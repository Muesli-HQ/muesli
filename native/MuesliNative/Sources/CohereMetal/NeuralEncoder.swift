import CoreML
import Foundation
import Metal

/// The encoder as a Core ML model on the Neural Engine (tools/export_coreml.py), in place of the Metal encoder. It takes
/// the Metal engine's raw log-mel frames and per-bin stats, padded to one of a few lengths, and writes the encoder's
/// output rows. The Neural Engine uses less power than the GPU for the same work.
///
/// The model is encoder.mlmodelc, one multifunction model: a function "b<B>" per padded mel length B, all sharing one
/// copy of the weights. Each function loads as its own MLModel, and switching between loaded functions costs nothing.
/// They load on a background thread: the first load on a Mac compiles each function for the Neural Engine, which takes
/// 1-2 minutes in all (macOS caches that, but may drop it under memory pressure), and a warm load still takes ~2 s.
/// Until a clip's length has a function loaded, the engine runs the Metal encoder for it.
final class NeuralEncoder {
    /// Padded mel lengths, one function each (export_coreml.py BUCKETS).
    static let buckets = Array(stride(from: 512, through: 3584, by: 512))
    /// Loaded before the others: it holds clips up to 10.24 s, most of what a dictation app sees.
    static let first = 1024
    /// Output rows of the longest bucket: an `enc` buffer must hold this many, since Core ML writes the whole bucket.
    static let maxRows = buckets.last! / 8

    private let lock = NSLock()
    private var models: [Int: MLModel] = [:]
    private var failure: Error?
    private let loading = DispatchGroup()

    init(folder: URL) throws {
        let url = folder.appendingPathComponent("encoder.mlmodelc")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw EngineError.badModel("no encoder.mlmodelc in \(folder.path): run tools/export_coreml.py")
        }
        loading.enter()
        Thread.detachNewThread { [self] in
            defer { loading.leave() }
            // First-time Neural Engine compiles don't overlap, so the first function comes alone; warm loads of the rest
            // do overlap (~1.7 s for all seven at once instead of ~4 s one after another).
            load(url, [NeuralEncoder.first])
            load(url, NeuralEncoder.buckets.filter { $0 != NeuralEncoder.first })
        }
    }

    /// Loads these functions at once, each with one prediction on zeros: the first prediction after a load is slow.
    private func load(_ url: URL, _ buckets: [Int]) {
        guard #available(macOS 15.0, iOS 18.0, *) else { return }
        DispatchQueue.concurrentPerform(iterations: buckets.count) { i in
            let bucket = buckets[i]
            do {
                let config = MLModelConfiguration()
                config.computeUnits = .cpuAndNeuralEngine
                config.functionName = "b\(bucket)"
                let m = try MLModel(contentsOf: url, configuration: config)
                let mel = try MLMultiArray(shape: [NSNumber(value: bucket), 128], dataType: .float32)
                let stats = try MLMultiArray(shape: [128, 2], dataType: .float32)
                let lens = try MLMultiArray(shape: [4], dataType: .float32)
                memset(mel.dataPointer, 0, bucket * 128 * 4)
                memset(stats.dataPointer, 0, 128 * 2 * 4)
                let p = lens.dataPointer.assumingMemoryBound(to: Float.self)
                p[0] = Float(bucket); p[1] = Float(bucket / 2); p[2] = Float(bucket / 4); p[3] = Float(bucket / 8)
                _ = try m.prediction(from: MLDictionaryFeatureProvider(dictionary: ["mel": mel, "stats": stats, "lens": lens]))
                lock.withLock { models[bucket] = m }
            } catch {
                lock.withLock { failure = failure ?? error }
            }
        }
    }

    /// Waits until every function has loaded; throws the first load error.
    func wait() throws {
        loading.wait()
        if let failure = lock.withLock({ failure }) { throw failure }
    }

    /// True once every function has loaded.
    var ready: Bool { lock.withLock { models.count == NeuralEncoder.buckets.count } }

    /// The smallest loaded bucket that holds T frames; nil while there is none yet. Padding is masked, so a longer
    /// bucket gives the same output up to rounding.
    func bucket(for T: Int) -> Int? {
        lock.withLock { NeuralEncoder.buckets.first { $0 >= T && models[$0] != nil } }
    }

    /// One clip's inputs and output: Metal buffers the GPU fills (mel, stats) and reads (enc), with Core ML arrays over
    /// the same memory made once per bucket, so a run allocates nothing and copies nothing on the CPU.
    final class Slot {
        let mel, stats, enc: MTLBuffer
        private let lens: MLMultiArray
        private var inputs: [Int: MLFeatureProvider] = [:]
        private var options: [Int: MLPredictionOptions] = [:]

        /// `mel` holds the longest bucket of 128-float rows, `stats` 128 (mean, inverse std) pairs, `enc` maxRows rows
        /// of 768 halves.
        init(mel: MTLBuffer, stats: MTLBuffer, enc: MTLBuffer) throws {
            precondition(mel.length >= NeuralEncoder.buckets.last! * 128 * 4 && enc.length >= NeuralEncoder.maxRows * 768 * 2)
            self.mel = mel; self.stats = stats; self.enc = enc
            lens = try MLMultiArray(shape: [4], dataType: .float32)
        }

        fileprivate func prepare(_ bucket: Int, lens l: [Int]) throws -> (MLFeatureProvider, MLPredictionOptions) {
            let p = lens.dataPointer.assumingMemoryBound(to: Float.self)
            for (i, n) in l.enumerated() { p[i] = Float(n) }
            if let i = inputs[bucket], let o = options[bucket] { return (i, o) }
            let melArray = try MLMultiArray(dataPointer: mel.contents(), shape: [NSNumber(value: bucket), 128], dataType: .float32, strides: [128, 1])
            let statsArray = try MLMultiArray(dataPointer: stats.contents(), shape: [128, 2], dataType: .float32, strides: [2, 1])
            let i = try MLDictionaryFeatureProvider(dictionary: ["mel": melArray, "stats": statsArray, "lens": lens])
            // the output backing is `enc` itself: Core ML writes the encoder rows straight into the buffer the GPU reads
            let out = try MLMultiArray(dataPointer: enc.contents(), shape: [NSNumber(value: bucket / 8), 768], dataType: .float16, strides: [768, 1])
            let o = MLPredictionOptions()
            o.outputBackings = ["enc": out]
            inputs[bucket] = i
            options[bucket] = o
            return (i, o)
        }
    }

    /// Runs the encoder on `slot`: `mel` holds `bucket` rows with rows past T already zero. Writes `lens[3]` rows of
    /// 768 halves (and the bucket's padding rows after them) to `slot.enc`. Returns the prediction's wall time in
    /// seconds. Different slots may run on different threads at once.
    @discardableResult
    func run(_ slot: Slot, bucket: Int, lens: [Int]) throws -> Double {
        guard let m = lock.withLock({ models[bucket] }) else { throw EngineError.badModel("no encoder function loaded for bucket \(bucket)") }
        let (input, options) = try slot.prepare(bucket, lens: lens)
        let t0 = DispatchTime.now().uptimeNanoseconds
        let result = try m.prediction(from: input, options: options)
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
        // Core ML writes into the backing; should it ever hand back an array of its own, copy from that.
        if let enc = result.featureValue(for: "enc")?.multiArrayValue, enc.dataPointer != slot.enc.contents() {
            guard enc.dataType == .float16 else { throw EngineError.badModel("encoder.mlmodelc gave no float16 'enc' output") }
            let rows = lens[3], width = 768, rowStride = enc.strides[0].intValue, out = slot.enc.contents()
            enc.withUnsafeBytes { src in
                for r in 0..<rows { memcpy(out + r * width * 2, src.baseAddress! + r * rowStride * 2, width * 2) }
            }
        }
        return seconds
    }
}
