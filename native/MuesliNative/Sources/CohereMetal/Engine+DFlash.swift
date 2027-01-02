import Foundation
import Metal

/// Optional DFlash 2 speculative decoding sidecar (`draft_index.json` + page-aligned `draft.bin`) for `Engine`.
/// Shares the target's token embedding, LM head, and precomputed cross-attention K/V cache.
public final class DFlash {
    public static let indexFilename = "draft_index.json"
    public static let weightsFilename = "draft.bin"

    public struct Config: Decodable {
        public let format_version: Int
        public let target_num_layers: Int
        public let target_layers: [Int]
        public let context_layers: [Int]
        public let num_hidden_layers: Int
        public let num_proposals: Int
        public let hidden_size: Int
        public let num_attention_heads: Int
        public let num_key_value_heads: Int
        public let head_dim: Int
        public let intermediate_size: Int
        public let rms_norm_eps: Double
        public let rope_theta: Double
        public let vocab_size: Int
        public let eos_token_id: Int
        public let conv_taps: Int
        public let conv_group: Int
        public let selector_top_k: Int
        public let selector_rank: Int
    }

    struct Index: Decodable {
        let config: Config
        let tensors: [String: Model.Entry]
    }

    struct MatRef {
        let wBuf: MTLBuffer
        let q: Int, s: Int
        let pipe8: MTLComputePipelineState
        let pipe16: MTLComputePipelineState?
        func pipe(rows: Int) -> MTLComputePipelineState {
            rows <= 8 ? pipe8 : (pipe16 ?? pipe8)
        }
    }

    struct ConvRef {
        let norm: Int
        let base: Int
        let proj: MatRef
    }

    struct LayerRef {
        let targetLayer: Int
        let qkv: MatRef
        let ctxKV: MatRef
        let selfO: MatRef
        let crossQ: MatRef
        let crossO: MatRef
        let gateUp: MatRef
        let down: MatRef
        let qNorm: Int, kNorm: Int, crossQNorm: Int
        let convSelf: ConvRef, convCross: ConvRef, convFfn: ConvRef
        let cacheOffset: Int
    }

    struct TargetLayerMM {
        let qkv, selfO, crossQ, crossO, gateUp, down: MatRef
    }

    public let config: Config
    public let proposals: Int
    public let folder: URL
    public let fileBytes: Int
    let buffer: MTLBuffer
    private let entries: [String: Model.Entry]
    private let library: MTLLibrary

    // Global offsets in `buffer`
    let hiddenNorm: Int
    let maskEmbed: Int
    let finalNorm: Int
    let selPrev: Int, selPrevS: Int
    let selNext: Int, selNextS: Int

    // Weights / Metal 4 matmul2d pipelines
    let fc: [MatRef]
    let layers: [LayerRef]
    let selGate: MatRef
    let targetLayers: [TargetLayerMM]
    let targetHeadVerify: MTLComputePipelineState
    let draftHeadLogits: MTLComputePipelineState

    // DFlash.metal pipelines
    let rmsnormPipe: MTLComputePipelineState
    let draftEmbedPipe: MTLComputePipelineState
    let verifyEmbedPipe: MTLComputePipelineState
    let convInPipe: MTLComputePipelineState
    let convOutPipe: MTLComputePipelineState
    let prepPipe: MTLComputePipelineState
    let ctxPrepPipe: MTLComputePipelineState
    let selfAttnPipe: MTLComputePipelineState
    let topCandidatesPipe: MTLComputePipelineState
    let proposePipe: MTLComputePipelineState
    let verifyCommitPipe: MTLComputePipelineState

    // Scratch & cache buffers
    let maxCacheLen: Int
    let cacheK: MTLBuffer
    let cacheV: MTLBuffer
    let fused: MTLBuffer
    let normHalf: MTLBuffer
    let dyn: MTLBuffer
    let convHalf: MTLBuffer
    let subOut: MTLBuffer
    let draftLogits: MTLBuffer
    let gates: MTLBuffer
    let topCands: MTLBuffer
    let verifyPairs: MTLBuffer
    let draftToks: MTLBuffer
    let indirectArgs: MTLBuffer

    public var scratchBytes: Int {
        cacheK.length + cacheV.length + fused.length + normHalf.length + dyn.length + convHalf.length + subOut.length
            + draftLogits.length + gates.length + topCands.length + verifyPairs.length
            + draftToks.length + indirectArgs.length
    }

    /// True when both sidecar files exist in `folder`.
    public static func sidecarPresent(in folder: URL, fileManager: FileManager = .default) -> Bool {
        fileManager.fileExists(atPath: folder.appendingPathComponent(indexFilename).path)
            && fileManager.fileExists(atPath: folder.appendingPathComponent(weightsFilename).path)
    }

    /// Validates draft config compatibility and every tensor's shape, dtype, alignment, and file bounds
    /// before mapping `draft.bin` into GPU memory.
    public static func validate(indexData: Data, targetConfig: Model.Config, fileLength: Int) throws -> Config {
        let idx = try JSONDecoder().decode(Index.self, from: indexData)
        try check(config: idx.config, targetConfig: targetConfig, entries: idx.tensors, fileLength: fileLength)
        return idx.config
    }

    static func check(config c: Config, targetConfig: Model.Config, entries: [String: Model.Entry], fileLength: Int) throws {
        let dc = targetConfig.decoder
        guard c.format_version == 2 else { throw EngineError.badModel("draft format_version \(c.format_version) != 2") }
        guard c.target_num_layers == dc.layers,
              c.hidden_size == dc.dim,
              c.hidden_size == 1024,
              c.num_attention_heads == dc.heads,
              c.num_key_value_heads == dc.kv_heads,
              c.head_dim == dc.head_dim,
              c.intermediate_size == dc.ffn,
              c.vocab_size == dc.vocab,
              c.vocab_size <= 16384,
              c.eos_token_id == targetConfig.eos,
              c.conv_taps == 2, c.conv_group == 16,
              c.num_hidden_layers > 0,
              c.target_layers.count == c.num_hidden_layers,
              c.target_layers.allSatisfy({ $0 >= 0 && $0 < dc.layers }),
              !c.context_layers.isEmpty,
              c.context_layers.allSatisfy({ $0 >= 0 && $0 < dc.layers }),
              Set(c.context_layers).count == c.context_layers.count,
              c.num_proposals >= 1 && c.num_proposals <= 15,
              c.selector_top_k >= 1 && c.selector_top_k <= 16,
              c.selector_rank > 0 && c.selector_rank % 4 == 0 else {
            throw EngineError.badModel("draft config does not match target decoder")
        }

        func checkBytes(_ name: String, shape: [Int], dtype: String) throws {
            guard let e = entries[name] else { throw EngineError.badModel("missing draft tensor \(name)") }
            guard e.dtype == dtype else { throw EngineError.badModel("draft tensor \(name) dtype \(e.dtype) != \(dtype)") }
            guard e.shape == shape else { throw EngineError.badModel("draft tensor \(name) shape \(e.shape) != \(shape)") }
            guard e.offset >= 0 && e.offset % 256 == 0 else { throw EngineError.badModel("draft tensor \(name) offset unaligned") }
            let count = shape.reduce(1, *)
            let bytes: Int
            switch dtype {
            case "f32": bytes = count * 4
            case "f16": bytes = count * 2
            case "i8": bytes = count
            case "q4":
                guard shape.count == 2, shape[1] % 32 == 0 else {
                    throw EngineError.badModel("draft q4 tensor \(name) invalid shape \(shape)")
                }
                bytes = count / 2
            default:
                throw EngineError.badModel("unsupported draft dtype \(dtype) for \(name)")
            }
            guard e.offset + bytes <= fileLength else {
                throw EngineError.badModel("draft tensor \(name) exceeds draft.bin length (\(fileLength))")
            }
        }

        func checkQuantMat(_ name: String, rows: Int, cols: Int, allowQ4: Bool = true) throws {
            guard let e = entries[name] else { throw EngineError.badModel("missing draft matrix \(name)") }
            guard cols % 128 == 0 else { throw EngineError.badModel("draft matrix \(name) K=\(cols) not multiple of 128") }
            if e.dtype == "q4" {
                guard allowQ4 else { throw EngineError.badModel("draft matrix \(name) must be i8") }
                try checkBytes(name, shape: [rows, cols], dtype: "q4")
                try checkBytes(name + ".s", shape: [rows, cols / 32, 2], dtype: "f16")
            } else if e.dtype == "i8" {
                try checkBytes(name, shape: [rows, cols], dtype: "i8")
                try checkBytes(name + ".s", shape: [rows], dtype: "f32")
            } else {
                throw EngineError.badModel("draft matrix \(name) unsupported dtype \(e.dtype)")
            }
        }

        let D = c.hidden_size, F = c.intermediate_size, V = c.vocab_size
        let qkvRows = (c.num_attention_heads + 2 * c.num_key_value_heads) * c.head_dim
        let convProjRows = 4 * D / c.conv_group

        for i in 0..<c.context_layers.count {
            try checkQuantMat("fc.\(i).w", rows: D, cols: D)
        }
        try checkBytes("hidden_norm", shape: [D], dtype: "f32")
        try checkBytes("mask_embed", shape: [D], dtype: "f32")
        try checkBytes("final_norm", shape: [D], dtype: "f32")

        for j in 0..<c.num_hidden_layers {
            try checkQuantMat("l.\(j).self.qkv.w", rows: qkvRows, cols: D)
            try checkQuantMat("l.\(j).self.o.w", rows: D, cols: D)
            try checkBytes("l.\(j).self.qn", shape: [c.head_dim], dtype: "f32")
            try checkBytes("l.\(j).self.kn", shape: [c.head_dim], dtype: "f32")
            try checkQuantMat("l.\(j).cross.q.w", rows: D, cols: D)
            try checkQuantMat("l.\(j).cross.o.w", rows: D, cols: D)
            try checkBytes("l.\(j).cross.qn", shape: [c.head_dim], dtype: "f32")
            try checkQuantMat("l.\(j).mlp.gu.w", rows: 2 * F, cols: D)
            try checkQuantMat("l.\(j).mlp.down.w", rows: D, cols: F)
            try checkBytes("l.\(j).self.norm", shape: [D], dtype: "f32")
            try checkBytes("l.\(j).cross.norm", shape: [D], dtype: "f32")
            try checkBytes("l.\(j).ffn.norm", shape: [D], dtype: "f32")
            for sub in ["self", "cross", "ffn"] {
                try checkBytes("l.\(j).\(sub).conv.base", shape: [2, 2, D], dtype: "f16")
                try checkQuantMat("l.\(j).\(sub).conv.proj.w", rows: convProjRows, cols: D)
            }
        }
        try checkQuantMat("sel.gate.w", rows: c.selector_rank, cols: D)
        try checkQuantMat("sel.prev", rows: V, cols: c.selector_rank, allowQ4: false)
        try checkQuantMat("sel.next", rows: V, cols: c.selector_rank, allowQ4: false)
    }

    init(gpu: GPU, model: Model, dec: Engine.DecoderRefs, int4Roles: Set<Engine.Role>, folder: URL, proposals requestedProposals: Int) throws {
        self.folder = folder
        let indexURL = folder.appendingPathComponent(Self.indexFilename)
        let binURL = folder.appendingPathComponent(Self.weightsFilename)
        guard FileManager.default.fileExists(atPath: indexURL.path),
              FileManager.default.fileExists(atPath: binURL.path) else {
            throw EngineError.missingModel("\(Self.indexFilename) or \(Self.weightsFilename) missing in \(folder.path)")
        }
        let idx = try JSONDecoder().decode(Index.self, from: Data(contentsOf: indexURL))
        let dc = model.config.decoder
        let c = idx.config

        let fd = open(binURL.path, O_RDONLY)
        guard fd >= 0 else { throw EngineError.missingModel(binURL.path) }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, let length = Int(exactly: st.st_size), length > 0, length <= gpu.device.maxBufferLength else {
            throw EngineError.badModel("cannot stat draft.bin")
        }
        guard length % Int(getpagesize()) == 0 else {
            throw EngineError.badModel("draft.bin is not page-aligned")
        }
        try Self.check(config: c, targetConfig: model.config, entries: idx.tensors, fileLength: length)

        let S = max(1, min(requestedProposals, c.num_proposals))
        guard S <= 15 else { throw EngineError.badModel("draft proposals \(S) exceeds max 15") }
        self.config = c
        self.proposals = S
        self.entries = idx.tensors

        guard let ptr = mmap(nil, length, PROT_READ, MAP_PRIVATE, fd, 0), ptr != MAP_FAILED else {
            throw EngineError.badModel("mmap draft.bin failed")
        }
        guard let buf = gpu.device.makeBuffer(bytesNoCopy: ptr, length: length, options: .storageModeShared,
                                              deallocator: { p, l in munmap(p, l) }) else {
            munmap(ptr, length)
            throw EngineError.badModel("could not wrap draft.bin in MTLBuffer")
        }
        self.buffer = buf
        self.fileBytes = length

        guard let metalURL = Bundle.module.url(forResource: "DFlash", withExtension: "metal") else {
            throw EngineError.missingKernels
        }
        let lib = try gpu.device.makeLibrary(source: String(contentsOf: metalURL, encoding: .utf8), options: try GPU.metal4Options())
        self.library = lib

        var mmCache: [String: MTLComputePipelineState] = [:]
        func dfPipe(_ name: String, epi: Engine.Epi? = nil) throws -> MTLComputePipelineState {
            let key = epi.map { "\(name)|e\($0.rawValue)" } ?? name
            if let cached = mmCache[key] { return cached }
            let fn: MTLFunction?
            if let epi {
                let cv = MTLFunctionConstantValues()
                var v = epi.rawValue
                cv.setConstantValue(&v, type: .int, index: 0)
                fn = try lib.makeFunction(name: name, constantValues: cv)
            } else {
                fn = lib.makeFunction(name: name)
            }
            guard let fn else { throw EngineError.badModel("missing DFlash kernel \(name)") }
            let pipe = try gpu.device.makeComputePipelineState(function: fn)
            mmCache[key] = pipe
            return pipe
        }

        rmsnormPipe = try dfPipe("dflash_rmsnorm")
        draftEmbedPipe = try dfPipe("dflash_draft_embed")
        verifyEmbedPipe = try dfPipe("dflash_verify_embed")
        convInPipe = try dfPipe("dflash_conv_in")
        convOutPipe = try dfPipe("dflash_conv_out")
        prepPipe = try dfPipe("dflash_prep")
        ctxPrepPipe = try dfPipe("dflash_ctx_prep")
        selfAttnPipe = try dfPipe("dflash_self_attn")
        topCandidatesPipe = try dfPipe("dflash_top_candidates")
        proposePipe = try dfPipe("dflash_propose")
        verifyCommitPipe = try dfPipe("dflash_verify_commit")

        func off(_ name: String) -> Int { idx.tensors[name]!.offset }
        hiddenNorm = off("hidden_norm")
        maskEmbed = off("mask_embed")
        finalNorm = off("final_norm")
        selPrev = off("sel.prev")
        selPrevS = off("sel.prev.s")
        selNext = off("sel.next")
        selNextS = off("sel.next.s")

        let need16 = (1 + S) > 8

        func makeMM(wBuf: MTLBuffer, q: Int, s: Int, isQ4: Bool, epi: Engine.Epi) throws -> MatRef {
            let p8 = try dfPipe(isQ4 ? "dflash_mm_q4_8" : "dflash_mm_q8_8", epi: epi)
            let p16 = need16 ? try dfPipe(isQ4 ? "dflash_mm_q4_16" : "dflash_mm_q8_16", epi: epi) : nil
            return MatRef(wBuf: wBuf, q: q, s: s, pipe8: p8, pipe16: p16)
        }

        func makeDraftMat(_ name: String, epi: Engine.Epi) throws -> MatRef {
            let e = idx.tensors[name]!
            let es = idx.tensors[name + ".s"]!
            return try makeMM(wBuf: buf, q: e.offset, s: es.offset, isQ4: e.dtype == "q4", epi: epi)
        }

        fc = try (0..<c.context_layers.count).map { i in
            try makeDraftMat("fc.\(i).w", epi: i == 0 ? .float : .residual)
        }

        let maxCache = model.config.max_length + 16
        self.maxCacheLen = maxCache
        let cacheStride = c.num_key_value_heads * maxCache * c.head_dim * 2

        layers = try (0..<c.num_hidden_layers).map { j in
            let qkv = try makeDraftMat("l.\(j).self.qkv.w", epi: .store)
            let qkvEntry = idx.tensors["l.\(j).self.qkv.w"]!
            let isQ4 = (qkvEntry.dtype == "q4")
            let K = qkvEntry.shape[1]
            let ctxQOff = qkv.q + (isQ4 ? 1024 * (K / 2) : 1024 * K)
            let ctxSOff = qkv.s + (isQ4 ? 1024 * (K / 32) * 4 : 1024 * 4)
            let ctxKV = try makeMM(wBuf: buf, q: ctxQOff, s: ctxSOff, isQ4: isQ4, epi: .store)

            func makeConv(_ sub: String) throws -> ConvRef {
                ConvRef(
                    norm: off("l.\(j).\(sub).norm"),
                    base: off("l.\(j).\(sub).conv.base"),
                    proj: try makeDraftMat("l.\(j).\(sub).conv.proj.w", epi: .float)
                )
            }
            return LayerRef(
                targetLayer: c.target_layers[j],
                qkv: qkv,
                ctxKV: ctxKV,
                selfO: try makeDraftMat("l.\(j).self.o.w", epi: .float),
                crossQ: try makeDraftMat("l.\(j).cross.q.w", epi: .store),
                crossO: try makeDraftMat("l.\(j).cross.o.w", epi: .float),
                gateUp: try makeDraftMat("l.\(j).mlp.gu.w", epi: .swiglu),
                down: try makeDraftMat("l.\(j).mlp.down.w", epi: .float),
                qNorm: off("l.\(j).self.qn"),
                kNorm: off("l.\(j).self.kn"),
                crossQNorm: off("l.\(j).cross.qn"),
                convSelf: try makeConv("self"),
                convCross: try makeConv("cross"),
                convFfn: try makeConv("ffn"),
                cacheOffset: j * cacheStride
            )
        }
        selGate = try makeDraftMat("sel.gate.w", epi: .float)

        targetLayers = try dec.layers.map { tl in
            TargetLayerMM(
                qkv: try makeMM(wBuf: tl.qkv.wBuf, q: tl.qkv.q, s: tl.qkv.s, isQ4: int4Roles.contains(.qkv), epi: .store),
                selfO: try makeMM(wBuf: tl.selfO.wBuf, q: tl.selfO.q, s: tl.selfO.s, isQ4: int4Roles.contains(.selfO), epi: .residual),
                crossQ: try makeMM(wBuf: tl.crossQ.wBuf, q: tl.crossQ.q, s: tl.crossQ.s, isQ4: int4Roles.contains(.crossQ), epi: .store),
                crossO: try makeMM(wBuf: tl.crossO.wBuf, q: tl.crossO.q, s: tl.crossO.s, isQ4: int4Roles.contains(.crossO), epi: .residual),
                gateUp: try makeMM(wBuf: tl.gateUp.wBuf, q: tl.gateUp.q, s: tl.gateUp.s, isQ4: int4Roles.contains(.gateUp), epi: .swiglu),
                down: try makeMM(wBuf: tl.down.wBuf, q: tl.down.q, s: tl.down.s, isQ4: int4Roles.contains(.down), epi: .residual)
            )
        }

        let headIsQ4 = int4Roles.contains(.head)
        targetHeadVerify = try dfPipe(headIsQ4 ? (need16 ? "dflash_mm_q4_16_n64" : "dflash_mm_q4_8_n64")
                                               : (need16 ? "dflash_mm_q8_16_n64" : "dflash_mm_q8_8_n64"), epi: .argmax)
        draftHeadLogits = try dfPipe(headIsQ4 ? (S > 8 ? "dflash_mm_q4_16_n64" : "dflash_mm_q4_8_n64")
                                              : (S > 8 ? "dflash_mm_q8_16_n64" : "dflash_mm_q8_8_n64"), epi: .float)

        let R = max(Engine.maxRows, 1 + S)
        let dev = gpu.device
        func bp(_ n: Int) -> MTLBuffer { dev.makeBuffer(length: max(n, 16), options: .storageModePrivate)! }
        func bs(_ n: Int) -> MTLBuffer { dev.makeBuffer(length: max(n, 16), options: .storageModeShared)! }
        let draftCacheBytes = c.num_hidden_layers * cacheStride
        cacheK = bp(draftCacheBytes)
        cacheV = bp(draftCacheBytes)
        fused = bp(R * dc.dim * 4)
        normHalf = bp(R * dc.dim * 2)
        dyn = bp(R * (4 * dc.dim / c.conv_group) * 4)
        convHalf = bp(R * dc.dim * 2)
        subOut = bp(R * dc.dim * 4)
        draftLogits = bp(S * dc.vocab * 4)
        gates = bp(S * c.selector_rank * 4)
        topCands = bp(S * c.selector_top_k * 8)
        let numHeadTG = (dc.vocab + 63) / 64
        verifyPairs = bp(R * numHeadTG * 8)
        draftToks = bs(R * 4)
        indirectArgs = bs(16 * 12)
    }

    func initIndirectArgs() {
        let S = proposals
        let R = 1 + S
        let slots: [(UInt32, UInt32, UInt32)] = [
            (UInt32(R * 4), 1, 1),          // 0: embed (R * 1024 / 256)
            (UInt32(256 / 32), 1, 1),       // 1: N=256 mm (conv.proj, sel.gate)
            (UInt32(R), 1, 1),              // 2: rmsnorm (R rows)
            (UInt32(2048 / 32), 1, 1),      // 3: N=2048 mm (qkv)
            (12, UInt32(R), 1),             // 4: prep (12 heads x R rows)
            (8, UInt32(R), 1),              // 5: self_attn / cross_attn (8 heads x R rows)
            (UInt32(1024 / 32), 1, 1),      // 6: N=1024 mm (o, crossQ, down, fc, ctxKV)
            (1, UInt32(R), 1),              // 7: conv_in / conv_out (1 x R x 256)
            (UInt32(3072 / 32), 1, 1),      // 8: N=3072 mm (mlp.gu)
            (UInt32(16384 / 64), 1, 1),     // 9: N=16384 mm (lm_head, 64 cols/TG)
            (UInt32(S), 1, 1),              // 10: top_candidates / draft final rmsnorm (S rows)
            (1, 1, 1),                      // 11: propose / verify_commit
            (4, UInt32(R), 1),              // 12: ctx_prep (4 kv_heads x R rows)
        ]
        let p = indirectArgs.contents().assumingMemoryBound(to: UInt32.self)
        for (i, g) in slots.enumerated() {
            p[i * 3 + 0] = g.0
            p[i * 3 + 1] = g.1
            p[i * 3 + 2] = g.2
        }
    }
}

extension Engine {
    /// Speculative decoding loop with DFlash 2. Called from `decode()` when `dflash != nil`.
    func decodeDFlash(dflash df: DFlash, T3: Int, cross: MTLBuffer, mode: Mode, language: String,
                      prefix: (Pass) throws -> Void) throws
        -> (ids: [Int], probs: [Float], cb: MTLCommandBuffer, steps: Int, cpuEncode: Double, hitCap: Bool,
            guessRounds: Int, guessedRight: Int) {
        let prompt = try cfg.prompt(language, mode)
        let maxSteps = min(maxLen - prompt.count, Engine.tokenCap(encoderFrames: T3))
        let tok = tokens.contents().assumingMemoryBound(to: Int32.self)
        for (i, id) in prompt.enumerated() { tok[i] = Int32(id) }
        let st = state.contents().assumingMemoryBound(to: Int32.self)
        st[0] = Int32(prompt.count - 1)
        st[1] = 0
        st[2] = Int32(prompt.count)
        st[3] = Int32(df.maxCacheLen)
        st[4] = Int32(cfg.eos)
        st[5] = Int32(prompt.count + maxSteps)
        st[6] = 0
        st[7] = 0

        let t1 = Date()
        let cb = gpu.queue.makeCommandBuffer()!
        let pass = Pass(cb, profiler: profiler)
        try prefix(pass)
        encodeCrossKV(pass, from: cross, T3: T3)
        encodeEmbedding(pass, rows: prompt.count)
        pass.end()
        cb.commit()
        let cpuEncode = Date().timeIntervalSince(t1)

        initIndirectArgs(idle: false)
        df.initIndirectArgs()

        let maxRounds = max(0, maxSteps - 1)
        let firstRounds = min(3, maxRounds)

        let cbPrefill = gpu.queue.makeCommandBuffer()!
        let prefillPass = Pass(cbPrefill, profiler: profiler)
        encodeDFlashPrompt(prefillPass, df: df, S: T3, promptRows: prompt.count)
        for _ in 0..<firstRounds {
            encodeDFlashRound(prefillPass, df: df, S: T3)
        }
        prefillPass.end()
        cbPrefill.commit()

        var roundsEncoded = firstRounds
        var inflight: [MTLCommandBuffer] = [cb, cbPrefill]
        let roundsPerCB = 4
        while roundsEncoded < maxRounds && st[1] == 0 {
            if Task.isCancelled { break }
            while inflight.count >= 2 { inflight.removeFirst().waitUntilCompleted() }
            if st[1] != 0 || Task.isCancelled { break }
            let n = min(roundsPerCB, maxRounds - roundsEncoded)
            let cbRound = gpu.queue.makeCommandBuffer()!
            let roundPass = Pass(cbRound, profiler: profiler)
            for _ in 0..<n {
                encodeDFlashRound(roundPass, df: df, S: T3)
            }
            roundPass.end()
            cbRound.commit()
            inflight.append(cbRound)
            roundsEncoded += n
        }
        for c in inflight { c.waitUntilCompleted() }
        try Task.checkCancellation()
        if let error = cb.error ?? inflight.compactMap(\.error).first { throw error }

        let writtenEnd = min(Self.tokensWritten(st, maxLen: df.maxCacheLen), prompt.count + maxSteps)
        let written = prompt.count..<writtenEnd
        let ids = written.map { Int(tok[$0]) }
        let hitCap = ids.count >= maxSteps && ids.last != cfg.eos
        return (ids, [], cb, roundsEncoded, cpuEncode, hitCap, Int(st[6]), Int(st[7]))
    }

    private func dfRmsNorm(_ pass: Pass, _ label: String, df: DFlash, x: MTLBuffer, xOffset: Int = 0,
                           wBuf: MTLBuffer, wOff: Int, y: MTLBuffer, rows: Int, useNorm: Bool = true,
                           indirectSlot: Int = -1, bound: inout BoundState) {
        let e = pass.begin(label)
        if profiler != nil { bound.reset() }
        e.setComputePipelineState(df.rmsnormPipe)
        bound.bind(e, x, offset: xOffset, index: 0)
        bound.bind(e, wBuf, offset: wOff, index: 1)
        bound.bind(e, y, offset: 0, index: 2)
        bound.bind(e, state, offset: 0, index: 3)
        var ef = SIMD2<Float>(Float(cfg.decoder.eps), useNorm ? 1.0 : 0.0)
        bound.bytes(e, &ef, length: 8, index: 4)
        if indirectSlot >= 0 {
            e.dispatchThreadgroups(indirectBuffer: df.indirectArgs, indirectBufferOffset: indirectSlot * 12,
                                   threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        } else {
            e.dispatchThreadgroups(MTLSize(width: rows, height: 1, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        }
    }

    private func dfMM(_ pass: Pass, _ label: String, pipe: MTLComputePipelineState, wBuf: MTLBuffer, q: Int, s: Int,
                      x: MTLBuffer, xOffset: Int = 0, out: MTLBuffer, N: Int, K: Int, rows: Int,
                      threads: Int = 128, colsPerTG: Int = 32,
                      indirectBuf: MTLBuffer? = nil, indirectSlot: Int = -1, bound: inout BoundState) {
        let e = pass.begin(label)
        if profiler != nil { bound.reset() }
        e.setComputePipelineState(pipe)
        bound.bind(e, wBuf, offset: q, index: 0)
        bound.bind(e, x, offset: xOffset, index: 1)
        bound.bind(e, wBuf, offset: s, index: 2)
        bound.bind(e, out, offset: 0, index: 3)
        var params = (Int32(N), Int32(K), Int32(rows), Float(1.0))
        bound.bytes(e, &params, length: 16, index: 4)
        bound.bind(e, state, offset: 0, index: 5)
        if let indirectBuf, indirectSlot >= 0 {
            e.dispatchThreadgroups(indirectBuffer: indirectBuf, indirectBufferOffset: indirectSlot * 12,
                                   threadsPerThreadgroup: MTLSize(width: threads, height: 1, depth: 1))
        } else {
            e.dispatchThreadgroups(MTLSize(width: (N + colsPerTG - 1) / colsPerTG, height: 1, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: threads, height: 1, depth: 1))
        }
    }

    private func encodeDFlashPrompt(_ pass: Pass, df: DFlash, S: Int, promptRows: Int) {
        let dc = cfg.decoder, DD = dc.dim
        let qkvN = (dc.heads + 2 * dc.kv_heads) * dc.head_dim
        var sBytes = Int32(S), eps = Float(dc.eps), maxT3Bytes = Int32(maxT3)
        var M = Int32(promptRows)
        var numHeadPairs = Int32((dc.vocab + dec.head.perGroup - 1) / dec.head.perGroup)
        var numIndirect = Int32(13)
        let selfAttnSize = MTLSize(width: dec.selfAttnThreads, height: 1, depth: 1)
        let crossAttnSize = MTLSize(width: dec.crossAttnThreads, height: 1, depth: 1)
        let heads = MTLSize(width: dc.heads, height: promptRows, depth: 1)
        var bound = BoundState()

        let ctxMap: [Int: Int] = Dictionary(uniqueKeysWithValues: df.config.context_layers.enumerated().map { ($1, $0) })
        for (li, l) in dec.layers.enumerated() {
            let tm = df.targetLayers[li]
            dfRmsNorm(pass, "df prompt norm", df: df, x: xd, wBuf: model.buffer, wOff: l.inputNorm, y: df.normHalf, rows: promptRows, bound: &bound)
            dfMM(pass, "df prompt qkv", pipe: tm.qkv.pipe(rows: promptRows), wBuf: tm.qkv.wBuf, q: tm.qkv.q, s: tm.qkv.s,
                 x: df.normHalf, out: dqkv, N: qkvN, K: DD, rows: promptRows, bound: &bound)
            var e = pass.begin("df prompt prep")
            if profiler != nil { bound.reset() }
            e.setComputePipelineState(dec.prep)
            bound.bind(e, dqkv, offset: 0, index: 0)
            bound.bind(e, model.buffer, offset: l.qNorm, index: 1)
            bound.bind(e, model.buffer, offset: l.kNorm, index: 2)
            bound.bind(e, decCosSin, offset: 0, index: 3)
            bound.bind(e, cacheK, offset: l.cache, index: 4)
            bound.bind(e, cacheV, offset: l.cache, index: 5)
            bound.bind(e, state, offset: 0, index: 6)
            bound.bytes(e, &eps, length: 4, index: 7)
            bound.bytes(e, &M, length: 4, index: 8)
            e.dispatchThreadgroups(MTLSize(width: dc.heads + dc.kv_heads, height: promptRows, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))

            e = pass.begin("df prompt self_attn")
            if profiler != nil { bound.reset() }
            e.setComputePipelineState(dec.selfAttn)
            bound.bind(e, dqkv, offset: 0, index: 0)
            bound.bind(e, cacheK, offset: l.cache, index: 1)
            bound.bind(e, cacheV, offset: l.cache, index: 2)
            bound.bind(e, dah, offset: 0, index: 3)
            bound.bind(e, state, offset: 0, index: 4)
            bound.bytes(e, &M, length: 4, index: 5)
            e.dispatchThreadgroups(heads, threadsPerThreadgroup: selfAttnSize)

            dfMM(pass, "df prompt self.o", pipe: tm.selfO.pipe(rows: promptRows), wBuf: tm.selfO.wBuf, q: tm.selfO.q, s: tm.selfO.s,
                 x: dah, out: xd, N: DD, K: DD, rows: promptRows, bound: &bound)
            dfRmsNorm(pass, "df prompt norm", df: df, x: xd, wBuf: model.buffer, wOff: l.crossNorm, y: df.normHalf, rows: promptRows, bound: &bound)
            dfMM(pass, "df prompt cross.q", pipe: tm.crossQ.pipe(rows: promptRows), wBuf: tm.crossQ.wBuf, q: tm.crossQ.q, s: tm.crossQ.s,
                 x: df.normHalf, out: dq, N: DD, K: DD, rows: promptRows, bound: &bound)

            e = pass.begin("df prompt cross_attn")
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
            e.dispatchThreadgroups(heads, threadsPerThreadgroup: crossAttnSize)

            dfMM(pass, "df prompt cross.o", pipe: tm.crossO.pipe(rows: promptRows), wBuf: tm.crossO.wBuf, q: tm.crossO.q, s: tm.crossO.s,
                 x: dah, out: xd, N: DD, K: DD, rows: promptRows, bound: &bound)
            dfRmsNorm(pass, "df prompt norm", df: df, x: xd, wBuf: model.buffer, wOff: l.mlpNorm, y: df.normHalf, rows: promptRows, bound: &bound)
            dfMM(pass, "df prompt gate-up", pipe: tm.gateUp.pipe(rows: promptRows), wBuf: tm.gateUp.wBuf, q: tm.gateUp.q, s: tm.gateUp.s,
                 x: df.normHalf, out: dh, N: dc.ffn, K: DD, rows: promptRows, bound: &bound)
            dfMM(pass, "df prompt down", pipe: tm.down.pipe(rows: promptRows), wBuf: tm.down.wBuf, q: tm.down.q, s: tm.down.s,
                 x: dh, out: xd, N: DD, K: dc.ffn, rows: promptRows, bound: &bound)

            if let ci = ctxMap[li] {
                let fcMat = df.fc[ci]
                dfRmsNorm(pass, "df prompt f32->f16", df: df, x: xd, wBuf: df.buffer, wOff: 0, y: df.normHalf, rows: promptRows, useNorm: false, bound: &bound)
                dfMM(pass, "df prompt fc", pipe: fcMat.pipe(rows: promptRows), wBuf: fcMat.wBuf, q: fcMat.q, s: fcMat.s,
                     x: df.normHalf, out: df.fused, N: DD, K: DD, rows: promptRows, bound: &bound)
            }
        }
        encodeDFlashContextKV(pass, df: df, rows: promptRows, isPrompt: true, indirect: false, bound: &bound)

        gemv(pass, "df prompt head", dec.head, x: xd, xOffset: (promptRows - 1) * DD * 4, out: logits, N: dc.vocab, K: DD,
             rows: 1, norm: dec.finalNorm, bound: &bound)
        let e = pass.begin("df prompt next")
        if profiler != nil { bound.reset() }
        e.setComputePipelineState(dec.next)
        bound.bind(e, logits, offset: 0, index: 0)
        bound.bind(e, tokens, offset: 0, index: 1)
        bound.bind(e, state, offset: 0, index: 2)
        bound.bytes(e, &numHeadPairs, length: 4, index: 3)
        bound.bind(e, model.buffer, offset: dec.embed, index: 4)
        bound.bind(e, xd, offset: 0, index: 5)
        bound.bind(e, df.indirectArgs, offset: 0, index: 6)
        bound.bytes(e, &numIndirect, length: 4, index: 7)
        e.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
    }

    private func encodeDFlashContextKV(_ pass: Pass, df: DFlash, rows: Int, isPrompt: Bool, indirect: Bool, bound: inout BoundState) {
        let dc = cfg.decoder, DD = dc.dim
        var eps = Float(dc.eps)
        var promptFlag = Int32(isPrompt ? 1 : 0)
        let ind = indirect ? df.indirectArgs : nil
        dfRmsNorm(pass, "df ctx norm", df: df, x: df.fused, wBuf: df.buffer, wOff: df.hiddenNorm, y: df.normHalf,
                  rows: rows, indirectSlot: indirect ? 2 : -1, bound: &bound)
        for dl in df.layers {
            dfMM(pass, "df ctx kv", pipe: dl.ctxKV.pipe(rows: rows), wBuf: dl.ctxKV.wBuf, q: dl.ctxKV.q, s: dl.ctxKV.s,
                 x: df.normHalf, out: dqkv, N: 2 * dc.kv_heads * dc.head_dim, K: DD, rows: rows,
                 indirectBuf: ind, indirectSlot: 6, bound: &bound)
            let e = pass.begin("df ctx prep")
            if profiler != nil { bound.reset() }
            e.setComputePipelineState(df.ctxPrepPipe)
            bound.bind(e, dqkv, offset: 0, index: 0)
            bound.bind(e, df.buffer, offset: dl.kNorm, index: 1)
            bound.bind(e, decCosSin, offset: 0, index: 2)
            bound.bind(e, df.cacheK, offset: dl.cacheOffset, index: 3)
            bound.bind(e, df.cacheV, offset: dl.cacheOffset, index: 4)
            bound.bind(e, state, offset: 0, index: 5)
            bound.bytes(e, &eps, length: 4, index: 6)
            bound.bytes(e, &promptFlag, length: 4, index: 7)
            if let ind {
                e.dispatchThreadgroups(indirectBuffer: ind, indirectBufferOffset: 12 * 12,
                                       threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
            } else {
                e.dispatchThreadgroups(MTLSize(width: dc.kv_heads, height: rows, depth: 1),
                                       threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
            }
        }
    }

    private func encodeDFlashRound(_ pass: Pass, df: DFlash, S encFrames: Int) {
        let dc = cfg.decoder, DD = dc.dim
        let P = df.proposals
        let R = 1 + P
        let qkvN = (dc.heads + 2 * dc.kv_heads) * dc.head_dim
        let ind = df.indirectArgs
        var sBytes = Int32(encFrames), eps = Float(dc.eps), maxT3Bytes = Int32(maxT3)
        var bound = BoundState()

        // ---- 1. Draft block embed ----
        do {
            let e = pass.begin("df draft embed")
            if profiler != nil { bound.reset() }
            e.setComputePipelineState(df.draftEmbedPipe)
            bound.bind(e, model.buffer, offset: dec.embed, index: 0)
            bound.bind(e, df.buffer, offset: df.maskEmbed, index: 1)
            bound.bind(e, tokens, offset: 0, index: 2)
            bound.bind(e, xd, offset: 0, index: 3)
            bound.bind(e, state, offset: 0, index: 4)
            e.dispatchThreadgroups(indirectBuffer: ind, indirectBufferOffset: 0 * 12,
                                   threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        }

        func convIn(_ conv: DFlash.ConvRef) {
            dfRmsNorm(pass, "df draft norm", df: df, x: xd, wBuf: df.buffer, wOff: conv.norm, y: df.normHalf,
                      rows: R, indirectSlot: 2, bound: &bound)
            dfMM(pass, "df conv proj", pipe: conv.proj.pipe(rows: R), wBuf: conv.proj.wBuf, q: conv.proj.q, s: conv.proj.s,
                 x: df.normHalf, out: df.dyn, N: 4 * DD / df.config.conv_group, K: DD, rows: R,
                 indirectBuf: ind, indirectSlot: 1, bound: &bound)
            let e = pass.begin("df conv in")
            if profiler != nil { bound.reset() }
            e.setComputePipelineState(df.convInPipe)
            bound.bind(e, df.normHalf, offset: 0, index: 0)
            bound.bind(e, df.buffer, offset: conv.base, index: 1)
            bound.bind(e, df.dyn, offset: 0, index: 2)
            bound.bind(e, df.convHalf, offset: 0, index: 3)
            bound.bind(e, state, offset: 0, index: 4)
            var cp = (Int32(R), Int32(DD), Int32(0), Float(dc.eps))
            bound.bytes(e, &cp, length: 16, index: 5)
            e.dispatchThreadgroups(indirectBuffer: ind, indirectBufferOffset: 7 * 12,
                                   threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        }

        func convOut(_ conv: DFlash.ConvRef) {
            let e = pass.begin("df conv out")
            if profiler != nil { bound.reset() }
            e.setComputePipelineState(df.convOutPipe)
            bound.bind(e, df.subOut, offset: 0, index: 0)
            bound.bind(e, df.buffer, offset: conv.base, index: 1)
            bound.bind(e, df.dyn, offset: 0, index: 2)
            bound.bind(e, xd, offset: 0, index: 3)
            bound.bind(e, state, offset: 0, index: 4)
            var cp = (Int32(R), Int32(DD), Int32(1), Float(dc.eps))
            bound.bytes(e, &cp, length: 16, index: 5)
            e.dispatchThreadgroups(indirectBuffer: ind, indirectBufferOffset: 7 * 12,
                                   threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        }

        // ---- 2. Draft layers ----
        for dl in df.layers {
            convIn(dl.convSelf)
            dfMM(pass, "df draft qkv", pipe: dl.qkv.pipe(rows: R), wBuf: dl.qkv.wBuf, q: dl.qkv.q, s: dl.qkv.s,
                 x: df.convHalf, out: dqkv, N: qkvN, K: DD, rows: R, indirectBuf: ind, indirectSlot: 3, bound: &bound)
            var e = pass.begin("df draft prep")
            if profiler != nil { bound.reset() }
            e.setComputePipelineState(df.prepPipe)
            bound.bind(e, dqkv, offset: 0, index: 0)
            bound.bind(e, df.buffer, offset: dl.qNorm, index: 1)
            bound.bind(e, df.buffer, offset: dl.kNorm, index: 2)
            bound.bind(e, decCosSin, offset: 0, index: 3)
            bound.bind(e, df.cacheK, offset: dl.cacheOffset, index: 4)
            bound.bind(e, df.cacheV, offset: dl.cacheOffset, index: 5)
            bound.bind(e, state, offset: 0, index: 6)
            bound.bytes(e, &eps, length: 4, index: 7)
            e.dispatchThreadgroups(indirectBuffer: ind, indirectBufferOffset: 4 * 12,
                                   threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))

            e = pass.begin("df draft self_attn")
            if profiler != nil { bound.reset() }
            e.setComputePipelineState(df.selfAttnPipe)
            bound.bind(e, dqkv, offset: 0, index: 0)
            bound.bind(e, df.cacheK, offset: dl.cacheOffset, index: 1)
            bound.bind(e, df.cacheV, offset: dl.cacheOffset, index: 2)
            bound.bind(e, dah, offset: 0, index: 3)
            bound.bind(e, state, offset: 0, index: 4)
            var rc = SIMD2<Int32>(Int32(R), 0)
            bound.bytes(e, &rc, length: 8, index: 5)
            e.dispatchThreadgroups(indirectBuffer: ind, indirectBufferOffset: 5 * 12,
                                   threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))

            dfMM(pass, "df draft self.o", pipe: dl.selfO.pipe(rows: R), wBuf: dl.selfO.wBuf, q: dl.selfO.q, s: dl.selfO.s,
                 x: dah, out: df.subOut, N: DD, K: DD, rows: R, indirectBuf: ind, indirectSlot: 6, bound: &bound)
            convOut(dl.convSelf)

            convIn(dl.convCross)
            dfMM(pass, "df draft cross.q", pipe: dl.crossQ.pipe(rows: R), wBuf: dl.crossQ.wBuf, q: dl.crossQ.q, s: dl.crossQ.s,
                 x: df.convHalf, out: dq, N: DD, K: DD, rows: R, indirectBuf: ind, indirectSlot: 6, bound: &bound)
            e = pass.begin("df draft cross_attn")
            if profiler != nil { bound.reset() }
            e.setComputePipelineState(dec.crossAttn)
            bound.bind(e, dq, offset: 0, index: 0)
            bound.bind(e, df.buffer, offset: dl.crossQNorm, index: 1)
            bound.bind(e, crossKV, offset: dec.layers[dl.targetLayer].crossKV, index: 2)
            bound.bind(e, dah, offset: 0, index: 3)
            bound.bind(e, state, offset: 0, index: 4)
            bound.bytes(e, &sBytes, length: 4, index: 5)
            bound.bytes(e, &eps, length: 4, index: 6)
            bound.bytes(e, &maxT3Bytes, length: 4, index: 7)
            e.dispatchThreadgroups(indirectBuffer: ind, indirectBufferOffset: 5 * 12,
                                   threadsPerThreadgroup: MTLSize(width: dec.crossAttnThreads, height: 1, depth: 1))

            dfMM(pass, "df draft cross.o", pipe: dl.crossO.pipe(rows: R), wBuf: dl.crossO.wBuf, q: dl.crossO.q, s: dl.crossO.s,
                 x: dah, out: df.subOut, N: DD, K: DD, rows: R, indirectBuf: ind, indirectSlot: 6, bound: &bound)
            convOut(dl.convCross)

            convIn(dl.convFfn)
            dfMM(pass, "df draft mlp.gu", pipe: dl.gateUp.pipe(rows: R), wBuf: dl.gateUp.wBuf, q: dl.gateUp.q, s: dl.gateUp.s,
                 x: df.convHalf, out: dh, N: dc.ffn, K: DD, rows: R, indirectBuf: ind, indirectSlot: 8, bound: &bound)
            dfMM(pass, "df draft mlp.down", pipe: dl.down.pipe(rows: R), wBuf: dl.down.wBuf, q: dl.down.q, s: dl.down.s,
                 x: dh, out: df.subOut, N: DD, K: dc.ffn, rows: R, indirectBuf: ind, indirectSlot: 6, bound: &bound)
            convOut(dl.convFfn)
        }

        // ---- 3. Draft final_norm + LM head + selector ----
        dfRmsNorm(pass, "df draft final_norm", df: df, x: xd, xOffset: DD * 4, wBuf: df.buffer, wOff: df.finalNorm,
                  y: df.normHalf, rows: P, indirectSlot: 10, bound: &bound)
        dfMM(pass, "df draft head", pipe: df.draftHeadLogits, wBuf: dec.head.wBuf, q: dec.head.q, s: dec.head.s,
             x: df.normHalf, out: df.draftLogits, N: dc.vocab, K: DD, rows: P, threads: 128, colsPerTG: 64,
             indirectBuf: ind, indirectSlot: 9, bound: &bound)
        dfMM(pass, "df sel gate", pipe: df.selGate.pipe(rows: P), wBuf: df.selGate.wBuf, q: df.selGate.q, s: df.selGate.s,
             x: df.normHalf, out: df.gates, N: df.config.selector_rank, K: DD, rows: P,
             indirectBuf: ind, indirectSlot: 1, bound: &bound)

        var dfParams = (Int32(P), Int32(df.config.selector_top_k), Int32(df.config.selector_rank),
                        Int32(dc.vocab), Int32(df.maxCacheLen), Float(dc.eps))
        do {
            var e = pass.begin("df top_cands")
            if profiler != nil { bound.reset() }
            e.setComputePipelineState(df.topCandidatesPipe)
            bound.bind(e, df.draftLogits, offset: 0, index: 0)
            bound.bind(e, df.topCands, offset: 0, index: 1)
            bound.bind(e, state, offset: 0, index: 2)
            bound.bytes(e, &dfParams, length: 24, index: 3)
            e.dispatchThreadgroups(indirectBuffer: ind, indirectBufferOffset: 10 * 12,
                                   threadsPerThreadgroup: MTLSize(width: 512, height: 1, depth: 1))

            e = pass.begin("df propose")
            if profiler != nil { bound.reset() }
            e.setComputePipelineState(df.proposePipe)
            bound.bind(e, df.topCands, offset: 0, index: 0)
            bound.bind(e, df.gates, offset: 0, index: 1)
            bound.bind(e, df.buffer, offset: df.selPrev, index: 2)
            bound.bind(e, df.buffer, offset: df.selPrevS, index: 3)
            bound.bind(e, df.buffer, offset: df.selNext, index: 4)
            bound.bind(e, df.buffer, offset: df.selNextS, index: 5)
            bound.bind(e, tokens, offset: 0, index: 6)
            bound.bind(e, df.draftToks, offset: 0, index: 7)
            bound.bind(e, state, offset: 0, index: 8)
            bound.bytes(e, &dfParams, length: 24, index: 9)
            e.dispatchThreadgroups(indirectBuffer: ind, indirectBufferOffset: 11 * 12,
                                   threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        }

        // ---- 4. Target Verification pass over R = 1 + P rows ----
        do {
            let e = pass.begin("df verify embed")
            if profiler != nil { bound.reset() }
            e.setComputePipelineState(df.verifyEmbedPipe)
            bound.bind(e, model.buffer, offset: dec.embed, index: 0)
            bound.bind(e, df.draftToks, offset: 0, index: 1)
            bound.bind(e, xd, offset: 0, index: 2)
            bound.bind(e, state, offset: 0, index: 3)
            e.dispatchThreadgroups(indirectBuffer: ind, indirectBufferOffset: 0 * 12,
                                   threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        }

        let ctxMap: [Int: Int] = Dictionary(uniqueKeysWithValues: df.config.context_layers.enumerated().map { ($1, $0) })
        for (li, l) in dec.layers.enumerated() {
            let tm = df.targetLayers[li]
            dfRmsNorm(pass, "df verify norm", df: df, x: xd, wBuf: model.buffer, wOff: l.inputNorm, y: df.normHalf,
                      rows: R, indirectSlot: 2, bound: &bound)
            dfMM(pass, "df verify qkv", pipe: tm.qkv.pipe(rows: R), wBuf: tm.qkv.wBuf, q: tm.qkv.q, s: tm.qkv.s,
                 x: df.normHalf, out: dqkv, N: qkvN, K: DD, rows: R, indirectBuf: ind, indirectSlot: 3, bound: &bound)
            var e = pass.begin("df verify prep")
            if profiler != nil { bound.reset() }
            e.setComputePipelineState(df.prepPipe)
            bound.bind(e, dqkv, offset: 0, index: 0)
            bound.bind(e, model.buffer, offset: l.qNorm, index: 1)
            bound.bind(e, model.buffer, offset: l.kNorm, index: 2)
            bound.bind(e, decCosSin, offset: 0, index: 3)
            bound.bind(e, cacheK, offset: l.cache, index: 4)
            bound.bind(e, cacheV, offset: l.cache, index: 5)
            bound.bind(e, state, offset: 0, index: 6)
            bound.bytes(e, &eps, length: 4, index: 7)
            e.dispatchThreadgroups(indirectBuffer: ind, indirectBufferOffset: 4 * 12,
                                   threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))

            e = pass.begin("df verify self_attn")
            if profiler != nil { bound.reset() }
            e.setComputePipelineState(df.selfAttnPipe)
            bound.bind(e, dqkv, offset: 0, index: 0)
            bound.bind(e, cacheK, offset: l.cache, index: 1)
            bound.bind(e, cacheV, offset: l.cache, index: 2)
            bound.bind(e, dah, offset: 0, index: 3)
            bound.bind(e, state, offset: 0, index: 4)
            var rc = SIMD2<Int32>(Int32(R), 1)
            bound.bytes(e, &rc, length: 8, index: 5)
            e.dispatchThreadgroups(indirectBuffer: ind, indirectBufferOffset: 5 * 12,
                                   threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))

            dfMM(pass, "df verify self.o", pipe: tm.selfO.pipe(rows: R), wBuf: tm.selfO.wBuf, q: tm.selfO.q, s: tm.selfO.s,
                 x: dah, out: xd, N: DD, K: DD, rows: R, indirectBuf: ind, indirectSlot: 6, bound: &bound)
            dfRmsNorm(pass, "df verify norm", df: df, x: xd, wBuf: model.buffer, wOff: l.crossNorm, y: df.normHalf,
                      rows: R, indirectSlot: 2, bound: &bound)
            dfMM(pass, "df verify cross.q", pipe: tm.crossQ.pipe(rows: R), wBuf: tm.crossQ.wBuf, q: tm.crossQ.q, s: tm.crossQ.s,
                 x: df.normHalf, out: dq, N: DD, K: DD, rows: R, indirectBuf: ind, indirectSlot: 6, bound: &bound)

            e = pass.begin("df verify cross_attn")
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
            e.dispatchThreadgroups(indirectBuffer: ind, indirectBufferOffset: 5 * 12,
                                   threadsPerThreadgroup: MTLSize(width: dec.crossAttnThreads, height: 1, depth: 1))

            dfMM(pass, "df verify cross.o", pipe: tm.crossO.pipe(rows: R), wBuf: tm.crossO.wBuf, q: tm.crossO.q, s: tm.crossO.s,
                 x: dah, out: xd, N: DD, K: DD, rows: R, indirectBuf: ind, indirectSlot: 6, bound: &bound)
            dfRmsNorm(pass, "df verify norm", df: df, x: xd, wBuf: model.buffer, wOff: l.mlpNorm, y: df.normHalf,
                      rows: R, indirectSlot: 2, bound: &bound)
            dfMM(pass, "df verify gate-up", pipe: tm.gateUp.pipe(rows: R), wBuf: tm.gateUp.wBuf, q: tm.gateUp.q, s: tm.gateUp.s,
                 x: df.normHalf, out: dh, N: dc.ffn, K: DD, rows: R, indirectBuf: ind, indirectSlot: 8, bound: &bound)
            dfMM(pass, "df verify down", pipe: tm.down.pipe(rows: R), wBuf: tm.down.wBuf, q: tm.down.q, s: tm.down.s,
                 x: dh, out: xd, N: DD, K: dc.ffn, rows: R, indirectBuf: ind, indirectSlot: 6, bound: &bound)

            if let ci = ctxMap[li] {
                let fcMat = df.fc[ci]
                dfRmsNorm(pass, "df verify f32->f16", df: df, x: xd, wBuf: df.buffer, wOff: 0, y: df.normHalf,
                          rows: R, useNorm: false, indirectSlot: 2, bound: &bound)
                dfMM(pass, "df verify fc", pipe: fcMat.pipe(rows: R), wBuf: fcMat.wBuf, q: fcMat.q, s: fcMat.s,
                     x: df.normHalf, out: df.fused, N: DD, K: DD, rows: R, indirectBuf: ind, indirectSlot: 6, bound: &bound)
            }
        }

        // ---- 5. Target LM head (argmax for all R rows) + speculative context KV + commit ----
        dfRmsNorm(pass, "df verify final_norm", df: df, x: xd, wBuf: model.buffer, wOff: dec.finalNorm, y: df.normHalf,
                  rows: R, indirectSlot: 2, bound: &bound)
        dfMM(pass, "df verify head", pipe: df.targetHeadVerify, wBuf: dec.head.wBuf, q: dec.head.q, s: dec.head.s,
             x: df.normHalf, out: df.verifyPairs, N: dc.vocab, K: DD, rows: R, threads: 128, colsPerTG: 64,
             indirectBuf: ind, indirectSlot: 9, bound: &bound)

        encodeDFlashContextKV(pass, df: df, rows: R, isPrompt: false, indirect: true, bound: &bound)

        let e = pass.begin("df verify commit")
        if profiler != nil { bound.reset() }
        e.setComputePipelineState(df.verifyCommitPipe)
        bound.bind(e, df.verifyPairs, offset: 0, index: 0)
        bound.bind(e, df.draftToks, offset: 0, index: 1)
        bound.bind(e, tokens, offset: 0, index: 2)
        bound.bind(e, state, offset: 0, index: 3)
        bound.bind(e, ind, offset: 0, index: 4)
        var cfgVec = SIMD4<Int32>(Int32(R), Int32((dc.vocab + 63) / 64), 13, 0)
        bound.bytes(e, &cfgVec, length: 16, index: 5)
        e.dispatchThreadgroups(indirectBuffer: ind, indirectBufferOffset: 11 * 12,
                               threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
    }
}
