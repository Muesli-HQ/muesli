import Foundation
import Metal
import PromptLookupDecoding

public enum LFM3MetalError: Error, LocalizedError {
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
        case .missingKernels: return "LFM3Metal Kernels.metal resource is missing."
        case .missingWeights(let p): return "LFM3 Metal weights are missing at \(p)."
        case .invalidWeights(let msg): return "Invalid LFM3 Metal weights: \(msg)"
        case .unsupportedConfig(let msg): return "Unsupported LFM3 Metal config: \(msg)"
        case .exceedsCapacity(let prompt, let maxTok, let cap):
            return "Request (\(prompt) prompt + \(maxTok) output tokens) exceeds LFM3Metal capacity (\(cap))."
        case .invalidInput(let msg): return "Invalid LFM3 Metal input: \(msg)"
        case .commandBufferFailed(let msg): return "LFM3 Metal command buffer failed: \(msg)"
        }
    }
}

/// Pure-Swift Metal engine for LFM3 text models (1.7B, MLX affine 8-bit group_size=64).
/// Reads existing `model.safetensors` directly via zero-copy `mmap` -> `MTLBuffer(bytesNoCopy:)`
/// with byte-addressed Metal loads, plus exact GPU prefix-state caching for repeated static prompts.
public final class LFM3MetalEngine {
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
        public let pldStats: PromptLookupStats?

        public init(
            tokens: [Int],
            stopReason: StopReason,
            prefillSeconds: Double,
            decodeSeconds: Double,
            cachedPrefixTokens: Int,
            pldStats: PromptLookupStats? = nil
        ) {
            self.tokens = tokens
            self.stopReason = stopReason
            self.prefillSeconds = prefillSeconds
            self.decodeSeconds = decodeSeconds
            self.cachedPrefixTokens = cachedPrefixTokens
            self.pldStats = pldStats
        }
    }

    private struct ModelConfig: Decodable {
        struct Quantization: Decodable {
            let bits: Int
            let group_size: Int
            let mode: String
        }
        struct RopeParams: Decodable {
            let rope_type: String?
            let rope_theta: Float
            let partial_rotary_factor: Float?
        }
        let model_type: String?
        let hidden_size: Int
        let intermediate_size: Int
        let num_hidden_layers: Int
        let num_attention_heads: Int
        let num_key_value_heads: Int
        let head_dim: Int
        let vocab_size: Int
        let eos_token_id: Int
        let norm_eps: Float
        let conv_L_cache: Int
        let conv_bias: Bool?
        let sliding_window: Int
        let use_sandwich_norm: Bool?
        let tie_word_embeddings: Bool?
        let layer_types: [String]
        let rope_parameters: [String: RopeParams]?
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
        var w_byte_shift: Int32
    }

    private struct QKVGParams {
        var K: Int32
        var check_done: Int32
        var q_shift: Int32
        var k_shift: Int32
        var v_shift: Int32
        var g_shift: Int32
    }

    private struct SwiGLUParams {
        var K: Int32
        var check_done: Int32
        var w1_byte_shift: Int32
        var w3_byte_shift: Int32
    }

    private struct LMHeadParams {
        var K: Int32
        var check_done: Int32
        var w_byte_shift: Int32
    }

    private struct LMHeadBatchParams {
        var K: Int32
        var M: Int32
        var num_pairs: Int32
        var w_byte_shift: Int32
    }

    private struct AttnPrepParams {
        var max_seq: Int32
        var pos0: Int32
        var rot_pairs: Int32
        var cache_mask: Int32
        var rope_theta: Float
        var eps: Float
    }

    private struct AttnStepParams {
        var max_seq: Int32
        var pos0: Int32
        var window_size: Int32
        var cache_mask: Int32
    }

    private struct QuantLinearOffsets {
        let weight: Int
        let scales: Int
        let biases: Int
    }

    private enum OperatorKind {
        case conv(
            convIdx: Int,
            inProj: QuantLinearOffsets,   // [3*D, D]
            convW: Int,                   // [D, 7, 1] bf16
            outProj: QuantLinearOffsets   // [D, D]
        )
        case attention(
            isSliding: Bool,
            cacheIdx: Int,
            ropeTheta: Float,
            rotPairs: Int,
            qProj: QuantLinearOffsets,    // [2048, D]
            kProj: QuantLinearOffsets,    // [512, D]
            vProj: QuantLinearOffsets,    // [512, D]
            gateProj: QuantLinearOffsets, // [16, D]
            qNorm: Int,                   // [128] bf16
            kNorm: Int,                   // [128] bf16
            oProj: QuantLinearOffsets     // [D, 2048]
        )
    }

    private struct LayerOffsets {
        let operatorNorm: Int
        let op: OperatorKind
        let postOperatorNorm: Int?
        let ffnNorm: Int
        let w1: QuantLinearOffsets        // [I, D]
        let w3: QuantLinearOffsets        // [I, D]
        let w2: QuantLinearOffsets        // [D, I]
        let postFFNNorm: Int?
    }

    public static let prefillChunkSize = 64
    public static let maxSeqLen = 4096
    public static let maxCachedPrefixLen = 512
    public static let pldMaxBatchSize = 16
    /// Ring buffer length for sliding-window KV caches (must be power-of-2 >= sliding_window + prefillChunkSize).
    private static let slidingRingLen = 512
    /// History slots per ShortConv layer for PLD rewind (`conv_L_cache - 1` + `pldMaxBatchSize`).
    private static let pldConvHistoryStride = 6 + pldMaxBatchSize

    public let hiddenSize: Int
    public let intermediateSize: Int
    public let numLayers: Int
    public let vocabSize: Int
    public let eosTokenID: Int
    public let normEps: Float
    public let slidingWindow: Int
    public let weightBufferBytes: Int
    public let isZeroCopyMmap: Bool

    private let device: MTLDevice
    private let queue: MTLCommandQueue

    // Pipelines
    private let psoEmbed: MTLComputePipelineState
    private let psoRMSNorm: MTLComputePipelineState
    private let psoRMSNormAddRMSNorm: MTLComputePipelineState
    private let psoGemv: MTLComputePipelineState
    private let psoGemvQKVG: MTLComputePipelineState
    private let psoGemvSwiGLU: MTLComputePipelineState
    private let psoGemvSmall: MTLComputePipelineState
    private let psoGemmM16: MTLComputePipelineState
    private let psoGemmM32: MTLComputePipelineState
    private let psoGemm: MTLComputePipelineState
    private let psoSwiGLU: MTLComputePipelineState
    private let psoShortConv: MTLComputePipelineState
    private let psoShortConvVerify: MTLComputePipelineState
    private let psoShortConvRewind: MTLComputePipelineState
    private let psoAttnPrep: MTLComputePipelineState
    private let psoAttnStep: MTLComputePipelineState
    private let psoLMHeadArgmax: MTLComputePipelineState
    private let psoLMHeadArgmaxBatch: MTLComputePipelineState
    private let psoArgmaxReduce: MTLComputePipelineState
    private let psoArgmaxReduceBatch: MTLComputePipelineState

    // Weights
    private let weightsBuf: MTLBuffer
    private let embedTokens: QuantLinearOffsets
    private let finalNormOffset: Int
    private let layers: [LayerOffsets]
    private let numConvLayers: Int
    private let numFullAttnLayers: Int
    private let numSlidingAttnLayers: Int

    // Scratch & state buffers
    private let xBuf: MTLBuffer
    private let normBuf: MTLBuffer
    private let opOutBuf: MTLBuffer
    private let projBuf: MTLBuffer
    private let qBuf: MTLBuffer
    private let attnOutBuf: MTLBuffer
    private let convStatesBuf: MTLBuffer
    private let fullKCacheBuf: MTLBuffer
    private let fullVCacheBuf: MTLBuffer
    private let slidingKCacheBuf: MTLBuffer
    private let slidingVCacheBuf: MTLBuffer
    private let promptIDsBuf: MTLBuffer
    private let argmaxPairsBuf: MTLBuffer
    private let stateBuf: MTLBuffer
    private let outTokensBuf: MTLBuffer

    // Exact GPU prefix-state cache
    private var cachedPrefixTokens: [Int] = []
    private var prefixConvStatesBuf: MTLBuffer?
    private var prefixFullKCacheBuf: MTLBuffer?
    private var prefixFullVCacheBuf: MTLBuffer?
    private var prefixSlidingKCacheBuf: MTLBuffer?
    private var prefixSlidingVCacheBuf: MTLBuffer?

    // Lazy Prompt Lookup Decoding (PLD) scratch buffers (zero RAM overhead unless PLD is used)
    private var pldConvHistBuf: MTLBuffer?
    private var pldArgmaxPairsBuf: MTLBuffer?
    private var pldVerifyOutBuf: MTLBuffer?
    private var pendingConvRewind: Int?

    private let convStateLayerBytes: Int
    private let convHistLayerBytes: Int
    private let kvHeadRowBytes = 128 * MemoryLayout<UInt16>.stride
    private let fullKVCacheLayerBytes = 4 * maxSeqLen * 128 * MemoryLayout<UInt16>.stride
    private let slidingKVCacheLayerBytes = 4 * slidingRingLen * 128 * MemoryLayout<UInt16>.stride

    public init(directory: URL) throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            throw LFM3MetalError.noGPU
        }
        self.device = device
        self.queue = queue

        let configURL = directory.appendingPathComponent("config.json")
        let configData = try Data(contentsOf: configURL)
        let cfg = try JSONDecoder().decode(ModelConfig.self, from: configData)

        let quant = cfg.quantization ?? cfg.quantization_config
        guard let quant, quant.bits == 8, quant.group_size == 64, quant.mode == "affine" else {
            throw LFM3MetalError.unsupportedConfig("Requires MLX affine 8-bit group_size=64 quantization")
        }
        let tieWordEmbeddings = cfg.tie_word_embeddings ?? true
        let useSandwichNorm = cfg.use_sandwich_norm ?? true
        let convBias = cfg.conv_bias ?? false
        guard (cfg.model_type ?? "lfm3") == "lfm3",
              tieWordEmbeddings,
              !convBias,
              cfg.hidden_size == 2048,
              cfg.intermediate_size % 128 == 0,
              cfg.vocab_size % 16 == 0,
              cfg.num_attention_heads == 16,
              cfg.num_key_value_heads == 4,
              cfg.head_dim == 128,
              cfg.conv_L_cache == 7,
              (0..<cfg.vocab_size).contains(cfg.eos_token_id),
              cfg.sliding_window > 0,
              cfg.sliding_window <= Self.slidingRingLen - Self.prefillChunkSize,
              cfg.layer_types.count == cfg.num_hidden_layers else {
            throw LFM3MetalError.unsupportedConfig("Unsupported LFM3 dimensions or configuration")
        }

        let fullRopeCfg = cfg.rope_parameters?["full_attention"]
        let slidingRopeCfg = cfg.rope_parameters?["sliding_attention"]
        if let ft = fullRopeCfg?.rope_type, ft != "default" {
            throw LFM3MetalError.unsupportedConfig("Unsupported full_attention rope_type '\(ft)'")
        }
        if let st = slidingRopeCfg?.rope_type, st != "default" {
            throw LFM3MetalError.unsupportedConfig("Unsupported sliding_attention rope_type '\(st)'")
        }
        let fullRopeTheta = fullRopeCfg?.rope_theta ?? 1_000_000.0
        // Match mlx-swift-lm LFM3Configuration: absent rope_parameters defaults full_attention to 0.5,
        // while an explicit full_attention entry omitting partial_rotary_factor defaults to 1.0.
        let fullPartialFactor: Float = fullRopeCfg != nil ? (fullRopeCfg?.partial_rotary_factor ?? 1.0) : 0.5

        let slidingRopeTheta = slidingRopeCfg?.rope_theta ?? 10_000.0
        let slidingPartialFactor = slidingRopeCfg?.partial_rotary_factor ?? 1.0

        guard fullRopeTheta.isFinite, fullRopeTheta > 0,
              slidingRopeTheta.isFinite, slidingRopeTheta > 0,
              fullPartialFactor.isFinite, (0...1).contains(fullPartialFactor),
              slidingPartialFactor.isFinite, (0...1).contains(slidingPartialFactor) else {
            throw LFM3MetalError.unsupportedConfig("Invalid RoPE theta or partial_rotary_factor")
        }
        let fullRotPairs = Int(fullPartialFactor * Float(cfg.head_dim) / 2.0)
        let slidingRotPairs = Int(slidingPartialFactor * Float(cfg.head_dim) / 2.0)

        guard (0...64).contains(fullRotPairs), (0...64).contains(slidingRotPairs) else {
            throw LFM3MetalError.unsupportedConfig("Invalid RoPE partial_rotary_factor")
        }

        self.hiddenSize = cfg.hidden_size
        self.intermediateSize = cfg.intermediate_size
        self.numLayers = cfg.num_hidden_layers
        self.vocabSize = cfg.vocab_size
        self.eosTokenID = cfg.eos_token_id
        self.normEps = cfg.norm_eps
        self.slidingWindow = cfg.sliding_window
        self.convStateLayerBytes = (cfg.conv_L_cache - 1) * cfg.hidden_size * MemoryLayout<Float>.stride
        self.convHistLayerBytes = Self.pldConvHistoryStride * cfg.hidden_size * MemoryLayout<Float>.stride

        let safetensorsURL = directory.appendingPathComponent("model.safetensors")
        let loader = try SafetensorsLoader(url: safetensorsURL, device: device)

        // Detect uniform 16-byte alignment across all quantized weight tensors so Metal can
        // constant-fold the unaligned shift via function_constant(0) with zero runtime overhead.
        var commonShift: Int? = nil
        var uniformShift = true
        for (name, info) in loader.tensors where name.hasSuffix(".weight") && info.dtype == "U32" {
            let mod = info.offset & 15
            if let existing = commonShift {
                if existing != mod {
                    uniformShift = false
                    break
                }
            } else {
                commonShift = mod
            }
        }
        var shiftConst = Int32(uniformShift ? (commonShift ?? -1) : -1)
        let fnConstants = MTLFunctionConstantValues()
        fnConstants.setConstantValue(&shiftConst, type: .int, index: 0)

        guard let kernelURL = Bundle.module.url(forResource: "Kernels", withExtension: "metal") else {
            throw LFM3MetalError.missingKernels
        }
        let source = try String(contentsOf: kernelURL, encoding: .utf8)
        let options = MTLCompileOptions()
        if #available(macOS 15, *) {
            options.mathMode = .fast
        }
        let library = try device.makeLibrary(source: source, options: options)

        func makePSO(_ name: String, specialized: Bool = false) throws -> MTLComputePipelineState {
            let fn: MTLFunction
            if specialized {
                fn = try library.makeFunction(name: name, constantValues: fnConstants)
            } else {
                guard let plain = library.makeFunction(name: name) else {
                    throw LFM3MetalError.invalidWeights("Missing Metal kernel function \(name)")
                }
                fn = plain
            }
            return try device.makeComputePipelineState(function: fn)
        }

        psoEmbed = try makePSO("embed_q8")
        psoRMSNorm = try makePSO("rmsnorm_f32")
        psoRMSNormAddRMSNorm = try makePSO("rmsnorm_add_rmsnorm_f32")
        psoGemv = try makePSO("gemv_affine_q8_f32", specialized: true)
        psoGemvQKVG = try makePSO("gemv_qkvg_q8_f32", specialized: true)
        psoGemvSwiGLU = try makePSO("gemv_swiglu_q8_f32", specialized: true)
        psoGemvSmall = try makePSO("gemv_small_q8_f32", specialized: true)
        psoGemmM16 = try makePSO("gemm_affine_q8_m16_f32", specialized: true)
        psoGemmM32 = try makePSO("gemm_affine_q8_m32_f32", specialized: true)
        psoGemm = try makePSO("gemm_affine_q8_f32", specialized: true)
        psoSwiGLU = try makePSO("swiglu_f32")
        psoShortConv = try makePSO("lfm3_short_conv")
        psoShortConvVerify = try makePSO("lfm3_short_conv_verify")
        psoShortConvRewind = try makePSO("lfm3_short_conv_rewind")
        psoAttnPrep = try makePSO("lfm3_attn_prep")
        psoAttnStep = try makePSO("lfm3_attn_step")
        psoLMHeadArgmax = try makePSO("lm_head_argmax_q8", specialized: true)
        psoLMHeadArgmaxBatch = try makePSO("lm_head_argmax_batch_q8", specialized: true)
        psoArgmaxReduce = try makePSO("argmax_reduce")
        psoArgmaxReduceBatch = try makePSO("argmax_reduce_batch")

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
        finalNormOffset = try loader.require("model.embedding_norm.weight", dtype: "BF16", shape: [D])

        var builtLayers: [LayerOffsets] = []
        builtLayers.reserveCapacity(cfg.num_hidden_layers)
        var convCount = 0
        var fullCount = 0
        var slidingCount = 0

        for idx in 0..<cfg.num_hidden_layers {
            let p = "model.layers.\(idx)"
            let opNorm = try loader.require("\(p).operator_norm.weight", dtype: "BF16", shape: [D])
            let op: OperatorKind
            switch cfg.layer_types[idx] {
            case "conv":
                let cv = "\(p).conv"
                op = .conv(
                    convIdx: convCount,
                    inProj: try reqQuant("\(cv).in_proj", out: 3 * D, input: D),
                    convW: try loader.require("\(cv).conv.weight", dtype: "BF16", shape: [D, 7, 1]),
                    outProj: try reqQuant("\(cv).out_proj", out: D, input: D)
                )
                convCount += 1
            case "full_attention":
                let sa = "\(p).self_attn"
                op = .attention(
                    isSliding: false,
                    cacheIdx: fullCount,
                    ropeTheta: fullRopeTheta,
                    rotPairs: fullRotPairs,
                    qProj: try reqQuant("\(sa).q_proj", out: 2048, input: D),
                    kProj: try reqQuant("\(sa).k_proj", out: 512, input: D),
                    vProj: try reqQuant("\(sa).v_proj", out: 512, input: D),
                    gateProj: try reqQuant("\(sa).gate_proj", out: 16, input: D),
                    qNorm: try loader.require("\(sa).q_norm.weight", dtype: "BF16", shape: [128]),
                    kNorm: try loader.require("\(sa).k_norm.weight", dtype: "BF16", shape: [128]),
                    oProj: try reqQuant("\(sa).o_proj", out: D, input: 2048)
                )
                fullCount += 1
            case "sliding_attention":
                let sa = "\(p).self_attn"
                op = .attention(
                    isSliding: true,
                    cacheIdx: slidingCount,
                    ropeTheta: slidingRopeTheta,
                    rotPairs: slidingRotPairs,
                    qProj: try reqQuant("\(sa).q_proj", out: 2048, input: D),
                    kProj: try reqQuant("\(sa).k_proj", out: 512, input: D),
                    vProj: try reqQuant("\(sa).v_proj", out: 512, input: D),
                    gateProj: try reqQuant("\(sa).gate_proj", out: 16, input: D),
                    qNorm: try loader.require("\(sa).q_norm.weight", dtype: "BF16", shape: [128]),
                    kNorm: try loader.require("\(sa).k_norm.weight", dtype: "BF16", shape: [128]),
                    oProj: try reqQuant("\(sa).o_proj", out: D, input: 2048)
                )
                slidingCount += 1
            default:
                throw LFM3MetalError.unsupportedConfig("Unknown layer_type '\(cfg.layer_types[idx])'")
            }

            let postOpNorm = useSandwichNorm
                ? try loader.require("\(p).post_operator_norm.weight", dtype: "BF16", shape: [D])
                : nil
            let ffnNorm = try loader.require("\(p).ffn_norm.weight", dtype: "BF16", shape: [D])
            let postFFNNorm = useSandwichNorm
                ? try loader.require("\(p).post_ffn_norm.weight", dtype: "BF16", shape: [D])
                : nil

            builtLayers.append(LayerOffsets(
                operatorNorm: opNorm,
                op: op,
                postOperatorNorm: postOpNorm,
                ffnNorm: ffnNorm,
                w1: try reqQuant("\(p).feed_forward.w1", out: I, input: D),
                w3: try reqQuant("\(p).feed_forward.w3", out: I, input: D),
                w2: try reqQuant("\(p).feed_forward.w2", out: D, input: I),
                postFFNNorm: postFFNNorm
            ))
        }

        layers = builtLayers
        numConvLayers = convCount
        numFullAttnLayers = fullCount
        numSlidingAttnLayers = slidingCount
        weightsBuf = loader.buffer
        weightBufferBytes = loader.buffer.length
        isZeroCopyMmap = loader.isZeroCopyMmap

        func makeBuf(_ bytes: Int, options: MTLResourceOptions = .storageModePrivate) throws -> MTLBuffer {
            guard let buf = device.makeBuffer(length: max(bytes, 16), options: options) else {
                throw LFM3MetalError.invalidWeights("Failed to allocate \(bytes)-byte Metal buffer")
            }
            return buf
        }

        let M = Self.prefillChunkSize
        let maxProj = max(3 * D, max(3088, 2 * I))
        let maxAttnOrFFN = max(D, I)
        let fStride = MemoryLayout<Float>.stride

        xBuf = try makeBuf(M * D * fStride)
        normBuf = try makeBuf(M * D * fStride)
        opOutBuf = try makeBuf(M * D * fStride)
        projBuf = try makeBuf(M * maxProj * fStride)
        qBuf = try makeBuf(M * D * fStride)
        attnOutBuf = try makeBuf(M * maxAttnOrFFN * fStride)
        convStatesBuf = try makeBuf(max(1, convCount) * convStateLayerBytes)
        fullKCacheBuf = try makeBuf(max(1, fullCount) * fullKVCacheLayerBytes)
        fullVCacheBuf = try makeBuf(max(1, fullCount) * fullKVCacheLayerBytes)
        slidingKCacheBuf = try makeBuf(max(1, slidingCount) * slidingKVCacheLayerBytes)
        slidingVCacheBuf = try makeBuf(max(1, slidingCount) * slidingKVCacheLayerBytes)
        promptIDsBuf = try makeBuf(M * MemoryLayout<Int32>.stride, options: .storageModeShared)
        argmaxPairsBuf = try makeBuf((cfg.vocab_size / 4) * MemoryLayout<ArgmaxPair>.stride)
        stateBuf = try makeBuf(MemoryLayout<DecState>.stride, options: .storageModeShared)
        outTokensBuf = try makeBuf(Self.maxSeqLen * MemoryLayout<Int32>.stride, options: .storageModeShared)
    }

    /// Generates greedy tokens. When `cachePrefixLength` is provided (> 0 and < promptTokens.count),
    /// the GPU snapshots conv + full/sliding KV states after `cachePrefixLength` tokens and restores
    /// them on subsequent calls sharing the exact same prefix tokens.
    ///
    /// When `draftSourceTokens` has at least `pldConfig.minSourceTokens` elements and
    /// `pldConfig.maxDraftTokens > 0`, Prompt Lookup Decoding speculates spans from
    /// `draftSourceTokens` and verifies up to 16 tokens per GPU pass with exact greedy parity.
    public func generate(
        promptTokens: [Int],
        stopTokenIDs: [Int],
        maxTokens: Int = 1024,
        batchSize: Int = 16,
        cachePrefixLength: Int = 0,
        draftSourceTokens: [Int] = [],
        pldConfig: PromptLookupConfig = .default
    ) throws -> GenerationResult {
        pendingConvRewind = nil
        guard !promptTokens.isEmpty, maxTokens > 0 else {
            throw LFM3MetalError.invalidInput("Prompt tokens and maxTokens must be positive")
        }
        guard promptTokens.allSatisfy({ (0..<vocabSize).contains($0) }) else {
            throw LFM3MetalError.invalidInput("Prompt token ID out of vocabulary range 0..<\(vocabSize)")
        }
        let rawStop0 = stopTokenIDs.first ?? eosTokenID
        let rawStop1 = stopTokenIDs.dropFirst().first ?? rawStop0
        guard (0..<vocabSize).contains(rawStop0), (0..<vocabSize).contains(rawStop1) else {
            throw LFM3MetalError.invalidInput("Stop token ID out of vocabulary range 0..<\(vocabSize)")
        }
        guard promptTokens.count <= Self.maxSeqLen, maxTokens <= Self.maxSeqLen - promptTokens.count else {
            throw LFM3MetalError.exceedsCapacity(
                promptTokens: promptTokens.count,
                maxTokens: maxTokens,
                capacity: Self.maxSeqLen
            )
        }
        let cappedMax = maxTokens

        let stop0 = Int32(rawStop0)
        let stop1 = Int32(rawStop1)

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
            && prefixFullKCacheBuf != nil
            && prefixFullVCacheBuf != nil
            && prefixSlidingKCacheBuf != nil
            && prefixSlidingVCacheBuf != nil

        let prefillStart = Date()
        let promptPtr = promptIDsBuf.contents().assumingMemoryBound(to: Int32.self)
        var processed = 0
        let totalPrompt = promptTokens.count
        var reusedPrefixCount = 0

        if canUseCachedPrefix,
           let pConv = prefixConvStatesBuf,
           let pFullK = prefixFullKCacheBuf,
           let pFullV = prefixFullVCacheBuf,
           let pSlideK = prefixSlidingKCacheBuf,
           let pSlideV = prefixSlidingVCacheBuf {
            let prefixLen = cachedPrefixTokens.count
            guard let restoreCB = queue.makeCommandBuffer(),
                  let blit = restoreCB.makeBlitCommandEncoder() else {
                throw LFM3MetalError.commandBufferFailed("Failed to create prefix restore blit encoder")
            }
            blit.copy(from: pConv, sourceOffset: 0, to: convStatesBuf, destinationOffset: 0, size: convStatesBuf.length)
            if numSlidingAttnLayers > 0 {
                blit.copy(from: pSlideK, sourceOffset: 0, to: slidingKCacheBuf, destinationOffset: 0, size: slidingKCacheBuf.length)
                blit.copy(from: pSlideV, sourceOffset: 0, to: slidingVCacheBuf, destinationOffset: 0, size: slidingVCacheBuf.length)
            }
            let headCopyBytes = prefixLen * kvHeadRowBytes
            let prefixLayerBytes = 4 * prefixLen * kvHeadRowBytes
            for layerIdx in 0..<numFullAttnLayers {
                for kvHead in 0..<4 {
                    let srcOff = layerIdx * prefixLayerBytes + kvHead * headCopyBytes
                    let dstOff = layerIdx * fullKVCacheLayerBytes + kvHead * Self.maxSeqLen * kvHeadRowBytes
                    blit.copy(from: pFullK, sourceOffset: srcOff, to: fullKCacheBuf, destinationOffset: dstOff, size: headCopyBytes)
                    blit.copy(from: pFullV, sourceOffset: srcOff, to: fullVCacheBuf, destinationOffset: dstOff, size: headCopyBytes)
                }
            }
            blit.endEncoding()
            restoreCB.commit()
            restoreCB.waitUntilCompleted()
            if let err = restoreCB.error {
                throw LFM3MetalError.commandBufferFailed(err.localizedDescription)
            }
            processed = prefixLen
            reusedPrefixCount = prefixLen
            // If caller requested a longer prefix snapshot than what was cached, extend and save it.
            if targetPrefixLen > processed {
                while processed < targetPrefixLen {
                    if Task<Never, Never>.isCancelled { throw CancellationError() }
                    let chunkCount = min(Self.prefillChunkSize, targetPrefixLen - processed)
                    for i in 0..<chunkCount {
                        promptPtr[i] = Int32(promptTokens[processed + i])
                    }
                    guard let cb = queue.makeCommandBuffer(),
                          let enc = cb.makeComputeCommandEncoder() else {
                        throw LFM3MetalError.commandBufferFailed("Failed to create prefix extend encoder")
                    }
                    encodeForward(enc, M: chunkCount, pos0: Int32(processed), usePrompt: true, computeLogits: false)
                    enc.endEncoding()
                    cb.commit()
                    cb.waitUntilCompleted()
                    if let err = cb.error {
                        throw LFM3MetalError.commandBufferFailed(err.localizedDescription)
                    }
                    processed += chunkCount
                }
                try savePrefixSnapshot(tokens: Array(promptTokens.prefix(targetPrefixLen)))
            }
        } else {
            guard let resetCB = queue.makeCommandBuffer(),
                  let blit = resetCB.makeBlitCommandEncoder() else {
                throw LFM3MetalError.commandBufferFailed("Failed to create reset blit encoder")
            }
            blit.fill(buffer: convStatesBuf, range: 0..<convStatesBuf.length, value: 0)
            blit.endEncoding()
            resetCB.commit()
            resetCB.waitUntilCompleted()
            if let err = resetCB.error {
                throw LFM3MetalError.commandBufferFailed(err.localizedDescription)
            }

            if targetPrefixLen > 0 {
                while processed < targetPrefixLen {
                    if Task<Never, Never>.isCancelled { throw CancellationError() }
                    let chunkCount = min(Self.prefillChunkSize, targetPrefixLen - processed)
                    for i in 0..<chunkCount {
                        promptPtr[i] = Int32(promptTokens[processed + i])
                    }
                    guard let cb = queue.makeCommandBuffer(),
                          let enc = cb.makeComputeCommandEncoder() else {
                        throw LFM3MetalError.commandBufferFailed("Failed to create prefix prefill encoder")
                    }
                    encodeForward(enc, M: chunkCount, pos0: Int32(processed), usePrompt: true, computeLogits: false)
                    enc.endEncoding()
                    cb.commit()
                    cb.waitUntilCompleted()
                    if let err = cb.error {
                        throw LFM3MetalError.commandBufferFailed(err.localizedDescription)
                    }
                    processed += chunkCount
                }
                try savePrefixSnapshot(tokens: Array(promptTokens.prefix(targetPrefixLen)))
            }
        }

        // Prefill remaining suffix tokens (last chunk emits first generated token)
        while processed < totalPrompt {
            if Task<Never, Never>.isCancelled { throw CancellationError() }
            let chunkCount = min(Self.prefillChunkSize, totalPrompt - processed)
            let isLastChunk = (processed + chunkCount == totalPrompt)
            for i in 0..<chunkCount {
                promptPtr[i] = Int32(promptTokens[processed + i])
            }

            guard let cb = queue.makeCommandBuffer(),
                  let enc = cb.makeComputeCommandEncoder() else {
                throw LFM3MetalError.commandBufferFailed("Failed to create prefill command encoder")
            }
            encodeForward(enc, M: chunkCount, pos0: Int32(processed), usePrompt: true, computeLogits: isLastChunk)
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            if let err = cb.error {
                throw LFM3MetalError.commandBufferFailed(err.localizedDescription)
            }
            processed += chunkCount
        }
        let prefillSeconds = Date().timeIntervalSince(prefillStart)

        let validDraftSource = pldConfig.maxDraftTokens > 0
            ? draftSourceTokens.filter { (0..<vocabSize).contains($0) }
            : []
        let usePLD = statePtr.pointee.done == 0
            && cappedMax > 1
            && pldConfig.maxDraftTokens > 0
            && validDraftSource.count >= pldConfig.minSourceTokens
            && ((try? ensurePLDBuffers()) != nil)

        if usePLD {
            let decodeStart = Date()
            let firstToken = Int(statePtr.pointee.token_id)
            let startPos = Int(statePtr.pointee.pos)
            let stopSet = Set([rawStop0, rawStop1])
            let stats = try PromptLookupRunner.decode(
                engine: self,
                firstToken: firstToken,
                startPosition: startPos,
                sourceTokens: validDraftSource,
                stopTokenIDs: stopSet,
                primaryStopTokenID: rawStop0,
                maxTokens: cappedMax,
                config: pldConfig
            )
            let decodeSeconds = Date().timeIntervalSince(decodeStart)
            if Task<Never, Never>.isCancelled { throw CancellationError() }
            return GenerationResult(
                tokens: stats.tokens,
                stopReason: stats.stoppedByStopToken ? .stop : .length,
                prefillSeconds: prefillSeconds,
                decodeSeconds: decodeSeconds,
                cachedPrefixTokens: reusedPrefixCount,
                pldStats: stats
            )
        }

        // Autoregressive decode in GPU batches
        let decodeStart = Date()
        let stepsPerBatch = max(1, batchSize)
        while statePtr.pointee.done == 0 {
            if Task<Never, Never>.isCancelled { throw CancellationError() }
            let remaining = cappedMax - Int(statePtr.pointee.out_count)
            if remaining <= 0 { break }
            let count = min(stepsPerBatch, remaining)

            guard let cb = queue.makeCommandBuffer(),
                  let enc = cb.makeComputeCommandEncoder() else {
                throw LFM3MetalError.commandBufferFailed("Failed to create decode command encoder")
            }
            for _ in 0..<count {
                encodeForward(enc, M: 1, pos0: -1, usePrompt: false, computeLogits: true)
            }
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            if let err = cb.error {
                throw LFM3MetalError.commandBufferFailed(err.localizedDescription)
            }
        }
        let decodeSeconds = Date().timeIntervalSince(decodeStart)
        if Task<Never, Never>.isCancelled { throw CancellationError() }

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
        let prefixLayerBytes = 4 * prefixLen * kvHeadRowBytes
        let totalFullKVBytes = max(1, numFullAttnLayers) * prefixLayerBytes

        guard let pConv = device.makeBuffer(length: convStatesBuf.length, options: .storageModePrivate),
              let pFullK = device.makeBuffer(length: max(16, totalFullKVBytes), options: .storageModePrivate),
              let pFullV = device.makeBuffer(length: max(16, totalFullKVBytes), options: .storageModePrivate),
              let pSlideK = device.makeBuffer(length: slidingKCacheBuf.length, options: .storageModePrivate),
              let pSlideV = device.makeBuffer(length: slidingVCacheBuf.length, options: .storageModePrivate),
              let cb = queue.makeCommandBuffer(),
              let blit = cb.makeBlitCommandEncoder() else {
            return
        }
        blit.copy(from: convStatesBuf, sourceOffset: 0, to: pConv, destinationOffset: 0, size: convStatesBuf.length)
        if numSlidingAttnLayers > 0 {
            blit.copy(from: slidingKCacheBuf, sourceOffset: 0, to: pSlideK, destinationOffset: 0, size: slidingKCacheBuf.length)
            blit.copy(from: slidingVCacheBuf, sourceOffset: 0, to: pSlideV, destinationOffset: 0, size: slidingVCacheBuf.length)
        }
        let headCopyBytes = prefixLen * kvHeadRowBytes
        for layerIdx in 0..<numFullAttnLayers {
            for kvHead in 0..<4 {
                let srcOff = layerIdx * fullKVCacheLayerBytes + kvHead * Self.maxSeqLen * kvHeadRowBytes
                let dstOff = layerIdx * prefixLayerBytes + kvHead * headCopyBytes
                blit.copy(from: fullKCacheBuf, sourceOffset: srcOff, to: pFullK, destinationOffset: dstOff, size: headCopyBytes)
                blit.copy(from: fullVCacheBuf, sourceOffset: srcOff, to: pFullV, destinationOffset: dstOff, size: headCopyBytes)
            }
        }
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        if cb.error == nil {
            prefixConvStatesBuf = pConv
            prefixFullKCacheBuf = pFullK
            prefixFullVCacheBuf = pFullV
            prefixSlidingKCacheBuf = pSlideK
            prefixSlidingVCacheBuf = pSlideV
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
        checkDone: Int32,
        addResidual: Int32 = 0
    ) {
        var dVal = Int32(hiddenSize)
        var epsVal = normEps
        var cdVal = checkDone
        var addVal = addResidual
        enc.setComputePipelineState(psoRMSNorm)
        enc.setBuffer(inBuf, offset: inOffset, index: 0)
        enc.setBuffer(weightsBuf, offset: weightOffset, index: 1)
        enc.setBuffer(outBuf, offset: 0, index: 2)
        enc.setBuffer(stateBuf, offset: 0, index: 3)
        enc.setBytes(&dVal, length: MemoryLayout<Int32>.stride, index: 4)
        enc.setBytes(&epsVal, length: MemoryLayout<Float>.stride, index: 5)
        enc.setBytes(&cdVal, length: MemoryLayout<Int32>.stride, index: 6)
        enc.setBytes(&addVal, length: MemoryLayout<Int32>.stride, index: 7)
        enc.dispatchThreadgroups(MTLSize(width: 1, height: M, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
    }

    private func encodeRMSNormAddRMSNorm(
        _ enc: MTLComputeCommandEncoder,
        opOutBuf: MTLBuffer,
        postWeightOffset: Int,
        xBuf: MTLBuffer,
        nextWeightOffset: Int,
        normOutBuf: MTLBuffer,
        M: Int,
        checkDone: Int32
    ) {
        var epsVal = normEps
        var cdVal = checkDone
        enc.setComputePipelineState(psoRMSNormAddRMSNorm)
        enc.setBuffer(opOutBuf, offset: 0, index: 0)
        enc.setBuffer(weightsBuf, offset: postWeightOffset, index: 1)
        enc.setBuffer(xBuf, offset: 0, index: 2)
        enc.setBuffer(weightsBuf, offset: nextWeightOffset, index: 3)
        enc.setBuffer(normOutBuf, offset: 0, index: 4)
        enc.setBuffer(stateBuf, offset: 0, index: 5)
        enc.setBytes(&epsVal, length: MemoryLayout<Float>.stride, index: 6)
        enc.setBytes(&cdVal, length: MemoryLayout<Int32>.stride, index: 7)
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
        let wAligned = linear.weight & ~15
        let wShift = Int32(linear.weight & 15)
        var params = GemvParams(
            N: Int32(N),
            K: Int32(K),
            M: Int32(M),
            epilogue: epilogue,
            check_done: checkDone,
            out_stride: Int32(outStride ?? N),
            out_col_offset: Int32(outColOffset),
            w_byte_shift: wShift
        )
        if M == 1 {
            enc.setComputePipelineState(psoGemv)
            enc.setBuffer(weightsBuf, offset: wAligned, index: 0)
            enc.setBuffer(weightsBuf, offset: linear.scales, index: 1)
            enc.setBuffer(weightsBuf, offset: linear.biases, index: 2)
            enc.setBuffer(inBuf, offset: 0, index: 3)
            enc.setBuffer(outBuf, offset: 0, index: 4)
            enc.setBuffer(stateBuf, offset: 0, index: 5)
            enc.setBytes(&params, length: MemoryLayout<GemvParams>.stride, index: 6)
            enc.dispatchThreadgroups(MTLSize(width: N, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
        } else if M <= 4 {
            enc.setComputePipelineState(psoGemvSmall)
            enc.setBuffer(weightsBuf, offset: wAligned, index: 0)
            enc.setBuffer(weightsBuf, offset: linear.scales, index: 1)
            enc.setBuffer(weightsBuf, offset: linear.biases, index: 2)
            enc.setBuffer(inBuf, offset: 0, index: 3)
            enc.setBuffer(outBuf, offset: 0, index: 4)
            enc.setBytes(&params, length: MemoryLayout<GemvParams>.stride, index: 5)
            enc.dispatchThreadgroups(MTLSize(width: N, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
        } else if M <= Self.pldMaxBatchSize {
            enc.setComputePipelineState(psoGemmM16)
            enc.setBuffer(weightsBuf, offset: wAligned, index: 0)
            enc.setBuffer(weightsBuf, offset: linear.scales, index: 1)
            enc.setBuffer(weightsBuf, offset: linear.biases, index: 2)
            enc.setBuffer(inBuf, offset: 0, index: 3)
            enc.setBuffer(outBuf, offset: 0, index: 4)
            enc.setBytes(&params, length: MemoryLayout<GemvParams>.stride, index: 5)
            enc.dispatchThreadgroups(MTLSize(width: (N + 31) / 32, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        } else if M <= 32 {
            enc.setComputePipelineState(psoGemmM32)
            enc.setBuffer(weightsBuf, offset: wAligned, index: 0)
            enc.setBuffer(weightsBuf, offset: linear.scales, index: 1)
            enc.setBuffer(weightsBuf, offset: linear.biases, index: 2)
            enc.setBuffer(inBuf, offset: 0, index: 3)
            enc.setBuffer(outBuf, offset: 0, index: 4)
            enc.setBytes(&params, length: MemoryLayout<GemvParams>.stride, index: 5)
            enc.dispatchThreadgroups(MTLSize(width: (N + 31) / 32, height: (M + 31) / 32, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        } else {
            enc.setComputePipelineState(psoGemm)
            enc.setBuffer(weightsBuf, offset: wAligned, index: 0)
            enc.setBuffer(weightsBuf, offset: linear.scales, index: 1)
            enc.setBuffer(weightsBuf, offset: linear.biases, index: 2)
            enc.setBuffer(inBuf, offset: 0, index: 3)
            enc.setBuffer(outBuf, offset: 0, index: 4)
            enc.setBytes(&params, length: MemoryLayout<GemvParams>.stride, index: 5)
            enc.dispatchThreadgroups(MTLSize(width: (N + 31) / 32, height: (M + 63) / 64, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        }
    }

    private func encodeForward(
        _ enc: MTLComputeCommandEncoder,
        M: Int,
        pos0: Int32,
        usePrompt: Bool,
        computeLogits: Bool,
        verifyPLD: Bool = false
    ) {
        let checkDone: Int32 = usePrompt ? 0 : 1
        var dVal = Int32(hiddenSize)
        var usePromptVal: Int32 = usePrompt ? 1 : 0
        var mVal = Int32(M)
        var cdVal = checkDone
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

        // 2. 24 Hybrid Layers (13 ShortConv + 6 Full Attention + 5 Sliding Attention)
        //    Track whether normBuf already holds the pre-norm for the current layer's operator
        //    (produced by the previous layer's fused rmsnorm_add_rmsnorm).
        var normReady = false
        for (layerIdx, layer) in layers.enumerated() {
            if !normReady {
                encodeRMSNorm(enc, inBuf: xBuf, weightOffset: layer.operatorNorm, outBuf: normBuf, M: M, checkDone: checkDone)
            }
            var ffnNormReady = false

            switch layer.op {
            case let .conv(convIdx, inProj, convW, outProj):
                encodeMatMul(enc, linear: inProj, inBuf: normBuf, outBuf: projBuf,
                             N: 3 * hiddenSize, K: hiddenSize, M: M, epilogue: 0, checkDone: checkDone)

                if verifyPLD && M > 1, let convHistBuf = pldConvHistBuf {
                    enc.setComputePipelineState(psoShortConvVerify)
                    enc.setBuffer(projBuf, offset: 0, index: 0)
                    enc.setBuffer(weightsBuf, offset: convW, index: 1)
                    enc.setBuffer(convStatesBuf, offset: convIdx * convStateLayerBytes, index: 2)
                    enc.setBuffer(convHistBuf, offset: convIdx * convHistLayerBytes, index: 3)
                    enc.setBuffer(attnOutBuf, offset: 0, index: 4)
                    enc.setBytes(&dVal, length: MemoryLayout<Int32>.stride, index: 5)
                    enc.setBytes(&mVal, length: MemoryLayout<Int32>.stride, index: 6)
                    enc.dispatchThreadgroups(MTLSize(width: hiddenSize / 256, height: 1, depth: 1),
                                             threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
                } else {
                    enc.setComputePipelineState(psoShortConv)
                    enc.setBuffer(projBuf, offset: 0, index: 0)
                    enc.setBuffer(weightsBuf, offset: convW, index: 1)
                    enc.setBuffer(convStatesBuf, offset: convIdx * convStateLayerBytes, index: 2)
                    enc.setBuffer(attnOutBuf, offset: 0, index: 3)
                    enc.setBuffer(stateBuf, offset: 0, index: 4)
                    enc.setBytes(&dVal, length: MemoryLayout<Int32>.stride, index: 5)
                    enc.setBytes(&mVal, length: MemoryLayout<Int32>.stride, index: 6)
                    enc.setBytes(&cdVal, length: MemoryLayout<Int32>.stride, index: 7)
                    enc.dispatchThreadgroups(MTLSize(width: hiddenSize / 256, height: 1, depth: 1),
                                             threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
                }

                if let postOpNorm = layer.postOperatorNorm {
                    encodeMatMul(enc, linear: outProj, inBuf: attnOutBuf, outBuf: opOutBuf,
                                 N: hiddenSize, K: hiddenSize, M: M, epilogue: 0, checkDone: checkDone)
                    encodeRMSNormAddRMSNorm(enc, opOutBuf: opOutBuf, postWeightOffset: postOpNorm,
                                            xBuf: xBuf, nextWeightOffset: layer.ffnNorm, normOutBuf: normBuf,
                                            M: M, checkDone: checkDone)
                    ffnNormReady = true
                } else {
                    encodeMatMul(enc, linear: outProj, inBuf: attnOutBuf, outBuf: xBuf,
                                 N: hiddenSize, K: hiddenSize, M: M, epilogue: 1, checkDone: checkDone)
                }

            case let .attention(isSliding, cacheIdx, ropeTheta, rotPairs, qProj, kProj, vProj, gateProj, qNorm, kNorm, oProj):
                if M == 1 {
                    var qkvg = QKVGParams(
                        K: Int32(hiddenSize),
                        check_done: checkDone,
                        q_shift: Int32(qProj.weight & 15),
                        k_shift: Int32(kProj.weight & 15),
                        v_shift: Int32(vProj.weight & 15),
                        g_shift: Int32(gateProj.weight & 15)
                    )
                    enc.setComputePipelineState(psoGemvQKVG)
                    enc.setBuffer(weightsBuf, offset: qProj.weight & ~15, index: 0)
                    enc.setBuffer(weightsBuf, offset: qProj.scales, index: 1)
                    enc.setBuffer(weightsBuf, offset: qProj.biases, index: 2)
                    enc.setBuffer(weightsBuf, offset: kProj.weight & ~15, index: 3)
                    enc.setBuffer(weightsBuf, offset: kProj.scales, index: 4)
                    enc.setBuffer(weightsBuf, offset: kProj.biases, index: 5)
                    enc.setBuffer(weightsBuf, offset: vProj.weight & ~15, index: 6)
                    enc.setBuffer(weightsBuf, offset: vProj.scales, index: 7)
                    enc.setBuffer(weightsBuf, offset: vProj.biases, index: 8)
                    enc.setBuffer(weightsBuf, offset: gateProj.weight & ~15, index: 9)
                    enc.setBuffer(weightsBuf, offset: gateProj.scales, index: 10)
                    enc.setBuffer(weightsBuf, offset: gateProj.biases, index: 11)
                    enc.setBuffer(normBuf, offset: 0, index: 12)
                    enc.setBuffer(projBuf, offset: 0, index: 13)
                    enc.setBuffer(stateBuf, offset: 0, index: 14)
                    enc.setBytes(&qkvg, length: MemoryLayout<QKVGParams>.stride, index: 15)
                    enc.dispatchThreadgroups(MTLSize(width: 3088, height: 1, depth: 1),
                                             threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
                } else {
                    encodeMatMul(enc, linear: qProj, inBuf: normBuf, outBuf: projBuf,
                                 N: 2048, K: hiddenSize, M: M, epilogue: 0, checkDone: checkDone, outStride: 3088, outColOffset: 0)
                    encodeMatMul(enc, linear: kProj, inBuf: normBuf, outBuf: projBuf,
                                 N: 512, K: hiddenSize, M: M, epilogue: 0, checkDone: checkDone, outStride: 3088, outColOffset: 2048)
                    encodeMatMul(enc, linear: vProj, inBuf: normBuf, outBuf: projBuf,
                                 N: 512, K: hiddenSize, M: M, epilogue: 0, checkDone: checkDone, outStride: 3088, outColOffset: 2560)
                    encodeMatMul(enc, linear: gateProj, inBuf: normBuf, outBuf: projBuf,
                                 N: 16, K: hiddenSize, M: M, epilogue: 0, checkDone: checkDone, outStride: 3088, outColOffset: 3072)
                }

                let kBuf = isSliding ? slidingKCacheBuf : fullKCacheBuf
                let vBuf = isSliding ? slidingVCacheBuf : fullVCacheBuf
                let kvOffset = cacheIdx * (isSliding ? slidingKVCacheLayerBytes : fullKVCacheLayerBytes)
                let cacheLen = isSliding ? Self.slidingRingLen : Self.maxSeqLen
                let cacheMask: Int32 = isSliding ? Int32(Self.slidingRingLen - 1) : 0
                let winSize: Int32 = isSliding ? Int32(slidingWindow) : 0

                var prepParams = AttnPrepParams(
                    max_seq: Int32(cacheLen),
                    pos0: pos0,
                    rot_pairs: Int32(rotPairs),
                    cache_mask: cacheMask,
                    rope_theta: ropeTheta,
                    eps: normEps
                )
                enc.setComputePipelineState(psoAttnPrep)
                enc.setBuffer(projBuf, offset: 0, index: 0)
                enc.setBuffer(weightsBuf, offset: qNorm, index: 1)
                enc.setBuffer(weightsBuf, offset: kNorm, index: 2)
                enc.setBuffer(qBuf, offset: 0, index: 3)
                enc.setBuffer(kBuf, offset: kvOffset, index: 4)
                enc.setBuffer(vBuf, offset: kvOffset, index: 5)
                enc.setBuffer(stateBuf, offset: 0, index: 6)
                enc.setBytes(&prepParams, length: MemoryLayout<AttnPrepParams>.stride, index: 7)
                enc.dispatchThreadgroups(MTLSize(width: 20, height: M, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))

                var stepParams = AttnStepParams(
                    max_seq: Int32(cacheLen),
                    pos0: pos0,
                    window_size: winSize,
                    cache_mask: cacheMask
                )
                enc.setComputePipelineState(psoAttnStep)
                enc.setBuffer(qBuf, offset: 0, index: 0)
                enc.setBuffer(projBuf, offset: 0, index: 1)
                enc.setBuffer(kBuf, offset: kvOffset, index: 2)
                enc.setBuffer(vBuf, offset: kvOffset, index: 3)
                enc.setBuffer(attnOutBuf, offset: 0, index: 4)
                enc.setBuffer(stateBuf, offset: 0, index: 5)
                enc.setBytes(&stepParams, length: MemoryLayout<AttnStepParams>.stride, index: 6)
                enc.dispatchThreadgroups(MTLSize(width: 16, height: M, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))

                if let postOpNorm = layer.postOperatorNorm {
                    encodeMatMul(enc, linear: oProj, inBuf: attnOutBuf, outBuf: opOutBuf,
                                 N: hiddenSize, K: 2048, M: M, epilogue: 0, checkDone: checkDone)
                    encodeRMSNormAddRMSNorm(enc, opOutBuf: opOutBuf, postWeightOffset: postOpNorm,
                                            xBuf: xBuf, nextWeightOffset: layer.ffnNorm, normOutBuf: normBuf,
                                            M: M, checkDone: checkDone)
                    ffnNormReady = true
                } else {
                    encodeMatMul(enc, linear: oProj, inBuf: attnOutBuf, outBuf: xBuf,
                                 N: hiddenSize, K: 2048, M: M, epilogue: 1, checkDone: checkDone)
                }
            }

            // MLP: ffn_norm -> w1 & w3 -> SwiGLU -> w2 -> (post_ffn_norm) + residual (+ fused next pre-norm!)
            if !ffnNormReady {
                encodeRMSNorm(enc, inBuf: xBuf, weightOffset: layer.ffnNorm, outBuf: normBuf, M: M, checkDone: checkDone)
            }
            if M == 1 {
                var sgParams = SwiGLUParams(
                    K: Int32(hiddenSize),
                    check_done: checkDone,
                    w1_byte_shift: Int32(layer.w1.weight & 15),
                    w3_byte_shift: Int32(layer.w3.weight & 15)
                )
                enc.setComputePipelineState(psoGemvSwiGLU)
                enc.setBuffer(weightsBuf, offset: layer.w1.weight & ~15, index: 0)
                enc.setBuffer(weightsBuf, offset: layer.w1.scales, index: 1)
                enc.setBuffer(weightsBuf, offset: layer.w1.biases, index: 2)
                enc.setBuffer(weightsBuf, offset: layer.w3.weight & ~15, index: 3)
                enc.setBuffer(weightsBuf, offset: layer.w3.scales, index: 4)
                enc.setBuffer(weightsBuf, offset: layer.w3.biases, index: 5)
                enc.setBuffer(normBuf, offset: 0, index: 6)
                enc.setBuffer(attnOutBuf, offset: 0, index: 7)
                enc.setBuffer(stateBuf, offset: 0, index: 8)
                enc.setBytes(&sgParams, length: MemoryLayout<SwiGLUParams>.stride, index: 9)
                enc.dispatchThreadgroups(MTLSize(width: intermediateSize, height: 1, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
            } else {
                encodeMatMul(enc, linear: layer.w1, inBuf: normBuf, outBuf: projBuf,
                             N: intermediateSize, K: hiddenSize, M: M, epilogue: 0, checkDone: checkDone, outStride: 2 * intermediateSize, outColOffset: 0)
                encodeMatMul(enc, linear: layer.w3, inBuf: normBuf, outBuf: projBuf,
                             N: intermediateSize, K: hiddenSize, M: M, epilogue: 0, checkDone: checkDone, outStride: 2 * intermediateSize, outColOffset: intermediateSize)

                enc.setComputePipelineState(psoSwiGLU)
                enc.setBuffer(projBuf, offset: 0, index: 0)
                enc.setBuffer(attnOutBuf, offset: 0, index: 1)
                enc.setBuffer(stateBuf, offset: 0, index: 2)
                enc.setBytes(&iVal, length: MemoryLayout<Int32>.stride, index: 3)
                enc.setBytes(&cdVal, length: MemoryLayout<Int32>.stride, index: 4)
                enc.dispatchThreadgroups(MTLSize(width: (intermediateSize + 255) / 256, height: M, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            }

            if let postFFNNorm = layer.postFFNNorm {
                encodeMatMul(enc, linear: layer.w2, inBuf: attnOutBuf, outBuf: opOutBuf,
                             N: hiddenSize, K: intermediateSize, M: M, epilogue: 0, checkDone: checkDone)
                if layerIdx + 1 < layers.count {
                    encodeRMSNormAddRMSNorm(enc, opOutBuf: opOutBuf, postWeightOffset: postFFNNorm,
                                            xBuf: xBuf, nextWeightOffset: layers[layerIdx + 1].operatorNorm,
                                            normOutBuf: normBuf, M: M, checkDone: checkDone)
                    normReady = true
                } else if computeLogits || verifyPLD {
                    encodeRMSNormAddRMSNorm(enc, opOutBuf: opOutBuf, postWeightOffset: postFFNNorm,
                                            xBuf: xBuf, nextWeightOffset: finalNormOffset,
                                            normOutBuf: normBuf, M: M, checkDone: checkDone)
                    normReady = true
                } else {
                    encodeRMSNorm(enc, inBuf: opOutBuf, weightOffset: postFFNNorm, outBuf: xBuf,
                                  M: M, checkDone: checkDone, addResidual: 1)
                    normReady = false
                }
            } else {
                encodeMatMul(enc, linear: layer.w2, inBuf: attnOutBuf, outBuf: xBuf,
                             N: hiddenSize, K: intermediateSize, M: M, epilogue: 1, checkDone: checkDone)
                normReady = false
            }
        }

        // 3. Final RMSNorm (if not already fused with last layer's post_ffn_norm) + Fused Tied LM Head Argmax + Reduce
        if verifyPLD, let pairsBuf = pldArgmaxPairsBuf, let verifyOutBuf = pldVerifyOutBuf {
            if !normReady {
                encodeRMSNorm(enc, inBuf: xBuf, inOffset: 0, weightOffset: finalNormOffset,
                              outBuf: normBuf, M: M, checkDone: 0)
            }
            let numPairs = vocabSize / 4
            if M == 1 {
                var lmParams = LMHeadParams(
                    K: Int32(hiddenSize),
                    check_done: 0,
                    w_byte_shift: Int32(embedTokens.weight & 15)
                )
                enc.setComputePipelineState(psoLMHeadArgmax)
                enc.setBuffer(weightsBuf, offset: embedTokens.weight & ~15, index: 0)
                enc.setBuffer(weightsBuf, offset: embedTokens.scales, index: 1)
                enc.setBuffer(weightsBuf, offset: embedTokens.biases, index: 2)
                enc.setBuffer(normBuf, offset: 0, index: 3)
                enc.setBuffer(pairsBuf, offset: 0, index: 4)
                enc.setBuffer(stateBuf, offset: 0, index: 5)
                enc.setBytes(&lmParams, length: MemoryLayout<LMHeadParams>.stride, index: 6)
                enc.dispatchThreadgroups(MTLSize(width: numPairs, height: 1, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
            } else {
                var batchParams = LMHeadBatchParams(
                    K: Int32(hiddenSize),
                    M: Int32(M),
                    num_pairs: Int32(numPairs),
                    w_byte_shift: Int32(embedTokens.weight & 15)
                )
                enc.setComputePipelineState(psoLMHeadArgmaxBatch)
                enc.setBuffer(weightsBuf, offset: embedTokens.weight & ~15, index: 0)
                enc.setBuffer(weightsBuf, offset: embedTokens.scales, index: 1)
                enc.setBuffer(weightsBuf, offset: embedTokens.biases, index: 2)
                enc.setBuffer(normBuf, offset: 0, index: 3)
                enc.setBuffer(pairsBuf, offset: 0, index: 4)
                enc.setBytes(&batchParams, length: MemoryLayout<LMHeadBatchParams>.stride, index: 5)
                enc.dispatchThreadgroups(MTLSize(width: numPairs, height: 1, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
            }

            var pairsVal = Int32(numPairs)
            enc.setComputePipelineState(psoArgmaxReduceBatch)
            enc.setBuffer(pairsBuf, offset: 0, index: 0)
            enc.setBuffer(verifyOutBuf, offset: 0, index: 1)
            enc.setBytes(&pairsVal, length: MemoryLayout<Int32>.stride, index: 2)
            enc.dispatchThreadgroups(MTLSize(width: 1, height: M, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        } else if computeLogits {
            let lastOffset = (M - 1) * hiddenSize * MemoryLayout<Float>.stride
            let lmHeadInOffset: Int
            if normReady {
                lmHeadInOffset = lastOffset
            } else {
                encodeRMSNorm(enc, inBuf: xBuf, inOffset: lastOffset, weightOffset: finalNormOffset,
                              outBuf: normBuf, M: 1, checkDone: checkDone)
                lmHeadInOffset = 0
            }

            let numPairs = vocabSize / 4
            var lmParams = LMHeadParams(
                K: Int32(hiddenSize),
                check_done: checkDone,
                w_byte_shift: Int32(embedTokens.weight & 15)
            )
            enc.setComputePipelineState(psoLMHeadArgmax)
            enc.setBuffer(weightsBuf, offset: embedTokens.weight & ~15, index: 0)
            enc.setBuffer(weightsBuf, offset: embedTokens.scales, index: 1)
            enc.setBuffer(weightsBuf, offset: embedTokens.biases, index: 2)
            enc.setBuffer(normBuf, offset: lmHeadInOffset, index: 3)
            enc.setBuffer(argmaxPairsBuf, offset: 0, index: 4)
            enc.setBuffer(stateBuf, offset: 0, index: 5)
            enc.setBytes(&lmParams, length: MemoryLayout<LMHeadParams>.stride, index: 6)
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

    // MARK: - Prompt Lookup Decoding (PLD)

    private func ensurePLDBuffers() throws {
        if pldConvHistBuf != nil && pldArgmaxPairsBuf != nil && pldVerifyOutBuf != nil {
            return
        }
        let histBytes = max(1, numConvLayers) * convHistLayerBytes
        let pairsBytes = Self.pldMaxBatchSize * (vocabSize / 4) * MemoryLayout<ArgmaxPair>.stride
        let outBytes = Self.pldMaxBatchSize * MemoryLayout<Int32>.stride
        guard let hist = device.makeBuffer(length: max(16, histBytes), options: .storageModePrivate),
              let pairs = device.makeBuffer(length: max(16, pairsBytes), options: .storageModePrivate),
              let out = device.makeBuffer(length: max(16, outBytes), options: .storageModeShared) else {
            throw LFM3MetalError.invalidWeights("Failed to allocate LFM3Metal PLD buffers")
        }
        pldConvHistBuf = hist
        pldArgmaxPairsBuf = pairs
        pldVerifyOutBuf = out
    }
}

extension LFM3MetalEngine: PromptLookupVerifiableEngine {
    public var maxVerifyBatchSize: Int { Self.pldMaxBatchSize }

    public func verifyBatch(tokens: [Int], at position: Int) throws -> [Int] {
        guard (1...Self.pldMaxBatchSize).contains(tokens.count) else {
            throw LFM3MetalError.invalidInput("verifyBatch requires 1...\(Self.pldMaxBatchSize) tokens, got \(tokens.count)")
        }
        guard position >= 0, position <= Self.maxSeqLen - tokens.count else {
            throw LFM3MetalError.exceedsCapacity(
                promptTokens: position,
                maxTokens: tokens.count,
                capacity: Self.maxSeqLen
            )
        }
        guard tokens.allSatisfy({ (0..<vocabSize).contains($0) }) else {
            throw LFM3MetalError.invalidInput("verifyBatch token ID out of vocabulary range 0..<\(vocabSize)")
        }

        try ensurePLDBuffers()
        let promptPtr = promptIDsBuf.contents().assumingMemoryBound(to: Int32.self)
        for i in 0..<tokens.count {
            promptPtr[i] = Int32(tokens[i])
        }

        guard let cb = queue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else {
            throw LFM3MetalError.commandBufferFailed("Failed to create PLD verify command encoder")
        }

        if let committed = pendingConvRewind {
            pendingConvRewind = nil
            if numConvLayers > 0, let convHistBuf = pldConvHistBuf {
                var dVal = Int32(hiddenSize)
                var strideVal = Int32(Self.pldConvHistoryStride)
                var commVal = Int32(committed)
                enc.setComputePipelineState(psoShortConvRewind)
                enc.setBuffer(convHistBuf, offset: 0, index: 0)
                enc.setBuffer(convStatesBuf, offset: 0, index: 1)
                enc.setBytes(&dVal, length: MemoryLayout<Int32>.stride, index: 2)
                enc.setBytes(&strideVal, length: MemoryLayout<Int32>.stride, index: 3)
                enc.setBytes(&commVal, length: MemoryLayout<Int32>.stride, index: 4)
                enc.dispatchThreadgroups(MTLSize(width: hiddenSize / 256, height: numConvLayers, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            }
        }

        encodeForward(enc, M: tokens.count, pos0: Int32(position), usePrompt: true, computeLogits: false, verifyPLD: true)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        if let err = cb.error {
            throw LFM3MetalError.commandBufferFailed(err.localizedDescription)
        }

        guard let verifyOutBuf = pldVerifyOutBuf else {
            throw LFM3MetalError.commandBufferFailed("Missing PLD verify output buffer")
        }
        let outPtr = verifyOutBuf.contents().assumingMemoryBound(to: Int32.self)
        var predicted: [Int] = []
        predicted.reserveCapacity(tokens.count)
        for i in 0..<tokens.count {
            predicted.append(Int(outPtr[i]))
        }
        return predicted
    }

    public func rewindRecurrentState(committedCount: Int) throws {
        guard (1..<Self.pldMaxBatchSize).contains(committedCount) else {
            throw LFM3MetalError.invalidInput("Invalid PLD rewind committedCount \(committedCount)")
        }
        pendingConvRewind = committedCount
    }
}
