import Foundation
import Metal

/// The model's two word timestamp heads on the GPU, as transformers' `CohereAsrV2AlignmentHead` computes them: the word
/// timestamp (CTC) head on the output of encoder block 8, per encoder frame (80 ms), and the word boundary head on block
/// 18 (Nano) or 24 (2.15B) and the log-mel features, per spectrogram frame (10 ms). They read the encoder pass that
/// transcribes, so they cost only their own small multiplies. Made the first time timestamps are asked for; until then
/// nothing here exists.
final class AlignmentHeads {
    struct Config: Decodable {
        let ctc_layer, boundary_layer, classes, blank, hidden, kernel, subsampling, window, min_duration: Int
        let dilations: [Int]
        let penalty, norm_eps: Double
    }
    private struct Index: Decodable {
        struct Inner: Decodable { let align: Config? }
        let config: Inner
    }

    let config: Config
    private let model: Model
    private let library: MTLLibrary
    private let capturePipe, expandPipe, melColsPipe, statsPartialPipe, statsFinalPipe, normColsPipe, geluPipe,
                classifyPipe: MTLComputePipelineState

    // GPU buffers, sized for the longest chunk the engine transcribes
    private let h8, h18, encProj, hb, cols, g, gh, partial, stats: MTLBuffer
    private let ctcRows: MTLBuffer
    /// Word timestamp head: [encoder frames, selected classes], read on the CPU.
    let logits: MTLBuffer
    /// Word boundary head: (start, end) logits per spectrogram frame, read on the CPU.
    let bounds: MTLBuffer

    private struct Gemm { let pipeline: MTLComputePipelineState; let tm, tn, sgs: Int }
    private let ctcGemm, encGemm: (small: Gemm, large: Gemm)
    private let melGemm, convGemm, pwGemm: (small: Gemm, large: Gemm)
    private struct Block { let normW, normB, convW, convB, pwW, pwB: Int; let dilation: Int }
    private let blocks: [Block]
    private let ctcW, ctcB, encW, encB, sub, melW, melB, clsW, clsB: Int

    init(gpu: GPU, model: Model) throws {
        guard model.config.encoder.dim == 768 || model.config.encoder.dim == 1280 else {
            throw EngineError.badModel("word timestamps and forced alignment expect encoder.dim 768 or 1280")
        }
        // Asking an export made without the heads for word times is the caller's choice to change; a bundle that
        // describes the heads but lacks their weights is damaged.
        guard let align = try JSONDecoder().decode(Index.self, from: Data(contentsOf: model.folder.appendingPathComponent("index.json"))).config.align else {
            let hint = model.config.encoder.dim == 1280
                ? "re-export with tools/export.py --model-dir CohereLabs/cohere-transcribe-2.0 --encoder-quant q8 (or --include-alignment on devices with >4 GiB Metal buffers)"
                : "run tools/export.py again"
            throw EngineError.unsupported("this export has no word timestamp heads; \(hint)")
        }
        guard model.entries["align.ctc.w"] != nil else {
            throw EngineError.badModel("index.json describes word timestamp heads but their weights are missing")
        }
        var requiredTensors = [
            "align.ctc.w", "align.ctc.b",
            "align.proj.enc.w", "align.proj.enc.b", "align.proj.sub",
            "align.proj.mel.w", "align.proj.mel.b",
            "align.cls.w", "align.cls.b",
        ]
        for i in 0..<align.dilations.count {
            let o = "align.wb.\(i)."
            requiredTensors.append(contentsOf: [
                o + "norm.w", o + "norm.b",
                o + "conv.w", o + "conv.b",
                o + "pw.w", o + "pw.b",
            ])
        }
        let missing = requiredTensors.filter { model.entries[$0] == nil }
        guard missing.isEmpty else {
            throw EngineError.badModel("this export is missing word timestamp tensors: \(missing.joined(separator: ", "))")
        }
        guard align.hidden == 256, align.kernel == 5, align.subsampling == 8, align.dilations.count == 4,
              (0..<model.config.encoder.layers).contains(align.ctc_layer),
              (0..<model.config.encoder.layers).contains(align.boundary_layer),
              model.config.mel.bins == 128, align.classes > 0, (0..<align.classes).contains(align.blank),
              model.entries["align.ctc.w"]?.shape == [align.classes, model.config.encoder.dim],
              model.entries["align.ctc.w"]?.dtype == "f16",
              model.entries["align.ctc.b"]?.shape == [align.classes], model.entries["align.ctc.b"]?.dtype == "f32" else {
            throw EngineError.badModel("the word timestamp heads have a shape the kernels don't expect")
        }
        config = align
        self.model = model
        let device = gpu.device
        guard let url = Bundle.module.url(forResource: "Alignment", withExtension: "metal") else { throw EngineError.missingKernels }
        let library = try device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: GPU.metal4Options())
        self.library = library
        func pipe(_ name: String) throws -> MTLComputePipelineState {
            try device.makeComputePipelineState(function: library.makeFunction(name: name)!)
        }
        capturePipe = try pipe("align_capture")
        expandPipe = try pipe("align_expand")
        melColsPipe = try pipe("align_mel_cols")
        statsPartialPipe = try pipe("align_stats_partial")
        statsFinalPipe = try pipe("align_stats_final")
        normColsPipe = try pipe("align_norm_cols")
        geluPipe = try pipe("align_gelu")
        classifyPipe = try pipe("align_classify")

        // EPI_FLOAT = 5, EPI_RESIDUAL = 4 (Kernels.metal); every multiply here has a bias.
        func gemm(_ tm: Int, _ tn: Int, _ sgs: Int, epi: Int32) throws -> Gemm {
            Gemm(pipeline: try gpu.pipeline("gemm_\(tm)x\(tn)_\(sgs)", ints: [0: epi], bools: [1: true]), tm: tm, tn: tn, sgs: sgs)
        }
        ctcGemm = (try gemm(16, 128, 4, epi: 5), try gemm(32, 128, 4, epi: 5))
        encGemm = (try gemm(16, 32, 2, epi: 5), try gemm(32, 32, 4, epi: 5))
        // Avoid 16x32/4 with EPI_RESIDUAL (#7): 4 simdgroups overlap output elements and race on R += y.
        melGemm = (try gemm(16, 32, 2, epi: 4), try gemm(64, 64, 8, epi: 4))
        convGemm = (try gemm(16, 32, 4, epi: 5), try gemm(64, 64, 8, epi: 5))
        pwGemm = (try gemm(16, 32, 2, epi: 4), try gemm(64, 64, 8, epi: 4))

        let maxFrames = Int(Engine.maxClipSeconds * 16000) / model.config.mel.hop + 1
        let maxT3 = (maxFrames + 7) / 8 + 1
        let D = model.config.encoder.dim, H = align.hidden
        func shared(_ n: Int) -> MTLBuffer { device.makeBuffer(length: max(n, 16), options: .storageModeShared)! }
        func priv(_ n: Int) -> MTLBuffer { device.makeBuffer(length: max(n, 16), options: .storageModePrivate)! }
        h8 = priv(maxT3 * D * 2)
        h18 = priv(maxT3 * D * 2)
        // A feasible path can use at most two labels per encoder frame (WordTimes splits once), plus blank.
        let maxClasses = 2 * maxT3 + 1
        ctcRows = shared(maxClasses * (D * 2 + 4))
        logits = shared(maxT3 * maxClasses * 4)
        encProj = priv(maxT3 * H * 4)
        hb = priv(maxFrames * H * 4)
        cols = priv(maxFrames * H * align.kernel * 2)
        g = priv(maxFrames * H * 4)
        gh = priv(maxFrames * H * 2)
        partial = priv((maxFrames * H + 4095) / 4096 * 16)
        stats = priv(16)
        bounds = shared(maxFrames * 8)

        ctcW = model.offset("align.ctc.w"); ctcB = model.offset("align.ctc.b")
        encW = model.offset("align.proj.enc.w"); encB = model.offset("align.proj.enc.b")
        sub = model.offset("align.proj.sub")
        melW = model.offset("align.proj.mel.w"); melB = model.offset("align.proj.mel.b")
        clsW = model.offset("align.cls.w"); clsB = model.offset("align.cls.b")
        blocks = align.dilations.enumerated().map { i, d in
            let o = "align.wb.\(i)."
            return Block(normW: model.offset(o + "norm.w"), normB: model.offset(o + "norm.b"), convW: model.offset(o + "conv.w"),
                         convB: model.offset(o + "conv.b"), pwW: model.offset(o + "pw.w"), pwB: model.offset(o + "pw.b"), dilation: d)
        }
    }

    static func lastCapture(ctc: Int, boundary: Int, layers: Int) throws -> Int {
        // capture() writes one of two distinct buffers at each requested layer.
        guard (0..<layers).contains(ctc), (0..<layers).contains(boundary), ctc != boundary else {
            throw EngineError.badModel("invalid encoder layers for word timestamp heads")
        }
        return max(ctc, boundary)
    }

    /// Keeps the encoder's residual stream after block `layer` if a head reads it (call after every block).
    func capture(_ pass: Pass, layer: Int, x: MTLBuffer, rows: Int) {
        guard layer == config.ctc_layer || layer == config.boundary_layer else { return }
        let e = pass.begin("align capture")
        e.setComputePipelineState(capturePipe)
        e.setBuffer(x, offset: 0, index: 0)
        e.setBuffer(layer == config.ctc_layer ? h8 : h18, offset: 0, index: 1)
        var n4 = UInt32(rows * model.config.encoder.dim / 4)
        e.setBytes(&n4, length: 4, index: 2)
        e.dispatchThreads(MTLSize(width: Int(n4), height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
    }

    private func gemm(_ pass: Pass, _ label: String, _ choice: (small: Gemm, large: Gemm), x: MTLBuffer,
                      weights: MTLBuffer, w: Int, b: Int, out: MTLBuffer, M: Int, N: Int, K: Int) {
        let g = M <= 200 ? choice.small : choice.large
        var params = (Int32(M), Int32(N), Int32(K), Float(1))
        let e = pass.begin(label)
        e.setComputePipelineState(g.pipeline)
        e.setBuffer(x, offset: 0, index: 0)
        e.setBuffer(weights, offset: w, index: 1)
        e.setBuffer(weights, offset: b, index: 2)
        e.setBuffer(out, offset: 0, index: 3)
        e.setBytes(&params, length: 16, index: 4)
        e.dispatchThreadgroups(MTLSize(width: (N + g.tn - 1) / g.tn, height: (M + g.tm - 1) / g.tm, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 32 * g.sgs, height: 1, depth: 1))
    }

    /// Once the transcript is known, gather just its rows and biases from the mapped weights. Keep the full
    /// head's fp16 inputs, fp32 accumulation and tile sizes so each selected logit is computed the same way.
    func encodeCTC(_ pass: Pass, classes: [Int], T3: Int) throws {
        let D = model.config.encoder.dim, rowBytes = D * 2, count = classes.count
        guard T3 > 0, T3 <= h8.length / rowBytes, count > 0, count <= 2 * T3 + 1,
              classes.allSatisfy({ (0..<config.classes).contains($0) }) else {
            throw EngineError.badModel("invalid CTC rows for the word timestamp head")
        }
        let source = model.buffer.contents()
        let biases = source.advanced(by: ctcB).assumingMemoryBound(to: Float.self)
        let rows = ctcRows.contents()
        let biasOffset = count * rowBytes
        let selectedBiases = rows.advanced(by: biasOffset).assumingMemoryBound(to: Float.self)
        for (i, id) in classes.enumerated() {
            memcpy(rows.advanced(by: i * rowBytes), source.advanced(by: ctcW + id * rowBytes), rowBytes)
            selectedBiases[i] = biases[id]
        }
        gemm(pass, "align ctc", ctcGemm, x: h8, weights: ctcRows, w: 0, b: biasOffset, out: logits, M: T3, N: count, K: D)
    }

    /// The boundary head runs in the encoder pass. `mel` is the raw log-mel [T, 128] and `melStats` its per-bin
    /// (mean, 1 / (std + eps)). The CTC head uses the same pass's captured h8 later, after decoding.
    func encode(_ pass: Pass, T: Int, T3: Int, mel: MTLBuffer, melStats: MTLBuffer) {
        let D = model.config.encoder.dim, H = config.hidden
        let w = model.buffer
        func grid(_ e: MTLComputeCommandEncoder, _ width: Int, _ height: Int) {
            e.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: min(width, 64), height: 4, depth: 1))
        }

        // word boundary head: the projector
        gemm(pass, "align boundary", encGemm, x: h18, weights: w, w: encW, b: encB, out: encProj, M: T3, N: H, K: D)
        var e = pass.begin("align boundary")
        e.setComputePipelineState(expandPipe)
        e.setBuffer(encProj, offset: 0, index: 0)
        e.setBuffer(w, offset: sub, index: 1)
        e.setBuffer(hb, offset: 0, index: 2)
        var dims = SIMD2<Int32>(Int32(T), Int32(H))
        e.setBytes(&dims, length: 8, index: 3)
        grid(e, H, T)
        e = pass.begin("align boundary")
        e.setComputePipelineState(melColsPipe)
        e.setBuffer(mel, offset: 0, index: 0)
        e.setBuffer(melStats, offset: 0, index: 1)
        e.setBuffer(cols, offset: 0, index: 2)
        var frames = Int32(T)
        e.setBytes(&frames, length: 4, index: 3)
        grid(e, 5 * 128, T)
        gemm(pass, "align boundary", melGemm, x: cols, weights: w, w: melW, b: melB, out: hb, M: T, N: H, K: 5 * 128)

        // the residual blocks
        let groups = (T * H + 4095) / 4096
        for block in blocks {
            e = pass.begin("align boundary")
            e.setComputePipelineState(statsPartialPipe)
            e.setBuffer(hb, offset: 0, index: 0)
            e.setBuffer(partial, offset: 0, index: 1)
            var n = Int32(T * H)
            e.setBytes(&n, length: 4, index: 2)
            e.dispatchThreadgroups(MTLSize(width: groups, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            e = pass.begin("align boundary")
            e.setComputePipelineState(statsFinalPipe)
            e.setBuffer(partial, offset: 0, index: 0)
            e.setBuffer(stats, offset: 0, index: 1)
            var gCount = Int32(groups), eps = Float(config.norm_eps)
            e.setBytes(&gCount, length: 4, index: 2)
            e.setBytes(&eps, length: 4, index: 3)
            e.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            e = pass.begin("align boundary")
            e.setComputePipelineState(normColsPipe)
            e.setBuffer(hb, offset: 0, index: 0)
            e.setBuffer(stats, offset: 0, index: 1)
            e.setBuffer(w, offset: block.normW, index: 2)
            e.setBuffer(w, offset: block.normB, index: 3)
            e.setBuffer(cols, offset: 0, index: 4)
            var td = SIMD2<Int32>(Int32(T), Int32(block.dilation))
            e.setBytes(&td, length: 8, index: 5)
            grid(e, 5 * H / 4, T)
            gemm(pass, "align boundary", convGemm, x: cols, weights: w, w: block.convW, b: block.convB, out: g, M: T, N: H, K: 5 * H)
            e = pass.begin("align boundary")
            e.setComputePipelineState(geluPipe)
            e.setBuffer(g, offset: 0, index: 0)
            e.setBuffer(gh, offset: 0, index: 1)
            var n4 = UInt32(T * H / 4)
            e.setBytes(&n4, length: 4, index: 2)
            e.dispatchThreads(MTLSize(width: Int(n4), height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            gemm(pass, "align boundary", pwGemm, x: gh, weights: w, w: block.pwW, b: block.pwB, out: hb, M: T, N: H, K: H)
        }
        e = pass.begin("align boundary")
        e.setComputePipelineState(classifyPipe)
        e.setBuffer(hb, offset: 0, index: 0)
        e.setBuffer(w, offset: clsW, index: 1)
        e.setBuffer(w, offset: clsB, index: 2)
        e.setBuffer(bounds, offset: 0, index: 3)
        e.setBytes(&frames, length: 4, index: 4)
        e.dispatchThreadgroups(MTLSize(width: T, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
    }
}
