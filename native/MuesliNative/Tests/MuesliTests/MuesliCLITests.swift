import Foundation
import SQLite3
import Testing
import MuesliCore
@testable import MuesliCLI
@testable import MuesliNativeApp

@Suite("MuesliCLI", .serialized)
struct MuesliCLITests {
    @Test("summary output preference defaults off and round-trips into CLI configuration")
    func summaryOutputPreference() throws {
        for json in ["{}", #"{"meeting_summary_max_output_tokens":0}"#, #"{"meeting_summary_max_output_tokens":-1}"#] {
            let app = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
            let cli = try JSONDecoder().decode(CLISummaryConfig.self, from: Data(json.utf8))
            #expect(app.meetingSummaryMaxOutputTokens == nil)
            #expect(cli.meetingSummaryMaxOutputTokens == nil)
        }
        var app = AppConfig()
        app.meetingSummaryMaxOutputTokens = 20_000
        let data = try JSONEncoder().encode(app)
        #expect(try JSONDecoder().decode(AppConfig.self, from: data).meetingSummaryMaxOutputTokens == 20_000)
        #expect(try JSONDecoder().decode(CLISummaryConfig.self, from: data).meetingSummaryMaxOutputTokens == 20_000)
    }

    @Test("spec exposes the agent-facing command set")
    func specPayloadIncludesCommands() {
        let payload = MuesliCLI.specPayload()
        let names = Set(payload.commands.map(\.name))

        #expect(names.contains("spec"))
        #expect(names.contains("info"))
        #expect(names.contains("transcribe"))
        #expect(names.contains("meetings list"))
        #expect(names.contains("meetings get"))
        #expect(names.contains("meetings update-notes"))
        #expect(names.contains("dictations list"))
        #expect(names.contains("dictations get"))
        #expect(names.contains("captures list"))
        #expect(names.contains("captures get"))
        #expect(names.contains("captures frames"))
        #expect(names.contains("captures zoom"))

        let transcribeSpec = payload.commands.first { $0.name == "transcribe" }
        #expect(transcribeSpec?.usage.contains("nemotron35") == true)
        #expect(transcribeSpec?.usage.contains("--dictionary") == true)
        for model in TranscribeModel.allCases {
            #expect(
                transcribeSpec?.usage.contains(model.rawValue) == true,
                "CLI spec does not advertise \(model.rawValue)"
            )
        }
    }

    @Test("Settings help and spec cover every verb with usable examples")
    func settingsUsage() throws {
        let payload = MuesliCLI.specPayload()
        for command in SettingsCommand.configuration.subcommands {
            let verb = command.configuration.commandName ?? String(describing: command).lowercased()
            let spec = try #require(payload.commands.first { $0.name == "settings " + verb })
            let prefix = "muesli-cli settings " + verb
            #expect(command.helpMessage().contains(prefix))
            #expect(spec.examples.contains { $0.hasPrefix(prefix) })
        }
        #expect(try SettingsCommand.List.parse(["--filter", "activation delay"]).filter == "activation delay")
        #expect(try SettingsCommand.Set.parse(["meeting_activation_delay_ms", "650"]).value == "650")
        #expect(try SettingsCommand.Add.parse(["formatting_templates", "Writing", "--from-app", "com.apple.TextEdit"]).fromApp == "com.apple.TextEdit")
        #expect(try SettingsCommand.Reset.parse(["shortcuts"]).target == "shortcuts")
        #expect(try SettingsCommand.Open.parse(["shortcuts"]).pane == "shortcuts")
    }

    @Test("every app transcription model has a CLI choice and matching model identity")
    func appModelCatalogParity() throws {
        let existing: [TranscribeModel: BackendOption] = [
            .parakeetV3: .parakeetMultilingual, .parakeetV2: .parakeetEnglish,
            .parakeetRedux: .parakeetRedux, .phonon25: .phonon25,
            .parakeetUnified: .parakeetUnified, .senseVoice: .senseVoiceSmall,
            .qwen3Asr: .qwen3Asr, .nemotron35: .nemotron35Multilingual,
            .whisperTiny: .whisperTiny, .whisperTinyEnglish: .whisperTinyEnglish,
            .whisperSmall: .whisperSmall, .whisperSmallEnglish: .whisperSmallEnglish,
            .whisperMediumEnglish: .whisperMediumEnglish, .whisperLargeTurbo: .whisperLargeTurbo,
        ]
        let native = TranscribeModel.allCases.compactMap(\.nativeModel)
        let hosted = TranscribeModel.allCases.filter(\.isHosted)
        let appModelIDs = Set(BackendOption.catalog(appleSpeechAvailable: true).all.map(\.model))
        let cliModelIDs = Set(existing.values.map(\.model) + native.map(\.modelID))
        #expect(cliModelIDs == appModelIDs, "App/CLI transcription catalogs have drifted")
        // EOU is a meeting-caption helper, advertised in addition to local + hosted dictation models.
        #expect(existing.count + native.count + hosted.count + 1 == TranscribeModel.allCases.count)
        #expect(Set(native) == Set(NativeFileTranscriptionModel.allCases))
        #expect(
            hosted.filter { $0.hostedProvider == .gemini }.map(\.rawValue)
                == HostedFileTranscriber.geminiModels
        )
        #expect(
            hosted.filter { $0.hostedProvider == .openAI }.map(\.rawValue)
                == HostedFileTranscriber.openAIModels
        )
        #expect(hosted.filter { $0.hostedProvider == .openRouter } == [.openRouter])
        for model in TranscribeModel.allCases {
            let parsed = try TranscribeCommand.parse(["recording.wav", "--model", model.rawValue])
            #expect(parsed.model == model)
            #expect(TranscribeCommand.helpMessage().contains(model.rawValue))
        }
    }

    @Test("hosted CLI options validate OpenRouter model overrides and incompatible local flags")
    func hostedModelOptions() throws {
        let openRouter = try TranscribeCommand.parse([
            "test.wav", "--model", "openrouter", "--openrouter-model", "openai/gpt-audio-mini",
        ])
        #expect(openRouter.model == .openRouter)
        #expect(openRouter.openrouterModel == "openai/gpt-audio-mini")

        for args in [
            ["--model", "gemini-transcribe-1", "--openrouter-model", "openai/gpt-audio-mini"],
            ["--model", "openrouter", "--openrouter-model", "   "],
            ["--model", "gemini-transcribe-1", "--diarize"],
            ["--model", "gpt-live-transcribe", "--canary-pair", "cs-en"],
            ["--model", "openrouter", "--language", "zh"],
        ] {
            #expect(throws: (any Error).self) { try TranscribeCommand.parse(["test.wav"] + args) }
        }
    }

    @Test("hosted CLI routing dispatches Gemini, OpenAI, and OpenRouter with credential and model resolution")
    func hostedModelRouting() async throws {
        let wavURL = URL(fileURLWithPath: "/tmp/hosted-model-routing.wav")
        var config = CLISummaryConfig()
        config.geminiAPIKey = "AIzaSaved"
        config.openAIAPIKey = "sk-saved"
        config.openRouterAPIKey = "sk-or-saved"
        config.openRouterDictationModel = "openai/gpt-audio-mini"

        for model in TranscribeModel.allCases.filter(\.isHosted) {
            var captured: (URL, HostedFileTranscriptionProvider, String, String)?
            let adapter = HostedCLITranscriber(
                environment: ["GEMINI_API_KEY": "AQEnvOverride"],
                loadConfig: { _ in config },
                transcribeFile: { url, provider, apiKey, resolvedModel in
                    captured = (url, provider, apiKey, resolvedModel)
                    return "Hosted transcript for \(resolvedModel)"
                }
            )
            let router = RoutingAudioTranscriber(hosted: adapter)
            let result = try await router.transcribe(wavURL: wavURL, model: model, progress: { _ in })

            let call = try #require(captured)
            #expect(call.0 == wavURL)
            #expect(call.1 == model.hostedProvider)
            switch model.hostedProvider {
            case .gemini:
                #expect(call.2 == "AQEnvOverride")
                #expect(call.3 == model.rawValue)
            case .openAI:
                #expect(call.2 == "sk-saved")
                #expect(call.3 == model.rawValue)
            case .openRouter:
                #expect(call.2 == "sk-or-saved")
                #expect(call.3 == "openai/gpt-audio-mini")
            case nil:
                Issue.record("Expected hostedProvider for \(model)")
            }
            #expect(result.text == "Hosted transcript for \(call.3)")
            #expect(result.durationSeconds == nil)
            #expect(model.asrModelVersion == nil)
            #expect(model.whisperKitModelName == nil)
            #expect(model.nativeModel == nil)
        }

        // Explicit --openrouter-model overrides saved config model.
        var openRouterCapturedModel = ""
        let openRouterOverride = HostedCLITranscriber(
            openRouterModelOverride: "  google/gemini-2.5-flash  ",
            environment: ["OPENROUTER_API_KEY": "sk-or-env"],
            loadConfig: { _ in config },
            transcribeFile: { _, provider, apiKey, resolvedModel in
                #expect(provider == .openRouter)
                #expect(apiKey == "sk-or-env")
                openRouterCapturedModel = resolvedModel
                return "Overridden"
            }
        )
        let overridden = try await openRouterOverride.transcribe(wavURL: wavURL, model: .openRouter, progress: { _ in })
        #expect(openRouterCapturedModel == "google/gemini-2.5-flash")
        #expect(overridden.text == "Overridden")

        // Missing API key and missing OpenRouter model surface actionable CLIError.invalidInput.
        let emptyConfig = CLISummaryConfig()
        let missingGeminiKey = HostedCLITranscriber(
            environment: [:],
            loadConfig: { _ in emptyConfig },
            transcribeFile: { _, _, _, _ in Issue.record("Should not call backend without key"); return "" }
        )
        do {
            _ = try await missingGeminiKey.transcribe(wavURL: wavURL, model: .geminiTranscribe1, progress: { _ in })
            Issue.record("Expected missing Gemini API key error")
        } catch let error as CLIError {
            #expect(error.exitCode == 4)
            #expect(error.errorBody.fix?.contains("GEMINI_API_KEY") == true)
        }

        var openRouterNoModel = CLISummaryConfig()
        openRouterNoModel.openRouterAPIKey = "sk-or-only"
        let missingOpenRouterModel = HostedCLITranscriber(
            environment: [:],
            loadConfig: { _ in openRouterNoModel },
            transcribeFile: { _, _, _, _ in Issue.record("Should not call backend without model"); return "" }
        )
        do {
            _ = try await missingOpenRouterModel.transcribe(wavURL: wavURL, model: .openRouter, progress: { _ in })
            Issue.record("Expected missing OpenRouter model error")
        } catch let error as CLIError {
            #expect(error.exitCode == 4)
            #expect(error.errorBody.fix?.contains("--openrouter-model") == true)
        }

        // Propagates cancellation and maps hosted backend errors cleanly.
        let cancelling = HostedCLITranscriber(
            environment: ["OPENAI_API_KEY": "sk-live"],
            loadConfig: { _ in emptyConfig },
            transcribeFile: { _, _, _, _ in throw CancellationError() }
        )
        await #expect(throws: CancellationError.self) {
            _ = try await cancelling.transcribe(wavURL: wavURL, model: .openAILiveTranscribe, progress: { _ in })
        }

        let failing = HostedCLITranscriber(
            environment: ["GEMINI_API_KEY": "AIzaKey"],
            loadConfig: { _ in emptyConfig },
            transcribeFile: { _, _, _, _ in throw HostedFileTranscriptionError.server(.gemini, statusCode: 429) }
        )
        do {
            _ = try await failing.transcribe(wavURL: wavURL, model: .geminiHelium, progress: { _ in })
            Issue.record("Expected hosted failure CLIError")
        } catch let error as CLIError {
            #expect(error.exitCode == 4)
            #expect(error.errorBody.message == "Gemini transcription failed (HTTP 429).")
        }
    }

    @Test("translation and diarization options require compatible file models")
    func fluidModelOptions() throws {
        let canary = try TranscribeCommand.parse(["test.wav", "--model", "canary-1b-v2", "--canary-pair", "cs-en"])
        #expect(canary.canaryPair == "cs-en")
        let lite = try TranscribeCommand.parse(["test.wav", "--model", "nemotron-3.5-transcribe-lite", "--diarize"])
        #expect(lite.diarize)
        for args in [["--model", "lfm3-audio-2b", "--canary-pair", "cs-en"],
                     ["--model", "canary-1b-v2", "--canary-pair", "cs-fr"],
                     ["--model", "nemotron-unified", "--diarize"]] {
            #expect(throws: (any Error).self) { try TranscribeCommand.parse(["test.wav"] + args) }
        }
    }

    @Test("native CLI routing preserves model identity, audio URL, progress and raw text")
    func nativeModelRouting() async throws {
        let wavURL = URL(fileURLWithPath: "/tmp/native-model-routing.wav")
        for native in NativeFileTranscriptionModel.allCases {
            let model = try #require(TranscribeModel(rawValue: native.rawValue))
            var called = false
            var messages: [String] = []
            let adapter = NativeModelsCLITranscriber(transcribeFile: { url, selected, progress in
                #expect(url == wavURL)
                #expect(selected == native)
                called = true
                progress("ready")
                return "Raw transcription for \(selected.rawValue)"
            })
            let router = RoutingAudioTranscriber(native: adapter)
            let result = try await router.transcribe(wavURL: wavURL, model: model, progress: { messages.append($0) })
            #expect(called)
            #expect(messages == ["ready"])
            #expect(result.text == "Raw transcription for \(native.rawValue)")
            #expect(result.durationSeconds == nil) // Pipeline uses decoded file duration.
            #expect(model.asrModelVersion == nil)
            #expect(model.whisperKitModelName == nil)
        }
    }

    @Test("native CLI adapter propagates cancellation and rejects non-native models")
    func nativeAdapterErrors() async throws {
        let adapter = NativeModelsCLITranscriber(transcribeFile: { _, _, _ in throw CancellationError() })
        await #expect(throws: CancellationError.self) {
            try await adapter.transcribe(wavURL: URL(fileURLWithPath: "/tmp/audio.wav"), model: .appleSpeech, progress: { _ in })
        }
        await #expect(throws: CLIError.self) {
            try await adapter.transcribe(wavURL: URL(fileURLWithPath: "/tmp/audio.wav"), model: .parakeetV3, progress: { _ in })
        }
    }

    @Test("native CLI availability errors are actionable while unrelated runtime errors pass through")
    func nativeAvailabilityErrors() async throws {
        let url = URL(fileURLWithPath: "/tmp/audio.wav")
        let reason = "Apple Speech requires macOS 26 and compatible Apple hardware."
        let unavailable = NativeModelsCLITranscriber(transcribeFile: { _, _, _ in
            throw NativeFileTranscriptionError.unavailable(reason)
        })
        do {
            _ = try await unavailable.transcribe(wavURL: url, model: .appleSpeech, progress: { _ in })
            Issue.record("Expected a platform availability error")
        } catch let error as CLIError {
            #expect(error.exitCode == 4)
            #expect(error.errorBody.code == "invalid_input")
            #expect(error.errorBody.message == reason)
            #expect(error.errorBody.fix?.contains("compatible Mac") == true)
        }
        let failure = NativeModelsCLITranscriber(transcribeFile: { _, _, _ in
            throw NSError(domain: "ModelInference", code: 17)
        })
        do {
            _ = try await failure.transcribe(wavURL: url, model: .cohere, progress: { _ in })
            Issue.record("Expected the original inference error")
        } catch {
            #expect((error as NSError).domain == "ModelInference")
            #expect((error as NSError).code == 17)
        }
    }

    @Test("cancelled native file requests stop before file access or model preparation")
    func cancelledNativeFileRequest() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await NativeFileTranscriber.transcribe(
                wavURL: URL(fileURLWithPath: "/nonexistent/audio.wav"), model: .appleSpeech,
                progress: { _ in Issue.record("Cancelled request must not prepare models") }
            )
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("Gemma CLI replay supplies bounded PCM16 windows and removes temporary conversions", arguments: [1, 31])
    func gemmaReplayPCM16(seconds: Int) async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("cli-gemma-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: source) }
        try CLIWavWriter.writeWAV(samples: (0..<(seconds * 16_000)).map {
            Float(sin(Double($0) * 2 * .pi * 200 / 16_000) * 0.25)
        }, to: source)
        let probe = NativeReplayProbe()
        _ = try await NativeFileTranscriber.transcribeGemmaRecording(wavURL: source) { url in
            // The real Gemma parser rejects the Float32 replay output without
            // the adapter conversion; this exercises that exact file contract.
            let wav = try WavReader.readFloatMonoWAV(from: url)
            #expect(wav.sampleRate == 16_000)
            #expect(!wav.samples.isEmpty && wav.samples.count <= 80_000)
            #expect(wav.samples.contains { abs($0) > 0.2 })
            let index = await probe.record(url)
            return "window \(index)"
        }
        let urls = await probe.urls
        #expect(urls.count == (seconds == 1 ? 1 : 7))
        #expect(urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test("Gemma CLI replay removes its PCM16 conversion when inference fails")
    func gemmaReplayFailureCleanup() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("cli-gemma-failure-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: source) }
        try CLIWavWriter.writeWAV(samples: Array(repeating: 0.2, count: 16_000), to: source)
        let probe = NativeReplayProbe()
        await #expect(throws: CancellationError.self) {
            try await NativeFileTranscriber.transcribeGemmaRecording(wavURL: source) { url in
                _ = await probe.record(url)
                throw CancellationError()
            }
        }
        let urls = await probe.urls
        #expect(urls.count == 1)
        #expect(urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test("silent Cohere input never reaches inference or saves a meeting")
    func cohereSilenceGuard() async throws {
        let fixture = try TranscribeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try CLIWavWriter.writeWAV(samples: Array(repeating: 0, count: 16_000), to: fixture.wavURL)
        var postedChange = false
        let native = NativeModelsCLITranscriber(transcribeFile: { url, model, _ in
            #expect(model == .cohere)
            return try await NativeFileTranscriber.transcribeCohereRecording(wavURL: url, speechDetected: { candidate in
                let samples = try WavReader.readFloatMonoWAV(from: candidate).samples
                #expect(samples.allSatisfy { $0 == 0 })
                return false
            }, infer: { _ in
                Issue.record("Silent input must never prepare Cohere or invoke inference")
                return "Invented speech"
            })
        })
        let pipeline = MuesliAudioTranscriptionPipeline(
            audioPreparer: FakeAudioPreparer(wavURL: fixture.wavURL, durationSeconds: 1),
            transcriber: RoutingAudioTranscriber(native: native),
            dataChangePoster: { postedChange = true }
        )
        await #expect(throws: CLIError.self) {
            try await pipeline.run(request: .init(sourceURL: fixture.sourceURL,
                model: .cohere, title: nil, summarize: false, saveMeeting: true), context: fixture.context)
        }
        #expect(!postedChange)
        #expect(!FileManager.default.fileExists(atPath: fixture.context.databaseURL.path))
    }

    @Test("Cohere speech guard permits speech and propagates detection failures")
    func cohereSpeechGuardErrors() async throws {
        let url = URL(fileURLWithPath: "/tmp/audio.wav")
        let text = try await NativeFileTranscriber.transcribeCohereRecording(wavURL: url,
            speechDetected: { _ in true }, infer: { candidate in
                #expect(candidate == url)
                return "Spoken words"
            })
        #expect(text == "Spoken words")
        do {
            _ = try await NativeFileTranscriber.transcribeCohereRecording(wavURL: url,
                speechDetected: { _ in throw NSError(domain: "VAD", code: 12) }, infer: { _ in
                    Issue.record("Detection failure must not permit inference")
                    return "Invented speech"
                })
            Issue.record("Expected speech detection failure")
        } catch {
            #expect((error as NSError).domain == "VAD")
        }
    }

    @Test("real Cohere speech detector rejects silence without loading ASR weights",
          .enabled(if: ProcessInfo.processInfo.environment["MUESLI_APPLE_SPEECH_FIXTURE_DIR"] != nil))
    func cohereSilenceIntegration() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-silence-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try CLIWavWriter.writeWAV(samples: Array(repeating: 0, count: 16_000), to: url)
        let text = try await NativeFileTranscriber.transcribeCohereRecording(wavURL: url) { _ in
            Issue.record("Real silent input must not reach Cohere inference")
            return "Invented speech"
        }
        #expect(text.isEmpty)
    }

    @Test("native file models share the app's OS compatibility rules")
    func nativeModelCompatibility() {
        let mac14 = OperatingSystemVersion(majorVersion: 14, minorVersion: 2, patchVersion: 0)
        let mac15 = OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0)
        let mac26 = OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)
        for model in NativeFileTranscriptionModel.allCases {
            #expect((model.unavailabilityReason(currentOSVersion: mac14) == nil) == ([.medASR, .tinyASRAuto, .tinyASR, .tinyASRRussian, .tinyASRUkrainian].contains(model)))
            #expect((model.unavailabilityReason(currentOSVersion: mac15) == nil) == (model != .appleSpeech))
            #expect(model.unavailabilityReason(currentOSVersion: mac26) == nil)
        }
    }

    @Test("Apple Speech transcribes WAV and M4A through the CLI pipeline",
          .enabled(if: ProcessInfo.processInfo.environment["MUESLI_APPLE_SPEECH_FIXTURE_DIR"] != nil))
    func appleSpeechFileIntegration() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["MUESLI_APPLE_SPEECH_FIXTURE_DIR"]))
        for name in ["speech.wav", "speech.m4a"] {
            let pipeline = MuesliAudioTranscriptionPipeline()
            let result = try await pipeline.run(request: .init(
                sourceURL: root.appendingPathComponent(name), model: .appleSpeech,
                title: nil, summarize: false, saveMeeting: false
            ), context: CLIContext(dbPath: root.appendingPathComponent("unused.db").path, supportDir: root.path))
            #expect(!result.transcript.isEmpty)
            #expect(result.durationSeconds > 0)
            #expect(result.model == .appleSpeech)
            #expect(result.savedMeetingID == nil)
            let json = try #require(JSONSerialization.jsonObject(with: encodedJSON(TranscribeJSONPayload(result))) as? [String: Any])
            #expect(json["model"] as? String == "apple-speech")
            #expect(json["transcript"] as? String == result.transcript)
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("unused.db").path))
    }

    @Test("explicit db path overrides support directory resolution")
    func cliContextUsesExplicitDatabasePath() {
        let context = CLIContext(
            dbPath: "/tmp/custom-muesli.db",
            supportDir: "/tmp/ignored-support"
        )

        #expect(context.databaseURL.path == "/tmp/custom-muesli.db")
        #expect(context.supportDirectory.path == "/tmp/ignored-support")
    }

    @Test("explicit support dir resolves the default db name inside it")
    func cliContextUsesExplicitSupportDirectory() {
        let context = CLIContext(
            dbPath: nil,
            supportDir: "/tmp/muesli-support"
        )

        #expect(context.supportDirectory.path == "/tmp/muesli-support")
        #expect(context.databaseURL.path == "/tmp/muesli-support/muesli.db")
    }

    @Test("CLI reads a legacy OpenRouter credential without modifying storage")
    func summaryConfigReadsAppOpenRouterSettings() throws {
        let supportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-cli-openrouter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: supportDirectory) }

        try Data(
            #"{"meeting_summary_backend":"openrouter","openrouter_model":"openai/gpt-oss-120b:free"}"#.utf8
        )
            .write(to: supportDirectory.appendingPathComponent("config.json"))
        try Data(#"{"api_key":"sk-or-cli-test","user_id":"user_test"}"#.utf8)
            .write(to: supportDirectory.appendingPathComponent("openrouter-auth.json"))

        let vault = TestCredentialVault()
        let config = CLISummaryConfig.load(from: supportDirectory, vault: vault)
        #expect(config.meetingSummaryBackend == "openrouter")
        #expect(config.openRouterModel == "openai/gpt-oss-120b:free")
        #expect(config.openRouterAPIKey == "sk-or-cli-test")
        #expect(try vault.read("openrouter-auth") == nil)
        #expect(FileManager.default.fileExists(atPath: supportDirectory.appendingPathComponent("openrouter-auth.json").path))
    }

    @Test("CLI validates vault precedence without modifying either source", arguments: [false, true])
    func standaloneCLIOpenRouterReadsWithoutMigration(malformedVault: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cli-readonly-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = TestCredentialVault()
        let record = malformedVault ? Data("invalid".utf8) : Data(#"{"api_key":"synthetic-newer"}"#.utf8)
        try vault.write(record, account: "openrouter-auth")
        let legacy = Data(#"{"api_key":"synthetic-legacy"}"#.utf8)
        let path = root.appendingPathComponent("openrouter-auth.json"); try legacy.write(to: path)
        let loaded = CLISummaryConfig.load(from: root, vault: vault)
        #expect(loaded.openRouterAPIKey == (malformedVault ? "synthetic-legacy" : "synthetic-newer"))
        #expect(try Data(contentsOf: path) == legacy)
        #expect(try vault.read("openrouter-auth") == record)
    }

    @Test("CLI OpenRouter summaries use the free router when no model is configured")
    func cliOpenRouterUsesProviderManagedDefaultModel() {
        #expect(CLISummaryClient.resolvedOpenRouterModel("") == "openrouter/free")
        #expect(CLISummaryClient.resolvedOpenRouterModel("  \n") == "openrouter/free")
        #expect(CLISummaryClient.resolvedOpenRouterModel("custom/model") == "custom/model")
    }

    @Test("CLI reads provider keys after the app sanitizes its config")
    func cliReadsMigratedProviderCredentials() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("muesli-cli-credentials-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let vault = TestCredentialVault()
        let store = ConfigStore(supportDirectory: directory, vault: vault)
        var app = AppConfig()
        app.openAIAPIKey = "synthetic-openai"; app.anthropicAPIKey = "synthetic-anthropic"
        app.customLLMAPIKey = "synthetic-custom"
        app.customLLMHeaders = [.init(name: "X-Synthetic-Auth", value: "synthetic-header")]
        #expect(store.save(app))
        let file = try Data(contentsOf: store.configPath())
        #expect(!String(decoding: file, as: UTF8.self).contains("synthetic-openai"))
        let loaded = CLISummaryConfig.load(from: directory, vault: vault)
        #expect(loaded.openAIAPIKey == app.openAIAPIKey)
        #expect(loaded.anthropicAPIKey == app.anthropicAPIKey)
        #expect(loaded.customLLMAPIKey == app.customLLMAPIKey)
        #expect(loaded.customLLMHeaders.map(\.value) == app.customLLMHeaders.map(\.value))
    }

    @Test("CLI reads the app's dedicated Anthropic settings")
    func cliAnthropicConfiguration() throws {
        let data = Data(#"{"meeting_summary_backend":"anthropic","anthropic_api_key":"test-key","anthropic_workspace_id":"wrkspc_test","anthropic_model":"claude-opus-5-5"}"#.utf8)
        let config = try JSONDecoder().decode(CLISummaryConfig.self, from: data)
        #expect(config.meetingSummaryBackend == "anthropic")
        #expect(config.anthropicAPIKey == "test-key")
        #expect(config.anthropicWorkspaceID == "wrkspc_test")
        #expect(config.anthropicModel == "claude-opus-5-5")
    }

    @Test("CLI summary config decodes app-generated custom LLM settings")
    func cliSummaryConfigDecodesAppGeneratedSettings() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-cli-summary-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var appConfig = AppConfig()
        appConfig.meetingSummaryBackend = MeetingSummaryBackendOption.customLLM.backend
        appConfig.customLLMURL = "https://gateway.example.com/v1"
        appConfig.customLLMAPIKey = "static-key"
        appConfig.customLLMAPIKeyCommand = "/usr/local/bin/credential-helper"
        appConfig.customLLMHeaders = [
            CustomLLMRequestHeader(name: "source", value: "muesli"),
        ]
        appConfig.customLLMModel = "custom-model"
        appConfig.customLLMFormat = CustomLLMFormat.anthropic.rawValue

        let data = try JSONEncoder().encode(appConfig)
        try data.write(to: directory.appendingPathComponent("config.json"))

        let cliConfig = CLISummaryConfig.load(from: directory, vault: TestCredentialVault())
        #expect(cliConfig.meetingSummaryBackend == "custom_llm")
        #expect(cliConfig.customLLMURL == "https://gateway.example.com/v1")
        #expect(cliConfig.customLLMAPIKey == "static-key")
        #expect(cliConfig.customLLMHeaders.map(\.name) == ["source"])
        #expect(cliConfig.customLLMHeaders.map(\.value) == ["muesli"])
        #expect(cliConfig.customLLMModel == "custom-model")
        #expect(cliConfig.customLLMFormat == "anthropic")
    }

    @Test("migration runs before a read so a legacy database gains new columns")
    func migrationWarningsUpgradesLegacyDatabase() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("muesli-cli-migrate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // A meetings table shaped like an older Muesli release, predating
        // visual_context (mirrors makeLegacyStore in DictationStoreTests).
        let dbURL = dir.appendingPathComponent("muesli.db")
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        let legacySQL = """
        CREATE TABLE meetings (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            title TEXT NOT NULL,
            calendar_event_id TEXT,
            start_time TEXT NOT NULL,
            end_time TEXT,
            duration_seconds REAL,
            raw_transcript TEXT,
            formatted_notes TEXT,
            mic_audio_path TEXT,
            system_audio_path TEXT,
            word_count INTEGER NOT NULL DEFAULT 0,
            source TEXT NOT NULL DEFAULT 'meeting',
            created_at TEXT DEFAULT (datetime('now'))
        );
        """
        #expect(sqlite3_exec(db, legacySQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let context = CLIContext(dbPath: dbURL.path, supportDir: nil)
        #expect(migrationWarnings(context).isEmpty)
        // The read would fail with "no such column" without the migration above.
        #expect(try context.store.recentMeetings(limit: 1).isEmpty)
    }

    @Test("a failed migration is reported as a warning instead of thrown")
    func migrationWarningsReportsFailure() {
        // A directory in place of the database file: opening it fails, so the
        // migration cannot run and must surface as a warning, not a crash.
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("muesli-cli-unwritable-\(UUID().uuidString)")
        let dbURL = dir.appendingPathComponent("muesli.db")
        try? FileManager.default.createDirectory(at: dbURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let warnings = migrationWarnings(CLIContext(dbPath: dbURL.path, supportDir: nil))
        #expect(warnings.count == 1)
        #expect(warnings.first?.contains("Schema migration failed") == true)
    }

    @Test("a read that fails after a failed migration explains the stale schema")
    func withMigrationAttachesMigrationFailureToReadError() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("muesli-cli-enrich-\(UUID().uuidString)")
        let dbURL = dir.appendingPathComponent("muesli.db")
        try? FileManager.default.createDirectory(at: dbURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let context = CLIContext(dbPath: dbURL.path, supportDir: nil)
        #expect(throws: CLIError.self) {
            try withMigration(context) { try context.store.recentMeetings(limit: 1) }
        }
        do {
            _ = try withMigration(context) { try context.store.recentMeetings(limit: 1) }
        } catch let error as CLIError {
            #expect(error.errorBody.code == "database_error")
            #expect(error.errorBody.fix?.contains("Schema migration failed") == true)
        } catch {
            Issue.record("expected a CLIError, got \(error)")
        }
    }

    @Test("a successful read still reports a migration warning")
    func withMigrationKeepsWarningOnSuccessfulRead() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("muesli-cli-passthrough-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let context = CLIContext(dbPath: dir.appendingPathComponent("muesli.db").path, supportDir: nil)
        // A migration can fail against a schema that is already current (a busy
        // database while the app writes), where the read still succeeds. The
        // warning is the only signal the caller gets, so it must survive.
        try context.store.migrateIfNeeded()
        let (rows, warnings) = try withMigration(context, migrate: { _ in ["Schema migration failed: database is locked."] }) {
            try context.store.recentMeetings(limit: 5)
        }
        #expect(rows.isEmpty)
        #expect(warnings == ["Schema migration failed: database is locked."])
    }

    @Test("a read with no migration trouble reports no warnings")
    func withMigrationReportsNoWarningsOnCleanMigration() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("muesli-cli-clean-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let context = CLIContext(dbPath: dir.appendingPathComponent("muesli.db").path, supportDir: nil)
        let (rows, warnings) = try withMigration(context) { try context.store.recentMeetings(limit: 5) }
        #expect(rows.isEmpty)
        #expect(warnings.isEmpty)
    }

    @Test("meeting payloads expose applied template metadata")
    func meetingPayloadIncludesTemplateMetadata() {
        let record = MeetingRecord(
            id: 42,
            title: "Weekly Sync",
            startTime: "2026-03-22T10:00:00Z",
            durationSeconds: 1800,
            rawTranscript: "Transcript",
            formattedNotes: "## Summary",
            wordCount: 120,
            folderID: nil,
            selectedTemplateID: "weekly-team-meeting",
            selectedTemplateName: "Weekly Team Meeting",
            selectedTemplateKind: .builtin,
            selectedTemplatePrompt: "## Weekly Overview"
        )

        let listRow = MeetingListRow(record)
        let detailPayload = MeetingDetailPayload(record)

        #expect(listRow.selectedTemplateID == "weekly-team-meeting")
        #expect(listRow.selectedTemplateName == "Weekly Team Meeting")
        #expect(listRow.selectedTemplateKind == "builtin")
        #expect(detailPayload.selectedTemplatePrompt == "## Weekly Overview")
    }

    @Test("meeting discovery omits private content while detail includes the selected notes")
    func meetingListPrivacy() throws {
        let record = MeetingRecord(
            id: 42, title: "Weekly Sync", startTime: "2026-03-22T10:00:00Z",
            durationSeconds: 60, rawTranscript: "Private transcript", formattedNotes: "Private summary",
            wordCount: 2, folderID: nil, manualNotes: "Private handwritten notes"
        )
        let list = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(MeetingListRow(record))) as? [String: Any])
        let detail = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(MeetingDetailPayload(record))) as? [String: Any])
        #expect(list["id"] as? Int == 42)
        #expect(list["manualNotes"] == nil)
        #expect(list["rawTranscript"] == nil)
        #expect(list["formattedNotes"] == nil)
        #expect(detail["manualNotes"] as? String == record.manualNotes)
    }

    @Test("dictation CLI payloads do not expose local target app metadata")
    func dictationPayloadExcludesTargetAppMetadata() throws {
        let record = DictationRecord(
            id: 7,
            timestamp: "2026-08-16T10:00:00Z",
            durationSeconds: 2,
            rawText: "Hello Notes",
            appContext: "cleanup context",
            wordCount: 2,
            targetAppName: "Notes",
            targetAppBundleID: "com.apple.Notes"
        )

        for payload in [
            try JSONEncoder().encode(DictationListRow(record)),
            try JSONEncoder().encode(DictationDetailPayload(record)),
        ] {
            let object = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
            #expect(object["targetAppName"] == nil)
            #expect(object["targetAppBundleID"] == nil)
            #expect(object["target_app_name"] == nil)
            #expect(object["target_app_bundle_id"] == nil)
        }
    }

    @Test("transcribe validation rejects unsupported file extensions")
    func transcribeRejectsUnsupportedExtension() {
        #expect(throws: Error.self) {
            _ = try TranscribeCommand.parse(["recording.aiff"])
        }
    }

    @Test("transcribe enums accept documented model and format values")
    func transcribeEnumsAcceptDocumentedValues() {
        #expect(TranscribeModel(argument: "parakeet-v3") == .parakeetV3)
        #expect(TranscribeModel(argument: "parakeet-v2") == .parakeetV2)
        #expect(TranscribeModel(argument: "parakeet-redux") == .parakeetRedux)
        #expect(TranscribeModel.parakeetRedux.asrModelVersion == .redux)
        #expect(TranscribeModel(argument: "phonon-2.5") == .phonon25)
        #expect(TranscribeModel.phonon25.asrModelVersion == .v3)
        #expect(TranscribeModel.phonon25.whisperKitModelName == nil)
        #expect(TranscribeModel.parakeetRedux.whisperKitModelName == nil)
        #expect(TranscribeModel(argument: "parakeet-eou-320ms") == .parakeetEou320ms)
        #expect(TranscribeModel(argument: "sensevoice") == .senseVoice)
        #expect(TranscribeModel(argument: "qwen3-asr") == .qwen3Asr)
        #expect(TranscribeModel(argument: "nemotron35") == .nemotron35)
        #expect(TranscribeModel(argument: "whisper-tiny") == .whisperTiny)
        #expect(TranscribeModel(argument: "whisper-tiny-english") == .whisperTinyEnglish)
        #expect(TranscribeModel(argument: "whisper-small") == .whisperSmall)
        #expect(TranscribeModel(argument: "whisper-small-english") == .whisperSmallEnglish)
        #expect(TranscribeModel(argument: "whisper-medium-english") == .whisperMediumEnglish)
        #expect(TranscribeModel(argument: "whisper-large-turbo") == .whisperLargeTurbo)
        #expect(TranscribeModel.nemotron35.asrModelVersion == nil)
        #expect(TranscribeModel.whisperTiny.whisperKitModelName == "tiny")
        #expect(TranscribeModel.whisperTinyEnglish.whisperKitModelName == "tiny.en")
        #expect(TranscribeModel.whisperSmall.whisperKitModelName == "small")
        #expect(TranscribeModel.whisperSmallEnglish.whisperKitModelName == "small.en")
        #expect(TranscribeModel.whisperMediumEnglish.whisperKitModelName == "medium.en")
        #expect(TranscribeModel.whisperLargeTurbo.whisperKitModelName == "large-v3-v20240930_626MB")
        #expect(TranscribeModel(argument: "whisper-medium") == nil)
        #expect(TranscribeModel(argument: "canary-qwen") == nil)
        #expect(TranscribeOutputFormat(argument: "text") == .text)
        #expect(TranscribeOutputFormat(argument: "json") == .json)
        #expect(TranscribeOutputFormat(argument: "markdown") == .markdown)
        #expect(TranscribeOutputFormat(argument: "xml") == nil)
    }

    @Test("Traditional Chinese CLI choice validates model capability")
    func traditionalLanguageOption() throws {
        let command = try TranscribeCommand.parse(["recording.wav", "--model", "whisper-small", "--language", "zh-TW"])
        #expect(command.language == .chineseTraditional)
        for model in TranscribeModel.allCases {
            let accepts = [TranscribeModel.qwen3Asr, .cohere, .cohereNano, .appleSpeech, .nemotron35, .whisperTiny, .whisperSmall, .whisperLargeTurbo].contains(model)
            #expect(model.supportsChineseLanguage == accepts)
            if !accepts {
                #expect(throws: (any Error).self) {
                    try TranscribeCommand.parse(["recording.wav", "--model", model.rawValue, "--language", "zh-TW"])
                }
            }
        }
    }

    @Test("Nemotron CLI prompt IDs follow the shared language catalog")
    func nemotronPromptUsesLanguageCatalog() {
        #expect(Nemotron35CLITranscriber.resolvedPromptId(for: nil) == Nemotron35Language.auto.promptId)
        #expect(Nemotron35CLITranscriber.resolvedPromptId(for: .chinese) == Nemotron35Language.chinese.promptId)
        #expect(Nemotron35CLITranscriber.resolvedPromptId(for: .chineseTraditional) == Nemotron35Language.chineseTraditional.promptId)
    }

    @Test("Traditional CLI output converts dictionary results before saving and formatting")
    func traditionalPipelineOutput() async throws {
        let fixture = try TranscribeFixture()
        let dictionary = fixture.directory.appendingPathComponent("dictionary.json")
        try Data(#"[{"word":"demo","replacement":"头发发展"}]"#.utf8).write(to: dictionary)
        let pipeline = MuesliAudioTranscriptionPipeline(
            audioPreparer: FakeAudioPreparer(wavURL: fixture.wavURL, durationSeconds: 3),
            transcriber: FakeTranscriber(text: "demo"),
            summarizer: SuccessfulSummarizer(notes: "unused"), dataChangePoster: {}
        )
        let result = try await pipeline.run(request: MuesliAudioTranscriptionRequest(
            sourceURL: fixture.sourceURL, model: .whisperSmall, title: "Traditional",
            summarize: false, saveMeeting: true, dictionaryURL: dictionary, language: .chineseTraditional
        ), context: fixture.context)
        #expect(result.transcript == "頭髮發展")
        #expect(result.textOutput == "頭髮發展\n")
        #expect(result.markdownOutput.contains("頭髮發展"))
        #expect(TranscribeJSONPayload(result).transcript == "頭髮發展")
        let id = try #require(result.savedMeetingID)
        #expect(try fixture.context.store.meeting(id: id)?.rawTranscript == "頭髮發展")
    }

    @Test("CLI routes explicit Chinese hints to each capable model family")
    func routesChineseLanguage() async throws {
        let spy = LanguageSpyTranscriber()
        var router = RoutingAudioTranscriber()
        router.native = spy
        router.qwen3Asr = spy
        router.nemotron35 = spy
        router.whisper = spy
        for model in TranscribeModel.allCases.filter(\.supportsChineseLanguage) {
            for language in TranscribeLanguage.allCases {
                _ = try await router.transcribe(wavURL: URL(fileURLWithPath: "/unused.wav"), model: model, language: language, progress: { _ in })
                #expect(await spy.lastLanguage == language)
            }
        }
    }

    @Test("CLI Whisper uses Chinese tokens with a Traditional conditioning prompt")
    func cliTraditionalWhisperPrompt() {
        let options = WhisperCLITranscriber.makeDecodeOptions(modelName: "small", language: .chineseTraditional, promptTokens: [11, 22])
        #expect(options.language == "zh")
        #expect(options.promptTokens == [11, 22])
        #expect(!options.detectLanguage)
        #expect(options.skipSpecialTokens)
        #expect(WhisperCLITranscriber.makeDecodeOptions(modelName: "small", language: nil).detectLanguage)
        #expect(WhisperCLITranscriber.makeDecodeOptions(modelName: "tiny.en", language: nil).language == nil)
    }

    @Test("--dictionary parses into the request")
    func dictionaryOptionParses() throws {
        let command = try TranscribeCommand.parse(["recording.wav", "--dictionary", "/tmp/dictionary.json"])
        #expect(command.dictionary == "/tmp/dictionary.json")
    }

    @Test("loadCustomWords accepts a plain JSON array")
    func loadCustomWordsAcceptsPlainArray() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-cli-dictionary-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("""
        [{"word": "museli", "replacement": "muesli", "matching_threshold": 0.85}]
        """.utf8).write(to: url)

        let words = try MuesliAudioTranscriptionPipeline.loadCustomWords(from: url)
        #expect(words.count == 1)
        #expect(words[0].word == "muesli")
        #expect(words[0].aliases == ["museli"])
        #expect(words[0].targetWord == "muesli")
    }

    @Test("loadCustomWords accepts a config.json-shaped object")
    func loadCustomWordsAcceptsConfigShape() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-cli-dictionary-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("""
        {"custom_words": [{"word": "kubernete", "replacement": "Kubernetes"}], "other_config_key": true}
        """.utf8).write(to: url)

        let words = try MuesliAudioTranscriptionPipeline.loadCustomWords(from: url)
        #expect(words.count == 1)
        #expect(words[0].targetWord == "Kubernetes")
    }

    @Test("loadCustomWords rejects a missing file")
    func loadCustomWordsRejectsMissingFile() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("does-not-exist-\(UUID().uuidString).json")
        #expect(throws: Error.self) {
            _ = try MuesliAudioTranscriptionPipeline.loadCustomWords(from: url)
        }
    }

    @Test("loadCustomWords distinguishes unreadable paths from missing files")
    func loadCustomWordsRejectsUnreadablePath() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-cli-dictionary-directory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)

        do {
            _ = try MuesliAudioTranscriptionPipeline.loadCustomWords(from: url)
            Issue.record("Expected reading a directory as a dictionary to fail")
        } catch let error as CLIError {
            #expect(error.errorBody.code == "invalid_input")
            #expect(error.errorBody.message.contains("Could not read dictionary file"))
        }
    }

    @Test("pipeline validates the dictionary before transcription")
    func pipelineValidatesDictionaryBeforeTranscription() async throws {
        let fixture = try TranscribeFixture()
        let missingDictionaryURL = fixture.directory.appendingPathComponent("missing-dictionary.json")
        let pipeline = MuesliAudioTranscriptionPipeline(
            audioPreparer: FakeAudioPreparer(wavURL: fixture.wavURL, durationSeconds: 3),
            transcriber: FailingTranscriber(),
            summarizer: SuccessfulSummarizer(notes: "should not run"),
            dataChangePoster: {}
        )

        do {
            _ = try await pipeline.run(
                request: MuesliAudioTranscriptionRequest(
                    sourceURL: fixture.sourceURL,
                    model: .parakeetV3,
                    title: "Fail Fast Demo",
                    summarize: false,
                    saveMeeting: false,
                    dictionaryURL: missingDictionaryURL
                ),
                context: fixture.context
            )
            Issue.record("Expected the missing dictionary to fail before transcription")
        } catch let error as CLIError {
            #expect(error.errorBody.code == "not_found")
        }
    }

    @Test("pipeline applies the dictionary to the transcript")
    func pipelineAppliesDictionary() async throws {
        let fixture = try TranscribeFixture()
        let dictionaryURL = fixture.directory.appendingPathComponent("dictionary.json")
        try Data("""
        [{"word": "museli", "replacement": "muesli"}]
        """.utf8).write(to: dictionaryURL)

        let pipeline = MuesliAudioTranscriptionPipeline(
            audioPreparer: FakeAudioPreparer(wavURL: fixture.wavURL, durationSeconds: 3),
            transcriber: FakeTranscriber(text: "I love REDACTED museli"),
            summarizer: SuccessfulSummarizer(notes: "unused"),
            dataChangePoster: {}
        )

        let result = try await pipeline.run(
            request: MuesliAudioTranscriptionRequest(
                sourceURL: fixture.sourceURL,
                model: .parakeetV3,
                title: "Dictionary Demo",
                summarize: false,
                saveMeeting: false,
                dictionaryURL: dictionaryURL
            ),
            context: fixture.context
        )

        #expect(result.transcript == "I love muesli")
    }

    @Test("pipeline rejects a dictionary that removes the entire transcript")
    func pipelineRejectsDictionaryEmptiedTranscript() async throws {
        let fixture = try TranscribeFixture()
        let dictionaryURL = fixture.directory.appendingPathComponent("empty-dictionary.json")
        try Data("""
        [{"word": "hello", "replacement": ""}]
        """.utf8).write(to: dictionaryURL)

        let pipeline = MuesliAudioTranscriptionPipeline(
            audioPreparer: FakeAudioPreparer(wavURL: fixture.wavURL, durationSeconds: 3),
            transcriber: FakeTranscriber(text: "hello"),
            summarizer: SuccessfulSummarizer(notes: "should not run"),
            dataChangePoster: {}
        )

        do {
            _ = try await pipeline.run(
                request: MuesliAudioTranscriptionRequest(
                    sourceURL: fixture.sourceURL,
                    model: .parakeetV3,
                    title: "Empty Dictionary Demo",
                    summarize: true,
                    saveMeeting: true,
                    dictionaryURL: dictionaryURL
                ),
                context: fixture.context
            )
            Issue.record("Expected the post-dictionary empty transcript to be rejected")
        } catch let error as CLIError {
            #expect(error.errorBody.code == "invalid_input")
            #expect(error.errorBody.message.contains("No speech remains"))
        }
    }

    @Test("pipeline rejects a dictionary that leaves only punctuation")
    func pipelineRejectsDictionaryPunctuationOnlyTranscript() async throws {
        let fixture = try TranscribeFixture()
        let dictionaryURL = fixture.directory.appendingPathComponent("punctuation-dictionary.json")
        try Data("""
        [{"word": "hello", "replacement": ""}]
        """.utf8).write(to: dictionaryURL)

        let pipeline = MuesliAudioTranscriptionPipeline(
            audioPreparer: FakeAudioPreparer(wavURL: fixture.wavURL, durationSeconds: 3),
            transcriber: FakeTranscriber(text: "hello!"),
            summarizer: SuccessfulSummarizer(notes: "should not run"),
            dataChangePoster: {}
        )

        do {
            _ = try await pipeline.run(
                request: MuesliAudioTranscriptionRequest(
                    sourceURL: fixture.sourceURL,
                    model: .parakeetV3,
                    title: "Punctuation Dictionary Demo",
                    summarize: true,
                    saveMeeting: true,
                    dictionaryURL: dictionaryURL
                ),
                context: fixture.context
            )
            Issue.record("Expected a punctuation-only post-dictionary transcript to be rejected")
        } catch let error as CLIError {
            #expect(error.errorBody.code == "invalid_input")
            #expect(error.errorBody.message.contains("No speech remains"))
        }
    }

    @Test("transcribe text output is transcript only")
    func transcribeTextOutputIsTranscriptOnly() throws {
        let result = MuesliAudioTranscriptionResult(
            title: "Demo",
            transcript: "hello from muesli",
            summary: nil,
            durationSeconds: 2,
            wordCount: 3,
            model: .parakeetV3,
            warnings: [],
            savedMeetingID: nil
        )

        #expect(result.textOutput == "hello from muesli\n")
    }

    @Test("transcribe markdown output includes title summary and transcript")
    func transcribeMarkdownOutputIncludesSections() throws {
        let result = MuesliAudioTranscriptionResult(
            title: "Demo",
            transcript: "hello from muesli",
            summary: "## Summary\n\n- Done",
            durationSeconds: 2,
            wordCount: 3,
            model: .parakeetV3,
            warnings: [],
            savedMeetingID: nil
        )

        #expect(result.markdownOutput == """
        # Demo

        ## Summary

        - Done

        ## Raw Transcript

        hello from muesli
        """)
    }

    @Test("transcribe json payload follows CLI envelope")
    func transcribeJSONPayloadUsesEnvelope() throws {
        let payload = TranscribeJSONPayload(
            MuesliAudioTranscriptionResult(
                title: "Demo",
                transcript: "hello from muesli",
                summary: "## Summary\n\n- Done",
                durationSeconds: 4,
                wordCount: 3,
                model: .parakeetV2,
                warnings: ["summary warning"],
                savedMeetingID: 12
            )
        )
        let envelope = SuccessEnvelope(
            command: "muesli-cli transcribe",
            data: payload,
            meta: MetaBody(schemaVersion: 1, generatedAt: "2026-07-08T00:00:00Z", dbPath: "/tmp/muesli.db", warnings: ["summary warning"])
        )
        let data = try encodedJSON(envelope)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(json["ok"] as? Bool == true)
        #expect(json["command"] as? String == "muesli-cli transcribe")
        let payloadData = try #require(json["data"] as? [String: Any])
        #expect(payloadData["transcript"] as? String == "hello from muesli")
        #expect(payloadData["model"] as? String == "parakeet-v2")
        #expect(payloadData["savedMeetingID"] as? Int == 12)
        #expect(payloadData["summary"] as? String == "## Summary\n\n- Done")

        let nilPayload = TranscribeJSONPayload(
            MuesliAudioTranscriptionResult(
                title: "No Summary",
                transcript: "raw only",
                summary: nil,
                durationSeconds: 2,
                wordCount: 2,
                model: .parakeetV3,
                warnings: [],
                savedMeetingID: nil
            )
        )
        let nilData = try encodedJSON(nilPayload)
        let nilJSON = try #require(JSONSerialization.jsonObject(with: nilData) as? [String: Any])
        #expect(nilJSON.keys.contains("summary"))
        #expect(nilJSON["summary"] is NSNull)
        #expect(nilJSON.keys.contains("savedMeetingID"))
        #expect(nilJSON["savedMeetingID"] is NSNull)
    }

    @Test("transcribe summary failure keeps transcript with warning")
    func transcribeSummaryFailureKeepsTranscript() async throws {
        let fixture = try TranscribeFixture()
        let pipeline = MuesliAudioTranscriptionPipeline(
            audioPreparer: FakeAudioPreparer(wavURL: fixture.wavURL, durationSeconds: 3),
            transcriber: FakeTranscriber(text: "important transcript"),
            summarizer: FailingSummarizer(),
            dataChangePoster: {}
        )

        let result = try await pipeline.run(
            request: MuesliAudioTranscriptionRequest(
                sourceURL: fixture.sourceURL,
                model: .parakeetV3,
                title: "Failure Demo",
                summarize: true,
                saveMeeting: false
            ),
            context: fixture.context
        )

        #expect(result.transcript == "important transcript")
        #expect(result.summary == nil)
        #expect(result.warnings.count == 1)
        #expect(result.warnings[0].contains("Summary failed"))
    }

    @Test("transcribe save meeting inserts audio import and posts data change")
    func transcribeSaveMeetingInsertsAudioImport() async throws {
        let fixture = try TranscribeFixture()
        var posted = 0
        let pipeline = MuesliAudioTranscriptionPipeline(
            audioPreparer: FakeAudioPreparer(wavURL: fixture.wavURL, durationSeconds: 5),
            transcriber: FakeTranscriber(text: "save this imported meeting"),
            summarizer: SuccessfulSummarizer(notes: "## Summary\n\n- Saved"),
            dataChangePoster: { posted += 1 }
        )

        let result = try await pipeline.run(
            request: MuesliAudioTranscriptionRequest(
                sourceURL: fixture.sourceURL,
                model: .parakeetV3,
                title: "Saved Import",
                summarize: true,
                saveMeeting: true
            ),
            context: fixture.context
        )

        let id = try #require(result.savedMeetingID)
        let meeting = try #require(try fixture.context.store.meeting(id: id))
        #expect(meeting.title == "Saved Import")
        #expect(meeting.rawTranscript == "save this imported meeting")
        #expect(meeting.formattedNotes == "## Summary\n\n- Saved")
        #expect(meeting.source == .audioImport)
        let savedRecordingPath = try #require(meeting.savedRecordingPath)
        #expect(FileManager.default.fileExists(atPath: savedRecordingPath))
        #expect(URL(fileURLWithPath: savedRecordingPath).pathExtension == fixture.sourceURL.pathExtension)
        #expect(posted == 1)
    }

    @Test("transcribe output writes file content")
    func transcribeOutputWritesFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-cli-output-\(UUID().uuidString)", isDirectory: true)
        let outputURL = directory.appendingPathComponent("transcript.txt")
        try writeOutput("plain transcript\n", to: outputURL)

        #expect(try String(contentsOf: outputURL, encoding: .utf8) == "plain transcript\n")
    }

    @Test("nemotron35 CLI helper flushes one chunk of trailing silence before finish")
    func nemotron35CLIFlushesTrailingSilence() async throws {
        let probe = NemotronCLIProbe()
        let speech = Array(repeating: Float(0.25), count: 16_000)
        let transcript = try await Nemotron35CLITranscriber.transcribeSamples(
            speech,
            chunkSampleCount: Nemotron35CLITranscriber.trailingSilenceSampleCount,
            process: { samples in
                await probe.recordProcess(samples)
                return ""
            },
            finish: {
                await probe.recordFinish()
                return "final word"
            },
            reset: {
                await probe.recordReset()
            }
        )

        #expect(transcript == "final word")
        let processedChunks = await probe.processedChunks
        #expect(processedChunks.count == 2)
        #expect(processedChunks[0] == speech)
        #expect(processedChunks[1] == Array(repeating: Float(0), count: 35_840))
        #expect(await probe.finishCalls == 1)
        #expect(await probe.resetCalls == 1)

        await probe.clear()
        let empty = try await Nemotron35CLITranscriber.transcribeSamples(
            [],
            chunkSampleCount: Nemotron35CLITranscriber.trailingSilenceSampleCount,
            process: { samples in
                await probe.recordProcess(samples)
                return ""
            },
            finish: {
                await probe.recordFinish()
                return "unexpected"
            },
            reset: {
                await probe.recordReset()
            }
        )
        #expect(empty.isEmpty)
        #expect(await probe.processedChunks.isEmpty)
        #expect(await probe.finishCalls == 0)
        #expect(await probe.resetCalls == 0)
    }
}

private struct TranscribeFixture {
    let directory: URL
    let sourceURL: URL
    let wavURL: URL
    let context: CLIContext

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-cli-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        sourceURL = directory.appendingPathComponent("recording.wav")
        wavURL = directory.appendingPathComponent("prepared.wav")
        let samples = Array(repeating: Float(0.1), count: 16_000)
        try CLIWavWriter.writeWAV(samples: samples, to: sourceURL)
        try CLIWavWriter.writeWAV(samples: samples, to: wavURL)
        context = CLIContext(
            dbPath: directory.appendingPathComponent("muesli.db").path,
            supportDir: directory.path
        )
    }
}

private struct FakeAudioPreparer: AudioPreparing {
    let wavURL: URL
    let durationSeconds: Double

    func prepareAudio(sourceURL: URL) async throws -> PreparedAudioFile {
        PreparedAudioFile(wavURL: wavURL, durationSeconds: durationSeconds, deleteWhenDone: false)
    }
}

private struct FakeTranscriber: AudioTranscribing {
    let text: String

    func transcribe(wavURL: URL, model: TranscribeModel, language: TranscribeLanguage? = nil, progress: @escaping (String) -> Void) async throws -> HeadlessTranscription {
        progress("fake")
        return HeadlessTranscription(text: text, durationSeconds: nil)
    }
}

private struct FailingTranscriber: AudioTranscribing {
    func transcribe(wavURL: URL, model: TranscribeModel, language: TranscribeLanguage? = nil, progress: @escaping (String) -> Void) async throws -> HeadlessTranscription {
        throw CLIError.invalidInput("Transcription should not run when dictionary validation fails.")
    }
}

private struct SuccessfulSummarizer: MeetingSummarizing {
    let notes: String

    func summarize(transcript: String, title: String, supportDirectory: URL) async throws -> String {
        notes
    }
}

private struct FailingSummarizer: MeetingSummarizing {
    func summarize(transcript: String, title: String, supportDirectory: URL) async throws -> String {
        throw CLISummaryError.unavailable("summary backend unavailable")
    }
}

private actor NativeReplayProbe {
    private(set) var urls: [URL] = []
    func record(_ url: URL) -> Int {
        urls.append(url)
        return urls.count
    }
}

private actor NemotronCLIProbe {
    private(set) var processedChunks: [[Float]] = []
    private(set) var finishCalls = 0
    private(set) var resetCalls = 0

    func recordProcess(_ samples: [Float]) {
        processedChunks.append(samples)
    }

    func recordFinish() {
        finishCalls += 1
    }

    func recordReset() {
        resetCalls += 1
    }

    func clear() {
        processedChunks.removeAll()
        finishCalls = 0
        resetCalls = 0
    }
}

private actor LanguageSpyTranscriber: AudioTranscribing {
    var lastLanguage: TranscribeLanguage?
    func transcribe(wavURL: URL, model: TranscribeModel, language: TranscribeLanguage? = nil, progress: @escaping (String) -> Void) async throws -> HeadlessTranscription {
        lastLanguage = language
        return HeadlessTranscription(text: "unused", durationSeconds: nil)
    }
}
