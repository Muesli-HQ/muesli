import Foundation
import Metal

public enum BodhanMetalError: Error, LocalizedError {
    case noGPU
    case missingKernels
    case missingWeights(String)
    case invalidWeights(String)
    case invalidInput(String)
    case commandBufferFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noGPU: return "No Metal GPU device available."
        case .missingKernels: return "BodhanMetal Kernels.metal resource is missing."
        case .missingWeights(let p): return "Bodhan Metal decoder weights are missing at \(p)."
        case .invalidWeights(let msg): return "Invalid Bodhan Metal decoder weights: \(msg)"
        case .invalidInput(let msg): return "Invalid Bodhan Metal decoder input: \(msg)"
        case .commandBufferFailed(let msg): return "Bodhan Metal command buffer failed: \(msg)"
        }
    }
}

/// Pure-Swift Metal decoder for Bodhan (IndicCanary 24-layer Transformer AED).
/// Reads existing `decoder.safetensors` (both MLX affine INT8 and FP16) directly from disk.
public final class BodhanMetalEngine {
    public static let vocabSize = 7152
    public static let dModel = 1024
    public static let ffnDim = 4096
    public static let numLayers = 24
    public static let numHeads = 8
    public static let headDim = 128
    public static let maxPos = 1024
    public static let maxEncLen = 512

    public let isQuantizedInt8: Bool

    private struct DecState {
        var token_id: Int32
        var pos: Int32
        var done: Int32
        var eos_id: Int32
        var out_count: Int32
        var max_tokens: Int32
    }

    private struct GemvParams {
        var N: Int32
        var K: Int32
        var epilogue: Int32
        var check_done: Int32
    }

    private struct CrossProjParams {
        var enc_len: Int32
        var layer_idx: Int32
        var is_key: Int32
    }

    private struct LinearOffsets {
        let weight: Int
        let scales: Int // 0 when fp16
        let biases: Int // 0 when fp16
        let bias: Int
    }

    private struct NormOffsets {
        let weight: Int
        let bias: Int
    }

    private struct LayerOffsets {
        let ln1: NormOffsets
        let selfQKV: LinearOffsets
        let selfOut: LinearOffsets
        let ln2: NormOffsets
        let crossQ: LinearOffsets
        let crossK: LinearOffsets
        let crossV: LinearOffsets
        let crossOut: LinearOffsets
        let ln3: NormOffsets
        let ffnIn: LinearOffsets
        let ffnOut: LinearOffsets
    }

    private let device: MTLDevice
    private let queue: MTLCommandQueue

    // Pipelines
    private let psoEmbedLN: MTLComputePipelineState
    private let psoLN: MTLComputePipelineState
    private let psoGemv: MTLComputePipelineState
    private let psoCrossProj: MTLComputePipelineState
    private let psoSelfAttn: MTLComputePipelineState
    private let psoCrossAttn: MTLComputePipelineState
    private let psoArgmax: MTLComputePipelineState

    // Packed weights buffer
    private let weightsBuf: MTLBuffer
    private let tokEmbOffset: Int
    private let posEmbOffset: Int
    private let embLN: NormOffsets
    private let layers: [LayerOffsets]
    private let finalLN: NormOffsets
    private let lmHead: LinearOffsets

    // Scratch + KV cache buffers (owned serially by the transcriber actor)
    private let encBuf: MTLBuffer        // [maxEncLen, 1024] half
    private let crossKBuf: MTLBuffer     // [24, 8, maxEncLen, 128] half
    private let crossVBuf: MTLBuffer     // [24, 8, maxEncLen, 128] half
    private let selfKBuf: MTLBuffer      // [24, 8, maxPos, 128] half
    private let selfVBuf: MTLBuffer      // [24, 8, maxPos, 128] half
    private let xBuf: MTLBuffer          // [1024] half
    private let normBuf: MTLBuffer       // [1024] half
    private let qkvBuf: MTLBuffer        // [3072] half
    private let attnOutBuf: MTLBuffer    // [1024] half
    private let ffnBuf: MTLBuffer        // [4096] half
    private let logitsBuf: MTLBuffer     // [7152] half
    private let stateBuf: MTLBuffer      // DecState
    private let outTokensBuf: MTLBuffer  // [maxPos] Int32

    private let crossLayerBytes = numHeads * maxEncLen * headDim * 2
    private let selfLayerBytes = numHeads * maxPos * headDim * 2

    public init(safetensorsURL: URL, isQuantizedInt8: Bool) throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            throw BodhanMetalError.noGPU
        }
        self.device = device
        self.queue = queue
        self.isQuantizedInt8 = isQuantizedInt8

        guard let kernelURL = Bundle.module.url(forResource: "Kernels", withExtension: "metal") else {
            throw BodhanMetalError.missingKernels
        }
        let source = try String(contentsOf: kernelURL, encoding: .utf8)
        let options = MTLCompileOptions()
        if #available(macOS 15, *) {
            options.mathMode = .fast
        }
        let library = try device.makeLibrary(source: source, options: options)

        func makePSO(_ name: String) throws -> MTLComputePipelineState {
            guard let fn = library.makeFunction(name: name) else {
                throw BodhanMetalError.invalidWeights("Missing Metal kernel function \(name)")
            }
            return try device.makeComputePipelineState(function: fn)
        }

        psoEmbedLN = try makePSO("embed_and_layernorm")
        psoLN = try makePSO("layernorm_1024")
        psoGemv = try makePSO(isQuantizedInt8 ? "gemv_affine_q8" : "gemv_f16")
        psoCrossProj = try makePSO(isQuantizedInt8 ? "cross_kv_proj_affine_q8" : "cross_kv_proj_f16")
        psoSelfAttn = try makePSO("self_attn_step")
        psoCrossAttn = try makePSO("cross_attn_step")
        psoArgmax = try makePSO("argmax_step")

        // Load & pack weights from safetensors into one aligned MTLBuffer.
        let sf = try SafetensorsFile(url: safetensorsURL)
        let expectedCount = isQuantizedInt8 ? 1114 : 632
        guard sf.tensors.count == expectedCount else {
            throw BodhanMetalError.invalidWeights("Expected \(expectedCount) tensors, found \(sf.tensors.count)")
        }

        // First pass: calculate total aligned buffer size and record copy instructions.
        var copies: [(dstOffset: Int, src: UnsafeRawPointer, bytes: Int)] = []
        copies.reserveCapacity(1200)
        var cursor = 0

        @inline(__always)
        func align256(_ n: Int) -> Int { (n + 255) & ~255 }

        func reserveCopy(_ name: String, dtype: String, shape: [Int]) throws -> Int {
            let (ptr, bytes) = try sf.require(name, dtype: dtype, shape: shape)
            cursor = align256(cursor)
            let off = cursor
            copies.append((off, ptr, bytes))
            cursor += bytes
            return off
        }

        func reserveConcat(_ names: [String], dtype: String, shape: [Int]) throws -> Int {
            cursor = align256(cursor)
            let base = cursor
            for name in names {
                let (ptr, bytes) = try sf.require(name, dtype: dtype, shape: shape)
                copies.append((cursor, ptr, bytes))
                cursor += bytes
            }
            return base
        }

        func reserveNorm(_ prefix: String) throws -> NormOffsets {
            NormOffsets(
                weight: try reserveCopy("\(prefix).weight", dtype: "F16", shape: [Self.dModel]),
                bias: try reserveCopy("\(prefix).bias", dtype: "F16", shape: [Self.dModel])
            )
        }

        func reserveLinear(_ prefix: String, out: Int, input: Int) throws -> LinearOffsets {
            if isQuantizedInt8 {
                return LinearOffsets(
                    weight: try reserveCopy("\(prefix).weight", dtype: "U32", shape: [out, input / 4]),
                    scales: try reserveCopy("\(prefix).scales", dtype: "F16", shape: [out, input / 64]),
                    biases: try reserveCopy("\(prefix).biases", dtype: "F16", shape: [out, input / 64]),
                    bias: try reserveCopy("\(prefix).bias", dtype: "F16", shape: [out])
                )
            } else {
                return LinearOffsets(
                    weight: try reserveCopy("\(prefix).weight", dtype: "F16", shape: [out, input]),
                    scales: 0,
                    biases: 0,
                    bias: try reserveCopy("\(prefix).bias", dtype: "F16", shape: [out])
                )
            }
        }

        func reserveFusedQKV(_ layerPrefix: String) throws -> LinearOffsets {
            let prefixes = [
                "\(layerPrefix).query_net",
                "\(layerPrefix).key_net",
                "\(layerPrefix).value_net",
            ]
            if isQuantizedInt8 {
                return LinearOffsets(
                    weight: try reserveConcat(prefixes.map { "\($0).weight" }, dtype: "U32", shape: [Self.dModel, Self.dModel / 4]),
                    scales: try reserveConcat(prefixes.map { "\($0).scales" }, dtype: "F16", shape: [Self.dModel, Self.dModel / 64]),
                    biases: try reserveConcat(prefixes.map { "\($0).biases" }, dtype: "F16", shape: [Self.dModel, Self.dModel / 64]),
                    bias: try reserveConcat(prefixes.map { "\($0).bias" }, dtype: "F16", shape: [Self.dModel])
                )
            } else {
                return LinearOffsets(
                    weight: try reserveConcat(prefixes.map { "\($0).weight" }, dtype: "F16", shape: [Self.dModel, Self.dModel]),
                    scales: 0,
                    biases: 0,
                    bias: try reserveConcat(prefixes.map { "\($0).bias" }, dtype: "F16", shape: [Self.dModel])
                )
            }
        }

        tokEmbOffset = try reserveCopy("embedding.token_embedding.weight", dtype: "F16", shape: [Self.vocabSize, Self.dModel])
        posEmbOffset = try reserveCopy("embedding.position_embedding.pos_enc", dtype: "F16", shape: [Self.maxPos, Self.dModel])
        embLN = try reserveNorm("embedding.layer_norm")

        var builtLayers: [LayerOffsets] = []
        builtLayers.reserveCapacity(Self.numLayers)
        for i in 0..<Self.numLayers {
            let p = "layers.\(i)"
            builtLayers.append(LayerOffsets(
                ln1: try reserveNorm("\(p).layer_norm_1"),
                selfQKV: try reserveFusedQKV("\(p).first_sub_layer"),
                selfOut: try reserveLinear("\(p).first_sub_layer.out_projection", out: Self.dModel, input: Self.dModel),
                ln2: try reserveNorm("\(p).layer_norm_2"),
                crossQ: try reserveLinear("\(p).second_sub_layer.query_net", out: Self.dModel, input: Self.dModel),
                crossK: try reserveLinear("\(p).second_sub_layer.key_net", out: Self.dModel, input: Self.dModel),
                crossV: try reserveLinear("\(p).second_sub_layer.value_net", out: Self.dModel, input: Self.dModel),
                crossOut: try reserveLinear("\(p).second_sub_layer.out_projection", out: Self.dModel, input: Self.dModel),
                ln3: try reserveNorm("\(p).layer_norm_3"),
                ffnIn: try reserveLinear("\(p).third_sub_layer.dense_in", out: Self.ffnDim, input: Self.dModel),
                ffnOut: try reserveLinear("\(p).third_sub_layer.dense_out", out: Self.dModel, input: Self.ffnDim)
            ))
        }
        layers = builtLayers
        finalLN = try reserveNorm("final_layer_norm")
        lmHead = try reserveLinear("lm_head", out: Self.vocabSize, input: Self.dModel)

        let totalBytes = align256(cursor)
        guard totalBytes <= device.maxBufferLength,
              let wBuf = device.makeBuffer(length: totalBytes, options: .storageModeShared) else {
            throw BodhanMetalError.invalidWeights("Failed to allocate \(totalBytes)-byte Metal weight buffer")
        }
        let dstBase = wBuf.contents()
        withExtendedLifetime(sf) {
            for item in copies {
                memcpy(dstBase.advanced(by: item.dstOffset), item.src, item.bytes)
            }
        }
        weightsBuf = wBuf

        func makeBuf(_ bytes: Int, options: MTLResourceOptions = .storageModePrivate) throws -> MTLBuffer {
            guard let buf = device.makeBuffer(length: max(bytes, 16), options: options) else {
                throw BodhanMetalError.invalidWeights("Failed to allocate \(bytes)-byte Metal scratch buffer")
            }
            return buf
        }

        encBuf = try makeBuf(Self.maxEncLen * Self.dModel * 2, options: .storageModeShared)
        crossKBuf = try makeBuf(Self.numLayers * crossLayerBytes)
        crossVBuf = try makeBuf(Self.numLayers * crossLayerBytes)
        selfKBuf = try makeBuf(Self.numLayers * selfLayerBytes)
        selfVBuf = try makeBuf(Self.numLayers * selfLayerBytes)
        xBuf = try makeBuf(Self.dModel * 2)
        normBuf = try makeBuf(Self.dModel * 2)
        qkvBuf = try makeBuf(3 * Self.dModel * 2)
        attnOutBuf = try makeBuf(Self.dModel * 2)
        ffnBuf = try makeBuf(Self.ffnDim * 2)
        logitsBuf = try makeBuf(Self.vocabSize * 2, options: .storageModeShared)
        stateBuf = try makeBuf(MemoryLayout<DecState>.stride, options: .storageModeShared)
        outTokensBuf = try makeBuf(Self.maxPos * MemoryLayout<Int32>.stride, options: .storageModeShared)
    }

    /// Copies FP16 encoder frames directly into GPU memory and precomputes cross-attention K/V for all 24 layers.
    public func prepareCrossKV(fp16EncoderData: UnsafeRawPointer, encLen: Int) throws {
        guard encLen > 0, encLen <= Self.maxEncLen else {
            throw BodhanMetalError.invalidInput("Encoder length \(encLen) out of bounds 1...\(Self.maxEncLen)")
        }
        memcpy(encBuf.contents(), fp16EncoderData, encLen * Self.dModel * 2)

        guard let cb = queue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else {
            throw BodhanMetalError.commandBufferFailed("Failed to create cross-KV command encoder")
        }

        enc.setComputePipelineState(psoCrossProj)
        var maxEncVal = Int32(Self.maxEncLen)
        let tg = MTLSize(width: 128, height: 1, depth: 1)
        let grid = MTLSize(width: Self.dModel / 16, height: (encLen + 3) / 4, depth: 1)

        for layerIdx in 0..<Self.numLayers {
            let layer = layers[layerIdx]
            let kvOffset = layerIdx * crossLayerBytes

            // Key projection (scaled by 1 / 128^0.25)
            encodeCrossProj(enc, linear: layer.crossK, outBuf: crossKBuf, outOffset: kvOffset,
                            encLen: encLen, layerIdx: layerIdx, isKey: true, maxEncVal: &maxEncVal, grid: grid, tg: tg)
            // Value projection (unscaled)
            encodeCrossProj(enc, linear: layer.crossV, outBuf: crossVBuf, outOffset: kvOffset,
                            encLen: encLen, layerIdx: layerIdx, isKey: false, maxEncVal: &maxEncVal, grid: grid, tg: tg)
        }

        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        if let err = cb.error {
            throw BodhanMetalError.commandBufferFailed(err.localizedDescription)
        }
    }

    /// Runs the automatic language-ID prefix (3 tokens) and returns the final logits as Float16 values.
    public func prefixLogits(prefix: [Int], encLen: Int) throws -> [Float] {
        guard !prefix.isEmpty, prefix.count <= Self.maxPos else {
            throw BodhanMetalError.invalidInput("Invalid prefix length \(prefix.count)")
        }
        guard let cb = queue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else {
            throw BodhanMetalError.commandBufferFailed("Failed to create prefix command encoder")
        }

        let statePtr = stateBuf.contents().assumingMemoryBound(to: DecState.self)
        statePtr.pointee = DecState(token_id: 0, pos: 0, done: 0, eos_id: -1, out_count: 0, max_tokens: 0)

        for (idx, tok) in prefix.enumerated() {
            let computeLogits = (idx == prefix.count - 1)
            encodeDecoderStep(enc, encLen: encLen, overrideToken: Int32(tok), overridePos: Int32(idx),
                              computeLogits: computeLogits, runArgmax: false)
        }

        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        if let err = cb.error {
            throw BodhanMetalError.commandBufferFailed(err.localizedDescription)
        }

        let ptr = logitsBuf.contents().assumingMemoryBound(to: Float16.self)
        var out = [Float](repeating: 0, count: Self.vocabSize)
        for i in 0..<Self.vocabSize {
            out[i] = Float(ptr[i])
        }
        return out
    }

    public struct DecodeOutput: Equatable, Sendable {
        public let tokens: [Int]
        public let endedWithEOS: Bool
        public let loopDetection: BodhanTokenLoopDetector.Detection?
    }

    /// Runs prompt prefill followed by batched greedy autoregressive decoding on GPU.
    public func decode(prompt: [Int], encLen: Int, eosID: Int, maxTokens: Int, batchSize: Int = 16) throws -> (tokens: [Int], endedWithEOS: Bool) {
        let output = try decodeChecked(prompt: prompt, encLen: encLen, eosID: eosID, maxTokens: maxTokens, batchSize: batchSize, detectLoops: false)
        return (output.tokens, output.endedWithEOS)
    }

    /// Runs prompt prefill followed by batched greedy autoregressive decoding on GPU,
    /// optionally aborting early between batches when a repeating suffix loop is detected.
    public func decodeChecked(
        prompt: [Int],
        encLen: Int,
        eosID: Int,
        maxTokens: Int,
        batchSize: Int = 16,
        detectLoops: Bool = true
    ) throws -> DecodeOutput {
        guard !prompt.isEmpty, prompt.count + maxTokens <= Self.maxPos else {
            throw BodhanMetalError.invalidInput("Prompt (\(prompt.count)) + maxTokens (\(maxTokens)) exceeds \(Self.maxPos)")
        }
        guard maxTokens > 0 else { return DecodeOutput(tokens: [], endedWithEOS: false, loopDetection: nil) }

        let statePtr = stateBuf.contents().assumingMemoryBound(to: DecState.self)
        let tokPtr = outTokensBuf.contents().assumingMemoryBound(to: Int32.self)
        statePtr.pointee = DecState(
            token_id: 0,
            pos: Int32(prompt.count - 1),
            done: 0,
            eos_id: Int32(eosID),
            out_count: 0,
            max_tokens: Int32(maxTokens)
        )

        var tokens: [Int] = []
        tokens.reserveCapacity(maxTokens)

        func drainNewTokens() {
            let currentCount = Int(statePtr.pointee.out_count)
            if currentCount > tokens.count {
                for i in tokens.count..<currentCount {
                    tokens.append(Int(tokPtr[i]))
                }
            }
        }

        // 1. Prompt prefill + first generated token in one command buffer.
        guard let prefillCB = queue.makeCommandBuffer(),
              let prefillEnc = prefillCB.makeComputeCommandEncoder() else {
            throw BodhanMetalError.commandBufferFailed("Failed to create prefill command encoder")
        }

        for (idx, tok) in prompt.enumerated() {
            let isLast = (idx == prompt.count - 1)
            encodeDecoderStep(prefillEnc, encLen: encLen, overrideToken: Int32(tok), overridePos: Int32(idx),
                              computeLogits: isLast, runArgmax: isLast)
        }
        prefillEnc.endEncoding()
        prefillCB.commit()
        prefillCB.waitUntilCompleted()
        if let err = prefillCB.error {
            throw BodhanMetalError.commandBufferFailed(err.localizedDescription)
        }
        drainNewTokens()

        // 2. Autoregressive decode in batches of `batchSize` steps per command buffer.
        let stepsPerBatch = max(1, batchSize)
        while statePtr.pointee.done == 0 {
            if Task<Never, Never>.isCancelled { throw CancellationError() }
            let remaining = maxTokens - Int(statePtr.pointee.out_count)
            if remaining <= 0 { break }
            let batchCount = min(stepsPerBatch, remaining)

            guard let cb = queue.makeCommandBuffer(),
                  let enc = cb.makeComputeCommandEncoder() else {
                throw BodhanMetalError.commandBufferFailed("Failed to create decode command encoder")
            }
            for _ in 0..<batchCount {
                encodeDecoderStep(enc, encLen: encLen, overrideToken: -1, overridePos: -1,
                                  computeLogits: true, runArgmax: true)
            }
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            if let err = cb.error {
                throw BodhanMetalError.commandBufferFailed(err.localizedDescription)
            }
            let previousCount = tokens.count
            drainNewTokens()
            if detectLoops,
               let hit = BodhanTokenLoopDetector.detectFirst(in: tokens, startingAtLength: previousCount + 1) {
                return DecodeOutput(
                    tokens: Array(tokens.prefix(hit.prefixLength)),
                    endedWithEOS: false,
                    loopDetection: hit.detection
                )
            }
        }

        let previousCount = tokens.count
        drainNewTokens()
        if detectLoops,
           let hit = BodhanTokenLoopDetector.detectFirst(in: tokens, startingAtLength: previousCount + 1) {
            return DecodeOutput(
                tokens: Array(tokens.prefix(hit.prefixLength)),
                endedWithEOS: false,
                loopDetection: hit.detection
            )
        }
        let endedWithEOS = (Int(statePtr.pointee.token_id) == eosID)
        return DecodeOutput(tokens: tokens, endedWithEOS: endedWithEOS, loopDetection: nil)
    }

    /// Retry-only single-step decode that applies `BodhanTokenLoopDetector`'s n-gram ban
    /// and mild repetition penalty on CPU while reusing the already-prepared cross-KV cache.
    public func decodeWithRepetitionGuard(
        prompt: [Int],
        encLen: Int,
        eosID: Int,
        specialCount: Int,
        maxTokens: Int
    ) throws -> DecodeOutput {
        guard !prompt.isEmpty, prompt.count + maxTokens <= Self.maxPos else {
            throw BodhanMetalError.invalidInput("Prompt (\(prompt.count)) + maxTokens (\(maxTokens)) exceeds \(Self.maxPos)")
        }
        guard maxTokens > 0 else { return DecodeOutput(tokens: [], endedWithEOS: false, loopDetection: nil) }

        let statePtr = stateBuf.contents().assumingMemoryBound(to: DecState.self)
        statePtr.pointee = DecState(
            token_id: 0,
            pos: Int32(prompt.count - 1),
            done: 0,
            eos_id: Int32(eosID),
            out_count: 0,
            max_tokens: Int32(maxTokens)
        )

        guard let prefillCB = queue.makeCommandBuffer(),
              let prefillEnc = prefillCB.makeComputeCommandEncoder() else {
            throw BodhanMetalError.commandBufferFailed("Failed to create prefill command encoder")
        }
        for (idx, tok) in prompt.enumerated() {
            let isLast = (idx == prompt.count - 1)
            encodeDecoderStep(prefillEnc, encLen: encLen, overrideToken: Int32(tok), overridePos: Int32(idx),
                              computeLogits: isLast, runArgmax: false)
        }
        prefillEnc.endEncoding()
        prefillCB.commit()
        prefillCB.waitUntilCompleted()
        if let err = prefillCB.error {
            throw BodhanMetalError.commandBufferFailed(err.localizedDescription)
        }

        let logitsPtr = logitsBuf.contents().assumingMemoryBound(to: Float16.self)
        var tokens: [Int] = []
        tokens.reserveCapacity(maxTokens)
        var nextTok = BodhanTokenLoopDetector.selectGuardedNextToken(
            logits: logitsPtr,
            count: Self.vocabSize,
            generatedTokens: tokens,
            eosID: eosID,
            specialCount: specialCount
        )

        for step in 0..<maxTokens {
            if Task<Never, Never>.isCancelled { throw CancellationError() }
            if nextTok == eosID {
                return DecodeOutput(tokens: tokens, endedWithEOS: true, loopDetection: nil)
            }
            tokens.append(nextTok)
            if let loop = BodhanTokenLoopDetector.detect(in: tokens) {
                return DecodeOutput(tokens: tokens, endedWithEOS: false, loopDetection: loop)
            }
            if tokens.count >= maxTokens { break }

            guard let cb = queue.makeCommandBuffer(),
                  let enc = cb.makeComputeCommandEncoder() else {
                throw BodhanMetalError.commandBufferFailed("Failed to create guarded decode command encoder")
            }
            encodeDecoderStep(enc, encLen: encLen, overrideToken: Int32(nextTok), overridePos: Int32(prompt.count + step),
                              computeLogits: true, runArgmax: false)
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            if let err = cb.error {
                throw BodhanMetalError.commandBufferFailed(err.localizedDescription)
            }
            nextTok = BodhanTokenLoopDetector.selectGuardedNextToken(
                logits: logitsPtr,
                count: Self.vocabSize,
                generatedTokens: tokens,
                eosID: eosID,
                specialCount: specialCount
            )
        }

        return DecodeOutput(
            tokens: tokens,
            endedWithEOS: false,
            loopDetection: BodhanTokenLoopDetector.detect(in: tokens)
        )
    }

    // MARK: - Command Encoding Helpers

    private func encodeCrossProj(
        _ enc: MTLComputeCommandEncoder,
        linear: LinearOffsets,
        outBuf: MTLBuffer,
        outOffset: Int,
        encLen: Int,
        layerIdx: Int,
        isKey: Bool,
        maxEncVal: inout Int32,
        grid: MTLSize,
        tg: MTLSize
    ) {
        var params = CrossProjParams(enc_len: Int32(encLen), layer_idx: Int32(layerIdx), is_key: isKey ? 1 : 0)
        if isQuantizedInt8 {
            enc.setBuffer(weightsBuf, offset: linear.weight, index: 0)
            enc.setBuffer(weightsBuf, offset: linear.scales, index: 1)
            enc.setBuffer(weightsBuf, offset: linear.biases, index: 2)
            enc.setBuffer(weightsBuf, offset: linear.bias, index: 3)
            enc.setBuffer(encBuf, offset: 0, index: 4)
            enc.setBuffer(outBuf, offset: outOffset, index: 5)
            enc.setBytes(&params, length: MemoryLayout<CrossProjParams>.stride, index: 6)
            enc.setBytes(&maxEncVal, length: MemoryLayout<Int32>.stride, index: 7)
        } else {
            enc.setBuffer(weightsBuf, offset: linear.weight, index: 0)
            enc.setBuffer(weightsBuf, offset: linear.bias, index: 1)
            enc.setBuffer(encBuf, offset: 0, index: 2)
            enc.setBuffer(outBuf, offset: outOffset, index: 3)
            enc.setBytes(&params, length: MemoryLayout<CrossProjParams>.stride, index: 4)
            enc.setBytes(&maxEncVal, length: MemoryLayout<Int32>.stride, index: 5)
        }
        enc.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)
    }

    private func encodeLN(
        _ enc: MTLComputeCommandEncoder,
        inBuf: MTLBuffer,
        norm: NormOffsets,
        outBuf: MTLBuffer,
        checkDone: Int32
    ) {
        var cd = checkDone
        enc.setComputePipelineState(psoLN)
        enc.setBuffer(inBuf, offset: 0, index: 0)
        enc.setBuffer(weightsBuf, offset: norm.weight, index: 1)
        enc.setBuffer(weightsBuf, offset: norm.bias, index: 2)
        enc.setBuffer(outBuf, offset: 0, index: 3)
        enc.setBuffer(stateBuf, offset: 0, index: 4)
        enc.setBytes(&cd, length: MemoryLayout<Int32>.stride, index: 5)
        enc.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
    }

    private func encodeGemv(
        _ enc: MTLComputeCommandEncoder,
        linear: LinearOffsets,
        inBuf: MTLBuffer,
        outBuf: MTLBuffer,
        N: Int,
        K: Int,
        epilogue: Int32,
        checkDone: Int32
    ) {
        var params = GemvParams(N: Int32(N), K: Int32(K), epilogue: epilogue, check_done: checkDone)
        enc.setComputePipelineState(psoGemv)
        if isQuantizedInt8 {
            enc.setBuffer(weightsBuf, offset: linear.weight, index: 0)
            enc.setBuffer(weightsBuf, offset: linear.scales, index: 1)
            enc.setBuffer(weightsBuf, offset: linear.biases, index: 2)
            enc.setBuffer(weightsBuf, offset: linear.bias, index: 3)
            enc.setBuffer(inBuf, offset: 0, index: 4)
            enc.setBuffer(outBuf, offset: 0, index: 5)
            enc.setBuffer(stateBuf, offset: 0, index: 6)
            enc.setBytes(&params, length: MemoryLayout<GemvParams>.stride, index: 7)
        } else {
            enc.setBuffer(weightsBuf, offset: linear.weight, index: 0)
            enc.setBuffer(weightsBuf, offset: linear.bias, index: 1)
            enc.setBuffer(inBuf, offset: 0, index: 2)
            enc.setBuffer(outBuf, offset: 0, index: 3)
            enc.setBuffer(stateBuf, offset: 0, index: 4)
            enc.setBytes(&params, length: MemoryLayout<GemvParams>.stride, index: 5)
        }
        enc.dispatchThreadgroups(MTLSize(width: N / 16, height: 1, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
    }

    private func encodeDecoderStep(
        _ enc: MTLComputeCommandEncoder,
        encLen: Int,
        overrideToken: Int32,
        overridePos: Int32,
        computeLogits: Bool,
        runArgmax: Bool
    ) {
        let checkDone: Int32 = overrideToken < 0 ? 1 : 0
        var ovTok = overrideToken
        var ovPos = overridePos

        // 1. Token + Position Embedding + LayerNorm -> xBuf
        enc.setComputePipelineState(psoEmbedLN)
        enc.setBuffer(weightsBuf, offset: tokEmbOffset, index: 0)
        enc.setBuffer(weightsBuf, offset: posEmbOffset, index: 1)
        enc.setBuffer(weightsBuf, offset: embLN.weight, index: 2)
        enc.setBuffer(weightsBuf, offset: embLN.bias, index: 3)
        enc.setBuffer(xBuf, offset: 0, index: 4)
        enc.setBuffer(stateBuf, offset: 0, index: 5)
        enc.setBytes(&ovTok, length: MemoryLayout<Int32>.stride, index: 6)
        enc.setBytes(&ovPos, length: MemoryLayout<Int32>.stride, index: 7)
        enc.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))

        var maxPosVal = Int32(Self.maxPos)
        var maxEncVal = Int32(Self.maxEncLen)
        var encLenVal = Int32(encLen)
        var cdVal = checkDone

        // 2. 24 Transformer Decoder Layers
        for layerIdx in 0..<Self.numLayers {
            let layer = layers[layerIdx]
            let selfOff = layerIdx * selfLayerBytes
            let crossOff = layerIdx * crossLayerBytes

            // Self-Attention: LN1 -> fused QKV -> self_attn_step -> out_proj (residual add to xBuf)
            encodeLN(enc, inBuf: xBuf, norm: layer.ln1, outBuf: normBuf, checkDone: checkDone)
            encodeGemv(enc, linear: layer.selfQKV, inBuf: normBuf, outBuf: qkvBuf,
                       N: 3 * Self.dModel, K: Self.dModel, epilogue: 0, checkDone: checkDone)

            enc.setComputePipelineState(psoSelfAttn)
            enc.setBuffer(qkvBuf, offset: 0, index: 0)
            enc.setBuffer(selfKBuf, offset: selfOff, index: 1)
            enc.setBuffer(selfVBuf, offset: selfOff, index: 2)
            enc.setBuffer(attnOutBuf, offset: 0, index: 3)
            enc.setBuffer(stateBuf, offset: 0, index: 4)
            enc.setBytes(&maxPosVal, length: MemoryLayout<Int32>.stride, index: 5)
            enc.setBytes(&ovPos, length: MemoryLayout<Int32>.stride, index: 6)
            enc.dispatchThreadgroups(MTLSize(width: Self.numHeads, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))

            encodeGemv(enc, linear: layer.selfOut, inBuf: attnOutBuf, outBuf: xBuf,
                       N: Self.dModel, K: Self.dModel, epilogue: 2, checkDone: checkDone)

            // Cross-Attention: LN2 -> Q -> cross_attn_step -> out_proj (residual add to xBuf)
            encodeLN(enc, inBuf: xBuf, norm: layer.ln2, outBuf: normBuf, checkDone: checkDone)
            encodeGemv(enc, linear: layer.crossQ, inBuf: normBuf, outBuf: qkvBuf,
                       N: Self.dModel, K: Self.dModel, epilogue: 0, checkDone: checkDone)

            enc.setComputePipelineState(psoCrossAttn)
            enc.setBuffer(qkvBuf, offset: 0, index: 0)
            enc.setBuffer(crossKBuf, offset: crossOff, index: 1)
            enc.setBuffer(crossVBuf, offset: crossOff, index: 2)
            enc.setBuffer(attnOutBuf, offset: 0, index: 3)
            enc.setBuffer(stateBuf, offset: 0, index: 4)
            enc.setBytes(&maxEncVal, length: MemoryLayout<Int32>.stride, index: 5)
            enc.setBytes(&encLenVal, length: MemoryLayout<Int32>.stride, index: 6)
            enc.setBytes(&cdVal, length: MemoryLayout<Int32>.stride, index: 7)
            enc.dispatchThreadgroups(MTLSize(width: Self.numHeads, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))

            encodeGemv(enc, linear: layer.crossOut, inBuf: attnOutBuf, outBuf: xBuf,
                       N: Self.dModel, K: Self.dModel, epilogue: 2, checkDone: checkDone)

            // FFN: LN3 -> dense_in (fused ReLU) -> dense_out (residual add to xBuf)
            encodeLN(enc, inBuf: xBuf, norm: layer.ln3, outBuf: normBuf, checkDone: checkDone)
            encodeGemv(enc, linear: layer.ffnIn, inBuf: normBuf, outBuf: ffnBuf,
                       N: Self.ffnDim, K: Self.dModel, epilogue: 1, checkDone: checkDone)
            encodeGemv(enc, linear: layer.ffnOut, inBuf: ffnBuf, outBuf: xBuf,
                       N: Self.dModel, K: Self.ffnDim, epilogue: 2, checkDone: checkDone)
        }

        // 3. Final LayerNorm + LM Head + Optional Argmax
        if computeLogits {
            encodeLN(enc, inBuf: xBuf, norm: finalLN, outBuf: normBuf, checkDone: checkDone)
            encodeGemv(enc, linear: lmHead, inBuf: normBuf, outBuf: logitsBuf,
                       N: Self.vocabSize, K: Self.dModel, epilogue: 0, checkDone: checkDone)
            if runArgmax {
                var vocabVal = Int32(Self.vocabSize)
                enc.setComputePipelineState(psoArgmax)
                enc.setBuffer(logitsBuf, offset: 0, index: 0)
                enc.setBuffer(stateBuf, offset: 0, index: 1)
                enc.setBuffer(outTokensBuf, offset: 0, index: 2)
                enc.setBytes(&vocabVal, length: MemoryLayout<Int32>.stride, index: 3)
                enc.setBytes(&cdVal, length: MemoryLayout<Int32>.stride, index: 4)
                enc.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            }
        }
    }
}
