import Foundation
import Metal

public enum Qwen35MetalError: Error, LocalizedError {
    case noGPU
    case missingKernels
    case missingWeights(String)
    case invalidWeights(String)
    case unsupportedConfig(String)
    case exceedsCapacity(promptTokens: Int, maxTokens: Int, capacity: Int)
    case invalidInput(String)
    case commandBufferFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noGPU: return "No Metal GPU device available."
        case .missingKernels: return "Qwen35Metal Kernels.metal resource is missing."
        case .missingWeights(let p): return "Qwen3.5 Metal weights are missing at \(p)."
        case .invalidWeights(let msg): return "Invalid Qwen3.5 Metal weights: \(msg)"
        case .unsupportedConfig(let msg): return "Unsupported Qwen3.5 Metal config: \(msg)"
        case .exceedsCapacity(let prompt, let maxTok, let cap):
            return "Request (\(prompt) prompt + \(maxTok) output tokens) exceeds Qwen35Metal capacity (\(cap))."
        case .invalidInput(let msg): return "Invalid Qwen3.5 Metal input: \(msg)"
        case .commandBufferFailed(let msg): return "Qwen3.5 Metal command buffer failed: \(msg)"
        }
    }
}

/// Pure-Swift Metal engine for Qwen3.5 text models (0.8B & 2B, MLX affine 8-bit group_size=64).
/// Uses zero-copy `mmap` -> `MTLBuffer` when aligned (0.8B) and single-copy `pread` otherwise (2B),
/// plus exact GPU prefix-state caching for repeated static system prompts.
public final class Qwen35MetalEngine {
    public enum StopReason: String, Sendable {
        case stop
        case length
    }

    public struct GenerationResult: Sendable {
        public let tokens: [Int]
        public let stopReason: StopReason
        public let prefillSeconds: Double
        public let decodeSeconds: Double
        public let cachedPrefixTokens: Int
    }

    private struct ModelConfig: Decodable {
        struct Quantization: Decodable {
            let bits: Int
            let group_size: Int
            let mode: String
        }
        let hidden_size: Int
        let intermediate_size: Int
        let num_hidden_layers: Int
        let num_attention_heads: Int
        let num_key_value_heads: Int
        let head_dim: Int
        let linear_num_key_heads: Int
        let linear_num_value_heads: Int
        let linear_key_head_dim: Int
        let linear_value_head_dim: Int
        let linear_conv_kernel_dim: Int
        let vocab_size: Int
        let eos_token_id: Int
        let rms_norm_eps: Float
        let tie_word_embeddings: Bool
        let layer_types: [String]
        let quantization: Quantization?
        let quantization_config: Quantization?
    }

    private struct DecState {
        var token_id: Int32
        var pos: Int32
        var done: Int32
        var stop0: Int32
        var stop1: Int32
        var out_count: Int32
        var max_tokens: Int32
        var stopped_by_eos: Int32
    }

    private struct ArgmaxPair {
        var val: Float
        var idx: Int32
    }

    private struct GemvParams {
        var N: Int32
        var K: Int32
        var M: Int32
        var epilogue: Int32
        var check_done: Int32
        var out_stride: Int32
        var out_col_offset: Int32
    }

    private struct QuantLinearOffsets {
        let weight: Int
        let scales: Int
        let biases: Int
    }

    private enum AttentionKind {
        case linear(
            linearIdx: Int,
            inProjQKV: QuantLinearOffsets,   // [6144, D]
            inProjZ: QuantLinearOffsets,     // [2048, D]
            inProjB: QuantLinearOffsets,     // [16, D]
            inProjA: QuantLinearOffsets,     // [16, D]
            convW: Int,                      // [6144, 4] bf16
            aLog: Int,                       // [16] bf16
            dtBias: Int,                     // [16] bf16
            normW: Int,                      // [128] bf16
            outProj: QuantLinearOffsets      // [D, 2048]
        )
        case full(
            fullIdx: Int,
            qProj: QuantLinearOffsets,       // [4096, D]
            kProj: QuantLinearOffsets,       // [512, D]
            vProj: QuantLinearOffsets,       // [512, D]
            qNorm: Int,                      // [256] bf16
            kNorm: Int,                      // [256] bf16
            oProj: QuantLinearOffsets        // [D, 2048]
        )
    }

    private struct LayerOffsets {
        let inputNorm: Int
        let attn: AttentionKind
        let postAttnNorm: Int
        let gateProj: QuantLinearOffsets     // [I, D]
        let upProj: QuantLinearOffsets       // [I, D]
        let downProj: QuantLinearOffsets     // [D, I]
    }

    public static let prefillChunkSize = 32
    public static let maxSeqLen = 4096
    public static let maxCachedPrefixLen = 512

    public let hiddenSize: Int
    public let intermediateSize: Int
    public let numLayers: Int
    public let vocabSize: Int
    public let eosTokenID: Int
    public let rmsNormEps: Float
    public let weightBufferBytes: Int
    public let isZeroCopyMmap: Bool

    private let device: MTLDevice
    private let queue: MTLCommandQueue

    // Pipelines
    private let psoEmbed: MTLComputePipelineState
    private let psoRMSNorm: MTLComputePipelineState
    private let psoGemv: MTLComputePipelineState
    private let psoGemm: MTLComputePipelineState
    private let psoSwiGLU: MTLComputePipelineState
    private let psoGDNConv: MTLComputePipelineState
    private let psoGDNL2Norm: MTLComputePipelineState
    private let psoGDNRecurrent: MTLComputePipelineState
    private let psoGDNNormGated: MTLComputePipelineState
    private let psoFullAttnPrep: MTLComputePipelineState
    private let psoFullAttnStep: MTLComputePipelineState
    private let psoLMHeadArgmax: MTLComputePipelineState
    private let psoArgmaxReduce: MTLComputePipelineState

    // Weight buffer (zero-copy mmap or single pread)
    private let weightsBuf: MTLBuffer
    private let embedTokens: QuantLinearOffsets
    private let finalNormOffset: Int
    private let layers: [LayerOffsets]
    private let numLinearLayers: Int
    private let numFullLayers: Int

    // Active scratch & state buffers
    private let xBuf: MTLBuffer
    private let normBuf: MTLBuffer
    private let projBuf: MTLBuffer
    private let convOutBuf: MTLBuffer
    private let attnOutBuf: MTLBuffer
    private let convStatesBuf: MTLBuffer
    private let recStatesBuf: MTLBuffer
    private let kCacheBuf: MTLBuffer
    private let vCacheBuf: MTLBuffer
    private let promptIDsBuf: MTLBuffer
    private let argmaxPairsBuf: MTLBuffer
    private let stateBuf: MTLBuffer
    private let outTokensBuf: MTLBuffer

    // Exact GPU prefix-state cache (saves ~200+ static system-prompt prefill tokens)
    private var cachedPrefixTokens: [Int] = []
    private var prefixConvStatesBuf: MTLBuffer?
    private var prefixRecStatesBuf: MTLBuffer?
    private var prefixKCacheBuf: MTLBuffer?
    private var prefixVCacheBuf: MTLBuffer?

    private let convStateLayerBytes = 3 * 6144 * MemoryLayout<Float>.stride
    private let recStateLayerBytes = 16 * 128 * 128 * MemoryLayout<Float>.stride
    private let kvCacheLayerBytes = 2 * maxSeqLen * 256 * MemoryLayout<UInt16>.stride
    private let kvHeadRowBytes = 256 * MemoryLayout<UInt16>.stride

    public init(directory: URL) throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            throw Qwen35MetalError.noGPU
        }
        self.device = device
        self.queue = queue

        let configURL = directory.appendingPathComponent("config.json")
        let configData = try Data(contentsOf: configURL)
        let cfg = try JSONDecoder().decode(ModelConfig.self, from: configData)

        let quant = cfg.quantization ?? cfg.quantization_config
        guard let quant, quant.bits == 8, quant.group_size == 64, quant.mode == "affine" else {
            throw Qwen35MetalError.unsupportedConfig("Requires MLX affine 8-bit group_size=64 quantization")
        }
        guard cfg.tie_word_embeddings,
              cfg.hidden_size % 128 == 0,
              cfg.intermediate_size % 128 == 0,
              cfg.vocab_size % 16 == 0,
              cfg.num_attention_heads == 8,
              cfg.num_key_value_heads == 2,
              cfg.head_dim == 256,
              cfg.linear_num_key_heads == 16,
              cfg.linear_num_value_heads == 16,
              cfg.linear_key_head_dim == 128,
              cfg.linear_value_head_dim == 128,
              cfg.linear_conv_kernel_dim == 4,
              cfg.layer_types.count == cfg.num_hidden_layers else {
            throw Qwen35MetalError.unsupportedConfig("Unsupported Qwen3.5 dimensions or attention config")
        }

        self.hiddenSize = cfg.hidden_size
        self.intermediateSize = cfg.intermediate_size
        self.numLayers = cfg.num_hidden_layers
        self.vocabSize = cfg.vocab_size
        self.eosTokenID = cfg.eos_token_id
        self.rmsNormEps = cfg.rms_norm_eps

        guard let kernelURL = Bundle.module.url(forResource: "Kernels", withExtension: "metal") else {
            throw Qwen35MetalError.missingKernels
        }
        let source = try String(contentsOf: kernelURL, encoding: .utf8)
        let options = MTLCompileOptions()
        if #available(macOS 15, *) {
            options.mathMode = .fast
        }
        let library = try device.makeLibrary(source: source, options: options)

        func makePSO(_ name: String) throws -> MTLComputePipelineState {
            guard let fn = library.makeFunction(name: name) else {
                throw Qwen35MetalError.invalidWeights("Missing Metal kernel function \(name)")
            }
            return try device.makeComputePipelineState(function: fn)
        }

        psoEmbed = try makePSO("embed_q8")
        psoRMSNorm = try makePSO("rmsnorm_f32")
        psoGemv = try makePSO("gemv_affine_q8_f32")
        psoGemm = try makePSO("gemm_affine_q8_f32")
        psoSwiGLU = try makePSO("swiglu_f32")
        psoGDNConv = try makePSO("gdn_conv_silu")
        psoGDNL2Norm = try makePSO("gdn_l2norm_qk")
        psoGDNRecurrent = try makePSO("gdn_recurrent")
        psoGDNNormGated = try makePSO("gdn_rms_norm_gated")
        psoFullAttnPrep = try makePSO("full_attn_prep")
        psoFullAttnStep = try makePSO("full_attn_step")
        psoLMHeadArgmax = try makePSO("lm_head_argmax_q8")
        psoArgmaxReduce = try makePSO("argmax_reduce")

        let safetensorsURL = directory.appendingPathComponent("model.safetensors")
        let loader = try SafetensorsLoader(url: safetensorsURL, device: device)

        if let convInfo = loader.tensors["model.layers.0.linear_attn.conv1d.weight"],
           convInfo.shape.last != 1 {
            throw Qwen35MetalError.unsupportedConfig("Unsanitized conv1d.weight layout \(convInfo.shape)")
        }

        func reqQuant(_ prefix: String, out: Int, input: Int) throws -> QuantLinearOffsets {
            QuantLinearOffsets(
                weight: try loader.require("\(prefix).weight", dtype: "U32", shape: [out, input / 4]),
                scales: try loader.require("\(prefix).scales", dtype: "BF16", shape: [out, input / 64]),
                biases: try loader.require("\(prefix).biases", dtype: "BF16", shape: [out, input / 64])
            )
        }

        let D = cfg.hidden_size
        let I = cfg.intermediate_size

        embedTokens = try reqQuant("model.embed_tokens", out: cfg.vocab_size, input: D)
        finalNormOffset = try loader.require("model.norm.weight", dtype: "BF16", shape: [D])

        var builtLayers: [LayerOffsets] = []
        builtLayers.reserveCapacity(cfg.num_hidden_layers)
        var linCount = 0
        var fullCount = 0

        for idx in 0..<cfg.num_hidden_layers {
            let p = "model.layers.\(idx)"
            let inNorm = try loader.require("\(p).input_layernorm.weight", dtype: "BF16", shape: [D])
            let attn: AttentionKind
            switch cfg.layer_types[idx] {
            case "linear_attention":
                let la = "\(p).linear_attn"
                attn = .linear(
                    linearIdx: linCount,
                    inProjQKV: try reqQuant("\(la).in_proj_qkv", out: 6144, input: D),
                    inProjZ: try reqQuant("\(la).in_proj_z", out: 2048, input: D),
                    inProjB: try reqQuant("\(la).in_proj_b", out: 16, input: D),
                    inProjA: try reqQuant("\(la).in_proj_a", out: 16, input: D),
                    convW: try loader.require("\(la).conv1d.weight", dtype: "BF16", shape: [6144, 4, 1]),
                    aLog: try loader.require("\(la).A_log", dtype: "BF16", shape: [16]),
                    dtBias: try loader.require("\(la).dt_bias", dtype: "BF16", shape: [16]),
                    normW: try loader.require("\(la).norm.weight", dtype: "BF16", shape: [128]),
                    outProj: try reqQuant("\(la).out_proj", out: D, input: 2048)
                )
                linCount += 1
            case "full_attention":
                let sa = "\(p).self_attn"
                attn = .full(
                    fullIdx: fullCount,
                    qProj: try reqQuant("\(sa).q_proj", out: 4096, input: D),
                    kProj: try reqQuant("\(sa).k_proj", out: 512, input: D),
                    vProj: try reqQuant("\(sa).v_proj", out: 512, input: D),
                    qNorm: try loader.require("\(sa).q_norm.weight", dtype: "BF16", shape: [256]),
                    kNorm: try loader.require("\(sa).k_norm.weight", dtype: "BF16", shape: [256]),
                    oProj: try reqQuant("\(sa).o_proj", out: D, input: 2048)
                )
                fullCount += 1
            default:
                throw Qwen35MetalError.unsupportedConfig("Unknown layer_type '\(cfg.layer_types[idx])'")
            }

            let postNorm = try loader.require("\(p).post_attention_layernorm.weight", dtype: "BF16", shape: [D])
            builtLayers.append(LayerOffsets(
                inputNorm: inNorm,
                attn: attn,
                postAttnNorm: postNorm,
                gateProj: try reqQuant("\(p).mlp.gate_proj", out: I, input: D),
                upProj: try reqQuant("\(p).mlp.up_proj", out: I, input: D),
                downProj: try reqQuant("\(p).mlp.down_proj", out: D, input: I)
            ))
        }

        layers = builtLayers
        numLinearLayers = linCount
        numFullLayers = fullCount
        weightsBuf = loader.buffer
        weightBufferBytes = loader.buffer.length
        isZeroCopyMmap = loader.isZeroCopyMmap

        func makeBuf(_ bytes: Int, options: MTLResourceOptions = .storageModePrivate) throws -> MTLBuffer {
            guard let buf = device.makeBuffer(length: max(bytes, 16), options: options) else {
                throw Qwen35MetalError.invalidWeights("Failed to allocate \(bytes)-byte Metal buffer")
            }
            return buf
        }

        let M = Self.prefillChunkSize
        let maxProj = max(8224, 2 * I)
        let maxAttnOrFFN = max(2048, I)
        let fStride = MemoryLayout<Float>.stride

        xBuf = try makeBuf(M * D * fStride)
        normBuf = try makeBuf(M * D * fStride)
        projBuf = try makeBuf(M * maxProj * fStride)
        convOutBuf = try makeBuf(M * 6144 * fStride)
        attnOutBuf = try makeBuf(M * maxAttnOrFFN * fStride)
        convStatesBuf = try makeBuf(max(1, linCount) * convStateLayerBytes)
        recStatesBuf = try makeBuf(max(1, linCount) * recStateLayerBytes)
        kCacheBuf = try makeBuf(max(1, fullCount) * kvCacheLayerBytes)
        vCacheBuf = try makeBuf(max(1, fullCount) * kvCacheLayerBytes)
        promptIDsBuf = try makeBuf(M * MemoryLayout<Int32>.stride, options: .storageModeShared)
        argmaxPairsBuf = try makeBuf((cfg.vocab_size / 16) * MemoryLayout<ArgmaxPair>.stride)
        stateBuf = try makeBuf(MemoryLayout<DecState>.stride, options: .storageModeShared)
        outTokensBuf = try makeBuf(Self.maxSeqLen * MemoryLayout<Int32>.stride, options: .storageModeShared)
    }

    /// Generates greedy tokens. When `cachePrefixLength` is provided (> 0 and < promptTokens.count),
    /// the GPU snapshots recurrent + KV states after `cachePrefixLength` tokens and restores them
    /// on subsequent calls that share the exact same prefix tokens.
    public func generate(
        promptTokens: [Int],
        stopTokenIDs: [Int],
        maxTokens: Int = 1024,
        batchSize: Int = 16,
        cachePrefixLength: Int = 0
    ) throws -> GenerationResult {
        guard !promptTokens.isEmpty, maxTokens > 0 else {
            throw Qwen35MetalError.invalidInput("Prompt tokens and maxTokens must be positive")
        }
        guard promptTokens.count + maxTokens <= Self.maxSeqLen else {
            throw Qwen35MetalError.exceedsCapacity(
                promptTokens: promptTokens.count,
                maxTokens: maxTokens,
                capacity: Self.maxSeqLen
            )
        }
        let cappedMax = maxTokens

        let stop0 = Int32(stopTokenIDs.first ?? eosTokenID)
        let stop1 = Int32(stopTokenIDs.dropFirst().first ?? Int(stop0))

        let statePtr = stateBuf.contents().assumingMemoryBound(to: DecState.self)
        statePtr.pointee = DecState(
            token_id: 0,
            pos: Int32(promptTokens.count - 1),
            done: 0,
            stop0: stop0,
            stop1: stop1,
            out_count: 0,
            max_tokens: Int32(cappedMax),
            stopped_by_eos: 0
        )

        let targetPrefixLen = min(cachePrefixLength, min(Self.maxCachedPrefixLen, promptTokens.count - 1))
        let canUseCachedPrefix = !cachedPrefixTokens.isEmpty
            && cachedPrefixTokens.count < promptTokens.count
            && promptTokens.starts(with: cachedPrefixTokens)
            && prefixConvStatesBuf != nil
            && prefixRecStatesBuf != nil
            && prefixKCacheBuf != nil
            && prefixVCacheBuf != nil

        let prefillStart = Date()
        let promptPtr = promptIDsBuf.contents().assumingMemoryBound(to: Int32.self)
        var processed = 0
        let totalPrompt = promptTokens.count
        var reusedPrefixCount = 0

        if canUseCachedPrefix,
           let pConv = prefixConvStatesBuf,
           let pRec = prefixRecStatesBuf,
           let pK = prefixKCacheBuf,
           let pV = prefixVCacheBuf {
            let prefixLen = cachedPrefixTokens.count
            guard let restoreCB = queue.makeCommandBuffer(),
                  let blit = restoreCB.makeBlitCommandEncoder() else {
                throw Qwen35MetalError.commandBufferFailed("Failed to create prefix restore blit encoder")
            }
            blit.copy(from: pConv, sourceOffset: 0, to: convStatesBuf, destinationOffset: 0, size: convStatesBuf.length)
            blit.copy(from: pRec, sourceOffset: 0, to: recStatesBuf, destinationOffset: 0, size: recStatesBuf.length)
            let headCopyBytes = prefixLen * kvHeadRowBytes
            let prefixLayerBytes = 2 * prefixLen * kvHeadRowBytes
            for layerIdx in 0..<numFullLayers {
                for kvHead in 0..<2 {
                    let srcOff = layerIdx * prefixLayerBytes + kvHead * headCopyBytes
                    let dstOff = layerIdx * kvCacheLayerBytes + kvHead * Self.maxSeqLen * kvHeadRowBytes
                    blit.copy(from: pK, sourceOffset: srcOff, to: kCacheBuf, destinationOffset: dstOff, size: headCopyBytes)
                    blit.copy(from: pV, sourceOffset: srcOff, to: vCacheBuf, destinationOffset: dstOff, size: headCopyBytes)
                }
            }
            blit.endEncoding()
            restoreCB.commit()
            restoreCB.waitUntilCompleted()
            if let err = restoreCB.error {
                throw Qwen35MetalError.commandBufferFailed(err.localizedDescription)
            }
            processed = prefixLen
            reusedPrefixCount = prefixLen
        } else {
            guard let resetCB = queue.makeCommandBuffer(),
                  let blit = resetCB.makeBlitCommandEncoder() else {
                throw Qwen35MetalError.commandBufferFailed("Failed to create reset blit encoder")
            }
            blit.fill(buffer: convStatesBuf, range: 0..<convStatesBuf.length, value: 0)
            blit.fill(buffer: recStatesBuf, range: 0..<recStatesBuf.length, value: 0)
            blit.endEncoding()
            resetCB.commit()
            resetCB.waitUntilCompleted()
            if let err = resetCB.error {
                throw Qwen35MetalError.commandBufferFailed(err.localizedDescription)
            }

            // If caller requested prefix caching, prefill the exact prefix first and snapshot its GPU states.
            if targetPrefixLen > 0 {
                while processed < targetPrefixLen {
                    if Task<Never, Never>.isCancelled { throw CancellationError() }
                    let chunkCount = min(Self.prefillChunkSize, targetPrefixLen - processed)
                    for i in 0..<chunkCount {
                        promptPtr[i] = Int32(promptTokens[processed + i])
                    }
                    guard let cb = queue.makeCommandBuffer(),
                          let enc = cb.makeComputeCommandEncoder() else {
                        throw Qwen35MetalError.commandBufferFailed("Failed to create prefix prefill encoder")
                    }
                    encodeForward(enc, M: chunkCount, pos0: Int32(processed), usePrompt: true, computeLogits: false)
                    enc.endEncoding()
                    cb.commit()
                    cb.waitUntilCompleted()
                    if let err = cb.error {
                        throw Qwen35MetalError.commandBufferFailed(err.localizedDescription)
                    }
                    processed += chunkCount
                }
                try savePrefixSnapshot(tokens: Array(promptTokens.prefix(targetPrefixLen)))
            }
        }

        // Prefill remaining suffix tokens (always includes the last prompt token -> first generated token)
        while processed < totalPrompt {
            if Task<Never, Never>.isCancelled { throw CancellationError() }
            let chunkCount = min(Self.prefillChunkSize, totalPrompt - processed)
            let isLastChunk = (processed + chunkCount == totalPrompt)
            for i in 0..<chunkCount {
                promptPtr[i] = Int32(promptTokens[processed + i])
            }

            guard let cb = queue.makeCommandBuffer(),
                  let enc = cb.makeComputeCommandEncoder() else {
                throw Qwen35MetalError.commandBufferFailed("Failed to create prefill command encoder")
            }

            encodeForward(enc, M: chunkCount, pos0: Int32(processed), usePrompt: true, computeLogits: isLastChunk)
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            if let err = cb.error {
                throw Qwen35MetalError.commandBufferFailed(err.localizedDescription)
            }
            processed += chunkCount
        }
        let prefillSeconds = Date().timeIntervalSince(prefillStart)

        // Autoregressive decode in batches of `batchSize` steps per command buffer
        let decodeStart = Date()
        let stepsPerBatch = max(1, batchSize)
        while statePtr.pointee.done == 0 {
            if Task<Never, Never>.isCancelled { throw CancellationError() }
            let remaining = cappedMax - Int(statePtr.pointee.out_count)
            if remaining <= 0 { break }
            let count = min(stepsPerBatch, remaining)

            guard let cb = queue.makeCommandBuffer(),
                  let enc = cb.makeComputeCommandEncoder() else {
                throw Qwen35MetalError.commandBufferFailed("Failed to create decode command encoder")
            }
            for _ in 0..<count {
                encodeForward(enc, M: 1, pos0: -1, usePrompt: false, computeLogits: true)
            }
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            if let err = cb.error {
                throw Qwen35MetalError.commandBufferFailed(err.localizedDescription)
            }
        }
        let decodeSeconds = Date().timeIntervalSince(decodeStart)

        let outCount = Int(statePtr.pointee.out_count)
        let stoppedByEOS = statePtr.pointee.stopped_by_eos != 0
        let tokPtr = outTokensBuf.contents().assumingMemoryBound(to: Int32.self)
        var tokens: [Int] = []
        tokens.reserveCapacity(outCount)
        for i in 0..<outCount {
            tokens.append(Int(tokPtr[i]))
        }
        return GenerationResult(
            tokens: tokens,
            stopReason: stoppedByEOS ? .stop : .length,
            prefillSeconds: prefillSeconds,
            decodeSeconds: decodeSeconds,
            cachedPrefixTokens: reusedPrefixCount
        )
    }

    private func savePrefixSnapshot(tokens: [Int]) throws {
        let prefixLen = tokens.count
        let prefixLayerBytes = 2 * prefixLen * kvHeadRowBytes
        let totalKVBytes = max(1, numFullLayers) * prefixLayerBytes

        guard let pConv = device.makeBuffer(length: convStatesBuf.length, options: .storageModePrivate),
              let pRec = device.makeBuffer(length: recStatesBuf.length, options: .storageModePrivate),
              let pK = device.makeBuffer(length: max(16, totalKVBytes), options: .storageModePrivate),
              let pV = device.makeBuffer(length: max(16, totalKVBytes), options: .storageModePrivate),
              let cb = queue.makeCommandBuffer(),
              let blit = cb.makeBlitCommandEncoder() else {
            return
        }
        blit.copy(from: convStatesBuf, sourceOffset: 0, to: pConv, destinationOffset: 0, size: convStatesBuf.length)
        blit.copy(from: recStatesBuf, sourceOffset: 0, to: pRec, destinationOffset: 0, size: recStatesBuf.length)
        let headCopyBytes = prefixLen * kvHeadRowBytes
        for layerIdx in 0..<numFullLayers {
            for kvHead in 0..<2 {
                let srcOff = layerIdx * kvCacheLayerBytes + kvHead * Self.maxSeqLen * kvHeadRowBytes
                let dstOff = layerIdx * prefixLayerBytes + kvHead * headCopyBytes
                blit.copy(from: kCacheBuf, sourceOffset: srcOff, to: pK, destinationOffset: dstOff, size: headCopyBytes)
                blit.copy(from: vCacheBuf, sourceOffset: srcOff, to: pV, destinationOffset: dstOff, size: headCopyBytes)
            }
        }
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        if cb.error == nil {
            prefixConvStatesBuf = pConv
            prefixRecStatesBuf = pRec
            prefixKCacheBuf = pK
            prefixVCacheBuf = pV
            cachedPrefixTokens = tokens
        }
    }

    // MARK: - Command Encoding

    private func encodeRMSNorm(
        _ enc: MTLComputeCommandEncoder,
        inBuf: MTLBuffer,
        inOffset: Int = 0,
        weightOffset: Int,
        outBuf: MTLBuffer,
        M: Int,
        checkDone: Int32
    ) {
        var dVal = Int32(hiddenSize)
        var epsVal = rmsNormEps
        var cdVal = checkDone
        enc.setComputePipelineState(psoRMSNorm)
        enc.setBuffer(inBuf, offset: inOffset, index: 0)
        enc.setBuffer(weightsBuf, offset: weightOffset, index: 1)
        enc.setBuffer(outBuf, offset: 0, index: 2)
        enc.setBuffer(stateBuf, offset: 0, index: 3)
        enc.setBytes(&dVal, length: MemoryLayout<Int32>.stride, index: 4)
        enc.setBytes(&epsVal, length: MemoryLayout<Float>.stride, index: 5)
        enc.setBytes(&cdVal, length: MemoryLayout<Int32>.stride, index: 6)
        enc.dispatchThreadgroups(MTLSize(width: 1, height: M, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
    }

    private func encodeMatMul(
        _ enc: MTLComputeCommandEncoder,
        linear: QuantLinearOffsets,
        inBuf: MTLBuffer,
        outBuf: MTLBuffer,
        N: Int,
        K: Int,
        M: Int,
        epilogue: Int32,
        checkDone: Int32,
        outStride: Int? = nil,
        outColOffset: Int = 0
    ) {
        var params = GemvParams(
            N: Int32(N),
            K: Int32(K),
            M: Int32(M),
            epilogue: epilogue,
            check_done: checkDone,
            out_stride: Int32(outStride ?? N),
            out_col_offset: Int32(outColOffset)
        )
        if M == 1 {
            enc.setComputePipelineState(psoGemv)
            enc.setBuffer(weightsBuf, offset: linear.weight, index: 0)
            enc.setBuffer(weightsBuf, offset: linear.scales, index: 1)
            enc.setBuffer(weightsBuf, offset: linear.biases, index: 2)
            enc.setBuffer(inBuf, offset: 0, index: 3)
            enc.setBuffer(outBuf, offset: 0, index: 4)
            enc.setBuffer(stateBuf, offset: 0, index: 5)
            enc.setBytes(&params, length: MemoryLayout<GemvParams>.stride, index: 6)
            enc.dispatchThreadgroups(MTLSize(width: N / 16, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        } else {
            enc.setComputePipelineState(psoGemm)
            enc.setBuffer(weightsBuf, offset: linear.weight, index: 0)
            enc.setBuffer(weightsBuf, offset: linear.scales, index: 1)
            enc.setBuffer(weightsBuf, offset: linear.biases, index: 2)
            enc.setBuffer(inBuf, offset: 0, index: 3)
            enc.setBuffer(outBuf, offset: 0, index: 4)
            enc.setBytes(&params, length: MemoryLayout<GemvParams>.stride, index: 5)
            enc.dispatchThreadgroups(MTLSize(width: N / 16, height: (M + 3) / 4, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        }
    }

    private func encodeForward(
        _ enc: MTLComputeCommandEncoder,
        M: Int,
        pos0: Int32,
        usePrompt: Bool,
        computeLogits: Bool
    ) {
        let checkDone: Int32 = usePrompt ? 0 : 1
        var dVal = Int32(hiddenSize)
        var usePromptVal: Int32 = usePrompt ? 1 : 0
        var mVal = Int32(M)
        var cdVal = checkDone
        var epsVal = rmsNormEps
        var maxSeqVal = Int32(Self.maxSeqLen)
        var pos0Val = pos0
        var iVal = Int32(intermediateSize)

        // 1. Embedding lookup -> xBuf[M, D]
        enc.setComputePipelineState(psoEmbed)
        enc.setBuffer(weightsBuf, offset: embedTokens.weight, index: 0)
        enc.setBuffer(weightsBuf, offset: embedTokens.scales, index: 1)
        enc.setBuffer(weightsBuf, offset: embedTokens.biases, index: 2)
        enc.setBuffer(xBuf, offset: 0, index: 3)
        enc.setBuffer(promptIDsBuf, offset: 0, index: 4)
        enc.setBuffer(stateBuf, offset: 0, index: 5)
        enc.setBytes(&dVal, length: MemoryLayout<Int32>.stride, index: 6)
        enc.setBytes(&usePromptVal, length: MemoryLayout<Int32>.stride, index: 7)
        enc.dispatchThreadgroups(MTLSize(width: 1, height: M, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: hiddenSize / 4, height: 1, depth: 1))

        // 2. 24 Hybrid Layers
        for layer in layers {
            encodeRMSNorm(enc, inBuf: xBuf, weightOffset: layer.inputNorm, outBuf: normBuf, M: M, checkDone: checkDone)

            switch layer.attn {
            case let .linear(linIdx, inProjQKV, inProjZ, inProjB, inProjA, convW, aLog, dtBias, normW, outProj):
                // Project directly from zero-copy weights into projBuf[M, 8224]
                encodeMatMul(enc, linear: inProjQKV, inBuf: normBuf, outBuf: projBuf,
                             N: 6144, K: hiddenSize, M: M, epilogue: 0, checkDone: checkDone, outStride: 8224, outColOffset: 0)
                encodeMatMul(enc, linear: inProjZ, inBuf: normBuf, outBuf: projBuf,
                             N: 2048, K: hiddenSize, M: M, epilogue: 0, checkDone: checkDone, outStride: 8224, outColOffset: 6144)
                encodeMatMul(enc, linear: inProjB, inBuf: normBuf, outBuf: projBuf,
                             N: 16, K: hiddenSize, M: M, epilogue: 0, checkDone: checkDone, outStride: 8224, outColOffset: 8192)
                encodeMatMul(enc, linear: inProjA, inBuf: normBuf, outBuf: projBuf,
                             N: 16, K: hiddenSize, M: M, epilogue: 0, checkDone: checkDone, outStride: 8224, outColOffset: 8208)

                // Causal conv1d (k=4) + SiLU -> convOutBuf[M, 6144]
                enc.setComputePipelineState(psoGDNConv)
                enc.setBuffer(projBuf, offset: 0, index: 0)
                enc.setBuffer(weightsBuf, offset: convW, index: 1)
                enc.setBuffer(convStatesBuf, offset: linIdx * convStateLayerBytes, index: 2)
                enc.setBuffer(convOutBuf, offset: 0, index: 3)
                enc.setBuffer(stateBuf, offset: 0, index: 4)
                enc.setBytes(&mVal, length: MemoryLayout<Int32>.stride, index: 5)
                enc.setBytes(&cdVal, length: MemoryLayout<Int32>.stride, index: 6)
                enc.dispatchThreadgroups(MTLSize(width: 6144 / 256, height: 1, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))

                // Per-head L2-norm on Q (scaled) and K in-place
                enc.setComputePipelineState(psoGDNL2Norm)
                enc.setBuffer(convOutBuf, offset: 0, index: 0)
                enc.setBuffer(stateBuf, offset: 0, index: 1)
                enc.setBytes(&cdVal, length: MemoryLayout<Int32>.stride, index: 2)
                enc.dispatchThreadgroups(MTLSize(width: 32, height: M, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))

                // Gated DeltaNet recurrence -> attnOutBuf[M, 2048]
                enc.setComputePipelineState(psoGDNRecurrent)
                enc.setBuffer(convOutBuf, offset: 0, index: 0)
                enc.setBuffer(projBuf, offset: 0, index: 1)
                enc.setBuffer(weightsBuf, offset: aLog, index: 2)
                enc.setBuffer(weightsBuf, offset: dtBias, index: 3)
                enc.setBuffer(recStatesBuf, offset: linIdx * recStateLayerBytes, index: 4)
                enc.setBuffer(attnOutBuf, offset: 0, index: 5)
                enc.setBuffer(stateBuf, offset: 0, index: 6)
                enc.setBytes(&mVal, length: MemoryLayout<Int32>.stride, index: 7)
                enc.setBytes(&cdVal, length: MemoryLayout<Int32>.stride, index: 8)
                enc.dispatchThreadgroups(MTLSize(width: 1, height: 32, depth: 16),
                                         threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))

                // Per-head RMSNorm + SiLU(z) gate in-place in attnOutBuf[M, 2048]
                enc.setComputePipelineState(psoGDNNormGated)
                enc.setBuffer(attnOutBuf, offset: 0, index: 0)
                enc.setBuffer(projBuf, offset: 0, index: 1)
                enc.setBuffer(weightsBuf, offset: normW, index: 2)
                enc.setBuffer(stateBuf, offset: 0, index: 3)
                enc.setBytes(&epsVal, length: MemoryLayout<Float>.stride, index: 4)
                enc.setBytes(&cdVal, length: MemoryLayout<Int32>.stride, index: 5)
                enc.dispatchThreadgroups(MTLSize(width: 16, height: M, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))

                // out_proj + residual add into xBuf
                encodeMatMul(enc, linear: outProj, inBuf: attnOutBuf, outBuf: xBuf,
                             N: hiddenSize, K: 2048, M: M, epilogue: 1, checkDone: checkDone)

            case let .full(fullIdx, qProj, kProj, vProj, qNorm, kNorm, oProj):
                // Project directly from zero-copy weights into projBuf[M, 5120]
                encodeMatMul(enc, linear: qProj, inBuf: normBuf, outBuf: projBuf,
                             N: 4096, K: hiddenSize, M: M, epilogue: 0, checkDone: checkDone, outStride: 5120, outColOffset: 0)
                encodeMatMul(enc, linear: kProj, inBuf: normBuf, outBuf: projBuf,
                             N: 512, K: hiddenSize, M: M, epilogue: 0, checkDone: checkDone, outStride: 5120, outColOffset: 4096)
                encodeMatMul(enc, linear: vProj, inBuf: normBuf, outBuf: projBuf,
                             N: 512, K: hiddenSize, M: M, epilogue: 0, checkDone: checkDone, outStride: 5120, outColOffset: 4608)

                let kvOffset = fullIdx * kvCacheLayerBytes
                enc.setComputePipelineState(psoFullAttnPrep)
                enc.setBuffer(projBuf, offset: 0, index: 0)
                enc.setBuffer(weightsBuf, offset: qNorm, index: 1)
                enc.setBuffer(weightsBuf, offset: kNorm, index: 2)
                enc.setBuffer(convOutBuf, offset: 0, index: 3)
                enc.setBuffer(kCacheBuf, offset: kvOffset, index: 4)
                enc.setBuffer(vCacheBuf, offset: kvOffset, index: 5)
                enc.setBuffer(stateBuf, offset: 0, index: 6)
                enc.setBytes(&maxSeqVal, length: MemoryLayout<Int32>.stride, index: 7)
                enc.setBytes(&pos0Val, length: MemoryLayout<Int32>.stride, index: 8)
                enc.setBytes(&epsVal, length: MemoryLayout<Float>.stride, index: 9)
                enc.dispatchThreadgroups(MTLSize(width: 10, height: M, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))

                enc.setComputePipelineState(psoFullAttnStep)
                enc.setBuffer(convOutBuf, offset: 0, index: 0)
                enc.setBuffer(projBuf, offset: 0, index: 1)
                enc.setBuffer(kCacheBuf, offset: kvOffset, index: 2)
                enc.setBuffer(vCacheBuf, offset: kvOffset, index: 3)
                enc.setBuffer(attnOutBuf, offset: 0, index: 4)
                enc.setBuffer(stateBuf, offset: 0, index: 5)
                enc.setBytes(&maxSeqVal, length: MemoryLayout<Int32>.stride, index: 6)
                enc.setBytes(&pos0Val, length: MemoryLayout<Int32>.stride, index: 7)
                enc.dispatchThreadgroups(MTLSize(width: 8, height: M, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))

                encodeMatMul(enc, linear: oProj, inBuf: attnOutBuf, outBuf: xBuf,
                             N: hiddenSize, K: 2048, M: M, epilogue: 1, checkDone: checkDone)
            }

            // MLP: post_attention_layernorm -> gate_proj + up_proj -> SwiGLU -> down_proj + residual
            encodeRMSNorm(enc, inBuf: xBuf, weightOffset: layer.postAttnNorm, outBuf: normBuf, M: M, checkDone: checkDone)
            encodeMatMul(enc, linear: layer.gateProj, inBuf: normBuf, outBuf: projBuf,
                         N: intermediateSize, K: hiddenSize, M: M, epilogue: 0, checkDone: checkDone, outStride: 2 * intermediateSize, outColOffset: 0)
            encodeMatMul(enc, linear: layer.upProj, inBuf: normBuf, outBuf: projBuf,
                         N: intermediateSize, K: hiddenSize, M: M, epilogue: 0, checkDone: checkDone, outStride: 2 * intermediateSize, outColOffset: intermediateSize)

            enc.setComputePipelineState(psoSwiGLU)
            enc.setBuffer(projBuf, offset: 0, index: 0)
            enc.setBuffer(attnOutBuf, offset: 0, index: 1)
            enc.setBuffer(stateBuf, offset: 0, index: 2)
            enc.setBytes(&iVal, length: MemoryLayout<Int32>.stride, index: 3)
            enc.setBytes(&cdVal, length: MemoryLayout<Int32>.stride, index: 4)
            enc.dispatchThreadgroups(MTLSize(width: (intermediateSize + 255) / 256, height: M, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))

            encodeMatMul(enc, linear: layer.downProj, inBuf: attnOutBuf, outBuf: xBuf,
                         N: hiddenSize, K: intermediateSize, M: M, epilogue: 1, checkDone: checkDone)
        }

        // 3. Final RMSNorm (last token only) + Fused Tied LM Head Argmax + Reduce
        if computeLogits {
            let lastOffset = (M - 1) * hiddenSize * MemoryLayout<Float>.stride
            encodeRMSNorm(enc, inBuf: xBuf, inOffset: lastOffset, weightOffset: finalNormOffset,
                          outBuf: normBuf, M: 1, checkDone: checkDone)

            let numPairs = vocabSize / 16
            var kVal = Int32(hiddenSize)
            enc.setComputePipelineState(psoLMHeadArgmax)
            enc.setBuffer(weightsBuf, offset: embedTokens.weight, index: 0)
            enc.setBuffer(weightsBuf, offset: embedTokens.scales, index: 1)
            enc.setBuffer(weightsBuf, offset: embedTokens.biases, index: 2)
            enc.setBuffer(normBuf, offset: 0, index: 3)
            enc.setBuffer(argmaxPairsBuf, offset: 0, index: 4)
            enc.setBuffer(stateBuf, offset: 0, index: 5)
            enc.setBytes(&kVal, length: MemoryLayout<Int32>.stride, index: 6)
            enc.setBytes(&cdVal, length: MemoryLayout<Int32>.stride, index: 7)
            enc.dispatchThreadgroups(MTLSize(width: numPairs, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))

            var pairsVal = Int32(numPairs)
            enc.setComputePipelineState(psoArgmaxReduce)
            enc.setBuffer(argmaxPairsBuf, offset: 0, index: 0)
            enc.setBuffer(stateBuf, offset: 0, index: 1)
            enc.setBuffer(outTokensBuf, offset: 0, index: 2)
            enc.setBytes(&pairsVal, length: MemoryLayout<Int32>.stride, index: 3)
            enc.setBytes(&cdVal, length: MemoryLayout<Int32>.stride, index: 4)
            enc.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        }
    }
}
