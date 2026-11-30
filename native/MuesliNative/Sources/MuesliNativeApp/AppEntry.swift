import AppKit
import MuesliCore

/// Actual app startup logic, called by the thin @main shell in the
/// MuesliNativeAppShell executable target. AppDelegate and the rest of the app
/// live in the MuesliNativeApp library so the executable can stay a minimal shell
/// that Xcode can wrap as a real Application product.
@MainActor
public enum MuesliAppEntry {
    public static func run() {
        #if DEBUG
        if Bundle.main.bundleIdentifier == "com.muesli.dev.c", CommandLine.arguments.dropFirst().first == "--fluid-speech-bench" {
            UserDefaults.standard.setVolatileDomain([TelemetryPrivacyGate.disabledKey: true], forName: UserDefaults.argumentDomain)
            Task {
                do {
                    try await FluidSpeechBenchmark.run(Array(CommandLine.arguments.dropFirst(2)))
                    exit(0)
                } catch {
                    fputs("Fluid Speech benchmark failed: \(error)\n", stderr)
                    exit(1)
                }
            }
            NSApplication.shared.run()
            return
        }
        if Bundle.main.bundleIdentifier == "com.muesli.dev.c",
           CommandLine.arguments.dropFirst().first == "--fluid-catalog-replay" {
            let arguments = Array(CommandLine.arguments.dropFirst(2))
            guard arguments.count >= 2, let entry = FluidCatalogModel(rawValue: arguments[0]) else {
                fputs("Expected a catalog model ID, WAV path and optional Canary language pair.\n", stderr)
                exit(2)
            }
            // Synthetic replays bypass normal app startup and should emit no usage events.
            UserDefaults.standard.setVolatileDomain(
                [TelemetryPrivacyGate.disabledKey: true], forName: UserDefaults.argumentDomain
            )
            Task.detached {
                do {
                    guard let option = BackendOption.resolve(backend: entry.option.backend, model: entry.rawValue)
                    else { throw CocoaError(.featureUnsupported) }
                    if !option.isDownloaded {
                        try await ModelLibraryFileDownloader.download(
                            backend: option.backend, model: option.model, progress: nil, progressSnapshot: nil
                        )
                    }
                    let coordinator = TranscriptionCoordinator()
                    let url = URL(fileURLWithPath: arguments[1])
                    let result = try await coordinator.transcribeDictation(at: url, backend: option,
                        canaryPair: arguments.count > 2 ? arguments[2] : "en-en")
                    var report: [String: Any] = ["model": entry.rawValue, "text": result.text]
                    if option.supportsMeetingTranscription {
                        let recorded = try await coordinator.transcribeRecordedAudio(at: url, backend: option)
                        report["meetingText"] = recorded.text
                        if entry == .lite {
                            let segments = try await coordinator.diarizeRecordedAudio(at: url, backend: option)
                            report["speakerTranscript"] = await AudioFileImportController.formatTranscriptWithSpeakers(transcription: recorded, diarizationSegments: segments, meetingStart: .init(timeIntervalSince1970: 0))
                            report["speakers"] = Set(segments.map(\.speakerId)).count
                            report["speakerSegments"] = segments.count
                        }
                    }
                    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: report) + Data([10]))
                    exit(0)
                } catch {
                    fputs("Catalog replay failed: \(error)\n", stderr)
                    exit(1)
                }
            }
            dispatchMain()
        }

        // Exercise the actual actor preparation path, including scheduled warmup.
        if #available(macOS 15, *), ProcessInfo.processInfo.environment["MUESLI_BODHAN_PREPARE_BENCH"] == "1",
           let audio = ProcessInfo.processInfo.environment["MUESLI_BODHAN_BENCH_AUDIO"],
           let output = ProcessInfo.processInfo.environment["MUESLI_BODHAN_BENCH_OUTPUT"] {
            Task.detached {
                do {
                    let transcriber = BodhanTranscriber()
                    let model = ProcessInfo.processInfo.environment["MUESLI_BODHAN_BENCH_MODEL"] ?? BodhanModel.flex.rawValue
                    let start = Date()
                    try await transcriber.prepare(modelID: model, progress: { _, status in
                        if let status { fputs("[bodhan-prepare-check] \(status)\n", stderr) }
                    })
                    var rows: [[String: Any]] = []
                    for _ in 0..<2 {
                        let call = Date()
                        let result = try await transcriber.transcribe(wavURL: URL(fileURLWithPath: audio), modelID: model, language: .automatic, outputMode: BodhanOutputMode.resolved(ProcessInfo.processInfo.environment["MUESLI_BODHAN_BENCH_MODE"]))
                        rows.append(["text": result.text, "processingSeconds": result.processingTime,
                                     "callSeconds": Date().timeIntervalSince(call)])
                    }
                    let report: [String: Any] = ["runs": rows, "prepareAndRunSeconds": Date().timeIntervalSince(start)]
                    try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                        .write(to: URL(fileURLWithPath: output), options: .atomic)
                    await transcriber.shutdown()
                    exit(0)
                } catch {
                    fputs("Bodhan preparation benchmark failed: \(error)\n", stderr)
                    exit(1)
                }
            }
            dispatchMain()
        }
        if #available(macOS 15, *), let root = ProcessInfo.processInfo.environment["MUESLI_BODHAN_BENCH_ROOT"],
           let audio = ProcessInfo.processInfo.environment["MUESLI_BODHAN_BENCH_AUDIO"],
           let output = ProcessInfo.processInfo.environment["MUESLI_BODHAN_BENCH_OUTPUT"] {
            do {
                let runtime = try BodhanCoreML(root: URL(fileURLWithPath: root))
                let data = try Data(contentsOf: URL(fileURLWithPath: audio))
                guard data.count % 4 == 0 else { throw CocoaError(.fileReadCorruptFile) }
                let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                var results: [BodhanCoreML.Result] = []
                try runtime.warmupEncoderShapes()
                let lengths = ProcessInfo.processInfo.environment["MUESLI_BODHAN_BENCH_LENGTHS"]?
                    .split(separator: ",").compactMap { Double($0) } ?? []
                // The explicit mode matches the preparation benchmark; retain the legacy
                // mixed flag and native default for existing raw-benchmark scripts.
                let outputMode = ProcessInfo.processInfo.environment["MUESLI_BODHAN_BENCH_MODE"]
                    .map { BodhanOutputMode.resolved($0) }
                    ?? (ProcessInfo.processInfo.environment["MUESLI_BODHAN_BENCH_MIXED"] == "1" ? .mixed : .native)
                for index in 0..<(lengths.isEmpty ? 3 : lengths.count) {
                    let input = lengths.isEmpty ? samples : Array(samples.prefix(Int(lengths[index]*16000)))
                    results.append(try runtime.transcribe(samples: input, language: "hi",
                        outputMode: outputMode))
                }
                try JSONEncoder().encode(results).write(to: URL(fileURLWithPath: output), options: .atomic)
            } catch {
                fputs("Bodhan benchmark failed: \(error)\n", stderr)
                exit(1)
            }
            return
        }
        #endif
        let application = NSApplication.shared
        let appDelegate = AppDelegate()
        application.delegate = appDelegate
        application.setActivationPolicy(.accessory)
        _ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
    }
}
