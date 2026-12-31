import Foundation
#if os(macOS)
import IOKit
#endif
import Metal

/// Hardware tier used to select Apple Silicon GEMM tile sizes and Split-K configurations.
public enum GPUProfile: String, CaseIterable {
    case apple9Compact = "apple9-compact"    // M3 / M3 Pro / M4 / M4 Pro / A17 / A18 (<= 24 GPU cores)
    case apple9Wide = "apple9-wide"          // M3 Max / M3 Ultra / M4 Max (>= 32 GPU cores)
    case apple10Compact = "apple10-compact"  // M5 / M5 Pro / A19+ (<= 24 GPU cores, GPU Neural Accelerators)
    case apple10Wide = "apple10-wide"        // M5 Max / M5 Ultra (>= 32 GPU cores, GPU Neural Accelerators)

    public static func detect(device: MTLDevice) -> (profile: GPUProfile, coreCount: Int) {
        let cores = detectGPUCoreCount(device: device)
        if let raw = ProcessInfo.processInfo.environment["COHERE_METAL_PROFILE"],
           let forced = GPUProfile(rawValue: raw.lowercased()) {
            return (forced, cores)
        }
        // MTLGPUFamilyApple10 = 1010 (M5 / A19+ with GPU Neural Accelerators).
        let isApple10: Bool = {
            if let fam10 = MTLGPUFamily(rawValue: 1010), device.supportsFamily(fam10) { return true }
            return device.name.contains("M5")
        }()
        let isWide = cores >= 32 || (cores == 0 && (device.name.contains("Max") || device.name.contains("Ultra")))
        switch (isApple10, isWide) {
        case (true, true): return (.apple10Wide, cores)
        case (true, false): return (.apple10Compact, cores)
        case (false, true): return (.apple9Wide, cores)
        case (false, false): return (.apple9Compact, cores)
        }
    }

    private static func detectGPUCoreCount(device: MTLDevice) -> Int {
        #if os(macOS)
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"), &iterator) == KERN_SUCCESS else {
            return 0
        }
        defer { IOObjectRelease(iterator) }
        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer { IOObjectRelease(service); service = IOIteratorNext(iterator) }
            if let prop = IORegistryEntryCreateCFProperty(service, "gpu-core-count" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber {
                let n = prop.intValue
                if n > 0 { return n }
            }
        }
        #endif
        return 0
    }
}

/// The Metal device, the compiled kernels, and a cache of pipelines keyed by kernel name and function constants.
public final class GPU {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    public let profile: GPUProfile
    public let gpuCoreCount: Int
    let library: MTLLibrary
    private var pipelines: [String: MTLComputePipelineState] = [:]

    public init() throws {
        // The kernels use Metal 4's tensor ops (MetalPerformancePrimitives).
        guard #available(macOS 26, iOS 26, *) else { throw EngineError.needsMacOS26 }
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw EngineError.noGPU
        }
        self.device = device
        self.queue = queue
        let detected = GPUProfile.detect(device: device)
        self.profile = detected.profile
        self.gpuCoreCount = detected.coreCount
        guard let url = Bundle.module.url(forResource: "Kernels", withExtension: "metal") else {
            throw EngineError.missingKernels
        }
        library = try device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: Self.metal4Options())
    }

    /// Compile options for the kernels, which use Metal 4's tensor ops.
    static func metal4Options() throws -> MTLCompileOptions {
        guard #available(macOS 26, iOS 26, *) else { throw EngineError.needsMacOS26 }
        let options = MTLCompileOptions()
        options.languageVersion = .version4_0
        options.mathMode = .fast
        return options
    }

    /// A pipeline for `name`, specialised by integer and boolean function constants (index -> value).
    func pipeline(_ name: String, ints: [Int: Int32] = [:], bools: [Int: Bool] = [:]) throws -> MTLComputePipelineState {
        let key = name + ints.sorted { $0.key < $1.key }.map { "|i\($0.key)=\($0.value)" }.joined()
            + bools.sorted { $0.key < $1.key }.map { "|b\($0.key)=\($0.value)" }.joined()
        if let cached = pipelines[key] { return cached }
        let constants = MTLFunctionConstantValues()
        for (index, value) in ints {
            var v = value
            constants.setConstantValue(&v, type: .int, index: index)
        }
        for (index, value) in bools {
            var v = value
            constants.setConstantValue(&v, type: .bool, index: index)
        }
        let function = try library.makeFunction(name: name, constantValues: constants)
        let state = try device.makeComputePipelineState(function: function)
        pipelines[key] = state
        return state
    }

    func buffer(bytes count: Int) -> MTLBuffer {
        device.makeBuffer(length: max(count, 16), options: .storageModeShared)!
    }
}

public enum EngineError: LocalizedError {
    case noGPU, needsMacOS26, missingKernels, missingModel(String), badModel(String)
    /// The engine and the bundle work, but not for what this call asked: a language the bundle was not exported with,
    /// word times from a bundle that has none, a clip too long to align. The caller can ask for something else.
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .noGPU: "No Metal GPU"
        case .needsMacOS26: "Cohere on Metal needs macOS 26 or iOS 26 or later"
        case .missingKernels: "Kernels.metal is missing from the bundle"
        case let .missingModel(path): "No exported model at \(path) (run tools/export.py)"
        case let .badModel(why): "Exported model is not usable: \(why)"
        case let .unsupported(why): why
        }
    }
}
