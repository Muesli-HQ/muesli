import Accelerate
import Foundation
import Metal

/// Cohere Transcribe 2.0 and Nano on the GPU: audio in, text out. Not thread-safe; one transcription at a time.
public final class Engine: ChunkModel {
    public enum Mode: String, Sendable { case verbatim, clean }
    /// Where the encoder runs. The decoder always runs on the GPU.
    public enum EncoderBackend: String, Sendable { case gpu, neuralEngine = "ane" }
    /// Convenience decoder weight precision presets for fp16 bundles (pre-quantized bundles use their stored types).
    public enum DecoderPrecision: String, CaseIterable, Sendable {
        case int4      // all decoder roles in 4-bit (fastest, smallest)
        case balanced  // output head + MLP gate-up in 8-bit, rest in 4-bit
        case int8      // all decoder roles in 8-bit

        public var int4Roles: Set<Role> {
            switch self {
            case .int4: Set(Role.allCases)
            case .balanced: [.qkv, .selfO, .crossQ, .crossO, .down]
            case .int8: []
            }
        }
    }

    public struct Timing: Sendable {
        public var mel: Double = 0, encoder: Double = 0, decoder: Double = 0, cpuEncode: Double = 0, tokens = 0, steps = 0
        /// With a guess: how many rounds of checking it took, and how many of its tokens were right.
        public var guessRounds = 0, guessedRight = 0
        public var total: Double { mel + encoder + decoder }
        public init() {}
        mutating func add(_ t: Timing) {
            mel += t.mel; encoder += t.encoder; decoder += t.decoder; cpuEncode += t.cpuEncode
            tokens += t.tokens; steps += t.steps
            guessRounds += t.guessRounds; guessedRight += t.guessedRight
        }
    }

    let gpu: GPU
    public let model: Model
    public var folder: URL { model.folder }
    public var config: Model.Config { cfg }
    public var device: MTLDevice { gpu.device }
    public var gpuProfile: GPUProfile { gpu.profile }
    let detok: Detokenizer
    /// When set, every operation is timed on the GPU (slower; for finding where the time goes).
    public var profiler: Profiler?
    /// Research opt-in: encoder/decoder layer indices to skip (empty by default -> byte-identical path).
    public var skipEncLayers: Set<Int> = []
    public var skipDecLayers: Set<Int> = []
    let cfg: Model.Config
    /// Set when the encoder runs on the Neural Engine (Core ML) instead of the GPU.
    private let neural: NeuralEncoder?
    /// The Neural Engine path's two sets of chunk buffers, and the command queue the pipelined path makes mel on, so
    /// it never waits behind the decoder's command buffers.
    private var slots: [NeuralSlot] = []
    private var melQueue: MTLCommandQueue?

    // sizes
    static let maxClipSeconds = 35.0
    let maxFrames: Int, maxT1: Int, maxT2: Int, maxT3: Int, maxLen: Int

    // Number of first depthwise output rows per dispatch. Its input tile fits in sub1p's storage.
    static let subTileRows = 192

    // encoder buffers
    let audioBuf, melBuf, melStats, melTw, melBinRange, convW, sub0, sub1, sub1p, sub2, sub2p: MTLBuffer
    let x, xn, h, qkv, ah, g, g2, enc: MTLBuffer
    let encCosSin, decCosSin: MTLBuffer
    // decoder buffers
    let crossKV, crossKNW, xd, dqkv, dah, dq, dh, logits, cacheK, cacheV, tokens, state, indirectArgs: MTLBuffer
    /// Decoder rows fed per step at most (Kernels.metal MAX_ROWS): the first step feeds the whole prompt.
    static let maxRows = 8
    // The decoder's matrices re-packed at load (see quantizeDecoder), when the bundle stores fp16 decoder weights.
    var packed: MTLBuffer?
    /// The decoder roles that run at 4 bits; the rest run as int8. For a bundle that stores its decoder matrices already
    /// quantized this is what the bundle holds, whatever `int4` asked for at init.
    public private(set) var int4Roles: Set<Role> = []
    /// How the bundle stores the encoder blocks' matrices: "fp16", "int8", or "mixed" when it holds both.
    public var encoderWeights: String {
        let matrices = ["ff1.gu.w", "ff1.down.w", "attn.qkv.w", "attn.o.w", "conv.pw1.w", "conv.pw2.w", "ff2.gu.w", "ff2.down.w"]
        let types = Set((0..<cfg.encoder.layers).flatMap { layer in matrices.map { model.entries["enc.\(layer).\($0)"]!.dtype } })
        return types == ["i8"] ? "int8" : types == ["f16"] ? "fp16" : "mixed"
    }
    var dec: DecoderRefs!
    var encRefs: EncoderRefs!
    /// The word timestamp heads and their tokenizer, made the first time timestamps are asked for (Engine+Timestamps.swift).
    var alignment: (heads: AlignmentHeads, tokenizer: AlignmentTokenizer)?
    /// Lazy research state for word-gated micro-beam search (--beam, OFF by default).
    var beamState: BeamState?
    /// Optional DFlash 2 speculative decoding sidecar (`draft_index.json` + `draft.bin`).
    public private(set) var dflash: DFlash?
    /// Toggle DFlash speculative decoding when a sidecar is loaded (defaults to `true` when loaded).
    public var useDFlash: Bool = true
    let cacheStrideLen: Int

    /// `int4`: decoder roles stored at 4 bits; the rest are int8. All 4-bit scores the same as fp16 (see README, Accuracy)
    /// and reads 37% fewer bytes per token than int8.
    /// `rows`: rows per simdgroup in a role's matrix-vector product (tuning).
    /// `encoder`: `.neuralEngine` runs the encoder through Core ML (encoder.mlmodelc, from tools/export_coreml.py). It
    /// loads in the background, and clips run on the GPU encoder until it is ready (see waitForNeuralEngine).
    public convenience init(folder: URL = Model.defaultFolder, decoderPrecision: DecoderPrecision,
                            encoder: EncoderBackend = .gpu) throws {
        try self.init(folder: folder, int4: decoderPrecision.int4Roles, encoder: encoder)
    }

    public init(folder: URL = Model.defaultFolder, int4: Set<Role> = Set(Role.allCases), rows: [Role: Int] = [:],
                encoder: EncoderBackend = .gpu, draftFolder: URL? = nil, draftProposals: Int = 15) throws {
        gpu = try GPU()
        model = try Model(device: gpu.device, folder: folder)
        cfg = model.config
        guard encoder != .neuralEngine || cfg.encoder.dim == 768 else {
            throw EngineError.badModel("the Neural Engine encoder supports Nano only; use the GPU for the 2.15B model")
        }
        neural = encoder == .neuralEngine ? try NeuralEncoder(folder: folder) : nil
        detok = try Detokenizer(folder: folder)

        maxFrames = Int(Engine.maxClipSeconds * 16000) / cfg.mel.hop + 1
        maxT1 = (maxFrames - 1) / 2 + 1
        maxT2 = (maxT1 - 1) / 2 + 1
        maxT3 = (maxT2 - 1) / 2 + 1
        maxLen = cfg.max_length
        let D = cfg.encoder.dim, F = cfg.encoder.ffn, DD = cfg.decoder.dim, L = cfg.decoder.layers
        let device = gpu.device
        func b(_ n: Int) -> MTLBuffer { device.makeBuffer(length: max(n, 16), options: .storageModeShared)! }
        func bp(_ n: Int) -> MTLBuffer { device.makeBuffer(length: max(n, 16), options: .storageModePrivate)! }
        audioBuf = b(Int(Engine.maxClipSeconds * 16000 + 16000) * 4)
        melBuf = b(maxFrames * 128 * 4)
        melStats = b(128 * 8)
        // 512-point real FFT twiddles W_512^k for k in 0..<256, plus sparse [kStart, kEnd) per mel bin
        let nFft = cfg.mel.n_fft, nb = nFft / 2 + 1
        var tw = [SIMD2<Float>](repeating: .zero, count: nFft / 2)
        for k in 0..<(nFft / 2) {
            let a = -2.0 * Double.pi * Double(k) / Double(nFft)
            tw[k] = SIMD2<Float>(Float(cos(a)), Float(sin(a)))
        }
        melTw = device.makeBuffer(bytes: tw, length: tw.count * 8)!
        let filters = model.floats("mel.filters")
        var binRanges = [SIMD2<Int32>](repeating: .zero, count: cfg.mel.bins)
        for b in 0..<cfg.mel.bins {
            var lo = nb, hi = 0
            for k in 0..<nb where filters[b * nb + k] != 0 {
                if k < lo { lo = k }
                hi = k + 1
            }
            binRanges[b] = lo < hi ? SIMD2<Int32>(Int32(lo), Int32(hi)) : .zero
        }
        melBinRange = device.makeBuffer(bytes: binRanges, length: binRanges.count * 8)!

        // Transpose depthwise/conv0 weights from [C][9] to [9][C] for coalesced GPU loads.
        let modelRef = model
        var convWeights: [Float] = []
        func appendTransposed(_ name: String, channels: Int) -> Int {
            let off = convWeights.count * 4
            let src = modelRef.floats(name)
            convWeights.reserveCapacity(convWeights.count + 9 * channels)
            for k in 0..<9 {
                for c in 0..<channels { convWeights.append(src[c * 9 + k]) }
            }
            return off
        }
        let subConv0WOff = appendTransposed("sub.conv0.w", channels: 256)
        let subDw1WOff = appendTransposed("sub.dw1.w", channels: 256)
        let subDw2WOff = appendTransposed("sub.dw2.w", channels: 256)
        let encDwWOffs = (0..<cfg.encoder.layers).map { appendTransposed("enc.\($0).conv.dw.w", channels: D) }
        convW = device.makeBuffer(bytes: convWeights, length: convWeights.count * 4)!
        // Serial dispatches let each stage reuse the previous stage's scratch. Keep sub0 free
        // for split-K from the sub2p -> x projection onward, then for the cross-KV transpose.
        let dflashDisabled = ProcessInfo.processInfo.environment["COHERE_METAL_DISABLE_DFLASH"] == "1"
        let explicitDraft = draftFolder
        let resolvedDraftFolder: URL? = dflashDisabled
            ? nil
            : (explicitDraft ?? (DFlash.sidecarPresent(in: folder) ? folder : nil))
        let hasDraft = resolvedDraftFolder != nil && draftProposals > 0
        let clampedProposals = max(1, min(draftProposals, 15))
        let cacheStride = hasDraft ? (maxLen + 16) : maxLen
        cacheStrideLen = cacheStride
        let sub1Bytes = maxT2 * 32 * 256 * 2, sub2Bytes = maxT3 * 16 * 256 * 2
        let crossBytes = L * maxT3 * 2 * DD * 2
        let cacheBytes = L * cfg.decoder.kv_heads * cacheStride * cfg.decoder.head_dim * 2
        let tileBytes = (Self.subTileRows * 2 + 1) * 64 * 256 * 2
        sub0 = bp(max(tileBytes, sub1Bytes, crossBytes, cacheBytes))
        sub1 = bp(max(sub1Bytes, sub2Bytes, maxT3 * D * 4, crossBytes))
        sub1p = sub0
        sub2 = sub1
        sub2p = bp(max(sub2Bytes, maxT3 * max(F, 3 * D) * 2, cacheBytes))

        // Each block keeps the residual in x and alternates its intermediates between xn and h.
        x = sub1
        xn = bp(maxT3 * D * 2)
        h = sub2p
        qkv = h
        ah = xn
        g = h
        g2 = xn
        enc = xn

        // The transpose reads sub0 and writes crossKV. Self-attention fills its caches afterwards.
        crossKV = sub1
        cacheK = sub0
        cacheV = sub2p
        let cknW = b(L * cfg.decoder.head_dim * 4)
        for i in 0..<L {
            memcpy(cknW.contents().advanced(by: i * cfg.decoder.head_dim * 4),
                   model.buffer.contents().advanced(by: model.offset("dec.\(i).cross.kn")), cfg.decoder.head_dim * 4)
        }
        crossKNW = cknW
        let R = hasDraft ? max(Engine.maxRows, 1 + clampedProposals) : Engine.maxRows
        xd = bp(R * DD * 4)
        dqkv = bp(R * (cfg.decoder.heads + 2 * cfg.decoder.kv_heads) * cfg.decoder.head_dim * 2)
        dah = bp(R * DD * 2)
        dq = bp(R * DD * 2)
        dh = bp(R * cfg.decoder.ffn * 2)
        logits = bp(cfg.decoder.vocab * 4)
        tokens = b(cacheStride * 4)
        state = b(32)
        indirectArgs = b(16 * 12)
        if neural != nil {
            let samples = audioBuf.length / 4
            slots = try (0..<2).map { _ in try NeuralSlot(device: device, samples: samples, D: D) }
            melQueue = device.makeCommandQueue()
        }

        func ropeTablePacked(_ positions: Int, _ headDim: Int, _ theta: Double) -> MTLBuffer {
            let half = headDim / 2
            var cs = [SIMD2<Float>](repeating: .zero, count: positions * half)
            for p in 0..<positions {
                for i in 0..<half {
                    let inv = 1.0 / pow(theta, Double(2 * i) / Double(headDim))
                    let a = Double(p) * Double(Float(inv))  // torch computes inv_freq in fp32
                    cs[p * half + i] = SIMD2<Float>(Float(cos(Double(Float(a)))), Float(sin(Double(Float(a)))))
                }
            }
            return device.makeBuffer(bytes: cs, length: cs.count * 8)!
        }
        encCosSin = ropeTablePacked(maxT3 + 8, D / cfg.encoder.heads, cfg.encoder.rope_theta)
        decCosSin = ropeTablePacked(cacheStride + 8, cfg.decoder.head_dim, cfg.decoder.rope_theta)
        try warmPipelines()
        guard cfg.decoder.dim == 1024 else { throw EngineError.badModel("dec_next expects a decoder width of 1024") }
        guard cfg.prompts.values.allSatisfy({ $0.values.allSatisfy { $0.count <= Engine.maxRows } }) else { throw EngineError.badModel("prompt longer than \(Engine.maxRows)") }
        encRefs = try resolveEncoder(subConv0W: subConv0WOff, subDw1W: subDw1WOff, subDw2W: subDw2WOff, encDwW: encDwWOffs)
        try quantizeDecoder(int4: int4, rows: rows)
        if let resolvedDraftFolder, draftProposals > 0 {
            if explicitDraft != nil {
                dflash = try DFlash(gpu: gpu, model: model, dec: dec, int4Roles: int4Roles, folder: resolvedDraftFolder, proposals: clampedProposals)
            } else {
                do {
                    dflash = try DFlash(gpu: gpu, model: model, dec: dec, int4Roles: int4Roles, folder: resolvedDraftFolder, proposals: clampedProposals)
                } catch {
                    fputs("[cohere-metal] ignoring incompatible DFlash sidecar in \(resolvedDraftFolder.path): \(error.localizedDescription)\n", stderr)
                }
            }
        }
    }

    /// The decoder's matrices, by role. Each is stored as int8 (a scale per row) or 4-bit (a scale and offset per group
    /// of 32), chosen per role: `int4` lists the roles kept at 4 bits.
    public enum Role: String, CaseIterable, Sendable { case qkv, selfO = "self-o", crossQ = "cross-q", crossO = "cross-o", gateUp = "gate-up", down, head }

    /// One quantised matrix (either pre-packed in `model.buffer` or re-packed at load in `packed`), with the pipelines
    /// that multiply by it: one token, or several (the prompt).
    struct Mat {
        let wBuf: MTLBuffer
        let q: Int, s: Int  // offsets of the packed weights and of the scales inside `wBuf`
        let pipeline: MTLComputePipelineState
        let perGroup: Int
        let threads: Int
        let tgBytes: Int
        let multiRow: MTLComputePipelineState  // one row per simdgroup, up to maxRows tokens
        let multiPerGroup: Int
        let multiThreads: Int
    }

    /// Everything a decoder step binds, so encoding a step does no lookups.
    struct DecoderRefs {
        struct Layer {
            let qkv, selfO, crossQ, crossO, gateUp, down: Mat
            let inputNorm, crossNorm, mlpNorm: Int  // offsets in the model buffer: the RMSNorm weights before qkv, cross.q, gate-up
            let qNorm, kNorm, crossQNorm: Int
            let cache: Int, crossKV: Int  // offsets in cacheK/cacheV and crossKV
        }
        let layers: [Layer]
        let head: Mat
        let embed, finalNorm: Int
        let prep, selfAttn, selfAttnOne, crossAttn, next, embedRow: MTLComputePipelineState
        let selfAttnThreads, crossAttnThreads, selfAttnOneThreads, selfAttnOneGroups: Int
    }

    /// Prepares the decoder's matrices: pre-quantized tensors in weights.bin (`q4` or `i8`) are bound zero-copy from
    /// `model.buffer`, while any fp16 tensors are quantized once on the GPU into a private `packed` buffer.
    private func quantizeDecoder(int4: Set<Role>, rows rowChoice: [Role: Int]) throws {
        let dc = cfg.decoder
        let names: [(Role, String)] = [(.qkv, "self.qkv.w"), (.selfO, "self.o.w"), (.crossQ, "cross.q.w"), (.crossO, "cross.o.w"),
                                       (.gateUp, "mlp.gu.w"), (.down, "mlp.down.w")]
        let headName = model.entries["dec.head.w"] != nil ? "dec.head.w" : "dec.embed"
        var jobs: [(role: Role, name: String)] = [(.head, headName)]
        for i in 0..<dc.layers { jobs += names.map { ($0.0, "dec.\(i).\($0.1)") } }

        func q4Choice(_ role: Role) -> (lanes: Int, r: Int, threads: Int, tgCache: Bool) {
            switch role {
            case .qkv:    (8, 1, 128, true)
            case .selfO:  (32, 1, 64, false)
            case .crossQ: (32, 1, 256, true)
            case .crossO: (16, 1, 256, false)
            case .gateUp: (32, 1, 256, true)
            case .down:   (32, 1, 256, false)
            case .head:   (32, 2, 256, true)
            }
        }

        var runtimeJobs: [(role: Role, name: String)] = []
        var loc: [String: (buf: MTLBuffer, q: Int, s: Int, four: Bool)] = [:]
        var at: [String: (q: Int, s: Int)] = [:]
        var size = 0
        for job in jobs {
            let entry = model.entries[job.name]!
            if entry.dtype == "q4" || entry.dtype == "i8" {
                loc[job.name] = (model.buffer, entry.offset, model.offset(job.name + ".s"), entry.dtype == "q4")
                continue
            }
            runtimeJobs.append(job)
            let shape = entry.shape, rows = shape[0], K = shape[1]
            let four = int4.contains(job.role)
            let q = size, sc = q + (four ? rows * K / 2 : rows * K)
            size = (sc + (four ? rows * K / 32 * 4 : rows * 4) + 255) / 256 * 256
            at[job.name] = (q, sc)
        }
        if !runtimeJobs.isEmpty {
            let buffer = gpu.device.makeBuffer(length: size, options: .storageModePrivate)!
            let cb = gpu.queue.makeCommandBuffer()!
            let e = cb.makeComputeCommandEncoder(dispatchType: .concurrent)!
            let q8Pipe = try gpu.pipeline("quantize_rows"), q4Pipe = try gpu.pipeline("quantize_rows_q4")
            for job in runtimeJobs {
                let shape = model.entries[job.name]!.shape, (q, sc) = at[job.name]!
                var K = Int32(shape[1])
                e.setBuffer(model.buffer, offset: model.offset(job.name), index: 0)
                e.setBuffer(buffer, offset: q, index: 1)
                e.setBuffer(buffer, offset: sc, index: 2)
                e.setBytes(&K, length: 4, index: 3)
                if int4.contains(job.role) {
                    e.setComputePipelineState(q4Pipe)
                    e.dispatchThreads(MTLSize(width: shape[1] / 32, height: shape[0], depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
                } else {
                    e.setComputePipelineState(q8Pipe)
                    e.dispatchThreadgroups(MTLSize(width: shape[0], height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
                }
                loc[job.name] = (buffer, q, sc, int4.contains(job.role))
            }
            e.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            if let error = cb.error { throw error }
            packed = buffer
        } else {
            packed = nil
        }

        // Model.check makes every layer store a role's matrix the same way, so a role is 4-bit in all layers or in none.
        int4Roles = Set(jobs.filter { loc[$0.name]!.four }.map(\.role))

        func mat(_ name: String, _ role: Role) throws -> Mat {
            let (epi, norm): (Epi, Bool) = switch role {
            case .qkv, .crossQ: (.store, true)
            case .selfO, .crossO, .down: (.residual, false)
            case .gateUp: (.swiglu, true)
            case .head: (.argmax, true)
            }
            let info = loc[name]!
            let four = info.four, q = info.q, sc = info.s
            if four {
                let choice = q4Choice(role)
                let r = rowChoice[role] ?? choice.r
                let lanes = rowChoice[role] != nil ? 32 : choice.lanes
                let threads = rowChoice[role] != nil ? 256 : choice.threads
                let K = model.entries[name]!.shape[1]
                let kName = lanes == 32 ? "gemv_q4_r\(r)" : "gemv_q4_l\(lanes)_r\(r)"
                let pipeline = try gpu.pipeline(kName, ints: [0: epi.rawValue, 7: Int32(K / 32)], bools: [2: true, 4: norm, 5: choice.tgCache, 6: role == .head])
                let multiRow = try gpu.pipeline("gemv_q4_r1_rows", ints: [0: epi.rawValue, 7: Int32(K / 32)], bools: [2: true, 4: norm, 5: false, 6: false])
                let tgBytes = choice.tgCache ? (16 * (K / 32 + 1) + K / 32 + 8) * 4 : 16
                let perGroup = (threads / 32) * (32 / lanes) * r
                return Mat(wBuf: info.buf, q: q, s: sc, pipeline: pipeline, perGroup: perGroup, threads: threads, tgBytes: tgBytes,
                           multiRow: multiRow, multiPerGroup: 8, multiThreads: 256)
            } else {
                let r = rowChoice[role] ?? (role == .gateUp ? 2 : 4)
                let pipeline = try gpu.pipeline("gemv_q8_r\(r)", ints: [0: epi.rawValue], bools: [2: true, 4: norm, 6: role == .head])
                let multiRow = try gpu.pipeline("gemv_q8_r1_rows", ints: [0: epi.rawValue], bools: [2: true, 4: norm, 6: false])
                return Mat(wBuf: info.buf, q: q, s: sc, pipeline: pipeline, perGroup: 8 * r, threads: 256, tgBytes: 16,
                           multiRow: multiRow, multiPerGroup: 8, multiThreads: 256)
            }
        }
        let cacheStride = dc.kv_heads * cacheStrideLen * dc.head_dim * 2
        dec = DecoderRefs(
            layers: try (0..<dc.layers).map { i in
                let o = "dec.\(i)."
                return .init(qkv: try mat(o + "self.qkv.w", .qkv), selfO: try mat(o + "self.o.w", .selfO),
                             crossQ: try mat(o + "cross.q.w", .crossQ), crossO: try mat(o + "cross.o.w", .crossO),
                             gateUp: try mat(o + "mlp.gu.w", .gateUp), down: try mat(o + "mlp.down.w", .down),
                             inputNorm: model.offset(o + "input_layernorm"), crossNorm: model.offset(o + "post_attention_layernorm"),
                             mlpNorm: model.offset(o + "final_layernorm"),
                             qNorm: model.offset(o + "self.qn"), kNorm: model.offset(o + "self.kn"), crossQNorm: model.offset(o + "cross.qn"),
                             cache: i * cacheStride, crossKV: i * maxT3 * 2 * dc.dim * 2)
            },
            head: try mat(headName, .head), embed: model.offset("dec.embed"), finalNorm: model.offset("dec.norm"),
            prep: try gpu.pipeline("dec_prep"), selfAttn: try gpu.pipeline("dec_self_attn"),
            selfAttnOne: try gpu.pipeline("dec_self_attn_one"), crossAttn: try gpu.pipeline("dec_cross_attn"),
            next: try gpu.pipeline("dec_next"), embedRow: try gpu.pipeline("dec_embed"),
            selfAttnThreads: 128, crossAttnThreads: 256,
            selfAttnOneThreads: 256, selfAttnOneGroups: dc.heads)
    }

    /// Pre-resolved pipelines and offsets for one encoder GEMM across the M-tile buckets.
    enum GemmOp {
        case single(MTLComputePipelineState, tm: Int, tn: Int, sgs: Int)
        case splitK(split: MTLComputePipelineState, reduce: MTLComputePipelineState, tm: Int, tn: Int, sgs: Int, sk: Int)
    }

    struct GemmMat {
        let wBuf: MTLBuffer, w: Int, b: Int, s: Int  // s >= 0 when weights are int8 (per-row fp32 scales at offset s)
        let fullM5: Bool
        let opXS, opS, opM, opML, opL, opXL: GemmOp

        func pick(_ M: Int) -> GemmOp {
            // The 2.15B projections on M5 Pro change winners at multiples of 16.
            if fullM5 {
                if M <= 48 { return opXS }
                if M <= 64 { return opS }
                if M <= 80 { return opM }
                if M <= 96 { return opML }
                if M <= 128 { return opL }
                return opXL
            }
            if M <= 50 { return opXS }
            if M <= 110 { return opS }
            if M <= 190 { return opM }
            if M <= 250 { return opML }
            if M <= 2000 { return opL }
            return opXL
        }
    }

    /// Everything the encoder binds, resolved once at init so per-clip encoding does zero lookups or string allocations.
    struct EncoderRefs {
        struct Layer {
            let normFF1, normSelfAtt, normConv, normFF2: Int
            let ff1Gu, ff1Down, attnQkv, attnO, convPw1, convPw2, ff2Gu, ff2Down: GemmMat
            let attnQn, attnKn, convDwW, convDwB: Int
        }
        let melFrames, melStats, subConv0, subDw, rmsnorm, qkNormRope, attnEnc, dwconvSilu, crossKVNormTranspose: MTLComputePipelineState
        let melFilters, melWindow: Int
        let subConv0W, subConv0B, subDw1W, subDw1B, subDw2W, subDw2B: Int
        let subPw1, subPw2, subOut: GemmMat
        let encOutNorm: Int
        let layers: [Layer]
        let crossKV: GemmMat
    }

    /// New exports already store the decoder layers' K/V matrices back-to-back. Only older layouts need a copy.
    static func copyInterleavedCrossKV(_ weights: MTLBuffer, offsets: [Int], layerBytes: Int) throws -> MTLBuffer? {
        if zip(offsets, offsets.dropFirst()).allSatisfy({ $1 - $0 == layerBytes }) { return nil }
        guard let copy = weights.device.makeBuffer(length: offsets.count * layerBytes, options: .storageModeShared)
        else { throw EngineError.badModel("could not allocate cross-attention weights") }
        for (layer, offset) in offsets.enumerated() {
            memcpy(copy.contents().advanced(by: layer * layerBytes), weights.contents().advanced(by: offset), layerBytes)
        }
        return copy
    }

    // Representative frame counts in GemmMat.pick order. Use the same samples for warmup and dispatch.
    private var fullM5: Bool { cfg.encoder.dim == 1280 && gpu.profile == .apple10Compact }
    private var gemmSamples: [Int] { fullM5 ? [38, 61, 75, 93, 120, 400] : [38, 75, 138, 213, 400, 4600] }

    private func resolveEncoder(subConv0W: Int, subDw1W: Int, subDw2W: Int, encDwW: [Int]) throws -> EncoderRefs {
        let c = cfg.encoder, D = c.dim, F = c.ffn, dc = cfg.decoder, DD = dc.dim
        let samples = gemmSamples
        func gmat(_ wt: String, copy: MTLBuffer? = nil, _ bias: String?, N: Int, K: Int, epi: Epi) throws -> GemmMat {
            let paired = epi == .swiglu || epi == .glu
            let hasBias = bias != nil
            let isQ8 = model.entries[wt]?.dtype == "i8"
            let scaleOff = isQ8 ? model.offset(wt + ".s") : -1
            let prefix = isQ8 ? "gemm_q8" : "gemm"
            func makeOp(_ M: Int) throws -> GemmOp {
                if let sk = Engine.gemmSplitK(profile: gpu.profile, isQ8: isQ8, M: M, N: N, K: K, epi: epi) {
                    let pSplit = try gpu.pipeline("\(prefix)_splitk\(sk.sk)_\(sk.tm)x\(sk.tn)_\(sk.sgs)", ints: [0: epi.rawValue], bools: [1: hasBias])
                    let pRed = try gpu.pipeline("gemm_splitk\(sk.sk)_reduce", ints: [0: epi.rawValue], bools: [1: hasBias, 8: isQ8])
                    return .splitK(split: pSplit, reduce: pRed, tm: sk.tm, tn: sk.tn, sgs: sk.sgs, sk: sk.sk)
                }
                let t = Engine.gemmTile(profile: gpu.profile, isQ8: isQ8, M: M, N: N, K: K, paired: paired)
                let p = try gpu.pipeline("\(prefix)_\(t.0)x\(t.1)_\(t.2)", ints: [0: epi.rawValue], bools: [1: hasBias])
                return .single(p, tm: t.0, tn: t.1, sgs: t.2)
            }
            return GemmMat(wBuf: copy ?? model.buffer, w: copy == nil ? model.offset(wt) : 0,
                           b: bias.map { model.offset($0) } ?? 0, s: scaleOff,
                           fullM5: fullM5,
                           opXS: try makeOp(samples[0]), opS: try makeOp(samples[1]), opM: try makeOp(samples[2]),
                           opML: try makeOp(samples[3]), opL: try makeOp(samples[4]), opXL: try makeOp(samples[5]))
        }
        let layers = try (0..<c.layers).map { i in
            let o = "enc.\(i)."
            return EncoderRefs.Layer(
                normFF1: model.offset(o + "norm_feed_forward1"),
                normSelfAtt: model.offset(o + "norm_self_att"),
                normConv: model.offset(o + "norm_conv"),
                normFF2: model.offset(o + "norm_feed_forward2"),
                ff1Gu: try gmat(o + "ff1.gu.w", o + "ff1.gu.b", N: F, K: D, epi: .swiglu),
                ff1Down: try gmat(o + "ff1.down.w", o + "ff1.down.b", N: D, K: F, epi: .residual),
                attnQkv: try gmat(o + "attn.qkv.w", nil, N: 3 * D, K: D, epi: .store),
                attnO: try gmat(o + "attn.o.w", o + "attn.o.b", N: D, K: D, epi: .residual),
                convPw1: try gmat(o + "conv.pw1.w", o + "conv.pw1.b", N: D, K: D, epi: .glu),
                convPw2: try gmat(o + "conv.pw2.w", o + "conv.pw2.b", N: D, K: D, epi: .residual),
                ff2Gu: try gmat(o + "ff2.gu.w", o + "ff2.gu.b", N: F, K: D, epi: .swiglu),
                ff2Down: try gmat(o + "ff2.down.w", o + "ff2.down.b", N: D, K: F, epi: .residual),
                attnQn: model.offset(o + "attn.qn"),
                attnKn: model.offset(o + "attn.kn"),
                convDwW: encDwW[i],
                convDwB: model.offset(o + "conv.dw.b"))
        }
        let kvOffsets = (0..<dc.layers).map { model.offset("dec.\($0).cross.kv.w") }
        let kvCopy = try Self.copyInterleavedCrossKV(model.buffer, offsets: kvOffsets, layerBytes: 2 * DD * D * 2)
        return EncoderRefs(
            melFrames: try gpu.pipeline("mel_frames"),
            melStats: try gpu.pipeline("mel_stats"),
            subConv0: try gpu.pipeline("sub_conv0"),
            subDw: try gpu.pipeline("sub_dw"),
            rmsnorm: try gpu.pipeline(encoderKernels.rmsnorm),
            qkNormRope: try gpu.pipeline(encoderKernels.rope),
            attnEnc: try gpu.pipeline(encoderKernels.attention),
            dwconvSilu: try gpu.pipeline(encoderKernels.convolution),
            crossKVNormTranspose: try gpu.pipeline("cross_kv_norm_transpose"),
            melFilters: model.offset("mel.filters"),
            melWindow: model.offset("mel.window"),
            subConv0W: subConv0W,
            subConv0B: model.offset("sub.conv0.b"),
            subDw1W: subDw1W,
            subDw1B: model.offset("sub.dw1.b"),
            subDw2W: subDw2W,
            subDw2B: model.offset("sub.dw2.b"),
            subPw1: try gmat("sub.pw1.w", "sub.pw1.b", N: 256, K: 256, epi: .silu),
            subPw2: try gmat("sub.pw2.w", "sub.pw2.b", N: 256, K: 256, epi: .silu),
            subOut: try gmat("sub.out.w", "sub.out.b", N: D, K: 4096, epi: .float),
            encOutNorm: model.offset("enc.out_norm"),
            layers: layers,
            crossKV: try gmat("dec.0.cross.kv.w", copy: kvCopy, nil, N: dc.layers * 2 * DD, K: D, epi: .store))
    }

    // MARK: - public API

    /// With the Neural Engine encoder, waits until it has loaded and throws if it failed to. That takes a few seconds,
    /// or a few minutes the first time on a Mac while macOS compiles it; until then clips run on the GPU encoder.
    /// Returns at once on the GPU encoder.
    public func waitForNeuralEngine() throws {
        try neural?.wait()
    }

    /// Transcribes 16 kHz mono samples in [-1, 1).
    public func transcribe(_ audio: [Float], mode: Mode = .clean, language: String = "en") throws -> (text: String, timing: Timing) {
        let chunks = chunks(audio)
        if let neural, neural.ready, chunks.count > 1 { return try transcribePipelined(chunks, mode: mode, language: language) }
        return try transcribeChunks(chunks, mode: mode, language: language)
    }

    /// Runs the model once on a second of silence and drops the text. `transcribe` skips silence, so this is the way
    /// to keep the GPU's clocks up: call it every 200 ms or so while someone is speaking, and the real transcription is
    /// fast when they stop (README, "Latency after idle").
    public func keepWarm() throws {
        try transcribeSilence()
    }

    // MARK: - one chunk

    /// Frames after the feature extractor and after each of the three stride-2 subsampling convolutions.
    func frames(_ samples: Int) -> (T: Int, T1: Int, T2: Int, T3: Int) {
        let T = samples / cfg.mel.hop  // the frames the extractor keeps
        let T1 = (T - 1) / 2 + 1, T2 = (T1 - 1) / 2 + 1, T3 = (T2 - 1) / 2 + 1
        return (T, T1, T2, T3)
    }

    func transcribeChunk(_ audio: ArraySlice<Float>, mode: Mode, language: String) throws -> (String, Timing, Bool) {
        let r = try readChunk(audio, mode: mode, language: language)
        return (r.text, r.timing, r.hitCap)
    }

    /// One chunk's text, its timing, whether the decoder ran to its length cap without an end token, the
    /// tokens it wrote and, with `confidence`, the probability of each.
    /// `heads`: capture the CTC input and run the boundary head. CTC scoring waits for the decoded text.
    /// They read two encoder blocks (8 and 18 on Nano, 8 and 24 on the 2.15B model), which only the GPU encoder has, so a chunk with heads always encodes on the GPU.
    func readChunk(_ audio: ArraySlice<Float>, mode: Mode, language: String, heads: AlignmentHeads? = nil, confidence: Bool = false) throws
        -> (text: String, timing: Timing, hitCap: Bool, ids: [Int], probs: [Float]) {
        var timing = Timing()
        let (T, T1, T2, T3) = frames(audio.count)
        guard T >= 2 else { return ("", timing, false, [], []) }
        if heads == nil, neural?.bucket(for: T) != nil {
            // mel on the GPU, the encoder on the Neural Engine, then back to the GPU for everything after
            let slot = slots[0]
            let t0 = Date()
            guard let e = try encodeNeural(audio, slot, queue: gpu.queue, profiler: profiler) else { return ("", timing, false, [], []) }
            let d = try decode(T3: T3, cross: slot.enc, mode: mode, language: language, confidence: confidence) { _ in }
            let crossKV = d.cb.gpuEndTime - d.cb.gpuStartTime
            timing.mel = e.copy
            timing.encoder = e.seconds - e.copy + crossKV
            timing.decoder = Date().timeIntervalSince(t0) - e.seconds - crossKV
            timing.cpuEncode = d.cpuEncode
            timing.tokens = d.ids.count
            timing.steps = d.steps
            timing.guessRounds = d.guessRounds
            timing.guessedRight = d.guessedRight
            return (detok.decode(d.ids), timing, d.hitCap, d.ids, d.probs)
        }
        let t0 = Date()
        audio.withUnsafeBytes { _ = memcpy(audioBuf.contents(), $0.baseAddress!, $0.count) }
        timing.mel = Date().timeIntervalSince(t0)  // the copy; the features themselves are made on the GPU
        let t1 = Date()
        let d = try decode(T3: T3, cross: enc, mode: mode, language: language, confidence: confidence) { pass in
            encodeMel(pass, samples: audio.count, T: T, audio: audioBuf, mel: melBuf, stats: melStats)
            encodeEncoder(pass, T: T, T1: T1, T2: T2, T3: T3, heads: heads)
            heads?.encode(pass, T: T, T3: T3, mel: melBuf, melStats: melStats)
        }
        timing.encoder = d.cb.gpuEndTime - d.cb.gpuStartTime  // GPU time of the encoder
        timing.decoder = Date().timeIntervalSince(t1) - timing.encoder
        timing.cpuEncode = d.cpuEncode
        timing.tokens = d.ids.count
        timing.steps = d.steps
        timing.guessRounds = d.guessRounds
        timing.guessedRight = d.guessedRight
        return (detok.decode(d.ids), timing, d.hitCap, d.ids, d.probs)
    }

    /// Runs only mel + GPU encoder + word timestamp heads (skipping the decoder), for forced alignment of an existing transcript.
    /// `timing.encoder` is the wall-clock time of that pass, from the first command encoded to the GPU finishing, so
    /// `timing.total` is the whole call as the caller waits for it (as it is for a transcription, where the decoder's
    /// share holds the time off the GPU). `timing.cpuEncode` is the part of it spent encoding and submitting commands.
    func encodeForAlignment(_ audio: ArraySlice<Float>, heads: AlignmentHeads, classes: [Int]) throws -> Timing {
        var timing = Timing()
        let (T, T1, T2, T3) = frames(audio.count)
        guard T >= 2 else { return timing }
        let last = try AlignmentHeads.lastCapture(ctc: heads.config.ctc_layer, boundary: heads.config.boundary_layer,
                                                  layers: encRefs.layers.count)
        let t0 = Date()
        audio.withUnsafeBytes { _ = memcpy(audioBuf.contents(), $0.baseAddress!, $0.count) }
        timing.mel = Date().timeIntervalSince(t0)
        let t1 = Date()
        let cb = gpu.queue.makeCommandBuffer()!
        let pass = Pass(cb, profiler: profiler)
        encodeMel(pass, samples: audio.count, T: T, audio: audioBuf, mel: melBuf, stats: melStats)
        encodeEncoder(pass, T: T, T1: T1, T2: T2, T3: T3, heads: heads, through: last)
        heads.encode(pass, T: T, T3: T3, mel: melBuf, melStats: melStats)
        try heads.encodeCTC(pass, classes: classes, T3: T3)
        pass.end()
        cb.commit()
        timing.cpuEncode = Date().timeIntervalSince(t1)
        cb.waitUntilCompleted()
        if let error = cb.error { throw error }
        timing.encoder = Date().timeIntervalSince(t1)
        return timing
    }

    /// The decoder over one chunk's encoder output in `cross` (T3 rows): `prefix` encodes anything that must run first
    /// in the same command buffer (the GPU encoder), then come the cross-attention keys and values, then the steps.
    /// Returns the token ids, with `confidence` the softmax probability of each (otherwise none), the first command
    /// buffer, the steps encoded, the CPU time spent encoding the first, and whether the steps ran out before an end token.
    private func decode(T3: Int, cross: MTLBuffer, mode: Mode, language: String, confidence: Bool = false, prefix: (Pass) throws -> Void) throws
        -> (ids: [Int], probs: [Float], cb: MTLCommandBuffer, steps: Int, cpuEncode: Double, hitCap: Bool, guessRounds: Int, guessedRight: Int) {
        if let dflash, useDFlash, !confidence, skipDecLayers.isEmpty {
            return try decodeDFlash(dflash: dflash, T3: T3, cross: cross, mode: mode, language: language, prefix: prefix)
        }
        // decoder state
        let prompt = try cfg.prompt(language, mode)
        if confidence { try prepareBeamSearch() }
        let tok = tokens.contents().assumingMemoryBound(to: Int32.self)
        for (i, id) in prompt.enumerated() { tok[i] = Int32(id) }
        let st = state.contents().assumingMemoryBound(to: Int32.self)
        st[0] = Int32(prompt.count - 1); st[1] = 0; st[2] = Int32(prompt.count); st[3] = Int32(cacheStrideLen); st[4] = Int32(cfg.eos)

        let t1 = Date()
        let cb = gpu.queue.makeCommandBuffer()!
        let pass = Pass(cb, profiler: profiler)
        try prefix(pass)
        encodeCrossKV(pass, from: cross, T3: T3)
        encodeEmbedding(pass, rows: prompt.count)
        pass.end()
        cb.commit()
        let cpuEncode = Date().timeIntervalSince(t1)

        // Decoder steps (the first feeds the whole prompt, each later one a token), pipelined in 8-step chunks so the
        // GPU stays fed with zero bubbles while reducing CB overhead and checking unified-memory `st[1]` between chunks.
        let maxSteps = min(maxLen - prompt.count, Engine.tokenCap(encoderFrames: T3))
        initIndirectArgs(idle: false)
        var encodedSteps = 0
        var inflight: [MTLCommandBuffer] = [cb]
        while encodedSteps < maxSteps && st[1] == 0 {
            if Task.isCancelled { break }
            while inflight.count >= 2 { inflight.removeFirst().waitUntilCompleted() }
            if st[1] != 0 || Task.isCancelled { break }
            let n = min(8, maxSteps - encodedSteps)
            let cbStep = gpu.queue.makeCommandBuffer()!
            let stepPass = Pass(cbStep, profiler: profiler)
            let firstRows = encodedSteps == 0 ? prompt.count : 1
            if confidence {
                encodeScoredSteps(stepPass, bs: beamState!, score: .probability, count: n, S: T3, firstRows: firstRows)
            } else {
                encodeSteps(stepPass, count: n, S: T3, firstRows: firstRows)
            }
            stepPass.end()
            cbStep.commit()
            inflight.append(cbStep)
            encodedSteps += n
        }
        for c in inflight { c.waitUntilCompleted() }
        try Task.checkCancellation()
        if let error = cb.error ?? inflight.compactMap(\.error).first { throw error }
        let written = prompt.count..<min(Self.tokensWritten(st, maxLen: cacheStrideLen), prompt.count + maxSteps)
        let ids = written.map { Int(tok[$0]) }
        let probs = confidence ? Array(UnsafeBufferPointer(start: beamState!.probsBuf.contents().assumingMemoryBound(to: Float.self), count: maxLen)[written]) : []
        let hitCap = ids.count >= maxSteps && ids.last != cfg.eos
        return (ids, probs, cb, encodedSteps, cpuEncode, hitCap, 0, 0)
    }

    /// The prompt and the tokens decoded after it, from the decoder state. A step that ends the text leaves the position
    /// at the token before the one it wrote; a step that doesn't moves on to it. So when the steps run out first, the
    /// slot after the position still holds a token of an earlier clip.
    static func tokensWritten(_ st: UnsafePointer<Int32>, maxLen: Int) -> Int { min(Int(st[0]) + (st[1] == 0 ? 1 : 2), maxLen) }

    // MARK: - the Neural Engine path

    /// Buffers for one chunk in flight on the Neural Engine path, shared with the CPU so Core ML reads mel and writes
    /// the encoder's output in place. There are two, so the Neural Engine encodes the next chunk of a long recording
    /// while the GPU decodes this one.
    private final class NeuralSlot {
        let audio, mel, stats, enc: MTLBuffer
        let coreml: NeuralEncoder.Slot
        init(device: MTLDevice, samples: Int, D: Int) throws {
            func b(_ n: Int) -> MTLBuffer { device.makeBuffer(length: n, options: .storageModeShared)! }
            audio = b(samples * 4)
            mel = b(NeuralEncoder.buckets.last! * 128 * 4)  // Core ML reads a whole padded bucket
            stats = b(128 * 8)
            enc = b(NeuralEncoder.maxRows * D * 2)  // and writes a whole bucket's rows
            coreml = try NeuralEncoder.Slot(mel: mel, stats: stats, enc: enc)
        }
    }

    /// One chunk through mel (GPU, on `queue`) and the encoder (Neural Engine) into `slot.enc`. Safe to call off the
    /// calling thread with its own queue and no profiler. Returns the time spent copying the audio in and in all, in
    /// seconds; nil when the chunk is too short to transcribe.
    private func encodeNeural(_ audio: ArraySlice<Float>, _ slot: NeuralSlot, queue: MTLCommandQueue, profiler: Profiler?) throws
        -> (copy: Double, seconds: Double)? {
        let t0 = Date()
        let (T, T1, T2, T3) = frames(audio.count)
        guard T >= 2, let neural else { return nil }
        guard let bucket = neural.bucket(for: T) else { throw EngineError.badModel("no encoder function loaded for a clip of \(T) frames") }
        audio.withUnsafeBytes { _ = memcpy(slot.audio.contents(), $0.baseAddress!, $0.count) }
        let copy = Date().timeIntervalSince(t0)
        let cb = queue.makeCommandBuffer()!
        let pass = Pass(cb, profiler: profiler)
        encodeMel(pass, samples: audio.count, T: T, audio: slot.audio, mel: slot.mel, stats: slot.stats)
        pass.end()
        cb.commit()
        // the bucket's padding rows, zeroed while the GPU works (mel_frames writes rows < T only)
        memset(slot.mel.contents() + T * 128 * 4, 0, (bucket - T) * 128 * 4)
        cb.waitUntilCompleted()
        if let error = cb.error { throw error }
        try neural.run(slot.coreml, bucket: bucket, lens: [T, T1, T2, T3])
        return (copy, Date().timeIntervalSince(t0))
    }

    /// Several chunks on the Neural Engine path, pipelined: a worker thread runs mel and the encoder for chunk n + 1
    /// (its mel on a second command queue) while this thread decodes chunk n on the GPU, with two slots of buffers.
    /// `timing` is wall-clock honest: `encoder` counts only the time spent waiting for the encoder, plus the
    /// cross-attention keys and values.
    private func transcribePipelined(_ chunks: [ArraySlice<Float>], mode: Mode, language: String) throws -> (text: String, timing: Timing) {
        final class Shared {
            var results: [Result<(copy: Double, seconds: Double)?, Error>?]
            var cancelled = false
            let ready: [DispatchSemaphore]
            let free = DispatchSemaphore(value: 2)
            let done = DispatchGroup()
            init(_ n: Int) { results = Array(repeating: nil, count: n); ready = (0..<n).map { _ in DispatchSemaphore(value: 0) } }
        }
        let sh = Shared(chunks.count)
        let melQueue = self.melQueue!
        sh.done.enter()
        Thread.detachNewThread { [self] in
            defer { sh.done.leave() }
            for (i, chunk) in chunks.enumerated() {
                sh.free.wait()
                if sh.cancelled { return }
                sh.results[i] = Result { try encodeNeural(chunk, slots[i % 2], queue: melQueue, profiler: nil) }
                sh.ready[i].signal()
            }
        }
        defer {
            sh.cancelled = true
            sh.free.signal(); sh.free.signal()
            sh.done.wait()
        }
        var timing = Timing()
        var texts = [String](repeating: "", count: chunks.count)
        var redo: [(Int, Timing)] = []  // chunks that looped or hit the length cap: decoded again in halves at the end
        for (i, chunk) in chunks.enumerated() {
            let tw = Date()
            sh.ready[i].wait()
            let waited = Date().timeIntervalSince(tw)
            guard try sh.results[i]!.get() != nil, Self.peakAmplitude(chunk) >= Self.silencePeakThreshold else {
                sh.free.signal(); continue
            }
            let t1 = Date()
            let d = try decode(T3: frames(chunk.count).T3, cross: slots[i % 2].enc, mode: mode, language: language) { _ in }
            sh.free.signal()
            let crossKV = d.cb.gpuEndTime - d.cb.gpuStartTime
            var t = Timing()
            t.encoder = waited + crossKV
            t.decoder = Date().timeIntervalSince(t1) - crossKV
            t.cpuEncode = d.cpuEncode
            t.tokens = d.ids.count
            t.steps = d.steps
            let text = detok.decode(d.ids)
            if needsRecovery(chunk, text: text, hitCap: d.hitCap, depth: 0) { redo.append((i, t)); continue }
            timing.add(t)
            texts[i] = text
        }
        // Every chunk has been encoded by now, so the slots are free for the one-at-a-time path.
        for (i, spent) in redo {
            let (text, t) = try recover(chunks[i], mode: mode, language: language, depth: 0, spent: spent)
            timing.add(t)
            texts[i] = text
        }
        return (texts.filter { !$0.isEmpty }.joined(separator: Engine.separator(language)), timing)
    }

    // MARK: - encoding helpers

    enum Epi: Int32 { case store = 0, swiglu = 1, glu = 2, silu = 3, residual = 4, float = 5, argmax = 6 }

    /// Tile for the sequence matrix multiply (rows, columns, simdgroups), tuned across M3 Ultra, M4 Pro, M5 Pro,
    /// M5 Max, and M5 Ultra via `gemmbench` (fp16 and native Metal 4 int8).
    /// (768, 2304) and (768, 768) unpaired are the residual multiplies. They must never get 16x32/4 or 32x16/4: on
    /// some GPUs those tiles' simdgroups hold overlapping parts of the output, so the residual epilogue adds those
    /// elements twice and the two adds race (#7). `gemmbench residual` lists the tiles that do it on a GPU, and
    /// `gemmbench` leaves them out of a residual shape's ranking.
    static func gemmTile(profile: GPUProfile = .apple9Compact, isQ8: Bool = false, M: Int, N: Int, K: Int, paired: Bool) -> (Int, Int, Int) {
        switch profile {
        case .apple10Wide:
            if isQ8 {
                switch (N, K, paired) {
                case (2304, 768, true):  return M <= 50 ? (32, 16, 4) : M <= 110 ? (32, 16, 4) : (64, 32, 4)
                case (768, 2304, false): return (32, 32, 4)
                case (2304, 768, false): return M <= 110 ? (16, 32, 4) : (64, 32, 4)
                case (768, 768, true):   return M <= 110 ? (32, 16, 4) : (32, 16, 4)
                case (768, 768, false):  return M <= 110 ? (16, 32, 2) : (16, 64, 4)
                default: break
                }
            }
            switch (N, K, paired) {
            case (256, 256, false):  return M <= 2000 ? (16, 32, 4) : (32, 64, 4)
            case (768, 4096, false): return M <= 110 ? (16, 64, 4) : (32, 32, 4)
            case (2304, 768, true):  return M <= 50 ? (16, 32, 2) : M <= 110 ? (32, 32, 4) : (64, 64, 8)
            case (768, 2304, false): return M <= 110 ? (16, 64, 4) : (32, 32, 4)
            case (2304, 768, false): return M <= 50 ? (16, 32, 2) : M <= 110 ? (32, 32, 4) : (64, 64, 8)
            case (768, 768, true):   return M <= 110 ? (16, 32, 2) : (32, 32, 4)
            case (768, 768, false):  return M <= 110 ? (16, 32, 2) : (32, 32, 4)
            case (2048, 768, false): return M <= 110 ? (32, 32, 4) : (64, 64, 8)
            case (8192, 768, false): return M <= 50 ? (32, 16, 4) : M <= 110 ? (32, 32, 4) : (64, 128, 4)
            default: return (16, 32, 2)
            }

        case .apple10Compact:
            // 2.15B on M5 Pro. Use direct GEMMs here. Splitting K changed
            // decoded tokens on dev-other in both short buckets.
            if M <= 128 {
                switch (N, K, paired, isQ8) {
                case (3840, 1280, _, true) where M <= 96:
                    return M <= 64 ? (64, 64, 8) : (16, 32, 1)
                case (1280, 3840, false, true):
                    return M <= 48 ? (16, 64, 4) : M <= 80 ? (16, 16, 1) : (32, 16, 1)
                case (1280, 1280, _, true):
                    return M <= 80 ? (16, 32, 2) : (32, 16, 1)
                case (1280, 4096, false, false):
                    return M <= 48 ? (16, 64, 4) : (32, 32, 4)
                case (16384, 1280, false, false) where M <= 64:
                    return (64, 64, 8)
                default: break
                }
            }
            if isQ8 {
                switch (N, K, paired) {
                case (2304, 768, true):  return M <= 50 ? (16, 32, 2) : M <= 110 ? (32, 32, 2) : (16, 128, 4)
                case (768, 2304, false): return M <= 110 ? (16, 32, 2) : (32, 64, 2)
                case (2304, 768, false): return M <= 50 ? (16, 32, 4) : (16, 128, 4)
                case (768, 768, true):   return M <= 50 ? (16, 32, 4) : M <= 110 ? (16, 32, 2) : (32, 64, 2)
                case (768, 768, false):  return M <= 110 ? (32, 32, 4) : (16, 64, 2)
                default: break
                }
            }
            // fp16: the tiles tuned on an M5 Pro before #11. Same speed as #11's table there, and they keep the
            // transcripts unchanged. Every tile here has a gemm_q8 instantiation, for the int8 shapes not listed above.
            switch (N, K, paired) {
            case (256, 256, false): return (32, 32, 2)
            case (768, 4096, false): return M <= 250 ? (64, 64, 8) : (32, 64, 2)
            case (2304, 768, true):
                return M <= 50 ? (32, 32, 4) : M <= 110 ? (16, 32, 1) : M <= 190 ? (32, 32, 1) : M <= 250 ? (32, 64, 2) : (32, 32, 1)
            case (768, 2304, false): return M <= 250 ? (64, 64, 8) : (32, 64, 2)
            case (2304, 768, false):
                return M <= 110 ? (16, 32, 1) : M <= 190 ? (32, 32, 1) : M <= 250 ? (16, 32, 1) : (32, 64, 2)
            case (768, 768, true): return M <= 190 ? (32, 32, 4) : M <= 250 ? (64, 32, 4) : (32, 64, 2)
            case (768, 768, false): return M <= 190 ? (32, 32, 4) : M <= 250 ? (64, 64, 8) : (32, 64, 2)
            case (2048, 768, false): return M <= 50 ? (32, 32, 4) : M <= 110 ? (16, 32, 1) : M <= 190 ? (32, 32, 1) : M <= 250 ? (16, 64, 2) : (32, 64, 2)
            case (8192, 768, false):
                return M <= 50 ? (64, 64, 8) : M <= 110 ? (16, 32, 1) : M <= 190 ? (32, 64, 2) : M <= 250 ? (32, 32, 1) : (32, 64, 2)
            default: return (32, 64, 2)
            }

        case .apple9Wide:
            if isQ8 {
                switch (N, K, paired) {
                case (2304, 768, true):  return M <= 50 ? (16, 32, 4) : M <= 110 ? (8, 64, 4) : (8, 32, 2)
                case (768, 2304, false): return (8, 32, 2)
                case (2304, 768, false): return M <= 110 ? (16, 32, 4) : (16, 64, 4)
                case (768, 768, true):   return M <= 110 ? (8, 32, 2) : (16, 32, 4)
                case (768, 768, false):  return (8, 32, 2)
                default: break
                }
            }
            switch (N, K, paired) {
            case (256, 256, false):  return M <= 2000 ? (16, 32, 4) : (16, 64, 4)
            case (768, 4096, false): return M <= 50 ? (16, 32, 4) : M <= 110 ? (8, 32, 2) : (16, 32, 4)
            case (2304, 768, true):  return M <= 50 ? (16, 32, 4) : M <= 110 ? (8, 32, 2) : (8, 32, 2)
            case (768, 2304, false): return (8, 32, 2)
            case (2304, 768, false): return M <= 50 ? (16, 32, 4) : M <= 110 ? (8, 64, 4) : (16, 64, 2)
            case (768, 768, true):   return M <= 50 ? (16, 32, 4) : M <= 110 ? (8, 32, 2) : (16, 32, 4)
            case (768, 768, false):  return M <= 110 ? (8, 32, 2) : M <= 190 ? (8, 64, 4) : (32, 32, 4)
            case (2048, 768, false): return M <= 110 ? (8, 64, 4) : (16, 64, 4)
            case (8192, 768, false): return M <= 50 ? (16, 32, 2) : (16, 32, 2)
            default: return (16, 32, 2)
            }

        case .apple9Compact:
            switch (N, K, paired) {
            case (256, 256, false):  return M <= 2000 ? (32, 64, 2) : (64, 64, 8)
            case (768, 4096, false): return (16, 64, 4)
            case (2304, 768, true):  return (16, 32, 2)
            case (768, 2304, false): return M <= 50 ? (8, 64, 4) : (16, 32, 2)
            case (2304, 768, false): return (16, 32, 2)
            case (768, 768, true):   return M <= 50 ? (8, 64, 4) : M <= 110 ? (16, 32, 2) : (16, 64, 4)
            case (768, 768, false):  return M <= 50 ? (8, 32, 2) : M <= 110 ? (16, 32, 2) : (16, 64, 4)
            case (2048, 768, false): return M <= 80 ? (16, 32, 2) : M <= 160 ? (16, 64, 4) : (32, 32, 4)
            case (8192, 768, false): return M <= 50 ? (8, 64, 2) : (16, 32, 1)
            default: return (16, 32, 2)
            }
        }
    }

    /// Split-K configuration when splitting K beats single-pass GEMM (uses dead `sub0` scratch; never for crossKV).
    private static func gemmSplitK(profile: GPUProfile, isQ8: Bool, M: Int, N: Int, K: Int, epi: Epi) -> (tm: Int, tn: Int, sgs: Int, sk: Int)? {
        switch profile {
        case .apple10Wide:
            switch (N, K, epi) {
            case (768, 4096, .float):
                if M <= 110 { return (16, 32, 2, 4) }
                if M <= 450 { return (16, 64, 2, 4) }
                return nil
            case (2304, 768, .swiglu):
                if isQ8 {
                    if M <= 50 { return (8, 32, 2, 2) }
                    return nil
                } else {
                    if M <= 50 { return (16, 64, 4, 4) }
                    if M <= 110 { return (32, 32, 2, 2) }
                    return nil
                }
            case (768, 2304, .residual):
                if M <= 50 { return (8, 32, 2, 2) }
                if M <= 110 { return (16, 32, 2, 4) }
                if M <= 450 { return isQ8 ? (16, 64, 4, 2) : (16, 64, 2, 4) }
                return nil
            case (2304, 768, .store):
                if isQ8 && M <= 50 { return (8, 32, 2, 2) }
                return nil
            case (768, 768, .glu):
                if M <= 50 { return (8, 32, 2, 2) }
                if M <= 110 { return (16, 32, 2, 4) }
                if !isQ8 && M <= 450 { return (16, 64, 4, 2) }
                return nil
            case (768, 768, .residual):
                if M <= 50 { return (16, 64, 4, 4) }
                if M <= 110 { return (16, 32, 2, 4) }
                return nil
            default:
                return nil
            }

        case .apple10Compact:
            if !isQ8 {
            // fp16: main's M5 Pro split-K. Preserve baseline SK counts per bucket so K-reduction rounding matches main on transcripts and word timestamps.
            switch (N, K, epi) {
            case (768, 4096, .float):
                if M <= 50 { return (16, 32, 1, 4) }
                if M <= 110 { return (16, 32, 1, 2) }
                if M <= 190 { return (16, 32, 1, 4) }
                return nil
            case (768, 2304, .residual):
                if M <= 160 { return (16, 32, 1, 4) }
                return nil
            case (768, 768, .glu):
                if M <= 50 { return (16, 32, 1, 4) }
                if M <= 110 { return (16, 32, 1, 2) }
                return nil
            default:
                return nil
            }
            }
            // int8 encoder, from #11's M5 Pro measurements.
            switch (N, K, epi) {
            case (768, 2304, .residual):
                if M <= 50 { return (8, 32, 2, 2) }
                if M <= 110 { return (16, 64, 2, 4) }
                return nil
            case (768, 768, .glu):
                if M <= 110 { return (16, 64, 4, 2) }
                return nil
            case (768, 768, .residual):
                if M <= 50 { return (16, 32, 2, 4) }
                if M <= 110 { return (16, 64, 4, 2) }
                return nil
            default:
                return nil
            }

        case .apple9Wide:
            switch (N, K, epi) {
            case (768, 4096, .float):
                if M <= 50 { return (16, 32, 2, 4) }
                if M <= 110 { return (8, 32, 2, 4) }
                if M <= 450 { return (16, 32, 2, 2) }
                return nil
            case (2304, 768, .swiglu):
                if M <= 50 { return isQ8 ? (8, 32, 2, 2) : (16, 64, 4, 4) }
                return nil
            case (768, 2304, .residual):
                if M <= 110 { return (8, 32, 2, 4) }
                if M <= 450 { return (16, 32, 2, 2) }
                return nil
            case (2304, 768, .store):
                if M <= 50 { return (16, 32, 2, 4) }
                return nil
            case (768, 768, .glu):
                if M <= 50 { return isQ8 ? (16, 64, 4, 4) : (16, 32, 1, 4) }
                if M <= 110 { return (8, 32, 2, 4) }
                return nil
            case (768, 768, .residual):
                if M <= 110 { return (8, 32, 2, 4) }
                return nil
            default:
                return nil
            }

        case .apple9Compact:
            switch (N, K, epi) {
            case (768, 4096, .float):
                if M <= 50 { return (16, 64, 4, 4) }
                if M <= 450 { return (16, 32, 2, 4) }
                return nil
            case (2304, 768, .swiglu):
                if M <= 50 { return isQ8 ? (8, 32, 2, 2) : (8, 64, 2, 4) }
                return nil
            case (768, 2304, .residual):
                if M <= 50 { return (8, 32, 2, 4) }
                if M <= 110 { return (16, 32, 2, 4) }
                if M <= 450 { return (16, 32, 2, 2) }
                return nil
            case (768, 768, .glu):
                if M <= 50 { return (8, 32, 2, 4) }
                if M <= 110 { return isQ8 ? (16, 32, 2, 4) : (16, 32, 2, 2) }
                return nil
            case (768, 768, .residual):
                if M <= 50 { return (8, 32, 2, 4) }
                return nil
            default:
                return nil
            }
        }
    }


    func gemm(_ pass: Pass, _ label: String, x: (MTLBuffer, Int), mat: GemmMat, out: (MTLBuffer, Int),
                      M: Int, N: Int, K: Int, scale: Float = 1) {
        var params = (Int32(M), Int32(N), Int32(K), scale)
        switch mat.pick(M) {
        case let .splitK(pSplit, pRed, tm, tn, sgs, sk):
            var e = pass.begin(label)
            e.setComputePipelineState(pSplit)
            e.setBuffer(x.0, offset: x.1, index: 0)
            e.setBuffer(mat.wBuf, offset: mat.w, index: 1)
            e.setBuffer(sub0, offset: 0, index: 2)
            e.setBytes(&params, length: 16, index: 3)
            e.dispatchThreadgroups(MTLSize(width: (N + tn - 1) / tn, height: (M + tm - 1) / tm, depth: sk),
                                   threadsPerThreadgroup: MTLSize(width: 32 * sgs, height: 1, depth: 1))
            e = pass.begin(label)
            e.setComputePipelineState(pRed)
            e.setBuffer(sub0, offset: 0, index: 0)
            e.setBuffer(model.buffer, offset: mat.b, index: 1)
            e.setBuffer(out.0, offset: out.1, index: 2)
            e.setBytes(&params, length: 16, index: 3)
            e.setBuffer(model.buffer, offset: mat.s >= 0 ? mat.s : 0, index: 4)
            e.dispatchThreads(MTLSize(width: N / 4, height: M, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        case let .single(p, tm, tn, sgs):
            let e = pass.begin(label)
            e.setComputePipelineState(p)
            e.setBuffer(x.0, offset: x.1, index: 0)
            e.setBuffer(mat.wBuf, offset: mat.w, index: 1)
            e.setBuffer(model.buffer, offset: mat.b, index: 2)
            e.setBuffer(out.0, offset: out.1, index: 3)
            e.setBytes(&params, length: 16, index: 4)
            if mat.s >= 0 { e.setBuffer(model.buffer, offset: mat.s, index: 5) }
            e.dispatchThreadgroups(MTLSize(width: (N + tn - 1) / tn, height: (M + tm - 1) / tm, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: 32 * sgs, height: 1, depth: 1))
        }
    }

    struct BoundState {
        var bufs = [ObjectIdentifier?](repeating: nil, count: 10)
        var offs = [Int](repeating: -1, count: 10)
        mutating func bind(_ e: MTLComputeCommandEncoder, _ buf: MTLBuffer, offset: Int, index: Int) {
            let id = ObjectIdentifier(buf)
            if bufs[index] == id {
                if offs[index] != offset {
                    e.setBufferOffset(offset, index: index)
                    offs[index] = offset
                }
            } else {
                e.setBuffer(buf, offset: offset, index: index)
                bufs[index] = id
                offs[index] = offset
            }
        }
        mutating func bytes(_ e: MTLComputeCommandEncoder, _ ptr: UnsafeRawPointer, length: Int, index: Int) {
            e.setBytes(ptr, length: length, index: index)
            bufs[index] = nil
            offs[index] = -1
        }
        mutating func reset() {
            for i in 0..<10 { bufs[i] = nil; offs[i] = -1 }
        }
    }

    /// y = W x for `rows` consecutive rows of x (row stride K) into rows of y (stride N). norm: offset of the RMSNorm
    /// weight in front of this matrix (for the pipelines built with NORM). xOffset: byte offset of the first row.
    func gemv(_ pass: Pass, _ label: String, _ w: Mat, x: MTLBuffer, xOffset: Int = 0, out: MTLBuffer, N: Int, K: Int,
                      rows: Int, norm: Int = 0, indirectSlot: Int = -1, stateBuf: MTLBuffer? = nil, bound: inout BoundState) {
        let e = pass.begin(label)
        if profiler != nil { bound.reset() }
        let multi = rows > 1
        e.setComputePipelineState(multi ? w.multiRow : w.pipeline)
        bound.bind(e, w.wBuf, offset: w.q, index: 0)
        bound.bind(e, x, offset: xOffset, index: 1)
        bound.bind(e, w.wBuf, offset: w.s, index: 2)
        bound.bind(e, out, offset: 0, index: 3)
        var params = (Int32(N), Int32(K), Int32(rows), Float(1), Float(cfg.decoder.eps))
        bound.bytes(e, &params, length: 20, index: 4)
        bound.bind(e, stateBuf ?? state, offset: 0, index: 5)
        bound.bind(e, model.buffer, offset: norm, index: 6)
        e.setThreadgroupMemoryLength(multi ? 16 : w.tgBytes, index: 0)
        let th = multi ? w.multiThreads : w.threads
        if indirectSlot >= 0 && !multi {
            e.dispatchThreadgroups(indirectBuffer: indirectArgs, indirectBufferOffset: indirectSlot * 12,
                                   threadsPerThreadgroup: MTLSize(width: th, height: 1, depth: 1))
        } else {
            let pg = multi ? w.multiPerGroup : w.perGroup
            e.dispatchThreadgroups(MTLSize(width: (N + pg - 1) / pg, height: 1, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: th, height: 1, depth: 1))
        }
    }

    func rmsnorm(_ pass: Pass, x xin: MTLBuffer, wOff: Int, y: MTLBuffer, rows: Int, D: Int, eps: Double) {
        let e = pass.begin("enc rmsnorm")
        e.setComputePipelineState(encRefs.rmsnorm)
        e.setBuffer(xin, offset: 0, index: 0)
        e.setBuffer(model.buffer, offset: wOff, index: 1)
        e.setBuffer(y, offset: 0, index: 2)
        var params = (Int32(D), Float(eps))
        e.setBytes(&params, length: 8, index: 3)
        e.dispatchThreadgroups(MTLSize(width: rows, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
    }

    func normRope(_ pass: Pass, buf: (MTLBuffer, Int), rows: Int, rowStride: Int, qHeads: Int,
                            kHeads: Int, qOff: Int, kOff: Int, qwOff: Int, kwOff: Int, rope: Bool, eps: Double) {
        let nsg = 4
        let e = pass.begin("qk_norm_rope")
        e.setComputePipelineState(encRefs.qkNormRope)
        e.setBuffer(buf.0, offset: buf.1, index: 0)
        e.setBuffer(model.buffer, offset: qwOff, index: 1)
        e.setBuffer(model.buffer, offset: kwOff, index: 2)
        e.setBuffer(encCosSin, offset: 0, index: 3)
        var params = (Int32(rowStride), Int32(qHeads), Int32(kHeads), Int32(qOff), Int32(kOff), Int32(0), Int32(rope ? 1 : 0), Float(eps))
        e.setBytes(&params, length: 32, index: 4)
        e.dispatchThreadgroups(MTLSize(width: rows, height: (qHeads + kHeads + nsg - 1) / nsg, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 32 * nsg, height: 1, depth: 1))
    }

    /// Log-mel frames of `audio` into `mel`, and their per-bin (mean, inverse std) into `stats`.
    func encodeMel(_ pass: Pass, samples: Int, T: Int, audio audioBuf: MTLBuffer, mel melBuf: MTLBuffer, stats melStats: MTLBuffer) {
        var e = pass.begin("mel")
        e.setComputePipelineState(encRefs.melFrames)
        e.setBuffer(audioBuf, offset: 0, index: 0)
        e.setBuffer(model.buffer, offset: encRefs.melWindow, index: 1)
        e.setBuffer(melTw, offset: 0, index: 2)
        e.setBuffer(model.buffer, offset: encRefs.melFilters, index: 3)
        e.setBuffer(melBinRange, offset: 0, index: 4)
        e.setBuffer(melBuf, offset: 0, index: 5)
        var nt = SIMD2<Int32>(Int32(samples), Int32(T)), pg = SIMD2<Float>(Float(cfg.mel.preemphasis), Float(cfg.mel.log_guard))
        e.setBytes(&nt, length: 8, index: 6)
        e.setBytes(&pg, length: 8, index: 7)
        e.dispatchThreadgroups(MTLSize(width: (T + 3) / 4, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        e = pass.begin("mel")
        e.setComputePipelineState(encRefs.melStats)
        e.setBuffer(melBuf, offset: 0, index: 0)
        e.setBuffer(melStats, offset: 0, index: 1)
        var tFrames = Int32(T), normEps = Float(cfg.mel.norm_eps)
        e.setBytes(&tFrames, length: 4, index: 2)
        e.setBytes(&normEps, length: 4, index: 3)
        e.dispatchThreadgroups(MTLSize(width: 4, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
    }

    /// The first two convolutions need only a tile of the large 256-channel intermediate.
    /// Each output at t reads rows 2t-1...2t+1. Recompute the shared row at each seam so that
    /// only the real beginning and end of the clip are padded with zeros.
    func encodeSubsampler(_ pass: Pass, T: Int, T1: Int, T2: Int, T3: Int) {
        let D = cfg.encoder.dim
        func dw(_ input: MTLBuffer, _ output: MTLBuffer, Ti: Int, To: Int, Fi: Int, wOff: Int, bOff: Int,
                firstRow: Int = 0, pad: Int = 1) {
            let e = pass.begin("sub_dw")
            e.setComputePipelineState(encRefs.subDw)
            e.setBuffer(input, offset: 0, index: 0)
            e.setBuffer(convW, offset: wOff, index: 1)
            e.setBuffer(model.buffer, offset: bOff, index: 2)
            e.setBuffer(output, offset: firstRow * (Fi / 2) * 256 * 2, index: 3)
            var dims = SIMD4<Int32>(Int32(Ti), Int32(To), Int32(Fi), Int32(pad))
            e.setBytes(&dims, length: 16, index: 4)
            e.dispatchThreadgroups(MTLSize(width: 1, height: (Fi / 2) / 4, depth: To), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        }

        for start in stride(from: 0, to: T2, by: Self.subTileRows) {
            let end = min(start + Self.subTileRows, T2)
            let first = max(0, 2 * start - 1)
            let count = min(T1, 2 * end) - first
            let e = pass.begin("sub_conv0")
            e.setComputePipelineState(encRefs.subConv0)
            e.setBuffer(melBuf, offset: 0, index: 0)
            e.setBuffer(convW, offset: encRefs.subConv0W, index: 1)
            e.setBuffer(model.buffer, offset: encRefs.subConv0B, index: 2)
            e.setBuffer(sub0, offset: 0, index: 3)
            var dims = SIMD2<Int32>(Int32(T), Int32(first))
            e.setBytes(&dims, length: 8, index: 4)
            e.setBuffer(melStats, offset: 0, index: 5)
            e.dispatchThreadgroups(MTLSize(width: 1, height: 16, depth: count),
                                   threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            dw(sub0, sub1, Ti: count, To: end - start, Fi: 64, wOff: encRefs.subDw1W, bOff: encRefs.subDw1B,
               firstRow: start, pad: start == 0 ? 1 : 0)
        }
        gemm(pass, "gemm silu 256x256", x: (sub1, 0), mat: encRefs.subPw1, out: (sub1p, 0), M: T2 * 32, N: 256, K: 256)
        dw(sub1p, sub2, Ti: T2, To: T3, Fi: 32, wOff: encRefs.subDw2W, bOff: encRefs.subDw2B)
        gemm(pass, "gemm silu 256x256", x: (sub2, 0), mat: encRefs.subPw2, out: (sub2p, 0), M: T3 * 16, N: 256, K: 256)
        gemm(pass, "gemm float \(D)x4096", x: (sub2p, 0), mat: encRefs.subOut, out: (x, 0), M: T3, N: D, K: 4096)
    }

    /// The encoder on the GPU: melBuf and melStats in, `enc` out.
    /// Forced alignment only needs the captured layers. Transcription still needs the normalized final output.
    func encodeEncoder(_ pass: Pass, T: Int, T1: Int, T2: Int, T3: Int, heads: AlignmentHeads? = nil,
                       through lastCapture: Int? = nil) {
        let c = cfg.encoder, D = c.dim, F = c.ffn
        encodeSubsampler(pass, T: T, T1: T1, T2: T2, T3: T3)
        var tBytes = Int32(T3)
        let count = lastCapture.map { $0 + 1 } ?? encRefs.layers.count
        for i in 0..<count {
            let l = encRefs.layers[i]
            if skipEncLayers.contains(i) {
                heads?.capture(pass, layer: i, x: x, rows: T3)
                continue
            }
            // feed-forward 1 (half step)
            rmsnorm(pass, x: x, wOff: l.normFF1, y: xn, rows: T3, D: D, eps: c.eps)
            gemm(pass, "gemm swiglu \(F)x\(D)", x: (xn, 0), mat: l.ff1Gu, out: (h, 0), M: T3, N: F, K: D)
            gemm(pass, "gemm residual \(D)x\(F)", x: (h, 0), mat: l.ff1Down, out: (x, 0), M: T3, N: D, K: F, scale: 0.5)
            // self-attention
            rmsnorm(pass, x: x, wOff: l.normSelfAtt, y: xn, rows: T3, D: D, eps: c.eps)
            gemm(pass, "gemm store \(3 * D)x\(D)", x: (xn, 0), mat: l.attnQkv, out: (qkv, 0), M: T3, N: 3 * D, K: D)
            normRope(pass, buf: (qkv, 0), rows: T3, rowStride: 3 * D, qHeads: c.heads, kHeads: c.heads, qOff: 0, kOff: D,
                       qwOff: l.attnQn, kwOff: l.attnKn, rope: true, eps: c.eps)
            var e = pass.begin("attn_enc")
            e.setComputePipelineState(encRefs.attnEnc)
            e.setBuffer(qkv, offset: 0, index: 0)
            e.setBuffer(ah, offset: 0, index: 1)
            e.setBytes(&tBytes, length: 4, index: 2)
            e.dispatchThreadgroups(MTLSize(width: (T3 + 31) / 32, height: c.heads, depth: 1), threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
            gemm(pass, "gemm residual \(D)x\(D)", x: (ah, 0), mat: l.attnO, out: (x, 0), M: T3, N: D, K: D)
            // convolution module
            rmsnorm(pass, x: x, wOff: l.normConv, y: xn, rows: T3, D: D, eps: c.eps)
            gemm(pass, "gemm glu \(D)x\(D)", x: (xn, 0), mat: l.convPw1, out: (g, 0), M: T3, N: D, K: D)
            e = pass.begin("dwconv_silu")
            e.setComputePipelineState(encRefs.dwconvSilu)
            e.setBuffer(g, offset: 0, index: 0)
            e.setBuffer(convW, offset: l.convDwW, index: 1)
            e.setBuffer(model.buffer, offset: l.convDwB, index: 2)
            e.setBuffer(g2, offset: 0, index: 3)
            e.setBytes(&tBytes, length: 4, index: 4)
            e.dispatchThreadgroups(MTLSize(width: D / 256, height: (T3 + 3) / 4, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            gemm(pass, "gemm residual \(D)x\(D)", x: (g2, 0), mat: l.convPw2, out: (x, 0), M: T3, N: D, K: D)
            // feed-forward 2 (half step)
            rmsnorm(pass, x: x, wOff: l.normFF2, y: xn, rows: T3, D: D, eps: c.eps)
            gemm(pass, "gemm swiglu \(F)x\(D)", x: (xn, 0), mat: l.ff2Gu, out: (h, 0), M: T3, N: F, K: D)
            gemm(pass, "gemm residual \(D)x\(F)", x: (h, 0), mat: l.ff2Down, out: (x, 0), M: T3, N: D, K: F, scale: 0.5)
            heads?.capture(pass, layer: i, x: x, rows: T3)
        }
        if lastCapture != nil { return }
        rmsnorm(pass, x: x, wOff: encRefs.encOutNorm, y: enc, rows: T3, D: D, eps: c.eps)
    }

    /// Cross-attention keys and values for every decoder layer from the encoder's output in `enc` (T3 rows), once per
    /// clip: one merged GEMM, then the key norm and a transpose into the head-first layout the decoder reads.
    func encodeCrossKV(_ pass: Pass, from enc: MTLBuffer, T3: Int) {
        let D = cfg.encoder.dim, dc = cfg.decoder, DD = dc.dim
        gemm(pass, "gemm store \(dc.layers * 2 * DD)x\(D)", x: (enc, 0), mat: encRefs.crossKV, out: (sub0, 0), M: T3, N: dc.layers * 2 * DD, K: D)
        let e = pass.begin("cross_kv_norm_transpose")
        e.setComputePipelineState(encRefs.crossKVNormTranspose)
        e.setBuffer(sub0, offset: 0, index: 0)
        e.setBuffer(crossKNW, offset: 0, index: 1)
        e.setBuffer(crossKV, offset: 0, index: 2)
        var ckvParams = (Int32(T3), Int32(maxT3), Int32(dc.layers), Int32(dc.heads), Float(dc.eps))
        e.setBytes(&ckvParams, length: 20, index: 3)
        e.dispatchThreadgroups(MTLSize(width: T3, height: dc.layers, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 32 * dc.heads, height: 1, depth: 1))
        // reset the self-attention cache is unnecessary: positions are written before they are read
    }

    /// GPU milliseconds per decoder step, for tuning: `idle` steps return at once (what a step costs in launches alone);
    /// otherwise full steps over S cross-attention keys (the end token is disabled so every step runs).
    func initIndirectArgs(idle: Bool) {
        let dc = cfg.decoder, DD = dc.dim
        let qkvN = (dc.heads + 2 * dc.kv_heads) * dc.head_dim
        let l0 = dec.layers[0]
        func grid(_ N: Int, _ pg: Int) -> UInt32 { UInt32((N + pg - 1) / pg) }
        let widths: [UInt32] = [
            grid(qkvN, l0.qkv.perGroup),
            UInt32(dec.selfAttnOneGroups),
            grid(DD, l0.selfO.perGroup),
            grid(DD, l0.crossQ.perGroup),
            UInt32(dc.heads),
            grid(DD, l0.crossO.perGroup),
            grid(dc.ffn, l0.gateUp.perGroup),
            grid(DD, l0.down.perGroup),
            grid(dc.vocab, dec.head.perGroup),
            1
        ]
        let p = indirectArgs.contents().assumingMemoryBound(to: UInt32.self)
        for (i, w) in widths.enumerated() {
            p[i * 3] = idle ? 0 : w
            p[i * 3 + 1] = idle ? 0 : 1
            p[i * 3 + 2] = idle ? 0 : 1
        }
    }

    public func stepCost(steps: Int, S: Int, idle: Bool) throws -> Double {
        let tok = tokens.contents().assumingMemoryBound(to: Int32.self)
        for i in 0..<maxLen { tok[i] = Int32(100 + i) }
        let st = state.contents().assumingMemoryBound(to: Int32.self)
        st[0] = 0; st[1] = idle ? 1 : 0; st[2] = 1; st[3] = Int32(maxLen); st[4] = -1
        initIndirectArgs(idle: idle)
        let cb = gpu.queue.makeCommandBuffer()!
        let pass = Pass(cb)
        encodeSteps(pass, count: steps, S: S, firstRows: 1)
        pass.end()
        cb.commit()
        cb.waitUntilCompleted()
        return (cb.gpuEndTime - cb.gpuStartTime) * 1000 / Double(steps)
    }

    /// x = embeddings of the prompt's tokens, one row each (later steps load theirs in dec_next).
    func encodeEmbedding(_ pass: Pass, rows: Int) {
        var M = Int32(rows)
        let e = pass.begin("dec_embed")
        e.setComputePipelineState(dec.embedRow)
        e.setBuffer(model.buffer, offset: dec.embed, index: 0)
        e.setBuffer(tokens, offset: 0, index: 1)
        e.setBuffer(xd, offset: 0, index: 2)
        e.setBuffer(state, offset: 0, index: 3)
        e.setBytes(&M, length: 4, index: 4)
        e.dispatchThreads(MTLSize(width: rows * cfg.decoder.dim, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
    }

    /// `count` decoder steps, the first feeding `firstRows` tokens (the prompt) and the rest one each. Every kernel reads
    /// the position from `state`, so the CPU needs to know nothing about where decoding has got to.
    private func encodeSteps(_ pass: Pass, count: Int, S: Int, firstRows: Int) {
        let dc = cfg.decoder, DD = dc.dim
        let qkvN = (dc.heads + 2 * dc.kv_heads) * dc.head_dim
        var sBytes = Int32(S), eps = Float(dc.eps), maxT3Bytes = Int32(maxT3)
        var numHeadPairs = Int32((dc.vocab + dec.head.perGroup - 1) / dec.head.perGroup)
        var numIndirect = Int32(10)
        let selfAttnSize = MTLSize(width: dec.selfAttnThreads, height: 1, depth: 1)
        let selfAttnOneSize = MTLSize(width: dec.selfAttnOneThreads, height: 1, depth: 1)
        let crossAttnSize = MTLSize(width: dec.crossAttnThreads, height: 1, depth: 1)
        var bound = BoundState()
        for step in 0..<count {
            let rows = step == 0 ? firstRows : 1
            var M = Int32(rows)
            let heads = MTLSize(width: dc.heads, height: rows, depth: 1)
            for (li, l) in dec.layers.enumerated() {
                if skipDecLayers.contains(li) { continue }
                gemv(pass, "gemv qkv (norm)", l.qkv, x: xd, out: dqkv, N: qkvN, K: DD, rows: rows, norm: l.inputNorm, indirectSlot: 0, bound: &bound)
                var e: MTLComputeCommandEncoder
                if rows == 1 {
                    e = pass.begin("dec_self_attn (one)")
                    if profiler != nil { bound.reset() }
                    e.setComputePipelineState(dec.selfAttnOne)
                } else {
                    e = pass.begin("dec_prep")
                    if profiler != nil { bound.reset() }
                    e.setComputePipelineState(dec.prep)
                }
                bound.bind(e, dqkv, offset: 0, index: 0)
                bound.bind(e, model.buffer, offset: l.qNorm, index: 1)
                bound.bind(e, model.buffer, offset: l.kNorm, index: 2)
                bound.bind(e, decCosSin, offset: 0, index: 3)
                bound.bind(e, cacheK, offset: l.cache, index: 4)
                bound.bind(e, cacheV, offset: l.cache, index: 5)
                bound.bind(e, state, offset: 0, index: 6)
                bound.bytes(e, &eps, length: 4, index: 7)
                if rows == 1 {
                    bound.bind(e, dah, offset: 0, index: 8)
                    e.dispatchThreadgroups(indirectBuffer: indirectArgs, indirectBufferOffset: 1 * 12,
                                           threadsPerThreadgroup: selfAttnOneSize)
                } else {
                    bound.bytes(e, &M, length: 4, index: 8)
                    e.dispatchThreadgroups(MTLSize(width: dc.heads + dc.kv_heads, height: rows, depth: 1),
                                           threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
                    e = pass.begin("dec_self_attn")
                    if profiler != nil { bound.reset() }
                    e.setComputePipelineState(dec.selfAttn)
                    bound.bind(e, dqkv, offset: 0, index: 0)
                    bound.bind(e, cacheK, offset: l.cache, index: 1)
                    bound.bind(e, cacheV, offset: l.cache, index: 2)
                    bound.bind(e, dah, offset: 0, index: 3)
                    bound.bind(e, state, offset: 0, index: 4)
                    bound.bytes(e, &M, length: 4, index: 5)
                    e.dispatchThreadgroups(heads, threadsPerThreadgroup: selfAttnSize)
                }
                gemv(pass, "gemv self.o", l.selfO, x: dah, out: xd, N: DD, K: DD, rows: rows, indirectSlot: 2, bound: &bound)
                gemv(pass, "gemv cross.q (norm)", l.crossQ, x: xd, out: dq, N: DD, K: DD, rows: rows, norm: l.crossNorm, indirectSlot: 3, bound: &bound)
                e = pass.begin("dec_cross_attn")
                if profiler != nil { bound.reset() }
                e.setComputePipelineState(dec.crossAttn)
                bound.bind(e, dq, offset: 0, index: 0)
                bound.bind(e, model.buffer, offset: l.crossQNorm, index: 1)
                bound.bind(e, crossKV, offset: l.crossKV, index: 2)
                bound.bind(e, dah, offset: 0, index: 3)
                bound.bind(e, state, offset: 0, index: 4)
                bound.bytes(e, &sBytes, length: 4, index: 5)
                bound.bytes(e, &eps, length: 4, index: 6)
                bound.bytes(e, &maxT3Bytes, length: 4, index: 7)
                if rows == 1 {
                    e.dispatchThreadgroups(indirectBuffer: indirectArgs, indirectBufferOffset: 4 * 12,
                                           threadsPerThreadgroup: crossAttnSize)
                } else {
                    e.dispatchThreadgroups(heads, threadsPerThreadgroup: crossAttnSize)
                }
                gemv(pass, "gemv cross.o", l.crossO, x: dah, out: xd, N: DD, K: DD, rows: rows, indirectSlot: 5, bound: &bound)
                gemv(pass, "gemv gate-up (norm)", l.gateUp, x: xd, out: dh, N: dc.ffn, K: DD, rows: rows, norm: l.mlpNorm, indirectSlot: 6, bound: &bound)
                gemv(pass, "gemv down", l.down, x: dh, out: xd, N: DD, K: dc.ffn, rows: rows, indirectSlot: 7, bound: &bound)
            }
            // only the last row's next token matters
            gemv(pass, "gemv head (norm)", dec.head, x: xd, xOffset: (rows - 1) * DD * 4, out: logits, N: dc.vocab, K: DD, rows: 1,
                 norm: dec.finalNorm, indirectSlot: (rows == 1 ? 8 : -1), bound: &bound)
            let e = pass.begin("dec_next")
            if profiler != nil { bound.reset() }
            e.setComputePipelineState(dec.next)
            bound.bind(e, logits, offset: 0, index: 0)
            bound.bind(e, tokens, offset: 0, index: 1)
            bound.bind(e, state, offset: 0, index: 2)
            bound.bytes(e, &numHeadPairs, length: 4, index: 3)
            bound.bind(e, model.buffer, offset: dec.embed, index: 4)
            bound.bind(e, xd, offset: 0, index: 5)
            bound.bind(e, indirectArgs, offset: 0, index: 6)
            bound.bytes(e, &numIndirect, length: 4, index: 7)
            if rows == 1 {
                e.dispatchThreadgroups(indirectBuffer: indirectArgs, indirectBufferOffset: 9 * 12,
                                       threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            } else {
                e.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            }
        }
    }

    // Model.check accepts only these two encoder layouts.
    private var encoderKernels: (rmsnorm: String, rope: String, attention: String, convolution: String) {
        cfg.encoder.dim == 768
            ? ("rmsnorm_rows", "qk_norm_rope96", "attn_enc", "dwconv_silu")
            : ("rmsnorm_rows1280", "qk_norm_rope160", "attn_enc160", "dwconv_silu1280")
    }

    /// Compiles every pipeline up front so the first transcription doesn't pay for it.
    private func warmPipelines() throws {
        let encQ8 = model.entries["enc.0.ff1.gu.w"]?.dtype == "i8"
        let D = cfg.encoder.dim, F = cfg.encoder.ffn
        let shapes: [(N: Int, K: Int, epi: Epi, bias: Bool, q8: Bool)] = [
            (256, 256, .silu, true, false), (D, 4096, .float, true, false),
            (F, D, .swiglu, true, encQ8), (D, F, .residual, true, encQ8), (3 * D, D, .store, false, encQ8),
            (D, D, .residual, true, encQ8), (D, D, .glu, true, encQ8),
            (cfg.decoder.layers * 2 * cfg.decoder.dim, D, .store, false, false),
        ]
        for shape in shapes {
            let prefix = shape.q8 ? "gemm_q8" : "gemm"
            for M in gemmSamples {
                if let sk = Engine.gemmSplitK(profile: gpu.profile, isQ8: shape.q8, M: M, N: shape.N, K: shape.K, epi: shape.epi) {
                    _ = try gpu.pipeline("\(prefix)_splitk\(sk.sk)_\(sk.tm)x\(sk.tn)_\(sk.sgs)", ints: [0: shape.epi.rawValue], bools: [1: shape.bias])
                    _ = try gpu.pipeline("gemm_splitk\(sk.sk)_reduce", ints: [0: shape.epi.rawValue], bools: [1: shape.bias, 8: shape.q8])
                } else {
                    let (tm, tn, sgs) = Engine.gemmTile(profile: gpu.profile, isQ8: shape.q8, M: M, N: shape.N, K: shape.K, paired: shape.epi == .swiglu || shape.epi == .glu)
                    _ = try gpu.pipeline("\(prefix)_\(tm)x\(tn)_\(sgs)", ints: [0: shape.epi.rawValue], bools: [1: shape.bias])
                }
            }
        }
        for name in [encoderKernels.rmsnorm, encoderKernels.rope, encoderKernels.attention, encoderKernels.convolution, "sub_conv0", "sub_dw",
                     "mel_frames", "mel_stats", "cross_kv_norm_transpose", "quantize_rows", "quantize_rows_q4",
                     "dec_prep", "dec_self_attn", "dec_self_attn_one",
                     "dec_cross_attn", "dec_next", "dec_embed"] {
            _ = try gpu.pipeline(name)
        }
    }
}
