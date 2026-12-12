import CryptoKit
import Foundation
import Metal

public enum MuesliProMetalError: LocalizedError {
    case needsMacOS26
    case noGPU
    case missingKernels
    case invalidBundle(String)
    case sequenceTooLong(required: Int, limit: Int)
    case outputLimitExceeded

    public var errorDescription: String? {
        switch self {
        case .needsMacOS26:
            return "Muesli Pro Metal 4 backend requires macOS 26 or later."
        case .noGPU:
            return "No Metal GPU device available."
        case .missingKernels:
            return "MuesliProMetal Kernels.metal resource is missing from the bundle."
        case let .invalidBundle(reason):
            return "Invalid Muesli Pro Metal bundle: \(reason)"
        case let .sequenceTooLong(required, limit):
            return "Audio + prompt sequence (\(required) tokens) exceeds Metal decoder limit (\(limit))."
        case .outputLimitExceeded:
            return "The dictation exceeded the output limit."
        }
    }
}

// MARK: - GPU + Pipelines + Binary Archive Cache

private final class MetalGPU {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let library: MTLLibrary
    private let archive: MTLBinaryArchive?
    private let archiveURL: URL?
    private var archiveDirty = false
    private let lock = NSLock()
    private var pipelines: [String: MTLComputePipelineState] = [:]

    struct PipelineSpec: Hashable {
        let name: String
        let ints: [Int: Int32]
        let bools: [Int: Bool]
        init(_ name: String, ints: [Int: Int32] = [:], bools: [Int: Bool] = [:]) {
            self.name = name
            self.ints = ints
            self.bools = bools
        }
    }

    init() throws {
        guard #available(macOS 26, *) else {
            throw MuesliProMetalError.needsMacOS26
        }
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw MuesliProMetalError.noGPU
        }
        self.device = device
        self.queue = queue
        guard let url = Bundle.module.url(forResource: "Kernels", withExtension: "metal") else {
            throw MuesliProMetalError.missingKernels
        }
        let sourceData = try Data(contentsOf: url)
        guard let source = String(data: sourceData, encoding: .utf8) else {
            throw MuesliProMetalError.missingKernels
        }
        let options = MTLCompileOptions()
        options.languageVersion = .version4_0
        options.mathMode = .fast
        self.library = try device.makeLibrary(source: source, options: options)

        // Cache compiled compute PSOs in ~/Library/Caches/Muesli/MuesliProMetal/ keyed by shader + GPU + OS.
        let cacheURL = Self.resolveArchiveURL(shaderData: sourceData, deviceName: device.name)
        self.archiveURL = cacheURL
        if let cacheURL {
            let desc = MTLBinaryArchiveDescriptor()
            if FileManager.default.fileExists(atPath: cacheURL.path) {
                desc.url = cacheURL
            }
            self.archive = try? device.makeBinaryArchive(descriptor: desc)
        } else {
            self.archive = nil
        }
    }

    private static func resolveArchiveURL(shaderData: Data, deviceName: String) -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = caches.appendingPathComponent("Muesli/MuesliProMetal", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var hasher = SHA256()
        hasher.update(data: shaderData)
        hasher.update(data: Data(deviceName.utf8))
        hasher.update(data: Data(ProcessInfo.processInfo.operatingSystemVersionString.utf8))
        let digest = hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent("kernels-\(digest).metalarchive")
    }

    func precompile(_ specs: [PipelineSpec]) throws {
        let unique = Array(Set(specs))
        var firstError: Error?
        let errLock = NSLock()
        DispatchQueue.concurrentPerform(iterations: unique.count) { idx in
            let s = unique[idx]
            do {
                _ = try self.pipeline(s.name, ints: s.ints, bools: s.bools)
            } catch {
                errLock.lock()
                if firstError == nil { firstError = error }
                errLock.unlock()
            }
        }
        if let err = firstError { throw err }
        if archiveDirty, let archive, let archiveURL {
            let tmp = archiveURL.appendingPathExtension("tmp-\(UUID().uuidString)")
            do {
                try archive.serialize(to: tmp)
                let fm = FileManager.default
                if fm.fileExists(atPath: archiveURL.path) {
                    _ = try fm.replaceItemAt(archiveURL, withItemAt: tmp)
                } else {
                    try fm.moveItem(at: tmp, to: archiveURL)
                }
            } catch {
                try? FileManager.default.removeItem(at: tmp)
            }
            archiveDirty = false
        }
    }

    func pipeline(_ name: String, ints: [Int: Int32] = [:], bools: [Int: Bool] = [:]) throws -> MTLComputePipelineState {
        let key = name
            + ints.sorted { $0.key < $1.key }.map { "|i\($0.key)=\($0.value)" }.joined()
            + bools.sorted { $0.key < $1.key }.map { "|b\($0.key)=\($0.value)" }.joined()
        lock.lock()
        if let cached = pipelines[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let constants = MTLFunctionConstantValues()
        for (index, value) in ints {
            var v = value
            constants.setConstantValue(&v, type: .int, index: index)
        }
        for (index, value) in bools {
            var v = value
            constants.setConstantValue(&v, type: .bool, index: index)
        }
        let fn = try library.makeFunction(name: name, constantValues: constants)
        let desc = MTLComputePipelineDescriptor()
        desc.computeFunction = fn
        if let archive {
            desc.binaryArchives = [archive]
        }
        let state = try device.makeComputePipelineState(descriptor: desc, options: [], reflection: nil)
        lock.lock()
        pipelines[key] = state
        if let archive, (try? archive.addComputePipelineFunctions(descriptor: desc)) != nil {
            archiveDirty = true
        }
        lock.unlock()
        return state
    }

    func buffer(bytes count: Int, privateOnly: Bool = false) throws -> MTLBuffer {
        guard let buf = device.makeBuffer(
            length: max(count, 16),
            options: privateOnly ? .storageModePrivate : .storageModeShared
        ) else {
            throw MuesliProMetalError.invalidBundle("Failed to allocate Metal buffer of \(count) bytes.")
        }
        return buf
    }
}

// MARK: - Zero-Copy mmap Weight Bundle

private final class MetalLFM3Model {
    enum QuantKind { case i8, q4_g32, q4_g64 }

    struct Config: Decodable {
        let quant: String
        let vocab_size: Int
        let hidden_size: Int
        let num_hidden_layers: Int
        let num_attention_heads: Int
        let num_key_value_heads: Int
        let head_dim: Int
        let intermediate_size: Int
        let conv_L_cache: Int
        let sliding_window: Int
        let norm_eps: Float
        let layer_types: [String]
        let full_rope_theta: Double
        let full_partial_rotary_factor: Double
        let sliding_rope_theta: Double
    }

    struct Entry: Decodable {
        let offset: Int
        let shape: [Int]
        let dtype: String
    }

    private struct Index: Decodable {
        let config: Config
        let tensors: [String: Entry]
    }

    let config: Config
    let buffer: MTLBuffer
    let entries: [String: Entry]

    init(device: MTLDevice, folder: URL) throws {
        let indexURL = folder.appendingPathComponent("index.json")
        let weightsURL = folder.appendingPathComponent("weights.bin")
        let indexData = try Data(contentsOf: indexURL)
        let index = try JSONDecoder().decode(Index.self, from: indexData)
        guard index.config.hidden_size == 2048,
              index.config.head_dim == 128,
              index.config.num_attention_heads == 16,
              index.config.num_key_value_heads == 4,
              index.config.intermediate_size == 7680,
              index.config.conv_L_cache == 7,
              index.config.vocab_size >= 125_015,
              index.config.num_hidden_layers > 0,
              index.config.layer_types.count == index.config.num_hidden_layers,
              index.config.layer_types.allSatisfy({ $0 == "conv" || $0 == "sliding_attention" || $0 == "full_attention" })
        else {
            throw MuesliProMetalError.invalidBundle("Unsupported LFM3 geometry in index.json.")
        }
        self.config = index.config
        self.entries = index.tensors

        let fd = open(weightsURL.path, O_RDONLY)
        guard fd >= 0 else {
            throw MuesliProMetalError.invalidBundle("Cannot open \(weightsURL.path).")
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, let length = Int(exactly: st.st_size), length > 0 else {
            throw MuesliProMetalError.invalidBundle("Empty or unreadable weights.bin.")
        }
        guard let ptr = mmap(nil, length, PROT_READ, MAP_PRIVATE, fd, 0), ptr != MAP_FAILED else {
            throw MuesliProMetalError.invalidBundle("mmap failed for weights.bin.")
        }
        guard let buf = device.makeBuffer(
            bytesNoCopy: ptr,
            length: length,
            options: .storageModeShared,
            deallocator: { p, l in munmap(p, l) }
        ) else {
            munmap(ptr, length)
            throw MuesliProMetalError.invalidBundle("makeBuffer(bytesNoCopy:) failed for weights.bin.")
        }
        self.buffer = buf
    }

    private static func bytesPerElement(for dtype: String) -> Int? {
        switch dtype {
        case "f32": return 4
        case "f16": return 2
        case "i8", "q4", "q4_g64": return 1
        default: return nil
        }
    }

    func offset(_ name: String) throws -> Int {
        guard let e = entries[name],
              e.offset >= 0,
              !e.shape.isEmpty,
              let bpe = Self.bytesPerElement(for: e.dtype)
        else {
            throw MuesliProMetalError.invalidBundle("Missing or invalid tensor metadata '\(name)'.")
        }
        var elementCount = 1
        for dim in e.shape {
            guard dim > 0 else {
                throw MuesliProMetalError.invalidBundle("Non-positive dimension in tensor '\(name)'.")
            }
            let (prod, overflow) = elementCount.multipliedReportingOverflow(by: dim)
            guard !overflow else {
                throw MuesliProMetalError.invalidBundle("Overflow in tensor '\(name)' shape.")
            }
            elementCount = prod
        }
        let (byteLen, mulOverflow) = elementCount.multipliedReportingOverflow(by: bpe)
        let (endOff, addOverflow) = e.offset.addingReportingOverflow(byteLen)
        guard !mulOverflow, !addOverflow, endOff <= buffer.length else {
            throw MuesliProMetalError.invalidBundle("Tensor '\(name)' exceeds weights.bin size (\(buffer.length) bytes).")
        }
        return e.offset
    }

    func quantKind(_ baseName: String) -> QuantKind {
        switch entries[baseName + ".q"]?.dtype {
        case "q4": return .q4_g32
        case "q4_g64": return .q4_g64
        default: return .i8
        }
    }

    func scaleOffset(_ baseName: String) throws -> Int {
        try offset(baseName + (quantKind(baseName) == .i8 ? ".s" : ".sm"))
    }
}

// MARK: - Structs mirroring Kernels.metal

private struct GemmParams {
    var M: Int32
    var N: Int32
    var K: Int32
}

private struct GemvParams {
    var N: Int32
    var K: Int32
    var M: Int32
    var eps: Float
}

private struct DecState {
    var pos: Int32
    var done: Int32
    var maxLen: Int32
    var cacheStride: Int32
    var eos1: Int32
    var eos2: Int32
}

private struct ArgmaxPair {
    var val: Float
    var idx: Int32
}

private struct DispatchIndirectArgs {
    var x: UInt32
    var y: UInt32
    var z: UInt32
}

// MARK: - Public Metal 4 LFM3 Decoder Engine

/// Pure-Swift Metal 4 decoder for Muesli Pro / Lite ASR (LFM3-Audio-2B, macOS 26+ on Apple Silicon).
/// Not thread-safe: callers serialize access through an owning actor.
public final class MuesliProMetalEngine {
    public let hiddenSize: Int
    public let quantLabel: String

    private let gpu: MetalGPU
    private let model: MetalLFM3Model
    private let embQuant: MetalLFM3Model.QuantKind
    private let opQuant: MetalLFM3Model.QuantKind
    private let ffnQuant: MetalLFM3Model.QuantKind

    public static let maxSupportedSequenceLength = 8192

    private static let initialMaxSeqLen = 2048
    private var maxSeqLen = MuesliProMetalEngine.initialMaxSeqLen
    private let maxPrefillChunk = 512
    private let lmHeadVocabN = 125_015 // includes <|im_end|> (124900) and <|text_end|> (125014), excludes >=125015 audio tokens
    private let stepsPerBatch = 8

    // Precomputed RoPE tables: [maxSeqLen, 64] float2 (grown on demand up to maxSupportedSequenceLength)
    private var cosSinFull: MTLBuffer
    private var cosSinSliding: MTLBuffer

    // Persistent scratch + state buffers (sized for maxPrefillChunk)
    private let xBuf: MTLBuffer
    private let xNormBuf: MTLBuffer
    private let qkvgBuf: MTLBuffer
    private let bcxBuf: MTLBuffer
    private let opOutBuf: MTLBuffer
    private let ffnMidBuf: MTLBuffer
    private let residTmpBuf: MTLBuffer
    private let dequantBuf: MTLBuffer?

    // Staging buffers (grown on demand)
    private var tokenBuf: MTLBuffer
    private var audioStageBuf: MTLBuffer
    private var audioStageCapacity: Int

    // Layer caches (KV caches grown on demand with maxSeqLen)
    private var cacheK: [MTLBuffer]
    private var cacheV: [MTLBuffer]
    private let convState: [MTLBuffer]

    // System-prompt KV + ShortConv prefix snapshot cache (capped at 4 entries)
    private struct PrefixSnapshot {
        let len: Int
        let cacheK: [MTLBuffer]
        let cacheV: [MTLBuffer]
        let convState: [MTLBuffer]
    }
    private var prefixSnapshots: [[Int32]: PrefixSnapshot] = [:]

    // GPU-resident decode state & indirect args
    private let decStateBuf: MTLBuffer
    private let argmaxBuf: MTLBuffer
    private let indirectBuf: MTLBuffer
    private let numLMHeadTGs: Int
    private let indirectBaseArgs: [DispatchIndirectArgs]

    // Pipelines
    private let pRmsNormRows: MTLComputePipelineState
    private let pRmsNormResidual: MTLComputePipelineState
    private let pShortConvPrefill: MTLComputePipelineState
    private let pShortConvStep: MTLComputePipelineState
    private let pAttnPrep: MTLComputePipelineState
    private let pAttnPrefill: MTLComputePipelineState
    private let pAttnStep: MTLComputePipelineState
    private let pEmbed: MTLComputePipelineState
    private let pCopyHalfToFloat: MTLComputePipelineState
    private let pDecNext: MTLComputePipelineState

    private struct GemmBucket {
        let store: MTLComputePipelineState
        let swiglu: MTLComputePipelineState
        let flt: MTLComputePipelineState
        let tm: Int
        let tn: Int
    }
    private let pDequantQ4G32: MTLComputePipelineState?
    private let pDequantQ4G64: MTLComputePipelineState?
    private let q8GemmS: GemmBucket?
    private let q8GemmM: GemmBucket?
    private let f16Gemm: GemmBucket?

    private struct GemvSpec {
        let pipeline: MTLComputePipelineState
        let rowsPerTG: Int
        let threads: Int
        let tgBytes: Int
    }
    private let gInProj: GemvSpec
    private let gQkvg: GemvSpec
    private let gOutProj: GemvSpec
    private let gW13: GemvSpec
    private let gW2: GemvSpec
    private let gLMHead: GemvSpec

    private struct LayerOffsets {
        let isConv: Bool
        let window: Int32
        let opNorm: Int
        let postOpNorm: Int
        let ffnNorm: Int
        let postFfnNorm: Int
        let convKernel: Int
        let inProjQ: Int
        let inProjS: Int
        let outProjQ: Int
        let outProjS: Int
        let qNorm: Int
        let kNorm: Int
        let qkvgQ: Int
        let qkvgS: Int
        let oProjQ: Int
        let oProjS: Int
        let w13Q: Int
        let w13S: Int
        let w2Q: Int
        let w2S: Int
        let slotIdx: Int
    }
    private let layers: [LayerOffsets]
    private let embQOff: Int
    private let embSOff: Int
    private let embNormOff: Int

    public init(folder: URL) throws {
        self.gpu = try MetalGPU()
        self.model = try MetalLFM3Model(device: gpu.device, folder: folder)
        let cfg = model.config
        self.hiddenSize = cfg.hidden_size
        self.quantLabel = cfg.quant
        self.embQuant = model.quantKind("embed_tokens")
        self.opQuant = model.quantKind("L0.conv.in_proj")
        self.ffnQuant = model.quantKind("L0.ffn.w13")
        let anyG32 = (embQuant == .q4_g32 || opQuant == .q4_g32 || ffnQuant == .q4_g32)
        let anyG64 = (embQuant == .q4_g64 || opQuant == .q4_g64 || ffnQuant == .q4_g64)
        let anyQ4 = anyG32 || anyG64
        let anyQ8 = (embQuant == .i8 || opQuant == .i8 || ffnQuant == .i8)

        self.cosSinFull = try Self.makeCosSin(
            device: gpu.device, maxLen: maxSeqLen, headDim: cfg.head_dim,
            theta: cfg.full_rope_theta, partialFactor: cfg.full_partial_rotary_factor
        )
        self.cosSinSliding = try Self.makeCosSin(
            device: gpu.device, maxLen: maxSeqLen, headDim: cfg.head_dim,
            theta: cfg.sliding_rope_theta, partialFactor: 1.0
        )

        let D = cfg.hidden_size
        self.xBuf = try gpu.buffer(bytes: maxPrefillChunk * D * 4)
        self.xNormBuf = try gpu.buffer(bytes: maxPrefillChunk * D * 2, privateOnly: true)
        self.qkvgBuf = try gpu.buffer(bytes: maxPrefillChunk * 3088 * 2, privateOnly: true)
        self.bcxBuf = try gpu.buffer(bytes: maxPrefillChunk * 6144 * 2, privateOnly: true)
        self.opOutBuf = try gpu.buffer(bytes: maxPrefillChunk * D * 2, privateOnly: true)
        self.ffnMidBuf = try gpu.buffer(bytes: maxPrefillChunk * cfg.intermediate_size * 2, privateOnly: true)
        self.residTmpBuf = try gpu.buffer(bytes: maxPrefillChunk * D * 4, privateOnly: true)
        self.dequantBuf = anyQ4 ? try gpu.buffer(bytes: 15360 * D * 2, privateOnly: true) : nil

        self.tokenBuf = try gpu.buffer(bytes: maxSeqLen * 4)
        self.audioStageCapacity = maxPrefillChunk
        self.audioStageBuf = try gpu.buffer(bytes: audioStageCapacity * D * 2)

        var kBufs: [MTLBuffer] = []
        var vBufs: [MTLBuffer] = []
        var csBufs: [MTLBuffer] = []
        var layerList: [LayerOffsets] = []

        for (i, lt) in cfg.layer_types.enumerated() {
            let isConv = (lt == "conv")
            let slot: Int
            if isConv {
                slot = csBufs.count
                csBufs.append(try gpu.buffer(bytes: 6 * D * 4, privateOnly: true))
            } else {
                slot = kBufs.count
                kBufs.append(try gpu.buffer(bytes: cfg.num_key_value_heads * maxSeqLen * cfg.head_dim * 2, privateOnly: true))
                vBufs.append(try gpu.buffer(bytes: cfg.num_key_value_heads * maxSeqLen * cfg.head_dim * 2, privateOnly: true))
            }
            let win: Int32 = (lt == "sliding_attention") ? Int32(cfg.sliding_window) : 0
            layerList.append(LayerOffsets(
                isConv: isConv,
                window: win,
                opNorm: try model.offset("L\(i).operator_norm"),
                postOpNorm: try model.offset("L\(i).post_operator_norm"),
                ffnNorm: try model.offset("L\(i).ffn_norm"),
                postFfnNorm: try model.offset("L\(i).post_ffn_norm"),
                convKernel: isConv ? try model.offset("L\(i).conv.kernel") : 0,
                inProjQ: isConv ? try model.offset("L\(i).conv.in_proj.q") : 0,
                inProjS: isConv ? try model.scaleOffset("L\(i).conv.in_proj") : 0,
                outProjQ: isConv ? try model.offset("L\(i).conv.out_proj.q") : 0,
                outProjS: isConv ? try model.scaleOffset("L\(i).conv.out_proj") : 0,
                qNorm: isConv ? 0 : try model.offset("L\(i).attn.q_norm"),
                kNorm: isConv ? 0 : try model.offset("L\(i).attn.k_norm"),
                qkvgQ: isConv ? 0 : try model.offset("L\(i).attn.qkvg.q"),
                qkvgS: isConv ? 0 : try model.scaleOffset("L\(i).attn.qkvg"),
                oProjQ: isConv ? 0 : try model.offset("L\(i).attn.o_proj.q"),
                oProjS: isConv ? 0 : try model.scaleOffset("L\(i).attn.o_proj"),
                w13Q: try model.offset("L\(i).ffn.w13.q"),
                w13S: try model.scaleOffset("L\(i).ffn.w13"),
                w2Q: try model.offset("L\(i).ffn.w2.q"),
                w2S: try model.scaleOffset("L\(i).ffn.w2"),
                slotIdx: slot
            ))
        }
        self.cacheK = kBufs
        self.cacheV = vBufs
        self.convState = csBufs
        self.layers = layerList
        self.embQOff = try model.offset("embed_tokens.q")
        self.embSOff = try model.scaleOffset("embed_tokens")
        self.embNormOff = try model.offset("embedding_norm")

        let embKernelName = (embQuant == .q4_g64) ? "embed_tokens_q4_g64" : (embQuant == .q4_g32 ? "embed_tokens_q4" : "embed_tokens_q8")
        let nextKernelName = (embQuant == .q4_g64) ? "dec_next_q4_g64" : (embQuant == .q4_g32 ? "dec_next_q4" : "dec_next_q8")

        var specs: [MetalGPU.PipelineSpec] = [
            .init("rmsnorm_rows"), .init("rmsnorm_residual_add"),
            .init("short_conv_prefill"), .init("short_conv_step"),
            .init("lfm3_attn_prep"), .init("lfm3_attn_prefill"), .init("lfm3_attn_step"),
            .init(embKernelName), .init("copy_half_to_float"), .init(nextKernelName),
        ]
        if anyG32 { specs.append(.init("dequant_q4")) }
        if anyG64 { specs.append(.init("dequant_q4_g64")) }
        if anyQ4 {
            for e: Int32 in 0...2 { specs.append(.init("gemm_f16_64x128_4", ints: [0: e])) }
        }
        if anyQ8 {
            for e: Int32 in 0...2 {
                specs.append(.init("gemm_q8_64x64_4", ints: [0: e]))
                specs.append(.init("gemm_q8_32x64_4", ints: [0: e]))
            }
        }

        func gemvPipelineSpec(_ q: MetalLFM3Model.QuantKind, role: String) -> (MetalGPU.PipelineSpec, Int, Int, Int) {
            func tgG32(_ G: Int) -> Int { ((16 * (G + 1) + G + 8) * 4 + 15) / 16 * 16 }
            func tgG64(_ G: Int) -> Int { ((32 * (G + 1) + G + 8) * 4 + 15) / 16 * 16 }
            switch (q, role) {
            case (.q4_g64, "in_proj"):
                return (.init("gemv_q4_g64_r2_l32", ints: [0: 0, 7: 32], bools: [4: true, 5: true]), 16, 256, tgG64(32))
            case (.q4_g64, "qkvg"):
                return (.init("gemv_q4_g64_r1_l16", ints: [0: 0, 7: 32], bools: [4: true, 5: true]), 16, 256, tgG64(32))
            case (.q4_g64, "out_proj"):
                return (.init("gemv_q4_g64_r1_l32", ints: [0: 2, 7: 32], bools: [4: false, 5: false]), 8, 256, 16)
            case (.q4_g64, "w13"):
                return (.init("gemv_q4_g64_r2_l32", ints: [0: 1, 7: 32], bools: [4: true, 5: true]), 16, 256, tgG64(32))
            case (.q4_g64, "w2"):
                return (.init("gemv_q4_g64_r1_l32", ints: [0: 2, 7: 120], bools: [4: false, 5: false]), 8, 256, 16)
            case (.q4_g64, "lm_head"):
                return (.init("gemv_q4_g64_r1_l16", ints: [0: 3, 7: 32], bools: [4: true, 5: true, 6: true]), 16, 256, tgG64(32))
            case (.q4_g32, "in_proj"):
                return (.init("gemv_q4_r2_l32", ints: [0: 0, 7: 64], bools: [4: true, 5: true]), 16, 256, tgG32(64))
            case (.q4_g32, "qkvg"):
                return (.init("gemv_q4_r1_l16", ints: [0: 0, 7: 64], bools: [4: true, 5: true]), 16, 256, tgG32(64))
            case (.q4_g32, "out_proj"):
                return (.init("gemv_q4_r1_l32", ints: [0: 2, 7: 64], bools: [4: false, 5: false]), 8, 256, 16)
            case (.q4_g32, "w13"):
                return (.init("gemv_q4_r2_l32", ints: [0: 1, 7: 64], bools: [4: true, 5: true]), 16, 256, tgG32(64))
            case (.q4_g32, "w2"):
                return (.init("gemv_q4_r1_l32", ints: [0: 2, 7: 240], bools: [4: false, 5: false]), 8, 256, 16)
            case (.q4_g32, "lm_head"):
                return (.init("gemv_q4_r1_l16", ints: [0: 3, 7: 64], bools: [4: true, 5: true, 6: true]), 16, 256, tgG32(64))
            case (.i8, "in_proj"):
                return (.init("gemv_q8_r2", ints: [0: 0], bools: [4: true]), 16, 256, 0)
            case (.i8, "qkvg"):
                return (.init("gemv_q8_r2", ints: [0: 0], bools: [4: true]), 16, 256, 0)
            case (.i8, "out_proj"):
                return (.init("gemv_q8_r2", ints: [0: 2], bools: [4: false]), 16, 256, 0)
            case (.i8, "w13"):
                return (.init("gemv_q8_r2", ints: [0: 1], bools: [4: true]), 16, 256, 0)
            case (.i8, "w2"):
                return (.init("gemv_q8f_r2_l32", ints: [0: 2, 7: 240], bools: [4: false, 5: false]), 16, 256, 16)
            default:
                return (.init("gemv_q8_r2", ints: [0: 3], bools: [4: true, 6: true]), 16, 256, 0)
            }
        }
        let sInProj = gemvPipelineSpec(opQuant, role: "in_proj")
        let sQkvg = gemvPipelineSpec(opQuant, role: "qkvg")
        let sOutProj = gemvPipelineSpec(opQuant, role: "out_proj")
        let sW13 = gemvPipelineSpec(ffnQuant, role: "w13")
        let sW2 = gemvPipelineSpec(ffnQuant, role: "w2")
        let sLMHead = gemvPipelineSpec(embQuant, role: "lm_head")
        specs.append(contentsOf: [sInProj.0, sQkvg.0, sOutProj.0, sW13.0, sW2.0, sLMHead.0])

        try gpu.precompile(specs)

        self.pRmsNormRows = try gpu.pipeline("rmsnorm_rows")
        self.pRmsNormResidual = try gpu.pipeline("rmsnorm_residual_add")
        self.pShortConvPrefill = try gpu.pipeline("short_conv_prefill")
        self.pShortConvStep = try gpu.pipeline("short_conv_step")
        self.pAttnPrep = try gpu.pipeline("lfm3_attn_prep")
        self.pAttnPrefill = try gpu.pipeline("lfm3_attn_prefill")
        self.pAttnStep = try gpu.pipeline("lfm3_attn_step")
        self.pEmbed = try gpu.pipeline(embKernelName)
        self.pCopyHalfToFloat = try gpu.pipeline("copy_half_to_float")
        self.pDecNext = try gpu.pipeline(nextKernelName)

        let gpuRef = self.gpu
        func makeBucket(_ prefix: String, _ tm: Int, _ tn: Int) throws -> GemmBucket {
            GemmBucket(
                store: try gpuRef.pipeline("\(prefix)_\(tm)x\(tn)_4", ints: [0: 0]),
                swiglu: try gpuRef.pipeline("\(prefix)_\(tm)x\(tn)_4", ints: [0: 1]),
                flt: try gpuRef.pipeline("\(prefix)_\(tm)x\(tn)_4", ints: [0: 2]),
                tm: tm, tn: tn
            )
        }
        self.pDequantQ4G32 = anyG32 ? try gpu.pipeline("dequant_q4") : nil
        self.pDequantQ4G64 = anyG64 ? try gpu.pipeline("dequant_q4_g64") : nil
        self.f16Gemm = anyQ4 ? try makeBucket("gemm_f16", 64, 128) : nil
        if anyQ8 {
            self.q8GemmS = try makeBucket("gemm_q8", 64, 64)
            self.q8GemmM = try makeBucket("gemm_q8", 32, 64)
        } else {
            self.q8GemmS = nil
            self.q8GemmM = nil
        }

        func makeGemv(_ t: (MetalGPU.PipelineSpec, Int, Int, Int)) throws -> GemvSpec {
            GemvSpec(
                pipeline: try gpuRef.pipeline(t.0.name, ints: t.0.ints, bools: t.0.bools),
                rowsPerTG: t.1, threads: t.2, tgBytes: t.3
            )
        }
        self.gInProj = try makeGemv(sInProj)
        self.gQkvg = try makeGemv(sQkvg)
        self.gOutProj = try makeGemv(sOutProj)
        self.gW13 = try makeGemv(sW13)
        self.gW2 = try makeGemv(sW2)
        self.gLMHead = try makeGemv(sLMHead)

        self.numLMHeadTGs = (lmHeadVocabN + gLMHead.rowsPerTG - 1) / gLMHead.rowsPerTG
        self.decStateBuf = try gpu.buffer(bytes: MemoryLayout<DecState>.stride)
        self.argmaxBuf = try gpu.buffer(bytes: numLMHeadTGs * MemoryLayout<ArgmaxPair>.stride)

        self.indirectBaseArgs = [
            DispatchIndirectArgs(x: UInt32((6144 + gInProj.rowsPerTG - 1) / gInProj.rowsPerTG), y: 1, z: 1),
            DispatchIndirectArgs(x: UInt32((3088 + gQkvg.rowsPerTG - 1) / gQkvg.rowsPerTG), y: 1, z: 1),
            DispatchIndirectArgs(x: UInt32((2048 + gOutProj.rowsPerTG - 1) / gOutProj.rowsPerTG), y: 1, z: 1),
            DispatchIndirectArgs(x: UInt32((7680 + gW13.rowsPerTG - 1) / gW13.rowsPerTG), y: 1, z: 1),
            DispatchIndirectArgs(x: UInt32((2048 + gW2.rowsPerTG - 1) / gW2.rowsPerTG), y: 1, z: 1),
            DispatchIndirectArgs(x: UInt32(numLMHeadTGs), y: 1, z: 1),
            DispatchIndirectArgs(x: 1, y: 1, z: 1),
            DispatchIndirectArgs(x: UInt32((D + 255) / 256), y: 1, z: 1),
            DispatchIndirectArgs(x: UInt32(cfg.num_attention_heads), y: 1, z: 1),
        ]
        self.indirectBuf = try gpu.buffer(bytes: indirectBaseArgs.count * MemoryLayout<DispatchIndirectArgs>.stride)
    }

    private static func makeCosSin(
        device: MTLDevice, maxLen: Int, headDim: Int, theta: Double, partialFactor: Double
    ) throws -> MTLBuffer {
        let half = headDim / 2
        let rotatedHalf = Int(partialFactor * Double(headDim) / 2.0)
        var table = [Float](repeating: 0, count: maxLen * half * 2)
        var invFreq = [Double](repeating: 0, count: rotatedHalf)
        for i in 0..<rotatedHalf {
            invFreq[i] = 1.0 / pow(theta, Double(2 * i) / Double(headDim))
        }
        for pos in 0..<maxLen {
            let base = pos * half * 2
            for i in 0..<half {
                if i < rotatedHalf {
                    let angle = Double(pos) * invFreq[i]
                    table[base + i * 2] = Float(cos(angle))
                    table[base + i * 2 + 1] = Float(sin(angle))
                } else {
                    table[base + i * 2] = 1.0
                    table[base + i * 2 + 1] = 0.0
                }
            }
        }
        guard let buf = device.makeBuffer(bytes: table, length: table.count * 4, options: .storageModeShared) else {
            throw MuesliProMetalError.invalidBundle("Failed to allocate RoPE table.")
        }
        return buf
    }

    // MARK: - Prefill Encoding

    private func encodePrefillMatmul(
        _ enc: MTLComputeCommandEncoder,
        epi: Int,
        quant: MetalLFM3Model.QuantKind,
        xBuf: MTLBuffer,
        wQOff: Int, wSOff: Int,
        outBuf: MTLBuffer,
        M: Int, N: Int, K: Int,
        paired: Bool
    ) {
        let bucket: GemmBucket = (quant != .i8) ? f16Gemm! : ((M <= 80) ? q8GemmS! : q8GemmM!)
        let pipeline: MTLComputePipelineState
        switch epi {
        case 1: pipeline = bucket.swiglu
        case 2: pipeline = bucket.flt
        default: pipeline = bucket.store
        }
        let tm = bucket.tm, tn = bucket.tn
        let totalN = paired ? 2 * N : N
        if quant != .i8, let dBuf = dequantBuf {
            let pDeq = (quant == .q4_g64) ? pDequantQ4G64! : pDequantQ4G32!
            let G = (quant == .q4_g64) ? (K / 64) : (K / 32)
            enc.setComputePipelineState(pDeq)
            enc.setBuffer(model.buffer, offset: wQOff, index: 0)
            enc.setBuffer(model.buffer, offset: wSOff, index: 1)
            enc.setBuffer(dBuf, offset: 0, index: 2)
            var k32 = Int32(K)
            enc.setBytes(&k32, length: 4, index: 3)
            enc.dispatchThreads(
                MTLSize(width: G, height: totalN, depth: 1),
                threadsPerThreadgroup: MTLSize(width: min(G, 64), height: 4, depth: 1)
            )

            enc.setComputePipelineState(pipeline)
            enc.setBuffer(xBuf, offset: 0, index: 0)
            enc.setBuffer(dBuf, offset: 0, index: 1)
            enc.setBuffer(outBuf, offset: 0, index: 2)
            var gp = GemmParams(M: Int32(M), N: Int32(N), K: Int32(K))
            enc.setBytes(&gp, length: MemoryLayout<GemmParams>.stride, index: 3)
            enc.dispatchThreadgroups(
                MTLSize(width: (N + tn - 1) / tn, height: (M + tm - 1) / tm, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
            )
        } else {
            enc.setComputePipelineState(pipeline)
            enc.setBuffer(xBuf, offset: 0, index: 0)
            enc.setBuffer(model.buffer, offset: wQOff, index: 1)
            enc.setBuffer(model.buffer, offset: wSOff, index: 2)
            enc.setBuffer(outBuf, offset: 0, index: 3)
            var gp = GemmParams(M: Int32(M), N: Int32(N), K: Int32(K))
            enc.setBytes(&gp, length: MemoryLayout<GemmParams>.stride, index: 4)
            enc.dispatchThreadgroups(
                MTLSize(width: (N + tn - 1) / tn, height: (M + tm - 1) / tm, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
            )
        }
    }

    private func encodePrefillLayers(_ enc: MTLComputeCommandEncoder, M: Int, startPos: Int) {
        let cfg = model.config
        let D = cfg.hidden_size
        var d32 = Int32(D)
        var eps = cfg.norm_eps
        var m32 = Int32(M)
        var sp32 = Int32(startPos)
        var maxL32 = Int32(maxSeqLen)

        for layer in layers {
            enc.setComputePipelineState(pRmsNormRows)
            enc.setBuffer(xBuf, offset: 0, index: 0)
            enc.setBuffer(model.buffer, offset: layer.opNorm, index: 1)
            enc.setBuffer(xNormBuf, offset: 0, index: 2)
            enc.setBytes(&d32, length: 4, index: 3)
            enc.setBytes(&eps, length: 4, index: 4)
            enc.dispatchThreadgroups(
                MTLSize(width: M, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )

            if layer.isConv {
                encodePrefillMatmul(
                    enc, epi: 0, quant: opQuant, xBuf: xNormBuf,
                    wQOff: layer.inProjQ, wSOff: layer.inProjS, outBuf: bcxBuf,
                    M: M, N: 6144, K: D, paired: false
                )
                enc.setComputePipelineState(pShortConvPrefill)
                enc.setBuffer(bcxBuf, offset: 0, index: 0)
                enc.setBuffer(model.buffer, offset: layer.convKernel, index: 1)
                enc.setBuffer(convState[layer.slotIdx], offset: 0, index: 2)
                enc.setBuffer(opOutBuf, offset: 0, index: 3)
                enc.setBytes(&m32, length: 4, index: 4)
                enc.setBytes(&d32, length: 4, index: 5)
                enc.dispatchThreads(
                    MTLSize(width: D, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
                encodePrefillMatmul(
                    enc, epi: 2, quant: opQuant, xBuf: opOutBuf,
                    wQOff: layer.outProjQ, wSOff: layer.outProjS, outBuf: residTmpBuf,
                    M: M, N: D, K: D, paired: false
                )
            } else {
                encodePrefillMatmul(
                    enc, epi: 0, quant: opQuant, xBuf: xNormBuf,
                    wQOff: layer.qkvgQ, wSOff: layer.qkvgS, outBuf: qkvgBuf,
                    M: M, N: 3088, K: D, paired: false
                )
                let csBuf = (layer.window > 0) ? cosSinSliding : cosSinFull
                enc.setComputePipelineState(pAttnPrep)
                enc.setBuffer(qkvgBuf, offset: 0, index: 0)
                enc.setBuffer(model.buffer, offset: layer.qNorm, index: 1)
                enc.setBuffer(model.buffer, offset: layer.kNorm, index: 2)
                enc.setBuffer(csBuf, offset: 0, index: 3)
                enc.setBuffer(cacheK[layer.slotIdx], offset: 0, index: 4)
                enc.setBuffer(cacheV[layer.slotIdx], offset: 0, index: 5)
                enc.setBytes(&sp32, length: 4, index: 6)
                enc.setBytes(&maxL32, length: 4, index: 7)
                enc.setBytes(&eps, length: 4, index: 8)
                enc.dispatchThreadgroups(
                    MTLSize(width: 20, height: M, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
                )
                var win = layer.window
                enc.setComputePipelineState(pAttnPrefill)
                enc.setBuffer(qkvgBuf, offset: 0, index: 0)
                enc.setBuffer(cacheK[layer.slotIdx], offset: 0, index: 1)
                enc.setBuffer(cacheV[layer.slotIdx], offset: 0, index: 2)
                enc.setBuffer(opOutBuf, offset: 0, index: 3)
                enc.setBytes(&sp32, length: 4, index: 4)
                enc.setBytes(&maxL32, length: 4, index: 5)
                enc.setBytes(&win, length: 4, index: 6)
                enc.dispatchThreadgroups(
                    MTLSize(width: 16, height: M, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                )
                encodePrefillMatmul(
                    enc, epi: 2, quant: opQuant, xBuf: opOutBuf,
                    wQOff: layer.oProjQ, wSOff: layer.oProjS, outBuf: residTmpBuf,
                    M: M, N: D, K: D, paired: false
                )
            }

            enc.setComputePipelineState(pRmsNormResidual)
            enc.setBuffer(xBuf, offset: 0, index: 0)
            enc.setBuffer(residTmpBuf, offset: 0, index: 1)
            enc.setBuffer(model.buffer, offset: layer.postOpNorm, index: 2)
            enc.setBuffer(nil, offset: 0, index: 3)
            enc.setBytes(&d32, length: 4, index: 4)
            enc.setBytes(&eps, length: 4, index: 5)
            enc.dispatchThreadgroups(
                MTLSize(width: M, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )

            enc.setComputePipelineState(pRmsNormRows)
            enc.setBuffer(xBuf, offset: 0, index: 0)
            enc.setBuffer(model.buffer, offset: layer.ffnNorm, index: 1)
            enc.setBuffer(xNormBuf, offset: 0, index: 2)
            enc.setBytes(&d32, length: 4, index: 3)
            enc.setBytes(&eps, length: 4, index: 4)
            enc.dispatchThreadgroups(
                MTLSize(width: M, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )

            encodePrefillMatmul(
                enc, epi: 1, quant: ffnQuant, xBuf: xNormBuf,
                wQOff: layer.w13Q, wSOff: layer.w13S, outBuf: ffnMidBuf,
                M: M, N: cfg.intermediate_size, K: D, paired: true
            )
            encodePrefillMatmul(
                enc, epi: 2, quant: ffnQuant, xBuf: ffnMidBuf,
                wQOff: layer.w2Q, wSOff: layer.w2S, outBuf: residTmpBuf,
                M: M, N: D, K: cfg.intermediate_size, paired: false
            )

            enc.setComputePipelineState(pRmsNormResidual)
            enc.setBuffer(xBuf, offset: 0, index: 0)
            enc.setBuffer(residTmpBuf, offset: 0, index: 1)
            enc.setBuffer(model.buffer, offset: layer.postFfnNorm, index: 2)
            enc.setBuffer(nil, offset: 0, index: 3)
            enc.setBytes(&d32, length: 4, index: 4)
            enc.setBytes(&eps, length: 4, index: 5)
            enc.dispatchThreadgroups(
                MTLSize(width: M, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
        }
    }

    // MARK: - Decode Step Encoding

    private func encodeGemv(
        _ enc: MTLComputeCommandEncoder,
        spec: GemvSpec,
        wQOff: Int, wSOff: Int,
        xIn: MTLBuffer,
        outBuf: MTLBuffer,
        N: Int, K: Int,
        normOff: Int?,
        indirectSlot: Int
    ) {
        enc.setComputePipelineState(spec.pipeline)
        enc.setBuffer(model.buffer, offset: wQOff, index: 0)
        enc.setBuffer(xIn, offset: 0, index: 1)
        enc.setBuffer(model.buffer, offset: wSOff, index: 2)
        enc.setBuffer(outBuf, offset: 0, index: 3)
        var gp = GemvParams(N: Int32(N), K: Int32(K), M: 1, eps: model.config.norm_eps)
        enc.setBytes(&gp, length: MemoryLayout<GemvParams>.stride, index: 4)
        enc.setBuffer(decStateBuf, offset: 0, index: 5)
        if let normOff {
            enc.setBuffer(model.buffer, offset: normOff, index: 6)
        } else {
            enc.setBuffer(nil, offset: 0, index: 6)
        }
        if spec.tgBytes > 0 {
            enc.setThreadgroupMemoryLength(spec.tgBytes, index: 0)
        }
        enc.dispatchThreadgroups(
            indirectBuffer: indirectBuf,
            indirectBufferOffset: indirectSlot * MemoryLayout<DispatchIndirectArgs>.stride,
            threadsPerThreadgroup: MTLSize(width: spec.threads, height: 1, depth: 1)
        )
    }

    private func encodeDecodeSteps(_ enc: MTLComputeCommandEncoder, count: Int) {
        let cfg = model.config
        let D = cfg.hidden_size
        var d32 = Int32(D)
        var eps = cfg.norm_eps
        var numPairs32 = Int32(numLMHeadTGs)
        var numIndirect32 = Int32(indirectBaseArgs.count)

        for _ in 0..<count {
            for layer in layers {
                if layer.isConv {
                    encodeGemv(
                        enc, spec: gInProj, wQOff: layer.inProjQ, wSOff: layer.inProjS,
                        xIn: xBuf, outBuf: bcxBuf, N: 6144, K: D, normOff: layer.opNorm, indirectSlot: 0
                    )
                    enc.setComputePipelineState(pShortConvStep)
                    enc.setBuffer(bcxBuf, offset: 0, index: 0)
                    enc.setBuffer(model.buffer, offset: layer.convKernel, index: 1)
                    enc.setBuffer(convState[layer.slotIdx], offset: 0, index: 2)
                    enc.setBuffer(opOutBuf, offset: 0, index: 3)
                    enc.setBuffer(decStateBuf, offset: 0, index: 4)
                    enc.setBytes(&d32, length: 4, index: 5)
                    enc.dispatchThreadgroups(
                        indirectBuffer: indirectBuf,
                        indirectBufferOffset: 7 * MemoryLayout<DispatchIndirectArgs>.stride,
                        threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                    )
                    encodeGemv(
                        enc, spec: gOutProj, wQOff: layer.outProjQ, wSOff: layer.outProjS,
                        xIn: opOutBuf, outBuf: residTmpBuf, N: D, K: D, normOff: nil, indirectSlot: 2
                    )
                } else {
                    encodeGemv(
                        enc, spec: gQkvg, wQOff: layer.qkvgQ, wSOff: layer.qkvgS,
                        xIn: xBuf, outBuf: qkvgBuf, N: 3088, K: D, normOff: layer.opNorm, indirectSlot: 1
                    )
                    let csBuf = (layer.window > 0) ? cosSinSliding : cosSinFull
                    var win = layer.window
                    enc.setComputePipelineState(pAttnStep)
                    enc.setBuffer(qkvgBuf, offset: 0, index: 0)
                    enc.setBuffer(model.buffer, offset: layer.qNorm, index: 1)
                    enc.setBuffer(model.buffer, offset: layer.kNorm, index: 2)
                    enc.setBuffer(csBuf, offset: 0, index: 3)
                    enc.setBuffer(cacheK[layer.slotIdx], offset: 0, index: 4)
                    enc.setBuffer(cacheV[layer.slotIdx], offset: 0, index: 5)
                    enc.setBuffer(decStateBuf, offset: 0, index: 6)
                    enc.setBytes(&win, length: 4, index: 7)
                    enc.setBytes(&eps, length: 4, index: 8)
                    enc.setBuffer(opOutBuf, offset: 0, index: 9)
                    enc.dispatchThreadgroups(
                        indirectBuffer: indirectBuf,
                        indirectBufferOffset: 8 * MemoryLayout<DispatchIndirectArgs>.stride,
                        threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                    )
                    encodeGemv(
                        enc, spec: gOutProj, wQOff: layer.oProjQ, wSOff: layer.oProjS,
                        xIn: opOutBuf, outBuf: residTmpBuf, N: D, K: D, normOff: nil, indirectSlot: 2
                    )
                }

                enc.setComputePipelineState(pRmsNormResidual)
                enc.setBuffer(xBuf, offset: 0, index: 0)
                enc.setBuffer(residTmpBuf, offset: 0, index: 1)
                enc.setBuffer(model.buffer, offset: layer.postOpNorm, index: 2)
                enc.setBuffer(decStateBuf, offset: 0, index: 3)
                enc.setBytes(&d32, length: 4, index: 4)
                enc.setBytes(&eps, length: 4, index: 5)
                enc.dispatchThreadgroups(
                    indirectBuffer: indirectBuf,
                    indirectBufferOffset: 6 * MemoryLayout<DispatchIndirectArgs>.stride,
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )

                encodeGemv(
                    enc, spec: gW13, wQOff: layer.w13Q, wSOff: layer.w13S,
                    xIn: xBuf, outBuf: ffnMidBuf, N: cfg.intermediate_size, K: D, normOff: layer.ffnNorm, indirectSlot: 3
                )
                encodeGemv(
                    enc, spec: gW2, wQOff: layer.w2Q, wSOff: layer.w2S,
                    xIn: ffnMidBuf, outBuf: residTmpBuf, N: D, K: cfg.intermediate_size, normOff: nil, indirectSlot: 4
                )

                enc.setComputePipelineState(pRmsNormResidual)
                enc.setBuffer(xBuf, offset: 0, index: 0)
                enc.setBuffer(residTmpBuf, offset: 0, index: 1)
                enc.setBuffer(model.buffer, offset: layer.postFfnNorm, index: 2)
                enc.setBuffer(decStateBuf, offset: 0, index: 3)
                enc.setBytes(&d32, length: 4, index: 4)
                enc.setBytes(&eps, length: 4, index: 5)
                enc.dispatchThreadgroups(
                    indirectBuffer: indirectBuf,
                    indirectBufferOffset: 6 * MemoryLayout<DispatchIndirectArgs>.stride,
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
            }

            encodeGemv(
                enc, spec: gLMHead, wQOff: embQOff, wSOff: embSOff,
                xIn: xBuf, outBuf: argmaxBuf, N: lmHeadVocabN, K: D, normOff: embNormOff, indirectSlot: 5
            )

            enc.setComputePipelineState(pDecNext)
            enc.setBuffer(argmaxBuf, offset: 0, index: 0)
            enc.setBuffer(tokenBuf, offset: 0, index: 1)
            enc.setBuffer(decStateBuf, offset: 0, index: 2)
            enc.setBytes(&numPairs32, length: 4, index: 3)
            enc.setBuffer(model.buffer, offset: embQOff, index: 4)
            enc.setBuffer(model.buffer, offset: embSOff, index: 5)
            enc.setBuffer(xBuf, offset: 0, index: 6)
            enc.setBuffer(indirectBuf, offset: 0, index: 7)
            enc.setBytes(&numIndirect32, length: 4, index: 8)
            enc.dispatchThreadgroups(
                MTLSize(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
        }
    }

    private func encodeEmbedTokens(
        _ enc: MTLComputeCommandEncoder, count: Int, tokenByteOffset: Int, xFloatOffset: Int
    ) {
        var d32 = Int32(model.config.hidden_size)
        enc.setComputePipelineState(pEmbed)
        enc.setBuffer(model.buffer, offset: embQOff, index: 0)
        enc.setBuffer(model.buffer, offset: embSOff, index: 1)
        enc.setBuffer(tokenBuf, offset: tokenByteOffset, index: 2)
        enc.setBuffer(xBuf, offset: xFloatOffset * 4, index: 3)
        enc.setBytes(&d32, length: 4, index: 4)
        if embQuant != .i8 {
            let G = (embQuant == .q4_g64) ? (model.config.hidden_size / 64) : (model.config.hidden_size / 32)
            enc.dispatchThreads(
                MTLSize(width: G, height: count, depth: 1),
                threadsPerThreadgroup: MTLSize(width: min(G, 64), height: 1, depth: 1)
            )
        } else {
            enc.dispatchThreads(
                MTLSize(width: model.config.hidden_size, height: count, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
        }
    }

    // MARK: - Dynamic Capacity Management

    private func ensureSequenceCapacity(required: Int) throws {
        guard required <= Self.maxSupportedSequenceLength else {
            throw MuesliProMetalError.sequenceTooLong(required: required, limit: Self.maxSupportedSequenceLength)
        }
        guard required > maxSeqLen else { return }

        var nextCap = maxSeqLen
        while nextCap < required {
            nextCap = min(nextCap * 2, Self.maxSupportedSequenceLength)
        }
        let cfg = model.config
        let newCosFull = try Self.makeCosSin(
            device: gpu.device, maxLen: nextCap, headDim: cfg.head_dim,
            theta: cfg.full_rope_theta, partialFactor: cfg.full_partial_rotary_factor
        )
        let newCosSliding = try Self.makeCosSin(
            device: gpu.device, maxLen: nextCap, headDim: cfg.head_dim,
            theta: cfg.sliding_rope_theta, partialFactor: 1.0
        )
        let newTokenBuf = try gpu.buffer(bytes: nextCap * 4)
        var newCacheK: [MTLBuffer] = []
        var newCacheV: [MTLBuffer] = []
        newCacheK.reserveCapacity(cacheK.count)
        newCacheV.reserveCapacity(cacheV.count)
        let kvBytes = cfg.num_key_value_heads * nextCap * cfg.head_dim * 2
        for _ in 0..<cacheK.count {
            newCacheK.append(try gpu.buffer(bytes: kvBytes, privateOnly: true))
            newCacheV.append(try gpu.buffer(bytes: kvBytes, privateOnly: true))
        }
        self.cosSinFull = newCosFull
        self.cosSinSliding = newCosSliding
        self.tokenBuf = newTokenBuf
        self.cacheK = newCacheK
        self.cacheV = newCacheV
        self.maxSeqLen = nextCap
    }

    private func ensureAudioStageCapacity(tokens: Int) throws {
        guard tokens > audioStageCapacity else { return }
        let newBuf = try gpu.buffer(bytes: tokens * model.config.hidden_size * 2)
        self.audioStageBuf = newBuf
        self.audioStageCapacity = tokens
    }

    // MARK: - System-Prompt Prefix Snapshot

    private func ensurePrefixSnapshot(for prefixIds: [Int32]) throws -> PrefixSnapshot {
        if let existing = prefixSnapshots[prefixIds] { return existing }
        let n = prefixIds.count
        guard n > 0 else {
            throw MuesliProMetalError.invalidBundle("System prompt prefix cannot be empty.")
        }
        try ensureSequenceCapacity(required: n + 1)
        let D = model.config.hidden_size

        let cb = gpu.queue.makeCommandBuffer()!
        let blit = cb.makeBlitCommandEncoder()!
        for buf in convState {
            blit.fill(buffer: buf, range: 0..<buf.length, value: 0)
        }
        blit.endEncoding()

        let tPtr = tokenBuf.contents().assumingMemoryBound(to: Int32.self)
        for (i, id) in prefixIds.enumerated() { tPtr[i] = id }

        let enc = cb.makeComputeCommandEncoder()!
        var chunkStart = 0
        while chunkStart < n {
            let chunkLen = min(maxPrefillChunk, n - chunkStart)
            encodeEmbedTokens(enc, count: chunkLen, tokenByteOffset: chunkStart * 4, xFloatOffset: 0)
            encodePrefillLayers(enc, M: chunkLen, startPos: chunkStart)
            chunkStart += chunkLen
        }
        enc.endEncoding()

        let snapBlit = cb.makeBlitCommandEncoder()!
        let kvh = model.config.num_key_value_heads
        let hd = model.config.head_dim
        var snapK: [MTLBuffer] = []
        var snapV: [MTLBuffer] = []
        for idx in 0..<cacheK.count {
            let sk = try gpu.buffer(bytes: kvh * n * hd * 2, privateOnly: true)
            let sv = try gpu.buffer(bytes: kvh * n * hd * 2, privateOnly: true)
            for h in 0..<kvh {
                let srcOff = h * maxSeqLen * hd * 2
                let dstOff = h * n * hd * 2
                let bytes = n * hd * 2
                snapBlit.copy(from: cacheK[idx], sourceOffset: srcOff, to: sk, destinationOffset: dstOff, size: bytes)
                snapBlit.copy(from: cacheV[idx], sourceOffset: srcOff, to: sv, destinationOffset: dstOff, size: bytes)
            }
            snapK.append(sk)
            snapV.append(sv)
        }
        var snapConv: [MTLBuffer] = []
        for idx in 0..<convState.count {
            let sc = try gpu.buffer(bytes: 6 * D * 4, privateOnly: true)
            snapBlit.copy(from: convState[idx], sourceOffset: 0, to: sc, destinationOffset: 0, size: 6 * D * 4)
            snapConv.append(sc)
        }
        snapBlit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        if let err = cb.error { throw err }

        if prefixSnapshots.count >= 4 {
            prefixSnapshots.removeAll(keepingCapacity: true)
        }
        let snap = PrefixSnapshot(len: n, cacheK: snapK, cacheV: snapV, convState: snapConv)
        prefixSnapshots[prefixIds] = snap
        return snap
    }

    // MARK: - Public Inference API

    public func warmup(
        audioRows: [Float16],
        systemPrefixIds: [Int32],
        suffixPrefixIds: [Int32],
        lastSuffixToken: Int32,
        eosTokens: (Int32, Int32)
    ) throws {
        _ = try decode(
            audioRows: audioRows,
            systemPrefixIds: systemPrefixIds,
            contextIds: [],
            suffixPrefixIds: suffixPrefixIds,
            lastSuffixToken: lastSuffixToken,
            eosTokens: eosTokens,
            maxOutputTokens: 1,
            throwOnOutputLimit: false
        )
    }

    public func decode(
        audioRows: [Float16],
        systemPrefixIds: [Int32],
        contextIds: [Int32],
        suffixPrefixIds: [Int32],
        lastSuffixToken: Int32,
        eosTokens: (Int32, Int32),
        maxOutputTokens: Int,
        throwOnOutputLimit: Bool = true
    ) throws -> [Int32] {
        let D = model.config.hidden_size
        guard audioRows.count % D == 0 else {
            throw MuesliProMetalError.invalidBundle("Audio embedding buffer count (\(audioRows.count)) is not divisible by \(D).")
        }
        let audioTokens = audioRows.count / D
        guard audioTokens > 0, maxOutputTokens > 0 else { return [] }

        let startPos = systemPrefixIds.count
        let prefillLen = contextIds.count + audioTokens + suffixPrefixIds.count
        let firstDecodePos = startPos + prefillLen
        let maxLen = firstDecodePos + maxOutputTokens + 1
        try ensureSequenceCapacity(required: maxLen)
        try ensureAudioStageCapacity(tokens: audioTokens)

        let snap = try ensurePrefixSnapshot(for: systemPrefixIds)

        // Stage tokens [contextIds..., suffixPrefixIds..., lastSuffixToken]
        let tPtr = tokenBuf.contents().assumingMemoryBound(to: Int32.self)
        var tCursor = 0
        for id in contextIds { tPtr[tCursor] = id; tCursor += 1 }
        for id in suffixPrefixIds { tPtr[tCursor] = id; tCursor += 1 }
        let lastTokOff = tCursor * 4
        tPtr[tCursor] = lastSuffixToken

        _ = audioRows.withUnsafeBytes { raw in
            memcpy(audioStageBuf.contents(), raw.baseAddress!, raw.count)
        }

        let stPtr = decStateBuf.contents().assumingMemoryBound(to: DecState.self)
        stPtr.pointee = DecState(
            pos: Int32(firstDecodePos),
            done: 0,
            maxLen: Int32(maxLen),
            cacheStride: Int32(maxSeqLen),
            eos1: eosTokens.0,
            eos2: eosTokens.1
        )
        let indPtr = indirectBuf.contents().assumingMemoryBound(to: DispatchIndirectArgs.self)
        for (i, arg) in indirectBaseArgs.enumerated() { indPtr[i] = arg }

        // 1. Restore prefix snapshot + chunked prefill [context, audio, suffixPrefix] + load lastSuffixToken
        let cbPrefill = gpu.queue.makeCommandBuffer()!
        let blit = cbPrefill.makeBlitCommandEncoder()!
        let kvh = model.config.num_key_value_heads
        let hd = model.config.head_dim
        for idx in 0..<cacheK.count {
            for h in 0..<kvh {
                let srcOff = h * snap.len * hd * 2
                let dstOff = h * maxSeqLen * hd * 2
                let bytes = snap.len * hd * 2
                blit.copy(from: snap.cacheK[idx], sourceOffset: srcOff, to: cacheK[idx], destinationOffset: dstOff, size: bytes)
                blit.copy(from: snap.cacheV[idx], sourceOffset: srcOff, to: cacheV[idx], destinationOffset: dstOff, size: bytes)
            }
        }
        for idx in 0..<convState.count {
            blit.copy(from: snap.convState[idx], sourceOffset: 0, to: convState[idx], destinationOffset: 0, size: 6 * D * 4)
        }
        blit.endEncoding()

        let ctxEnd = contextIds.count
        let audioEnd = ctxEnd + audioTokens
        let encPrefill = cbPrefill.makeComputeCommandEncoder()!
        var chunkStart = 0
        while chunkStart < prefillLen {
            let chunkLen = min(maxPrefillChunk, prefillLen - chunkStart)
            let chunkEnd = chunkStart + chunkLen

            let c0 = max(chunkStart, 0)
            let c1 = min(chunkEnd, ctxEnd)
            if c1 > c0 {
                encodeEmbedTokens(
                    encPrefill,
                    count: c1 - c0,
                    tokenByteOffset: c0 * 4,
                    xFloatOffset: (c0 - chunkStart) * D
                )
            }

            let a0 = max(chunkStart, ctxEnd)
            let a1 = min(chunkEnd, audioEnd)
            if a1 > a0 {
                let audioRowStart = a0 - ctxEnd
                let audioElemCount = (a1 - a0) * D
                encPrefill.setComputePipelineState(pCopyHalfToFloat)
                encPrefill.setBuffer(audioStageBuf, offset: audioRowStart * D * 2, index: 0)
                encPrefill.setBuffer(xBuf, offset: (a0 - chunkStart) * D * 4, index: 1)
                var audioCount32 = Int32(audioElemCount)
                encPrefill.setBytes(&audioCount32, length: 4, index: 2)
                encPrefill.dispatchThreads(
                    MTLSize(width: audioElemCount, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
            }

            let s0 = max(chunkStart, audioEnd)
            let s1 = min(chunkEnd, prefillLen)
            if s1 > s0 {
                let suffixTokIndex = contextIds.count + (s0 - audioEnd)
                encodeEmbedTokens(
                    encPrefill,
                    count: s1 - s0,
                    tokenByteOffset: suffixTokIndex * 4,
                    xFloatOffset: (s0 - chunkStart) * D
                )
            }

            encodePrefillLayers(encPrefill, M: chunkLen, startPos: startPos + chunkStart)
            chunkStart = chunkEnd
        }
        encodeEmbedTokens(encPrefill, count: 1, tokenByteOffset: lastTokOff, xFloatOffset: 0)
        encPrefill.endEncoding()
        cbPrefill.commit()

        // 2. Pipelined 8-step GPU decode batches
        var encodedSteps = 0
        var inFlight: [MTLCommandBuffer] = []
        let maxSteps = maxOutputTokens

        func enqueueBatch() {
            guard encodedSteps < maxSteps else { return }
            let n = min(stepsPerBatch, maxSteps - encodedSteps)
            let cb = gpu.queue.makeCommandBuffer()!
            let enc = cb.makeComputeCommandEncoder()!
            encodeDecodeSteps(enc, count: n)
            enc.endEncoding()
            cb.commit()
            inFlight.append(cb)
            encodedSteps += n
        }

        enqueueBatch()
        enqueueBatch()

        cbPrefill.waitUntilCompleted()
        if let err = cbPrefill.error {
            for rem in inFlight { rem.waitUntilCompleted() }
            throw err
        }

        while !inFlight.isEmpty {
            if Task.isCancelled {
                for rem in inFlight { rem.waitUntilCompleted() }
                throw CancellationError()
            }
            let cb = inFlight.removeFirst()
            cb.waitUntilCompleted()
            if let err = cb.error {
                for rem in inFlight { rem.waitUntilCompleted() }
                throw err
            }
            if stPtr.pointee.done != 0 {
                for rem in inFlight { rem.waitUntilCompleted() }
                inFlight.removeAll()
                break
            }
            enqueueBatch()
        }

        let finalPos = Int(stPtr.pointee.pos)
        var generated: [Int32] = []
        var hitEOS = false
        let lastWritten = min(finalPos + 1, maxSeqLen - 1)
        if lastWritten >= firstDecodePos + 1 {
            generated.reserveCapacity(lastWritten - firstDecodePos)
            for p in (firstDecodePos + 1)...lastWritten {
                let id = tPtr[p]
                if id == eosTokens.0 || id == eosTokens.1 {
                    hitEOS = true
                    break
                }
                generated.append(id)
            }
        }
        if throwOnOutputLimit && !hitEOS {
            throw MuesliProMetalError.outputLimitExceeded
        }
        return generated
    }
}
