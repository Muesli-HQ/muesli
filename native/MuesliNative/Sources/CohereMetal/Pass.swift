import Foundation
import Metal

/// Where the engine encodes its dispatches. Normally one compute encoder for everything; when profiling, every
/// logical operation gets its own compute pass with GPU timestamps at its start and end, labelled by category.
final class Pass {
    let cb: MTLCommandBuffer
    private(set) var encoder: MTLComputeCommandEncoder
    private let profiler: Profiler?

    init(_ cb: MTLCommandBuffer, profiler: Profiler? = nil) {
        self.cb = cb
        self.profiler = profiler
        encoder = cb.makeComputeCommandEncoder()!
    }

    /// The encoder to use for the next operation, of the given category.
    func begin(_ category: String) -> MTLComputeCommandEncoder {
        guard let profiler, let (descriptor, ok) = profiler.passDescriptor(category), ok else { return encoder }
        encoder.endEncoding()
        encoder = cb.makeComputeCommandEncoder(descriptor: descriptor)!
        return encoder
    }

    func end() { encoder.endEncoding() }
}

/// GPU time per category, from stage-boundary timestamps (several sample buffers: each holds at most 4096 samples).
public final class Profiler {
    private static let perBuffer = 2048  // passes per sample buffer
    private var buffers: [MTLCounterSampleBuffer] = []
    private var labels: [String] = []
    private let device: MTLDevice
    private let set: MTLCounterSet

    public init?(device: MTLDevice) {
        guard device.supportsCounterSampling(.atStageBoundary),
              let set = device.counterSets?.first(where: { $0.name == MTLCommonCounterSet.timestamp.rawValue }) else { return nil }
        self.device = device
        self.set = set
    }

    func passDescriptor(_ category: String) -> (MTLComputePassDescriptor, Bool)? {
        let slot = labels.count % Profiler.perBuffer
        if slot == 0 {
            let d = MTLCounterSampleBufferDescriptor()
            d.counterSet = set
            d.sampleCount = Profiler.perBuffer * 2
            d.storageMode = .shared
            guard let b = try? device.makeCounterSampleBuffer(descriptor: d) else { return nil }
            buffers.append(b)
        }
        let d = MTLComputePassDescriptor()
        d.sampleBufferAttachments[0].sampleBuffer = buffers.last!
        d.sampleBufferAttachments[0].startOfEncoderSampleIndex = slot * 2
        d.sampleBufferAttachments[0].endOfEncoderSampleIndex = slot * 2 + 1
        labels.append(category)
        return (d, true)
    }

    public func reset() { labels.removeAll(); buffers.removeAll() }

    /// Microseconds per category, largest first, after the command buffers have completed.
    public func report() -> [(String, Double, Int)] {
        var stamps: [UInt64] = []
        for (i, b) in buffers.enumerated() {
            let n = min(Profiler.perBuffer, labels.count - i * Profiler.perBuffer)
            guard let data = try? b.resolveCounterRange(0..<n * 2) else { return [] }
            stamps += data.withUnsafeBytes { Array($0.bindMemory(to: UInt64.self)) }
        }
        var totals: [String: (Double, Int)] = [:]
        for (i, label) in labels.enumerated() {
            let a = stamps[2 * i], b = stamps[2 * i + 1]
            guard b >= a, a != 0 else { continue }
            let us = Double(b - a) / 1000  // Apple GPU timestamps are in nanoseconds
            totals[label, default: (0, 0)].0 += us
            totals[label, default: (0, 0)].1 += 1
        }
        return totals.map { ($0.key, $0.value.0, $0.value.1) }.sorted { $0.1 > $1.1 }
    }
}
