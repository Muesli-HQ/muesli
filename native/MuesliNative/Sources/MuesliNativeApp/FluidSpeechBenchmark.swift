#if DEBUG
import AppKit

@MainActor
enum FluidSpeechBenchmark {
    static func run(_ arguments: [String]) async throws {
        guard let mode = arguments.first, ["baseline", "mlx"].contains(mode), arguments.count > 1 else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        _ = NSApplication.shared
        let config = ConfigStore().load()
        let baseline = mode == "baseline"
        let option = baseline ? BackendOption.resolve(backend: config.sttBackend, model: config.sttModel) : FluidCatalogModel.speechPro.option
        guard let option, option.isDownloaded else { throw CocoaError(.fileNoSuchFile) }
        let coordinator = TranscriptionCoordinator()
        if baseline {
            guard let cleanup = PostProcessorOption.runtimeOption(id: config.activePostProcessorId), config.postProcessorBackend == "local" else {
                throw CocoaError(.fileNoSuchFile)
            }
            try await coordinator.prepareLocalCleanupForRecording(option: cleanup, config: config)
            fputs("Benchmark cleanup model: \(cleanup.id)\n", stderr)
        }
        try await coordinator.preloadRequired(backend: option, includeMeetingHelpers: false)
        let urls = arguments.dropFirst().map { URL(fileURLWithPath: $0) }
        // Same unscored warmup on every route.
        _ = try await coordinator.transcribeDictation(at: urls[0], backend: option, enablePostProcessor: baseline)
        for trial in 1...3 {
            for url in urls {
                let target = NSTextView()
                let board = NSPasteboard.withUniqueName()
                let samples = try fixtureSamples(url)
                let recorder = try PCMChunkRecorder(directoryName: "fluid-speech-benchmark")
                recorder.append(samples)
                // Replay the release callback with the complete utterance already recorded.
                let start = ProcessInfo.processInfo.systemUptime
                guard let recorded = recorder.stop()?.url else { throw CocoaError(.fileReadCorruptFile) }
                defer { try? FileManager.default.removeItem(at: recorded) }
                let asrStart = ProcessInfo.processInfo.systemUptime
                let result = try await TranscriptCleanupDebugLogger.$requestID.withValue("fluid-bench-\(trial)-\(url.lastPathComponent)") {
                    try await coordinator.transcribeDictation(at: recorded, backend: option, enablePostProcessor: baseline)
                }
                let asrDone = ProcessInfo.processInfo.systemUptime
                guard !result.text.isEmpty else { throw CocoaError(.validationMissingMandatoryProperty) }
                var insertedAt = start
                let inserted: Bool = await withCheckedContinuation { continuation in
                    PasteController.paste(text: result.text, pasteboard: board, targetApplicationProvider: { nil },
                        simulatePasteAction: { _ in
                            let pasted = target.readSelection(from: board)
                            insertedAt = ProcessInfo.processInfo.systemUptime
                            return pasted
                        },
                        onPasteFinished: { _ in continuation.resume(returning: target.string == result.text) })
                }
                board.releaseGlobally()
                guard inserted else { throw CocoaError(.userCancelled) }
                let row: [String: Any] = ["mode": mode, "model": option.model, "clip": url.lastPathComponent, "text": target.string,
                    "trial": trial, "asrCleanupMs": (asrDone - asrStart) * 1000, "recorderStopToHarnessInsertionMs": (insertedAt - start) * 1000]
                FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: row) + Data([10]))
            }
        }
    }
    // The replay accepts the original mono 16 kHz PCM WAV bytes, including the final partial packet.
    private static func fixtureSamples(_ url: URL) throws -> [Int16] {
        let data = try Data(contentsOf: url)
        let invalid = CocoaError(.fileReadCorruptFile)
        func tag(_ offset: Int) -> String {
            String(decoding: data[offset..<offset + 4], as: UTF8.self)
        }
        func word(_ offset: Int) -> Int {
            Int(data[offset]) | (Int(data[offset + 1]) << 8)
        }
        func size(_ offset: Int) -> Int {
            word(offset) | (word(offset + 2) << 16)
        }
        guard data.count >= 12, tag(0) == "RIFF", tag(8) == "WAVE" else { throw invalid }
        let limit = size(4) + 8
        guard limit <= data.count else { throw invalid }
        var offset = 12
        var validFormat = false
        while offset + 8 <= limit {
            let length = size(offset + 4)
            let start = offset + 8
            guard start + length <= limit else { throw invalid }
            switch tag(offset) {
            case "fmt ":
                validFormat = length >= 16 && word(start) == 1 && word(start + 2) == 1
                    && size(start + 4) == 16_000 && word(start + 12) == 2 && word(start + 14) == 16
            case "data":
                guard validFormat, length > 0, length.isMultiple(of: 2) else { throw invalid }
                return stride(from: start, to: start + length, by: 2).map { Int16(bitPattern: UInt16(word($0))) }
            default: break
            }
            offset = start + length + length % 2
        }
        throw invalid
    }

}
#endif
