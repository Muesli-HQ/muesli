import ArgumentParser
import AVFoundation
import FluidAudio
import Foundation
import MuesliCore
import MuesliNativeApp
import WhisperKit

enum TranscribeOutputFormat: String, CaseIterable, ExpressibleByArgument {
    case text
    case json
    case markdown
}

enum TranscribeLanguage: String, CaseIterable, ExpressibleByArgument, Sendable {
    case chinese = "zh"
    case chineseTraditional = "zh-TW"
}

enum TranscribeModel: String, CaseIterable, ExpressibleByArgument, Encodable {
    case muesliPro = "muesli-pro"
    case muesliLite = "muesli-lite"
    case parakeetV3 = "parakeet-v3"
    case parakeetV2 = "parakeet-v2"
    case parakeetRedux = "parakeet-redux"
    case phonon25 = "phonon-2.5"
    case parakeetUnified = "parakeet-unified"
    case parakeetEou320ms = "parakeet-eou-320ms"
    case senseVoice = "sensevoice"
    case qwen3Asr = "qwen3-asr"
    case nemotron35 = "nemotron35"
    case fluidSpeechPro = "fluid-speech-pro"
    case nemotronUnified = "nemotron-unified"
    case nemotronLite = "nemotron-3.5-transcribe-lite"
    case barkClean = "bark-3.0-clean"
    case canary = "canary-1b-v2"
    case lfmAudio = "lfm3-audio-2b"
    case appleSpeech = "apple-speech"
    case tinyASR = "tinyasr"
    case medASR = "medasr"
    case cohere = "cohere-transcribe"
    case cohereNano = "cohere-transcribe-nano"
    case bodhanCore = "bodhan-core"
    case bodhanFlex = "bodhan-flex"
    case bodhanCoreInt8 = "bodhan-core-int8"
    case bodhanFlexInt8 = "bodhan-flex-int8"
    case gemma4E2B = "gemma4-e2b"
    case gemma4E4B = "gemma4-e4b"
    case whisperTiny = "whisper-tiny"
    case whisperTinyEnglish = "whisper-tiny-english"
    case whisperSmall = "whisper-small"
    case whisperSmallEnglish = "whisper-small-english"
    case whisperMediumEnglish = "whisper-medium-english"
    case whisperLargeTurbo = "whisper-large-turbo"
    case geminiTranscribe1 = "gemini-transcribe-1"
    case gemini35Transcribe = "gemini-3.5-transcribe"
    case geminiHelium = "gemini-helium"
    case gemini35FlashLite = "gemini-3.5-flash-lite"
    case openAILiveTranscribe = "gpt-live-transcribe"
    case openAITranscribe = "gpt-transcribe"
    case openRouter = "openrouter"

    var hostedProvider: HostedFileTranscriptionProvider? {
        switch self {
        case .geminiTranscribe1, .gemini35Transcribe, .geminiHelium, .gemini35FlashLite:
            return .gemini
        case .openAILiveTranscribe, .openAITranscribe:
            return .openAI
        case .openRouter:
            return .openRouter
        default:
            return nil
        }
    }

    var isHosted: Bool { hostedProvider != nil }

    var supportsChineseLanguage: Bool {
        switch self {
        case .appleSpeech, .cohere, .cohereNano, .qwen3Asr, .nemotron35, .whisperTiny, .whisperSmall, .whisperLargeTurbo: return true
        default: return false
        }
    }

    /// `nil` for models that don't go through `FluidAudioCLITranscriber`'s
    /// batch `AsrManager` path (streaming, or a different FluidAudio manager).
    var asrModelVersion: AsrModelVersion? {
        switch self {
        case .parakeetV3, .phonon25: return .v3
        case .parakeetV2: return .v2
        case .parakeetRedux: return .redux
        case .muesliPro, .muesliLite,
             .fluidSpeechPro, .nemotronUnified, .nemotronLite, .barkClean, .canary, .lfmAudio,
             .appleSpeech, .tinyASR, .medASR, .cohere, .cohereNano, .bodhanCore, .bodhanFlex, .bodhanCoreInt8, .bodhanFlexInt8, .gemma4E2B, .gemma4E4B,
             .parakeetUnified, .parakeetEou320ms, .senseVoice, .qwen3Asr, .nemotron35,
             .whisperTiny, .whisperTinyEnglish,
             .whisperSmall, .whisperSmallEnglish, .whisperMediumEnglish,
             .whisperLargeTurbo,
             .geminiTranscribe1, .gemini35Transcribe, .geminiHelium, .gemini35FlashLite,
             .openAILiveTranscribe, .openAITranscribe, .openRouter:
            return nil
        }
    }

    /// WhisperKit's model identifiers, shared with the app's Whisper backend.
    var whisperKitModelName: String? {
        switch self {
        case .whisperTiny: return "tiny"
        case .whisperTinyEnglish: return "tiny.en"
        case .whisperSmall: return "small"
        case .whisperSmallEnglish: return "small.en"
        case .whisperMediumEnglish: return "medium.en"
        case .whisperLargeTurbo: return "large-v3-v20240930_626MB"
        case .muesliPro, .muesliLite,
             .fluidSpeechPro, .nemotronUnified, .nemotronLite, .barkClean, .canary, .lfmAudio,
             .appleSpeech, .tinyASR, .medASR, .cohere, .cohereNano, .bodhanCore, .bodhanFlex, .bodhanCoreInt8, .bodhanFlexInt8, .gemma4E2B, .gemma4E4B,
             .parakeetV3, .parakeetV2, .parakeetRedux, .phonon25, .parakeetUnified, .parakeetEou320ms, .senseVoice, .qwen3Asr, .nemotron35,
             .geminiTranscribe1, .gemini35Transcribe, .geminiHelium, .gemini35FlashLite,
             .openAILiveTranscribe, .openAITranscribe, .openRouter:
            return nil
        }
    }

    var nativeModel: NativeFileTranscriptionModel? {
        NativeFileTranscriptionModel(rawValue: rawValue)
    }

    static var modelHelp: String {
        "Transcription model: " + allCases.map(\.rawValue).joined(separator: ", ") + "."
    }
}

struct TranscribeJSONPayload: Encodable {
    let transcript: String
    let summary: String?
    let durationSeconds: Double
    let wordCount: Int
    let model: String
    let warnings: [String]
    let savedMeetingID: Int64?
    let title: String

    enum CodingKeys: String, CodingKey {
        case transcript
        case summary
        case durationSeconds
        case wordCount
        case model
        case warnings
        case savedMeetingID
        case title
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(transcript, forKey: .transcript)
        if let summary {
            try container.encode(summary, forKey: .summary)
        } else {
            try container.encodeNil(forKey: .summary)
        }
        try container.encode(durationSeconds, forKey: .durationSeconds)
        try container.encode(wordCount, forKey: .wordCount)
        try container.encode(model, forKey: .model)
        try container.encode(warnings, forKey: .warnings)
        if let savedMeetingID {
            try container.encode(savedMeetingID, forKey: .savedMeetingID)
        } else {
            try container.encodeNil(forKey: .savedMeetingID)
        }
        try container.encode(title, forKey: .title)
    }
}

struct TranscribeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "transcribe",
        abstract: "Transcribe a local audio file with muesli's local or hosted ASR models."
    )

    @OptionGroup var global: GlobalOptions
    @Argument(help: "Audio file to transcribe. Supported extensions: mp3, mp4, m4a, wav.")
    var file: String
    @Option(name: .long, help: "Output format: text, json, or markdown.")
    var format: TranscribeOutputFormat = .text
    @Option(name: .long, help: ArgumentHelp(TranscribeModel.modelHelp))
    var model: TranscribeModel = .parakeetUnified
    @Option(name: .long, help: "OpenRouter model ID when using --model openrouter (for example openai/gpt-audio-mini). Defaults to the saved OpenRouter dictation model.")
    var openrouterModel: String?
    @Option(name: .long, help: "Chinese output: zh (Chinese) or zh-TW (Traditional). Supported by Apple Speech, Cohere, multilingual Whisper, Qwen3-ASR and Nemotron 3.5. Omit for automatic detection.")
    var language: TranscribeLanguage?
    @Option(name: .long, help: "Canary source and target language codes, for example cs-en. Defaults to en-en.")
    var canaryPair: String?
    @Option(name: .long, help: "TinyASR regional pack ID (for example en-ru-uk, hi-mr-ur, zh, ja). Defaults to en-ru-uk.")
    var tinyasrPack: String?
    @Option(name: .long, help: "TinyASR language/script code within the selected pack, or auto. Defaults to auto.")
    var tinyasrLanguage: String?
    @Flag(name: .long, help: "Add speaker labels with Nemotron 3.5 Transcribe Lite.")
    var diarize = false
    @Flag(name: .long, help: "Generate meeting notes using the configured muesli summary backend when available.")
    var summarize = false
    @Flag(name: .long, help: "Save the transcript as an imported muesli meeting.")
    var saveMeeting = false
    @Option(name: .long, help: "Optional title override for saved meetings and markdown output.")
    var title: String?
    @Option(name: .long, help: "Write command output to a file instead of stdout.")
    var output: String?
    @Option(name: .long, help: "Path to a dictionary JSON array or an app config containing custom_words. Entries can be vocabulary words or spoken shortcuts.")
    var dictionary: String?

    mutating func validate() throws {
        if let openrouterModel {
            let trimmed = openrouterModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if model != .openRouter || trimmed.isEmpty {
                throw ValidationError("--openrouter-model requires --model openrouter and a non-empty OpenRouter model ID.")
            }
        }
        if let canaryPair, model != .canary || !NativeFileTranscriptionModel.supportsCanaryPair(canaryPair) {
            throw ValidationError("--canary-pair requires the Canary model and a supported language pair such as cs-en.")
        }
        if let tinyasrPack, model != .tinyASR || !NativeFileTranscriptionModel.supportsTinyASRPack(tinyasrPack) {
            throw ValidationError("--tinyasr-pack requires --model tinyasr and a valid TinyASR pack ID such as en-ru-uk.")
        }
        if let tinyasrLanguage, model != .tinyASR || !NativeFileTranscriptionModel.supportsTinyASRLanguage(tinyasrLanguage, inPack: tinyasrPack) {
            throw ValidationError("--tinyasr-language requires --model tinyasr and a language code supported by the selected pack (or auto).")
        }
        if diarize && model != .nemotronLite {
            throw ValidationError("--diarize requires --model nemotron-3.5-transcribe-lite.")
        }
        if language != nil && !model.supportsChineseLanguage {
            throw ValidationError("--language requires apple-speech, cohere-transcribe, multilingual Whisper, qwen3-asr, or nemotron35.")
        }
        let url = URL(fileURLWithPath: file)
        guard MuesliAudioFilePreparer.isSupportedFileURL(url) else {
            throw ValidationError("Unsupported audio file extension. Supported extensions: mp3, mp4, m4a, wav.")
        }
    }

    func run() async throws {
        let context = CLIContext(options: global)
        let sourceURL = URL(fileURLWithPath: file).standardizedFileURL
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw CLIError.notFound("Audio file does not exist: \(sourceURL.path)", fix: "Pass a local .mp3, .mp4, .m4a, or .wav file path.")
        }

        let native = NativeModelsCLITranscriber(
            canaryPair: canaryPair ?? "en-en",
            diarize: diarize,
            tinyASRPack: tinyasrPack,
            tinyASRLanguage: tinyasrLanguage
        )
        let hosted = HostedCLITranscriber(
            supportDirectory: context.supportDirectory,
            openRouterModelOverride: openrouterModel
        )
        let pipeline = MuesliAudioTranscriptionPipeline(
            transcriber: RoutingAudioTranscriber(native: native, hosted: hosted)
        )
        let result = try await pipeline.run(
            request: MuesliAudioTranscriptionRequest(
                sourceURL: sourceURL,
                model: model,
                title: title,
                summarize: summarize,
                saveMeeting: saveMeeting,
                dictionaryURL: dictionary.map { URL(fileURLWithPath: $0) },
                language: language
            ),
            context: context
        )

        let outputText: String
        switch format {
        case .text:
            outputText = result.textOutput
        case .markdown:
            outputText = result.markdownOutput + "\n"
        case .json:
            let payload = TranscribeJSONPayload(result)
            let envelope = SuccessEnvelope(
                command: "muesli-cli transcribe",
                data: payload,
                meta: MetaBody(
                    schemaVersion: 1,
                    generatedAt: timestampString(),
                    dbPath: context.databaseURL.path,
                    warnings: result.warnings
                )
            )
            outputText = String(decoding: try encodedJSON(envelope), as: UTF8.self)
        }

        if let output {
            try writeOutput(outputText, to: URL(fileURLWithPath: output))
        } else {
            FileHandle.standardOutput.write(Data(outputText.utf8))
        }
    }
}

extension TranscribeJSONPayload {
    init(_ result: MuesliAudioTranscriptionResult) {
        self.init(
            transcript: result.transcript,
            summary: result.summary,
            durationSeconds: result.durationSeconds,
            wordCount: result.wordCount,
            model: result.model.rawValue,
            warnings: result.warnings,
            savedMeetingID: result.savedMeetingID,
            title: result.title
        )
    }
}

func encodedJSON<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    var data = try encoder.encode(value)
    data.append(Data("\n".utf8))
    return data
}

func writeOutput(_ text: String, to url: URL) throws {
    let directory = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url, options: .atomic)
}

struct MuesliAudioTranscriptionRequest {
    let sourceURL: URL
    let model: TranscribeModel
    let title: String?
    let summarize: Bool
    let saveMeeting: Bool
    /// Path to a JSON array of `CustomWord`-shaped entries. When set, applied to the
    /// transcript via `CustomWordMatcher.apply` after transcription — the same dictionary
    /// correction step Muesli applies to dictations, so this measures "what if the
    /// dictionary were enabled" against exactly the shipped implementation.
    var dictionaryURL: URL? = nil
    var language: TranscribeLanguage? = nil
}

struct MuesliAudioTranscriptionResult {
    let title: String
    let transcript: String
    let summary: String?
    let durationSeconds: Double
    let wordCount: Int
    let model: TranscribeModel
    let warnings: [String]
    let savedMeetingID: Int64?

    var textOutput: String {
        transcript + "\n"
    }

    var markdownOutput: String {
        var sections = ["# \(title)"]
        if let summary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append(summary)
        }
        sections.append("## Raw Transcript\n\n\(transcript)")
        return sections.joined(separator: "\n\n")
    }
}

struct PreparedAudioFile {
    let wavURL: URL
    let durationSeconds: Double
    let deleteWhenDone: Bool
}

protocol AudioPreparing {
    func prepareAudio(sourceURL: URL) async throws -> PreparedAudioFile
}

protocol AudioTranscribing {
    func transcribe(wavURL: URL, model: TranscribeModel, language: TranscribeLanguage?, progress: @escaping (String) -> Void) async throws -> HeadlessTranscription
}

extension AudioTranscribing {
    func transcribe(wavURL: URL, model: TranscribeModel, progress: @escaping (String) -> Void) async throws -> HeadlessTranscription {
        try await transcribe(wavURL: wavURL, model: model, language: nil, progress: progress)
    }
}

protocol MeetingSummarizing {
    func summarize(transcript: String, title: String, supportDirectory: URL) async throws -> String
}

struct HeadlessTranscription {
    let text: String
    let durationSeconds: Double?
}

struct MuesliAudioTranscriptionPipeline {
    var audioPreparer: AudioPreparing
    var transcriber: AudioTranscribing
    var summarizer: MeetingSummarizing
    var dataChangePoster: () -> Void

    init(
        audioPreparer: AudioPreparing = MuesliAudioFilePreparer(),
        transcriber: AudioTranscribing = RoutingAudioTranscriber(),
        summarizer: MeetingSummarizing = ConfiguredCLIMeetingSummarizer(),
        dataChangePoster: @escaping () -> Void = MuesliNotifications.postDataDidChange
    ) {
        self.audioPreparer = audioPreparer
        self.transcriber = transcriber
        self.summarizer = summarizer
        self.dataChangePoster = dataChangePoster
    }

    func run(request: MuesliAudioTranscriptionRequest, context: CLIContext) async throws -> MuesliAudioTranscriptionResult {
        guard request.language == nil || request.model.supportsChineseLanguage else {
            throw CLIError.invalidInput("This model does not support --language.", fix: "Choose multilingual Whisper, qwen3-asr, or nemotron35.")
        }
        let customWords: [CustomWord]?
        if let dictionaryURL = request.dictionaryURL {
            customWords = try Self.loadCustomWords(from: dictionaryURL)
        } else {
            customWords = nil
        }

        fputs("[muesli-cli] preparing audio...\n", stderr)
        let prepared = try await audioPreparer.prepareAudio(sourceURL: request.sourceURL)
        defer {
            if prepared.deleteWhenDone {
                try? FileManager.default.removeItem(at: prepared.wavURL)
            }
        }

        if request.model.isHosted {
            fputs("[muesli-cli] transcribing with \(request.model.rawValue)...\n", stderr)
        } else {
            fputs("[muesli-cli] loading \(request.model.rawValue) and transcribing...\n", stderr)
        }
        let transcription = try await transcriber.transcribe(
            wavURL: prepared.wavURL,
            model: request.model,
            language: request.language,
            progress: { message in
                fputs("[muesli-cli] \(message)\n", stderr)
            }
        )
        var transcript = TranscriptionEngineArtifactsFilter.cleanRecognitionArtifacts(transcription.text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.hasMeaningfulSpeech(transcript) else {
            throw CLIError.invalidInput("No speech was transcribed from the selected audio file.", fix: "Check that the file contains audible speech and try again.")
        }
        if let customWords {
            transcript = CustomWordMatcher.apply(text: transcript, customWords: customWords)
            transcript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.hasMeaningfulSpeech(transcript) else {
                throw CLIError.invalidInput("No speech remains after applying the selected dictionary.", fix: "Remove dictionary entries that replace all recognized speech with empty text.")
            }
        }

        if request.model != .appleSpeech {
            transcript = ChineseTranscriptionOutput.apply(transcript, language: request.language?.rawValue)
        }

        var warnings: [String] = []
        let title = resolvedTitle(override: request.title, sourceURL: request.sourceURL)
        let duration = transcription.durationSeconds ?? prepared.durationSeconds
        let wordCount = DictationStore.countWords(in: transcript)

        let summary: String?
        if request.summarize {
            do {
                summary = try await summarizer.summarize(transcript: transcript, title: title, supportDirectory: context.supportDirectory)
            } catch {
                let message = "Summary failed: \(error.localizedDescription)"
                warnings.append(message)
                fputs("[muesli-cli] \(message)\n", stderr)
                summary = nil
            }
        } else {
            summary = nil
        }

        let savedMeetingID: Int64?
        if request.saveMeeting {
            try context.store.migrateIfNeeded()
            let savedRecordingPath: String?
            do {
                savedRecordingPath = try persistRecording(sourceURL: request.sourceURL, title: title, supportDirectory: context.supportDirectory)
            } catch {
                let message = "Saving audio copy failed: \(error.localizedDescription)"
                warnings.append(message)
                fputs("[muesli-cli] \(message)\n", stderr)
                savedRecordingPath = nil
            }
            let now = Date()
            let notes = summary ?? Self.rawTranscriptNotes(transcript: transcript, title: title, summaryRequested: request.summarize, warnings: warnings)
            savedMeetingID = try context.store.insertMeeting(
                title: title,
                calendarEventID: nil,
                startTime: now.addingTimeInterval(-max(duration, 0)),
                endTime: now,
                rawTranscript: transcript,
                formattedNotes: notes,
                micAudioPath: nil,
                systemAudioPath: nil,
                savedRecordingPath: savedRecordingPath,
                selectedTemplateID: "cli-audio-import",
                selectedTemplateName: "CLI Audio Import",
                selectedTemplateKind: .custom,
                selectedTemplatePrompt: nil,
                source: .audioImport
            )
            dataChangePoster()
        } else {
            savedMeetingID = nil
        }

        return MuesliAudioTranscriptionResult(
            title: title,
            transcript: transcript,
            summary: summary,
            durationSeconds: duration,
            wordCount: wordCount,
            model: request.model,
            warnings: warnings,
            savedMeetingID: savedMeetingID
        )
    }

    private static func hasMeaningfulSpeech(_ transcript: String) -> Bool {
        transcript.rangeOfCharacter(from: .alphanumerics) != nil
    }

    static func rawTranscriptNotes(transcript: String, title: String, summaryRequested: Bool, warnings: [String]) -> String {
        var sections: [String] = []
        if summaryRequested {
            sections.append("## Summary unavailable")
            if warnings.isEmpty {
                sections.append("muesli could not generate structured notes from the configured summary backend.")
            } else {
                sections.append(warnings.joined(separator: "\n"))
            }
        } else {
            sections.append("## Summary")
            sections.append("No generated summary was requested.")
        }
        sections.append("## Raw Transcript\n\n\(transcript)")
        return sections.joined(separator: "\n\n")
    }

    /// Loads `--dictionary`'s JSON file: either a plain array of `CustomWord`-shaped
    /// objects, or an object with a `custom_words` key (so a real `config.json`'s
    /// dictionary can be pointed at directly).
    static func loadCustomWords(from url: URL) throws -> [CustomWord] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CLIError.notFound("Dictionary file does not exist: \(url.path)", fix: "Pass a JSON array of dictionary entries with a word field.")
        }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw CLIError.invalidInput(
                "Could not read dictionary file \(url.path): \(error.localizedDescription)",
                fix: "Check that the path is a readable file and pass a JSON array of dictionary entries with a word field."
            )
        }
        do {
            return try CustomWordDictionaryCodec.decode(data)
        } catch {
            throw CLIError.invalidInput(
                "Could not parse \(url.path) as a dictionary.",
                fix: "Provide a JSON array of dictionary entries, optionally wrapped in a custom_words object."
            )
        }
    }

    private func resolvedTitle(override: String?, sourceURL: URL) -> String {
        let trimmed = override?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty { return trimmed }
        let stem = sourceURL.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return stem.isEmpty ? "Imported Audio" : stem
    }

    private func persistRecording(sourceURL: URL, title: String, supportDirectory: URL) throws -> String {
        let recordingsDirectory = supportDirectory.appendingPathComponent("meeting-recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        let fileExtension = sourceURL.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "wav"
            : sourceURL.pathExtension.lowercased()
        let filename = "\(formatter.string(from: Date()))_\(safeFilenameComponent(title))_\(UUID().uuidString.prefix(8)).\(fileExtension)"
        let destinationURL = recordingsDirectory.appendingPathComponent(filename)
        try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
        return destinationURL.path
    }

    private func safeFilenameComponent(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(.whitespaces).union(CharacterSet(charactersIn: "-_"))
        let scalars = value.unicodeScalars.map { scalar in
            allowed.contains(scalar) ? Character(scalar) : "-"
        }
        let collapsed = String(scalars)
            .split(whereSeparator: { $0.isWhitespace || $0 == "-" })
            .joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_ "))
        return collapsed.isEmpty ? "Imported-Audio" : String(collapsed.prefix(80))
    }
}

struct MuesliAudioFilePreparer: AudioPreparing {
    static let supportedExtensions: Set<String> = ["m4a", "mp4", "wav", "mp3"]

    static func isSupportedFileURL(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    enum PreparationError: Error, LocalizedError {
        case unsupportedFormat
        case conversionFailed(String)
        case noAudioTracks
        case readError(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedFormat:
                return "This audio file format is not supported."
            case .conversionFailed(let detail):
                return "Could not convert the audio file. \(detail)"
            case .noAudioTracks:
                return "The selected file does not contain any audio tracks."
            case .readError(let detail):
                return "Could not read the audio file. \(detail)"
            }
        }
    }

    func prepareAudio(sourceURL: URL) async throws -> PreparedAudioFile {
        guard Self.isSupportedFileURL(sourceURL) else {
            throw PreparationError.unsupportedFormat
        }
        try Task.checkCancellation()

        if let compatible = try compatibleWAVInfo(sourceURL: sourceURL) {
            let outputURL = try temporaryWAVURL()
            try FileManager.default.copyItem(at: sourceURL, to: outputURL)
            return PreparedAudioFile(wavURL: outputURL, durationSeconds: compatible.duration, deleteWhenDone: true)
        }

        let duration = try await audioDuration(sourceURL: sourceURL)
        try Task.checkCancellation()

        let decoded = try await decodeAssetReaderToTemporaryWAV(sourceURL: sourceURL)
        guard decoded.sampleCount > 0 else {
            try? FileManager.default.removeItem(at: decoded.wavURL)
            throw PreparationError.noAudioTracks
        }
        let resolvedDuration = duration ?? Double(decoded.sampleCount) / Double(CLIWavWriter.sampleRate)
        guard resolvedDuration > 0, resolvedDuration.isFinite else {
            try? FileManager.default.removeItem(at: decoded.wavURL)
            throw PreparationError.readError("Invalid audio duration.")
        }
        return PreparedAudioFile(wavURL: decoded.wavURL, durationSeconds: resolvedDuration, deleteWhenDone: true)
    }

    private struct CompatibleWAVInfo {
        let duration: TimeInterval
    }

    private func compatibleWAVInfo(sourceURL: URL) throws -> CompatibleWAVInfo? {
        guard sourceURL.pathExtension.lowercased() == "wav" else { return nil }
        let file = try AVAudioFile(forReading: sourceURL)
        let format = file.fileFormat
        guard format.sampleRate == Double(CLIWavWriter.sampleRate),
              format.channelCount == UInt32(CLIWavWriter.channels),
              format.commonFormat == .pcmFormatInt16 else {
            return nil
        }
        let duration = Double(file.length) / format.sampleRate
        guard duration > 0, duration.isFinite else {
            throw PreparationError.readError("Invalid audio duration.")
        }
        return CompatibleWAVInfo(duration: duration)
    }

    private func temporaryWAVURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-cli-import", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("import_\(UUID().uuidString).wav")
    }

    private func audioDuration(sourceURL: URL) async throws -> TimeInterval? {
        let asset = AVURLAsset(url: sourceURL)
        let tracks = try await asset.load(.tracks)
        guard tracks.contains(where: { $0.mediaType == .audio }) else {
            throw PreparationError.noAudioTracks
        }
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        return duration > 0 && duration.isFinite ? duration : nil
    }

    private func decodeAssetReaderToTemporaryWAV(sourceURL: URL) async throws -> (wavURL: URL, sampleCount: Int) {
        let asset = AVURLAsset(url: sourceURL)
        let tracks = try await asset.load(.tracks)
        guard let audioTrack = tracks.first(where: { $0.mediaType == .audio }) else {
            throw PreparationError.noAudioTracks
        }

        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw PreparationError.conversionFailed("Could not read audio samples from the selected file.")
        }
        reader.add(output)

        guard reader.startReading() else {
            throw PreparationError.readError(reader.error?.localizedDescription ?? "Unknown read error")
        }

        let converter = AudioConverter()
        let wavURL = try CLIWavWriter.temporaryWAVURL(directoryName: "muesli-cli-import")
        do {
            let sampleCount = try CLIWavWriter.writeWAV(to: wavURL) { handle in
                var totalSamples = 0
                while reader.status == .reading {
                    try Task.checkCancellation()
                    guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
                    let chunk = try converter.resampleSampleBuffer(sampleBuffer)
                    totalSamples += try CLIWavWriter.append(samples: chunk, to: handle)
                }
                guard reader.status == .completed else {
                    throw PreparationError.readError(reader.error?.localizedDescription ?? "Read did not complete")
                }
                return totalSamples
            }
            return (wavURL, sampleCount)
        } catch {
            try? FileManager.default.removeItem(at: wavURL)
            throw error
        }
    }
}

/// Dispatches to a per-model-family transcriber. Kept as a thin router so each
/// transcriber stays focused on one inference shape (single-pass FluidAudio
/// `AsrManager` batch, chunked EOU streaming, or a different FluidAudio manager
/// entirely for SenseVoice/Qwen3).
struct RoutingAudioTranscriber: AudioTranscribing {
    var batch: AudioTranscribing = FluidAudioCLITranscriber()
    var parakeetUnified: AudioTranscribing = ParakeetUnifiedCLITranscriber()
    var streaming: AudioTranscribing = StreamingEouCLITranscriber()
    var senseVoice: AudioTranscribing = SenseVoiceCLITranscriber()
    var qwen3Asr: AudioTranscribing = Qwen3AsrCLITranscriber()
    var nemotron35: AudioTranscribing = Nemotron35CLITranscriber()
    var whisper: AudioTranscribing = WhisperCLITranscriber()
    var native: AudioTranscribing = NativeModelsCLITranscriber()
    var hosted: AudioTranscribing = HostedCLITranscriber()

    func transcribe(wavURL: URL, model: TranscribeModel, language: TranscribeLanguage? = nil, progress: @escaping (String) -> Void) async throws -> HeadlessTranscription {
        let transcriber: AudioTranscribing
        switch model {
        case .muesliPro, .muesliLite,
             .fluidSpeechPro, .nemotronUnified, .nemotronLite, .barkClean, .canary, .lfmAudio,
             .appleSpeech, .tinyASR, .medASR, .cohere, .cohereNano, .bodhanCore, .bodhanFlex, .bodhanCoreInt8, .bodhanFlexInt8, .gemma4E2B, .gemma4E4B:
            transcriber = native
        case .parakeetV3, .parakeetV2, .parakeetRedux, .phonon25: transcriber = batch
        case .parakeetUnified: transcriber = parakeetUnified
        case .parakeetEou320ms: transcriber = streaming
        case .senseVoice: transcriber = senseVoice
        case .qwen3Asr: transcriber = qwen3Asr
        case .nemotron35: transcriber = nemotron35
        case .whisperTiny, .whisperTinyEnglish,
             .whisperSmall, .whisperSmallEnglish, .whisperMediumEnglish,
             .whisperLargeTurbo:
            transcriber = whisper
        case .geminiTranscribe1, .gemini35Transcribe, .geminiHelium, .gemini35FlashLite,
             .openAILiveTranscribe, .openAITranscribe, .openRouter:
            transcriber = hosted
        }
        return try await transcriber.transcribe(wavURL: wavURL, model: model, language: language, progress: progress)
    }
}

/// Routes hosted transcription models (Gemini, OpenAI, OpenRouter) through the
/// app's shipping hosted clients using saved Keychain/config credentials or
/// environment overrides (`GEMINI_API_KEY`, `OPENAI_API_KEY`, `OPENROUTER_API_KEY`).
struct HostedCLITranscriber: AudioTranscribing {
    typealias ConfigLoader = (URL) -> CLISummaryConfig
    typealias FileTranscriber = (URL, HostedFileTranscriptionProvider, String, String) async throws -> String

    var supportDirectory: URL
    var openRouterModelOverride: String?
    var environment: [String: String]
    var loadConfig: ConfigLoader
    var transcribeFile: FileTranscriber

    init(
        supportDirectory: URL = MuesliPaths.defaultSupportDirectoryURL(),
        openRouterModelOverride: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        loadConfig: @escaping ConfigLoader = { CLISummaryConfig.load(from: $0) },
        transcribeFile: @escaping FileTranscriber = {
            try await HostedFileTranscriber.transcribe(wavURL: $0, provider: $1, apiKey: $2, model: $3)
        }
    ) {
        self.supportDirectory = supportDirectory
        self.openRouterModelOverride = openRouterModelOverride
        self.environment = environment
        self.loadConfig = loadConfig
        self.transcribeFile = transcribeFile
    }

    func transcribe(
        wavURL: URL,
        model: TranscribeModel,
        language: TranscribeLanguage? = nil,
        progress: @escaping (String) -> Void
    ) async throws -> HeadlessTranscription {
        guard let provider = model.hostedProvider else {
            throw CLIError.invalidInput("\(model.rawValue) is not a hosted transcription model.")
        }
        let config = loadConfig(supportDirectory)
        let apiKey = resolvedAPIKey(for: provider, config: config)
        guard !apiKey.isEmpty else {
            throw CLIError.invalidInput(
                "No \(provider.displayName) API key is configured.",
                fix: Self.missingKeyFix(for: provider)
            )
        }
        let resolvedModel = resolvedModelID(for: model, provider: provider, config: config)
        guard !resolvedModel.isEmpty else {
            throw CLIError.invalidInput(
                "No \(provider.displayName) transcription model is configured.",
                fix: Self.missingModelFix(for: provider)
            )
        }

        let start = CFAbsoluteTimeGetCurrent()
        progress("transcribing with \(provider.displayName) (\(resolvedModel))")
        let text: String
        do {
            text = try await transcribeFile(wavURL, provider, apiKey, resolvedModel)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as HostedFileTranscriptionError {
            switch error {
            case .missingAPIKey(let failedProvider):
                throw CLIError.invalidInput(
                    error.localizedDescription,
                    fix: Self.missingKeyFix(for: failedProvider)
                )
            case .missingModel(let failedProvider):
                throw CLIError.invalidInput(
                    error.localizedDescription,
                    fix: Self.missingModelFix(for: failedProvider)
                )
            default:
                throw CLIError.invalidInput(error.localizedDescription)
            }
        }
        progress("transcription complete in \(String(format: "%.2f", CFAbsoluteTimeGetCurrent() - start))s")
        return HeadlessTranscription(text: text, durationSeconds: nil)
    }

    private func resolvedAPIKey(for provider: HostedFileTranscriptionProvider, config: CLISummaryConfig) -> String {
        switch provider {
        case .gemini:
            return GeminiAPISettings.resolvedAPIKey(
                environmentValue: environment["GEMINI_API_KEY"],
                savedValue: config.geminiAPIKey
            )
        case .openAI:
            return OpenAIAPISettings.resolvedAPIKey(
                environmentValue: environment["OPENAI_API_KEY"],
                savedValue: config.openAIAPIKey
            )
        case .openRouter:
            let envKey = environment["OPENROUTER_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !envKey.isEmpty { return envKey }
            return config.openRouterAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func resolvedModelID(
        for model: TranscribeModel,
        provider: HostedFileTranscriptionProvider,
        config: CLISummaryConfig
    ) -> String {
        switch provider {
        case .gemini, .openAI:
            return model.rawValue
        case .openRouter:
            let override = openRouterModelOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !override.isEmpty { return override }
            return config.openRouterDictationModel.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func missingKeyFix(for provider: HostedFileTranscriptionProvider) -> String {
        switch provider {
        case .gemini:
            return "Set GEMINI_API_KEY or configure Gemini in Settings → Dictations."
        case .openAI:
            return "Set OPENAI_API_KEY or configure OpenAI in Settings → Dictations."
        case .openRouter:
            return "Set OPENROUTER_API_KEY or connect OpenRouter in Settings → Dictations."
        }
    }

    private static func missingModelFix(for provider: HostedFileTranscriptionProvider) -> String {
        switch provider {
        case .gemini:
            return "Pass a Gemini model with --model (for example --model gemini-transcribe-1)."
        case .openAI:
            return "Pass an OpenAI model with --model (for example --model gpt-live-transcribe)."
        case .openRouter:
            return "Pass --openrouter-model <provider/model> or choose an OpenRouter dictation model in Settings → Dictations."
        }
    }
}

/// Uses the app's shipping implementations rather than duplicating their model
/// downloads, Apple asset reservations, CoreML/MLX policy or bounded file replay.
struct NativeModelsCLITranscriber: AudioTranscribing {
    var transcribeFile: (URL, NativeFileTranscriptionModel, String?, @escaping (String) -> Void) async throws -> String

    init(canaryPair: String = "en-en", diarize: Bool = false, tinyASRPack: String? = nil, tinyASRLanguage: String? = nil) {
        transcribeFile = {
            try await NativeFileTranscriber.transcribe(wavURL: $0, model: $1, progress: $3,
                canaryPair: canaryPair, diarize: diarize, language: $2,
                tinyASRPack: tinyASRPack, tinyASRLanguage: tinyASRLanguage)
        }
    }

    init(transcribeFile: @escaping (URL, NativeFileTranscriptionModel, @escaping (String) -> Void) async throws -> String) {
        self.transcribeFile = { url, model, _, progress in try await transcribeFile(url, model, progress) }
    }

    func transcribe(wavURL: URL, model: TranscribeModel, language: TranscribeLanguage? = nil, progress: @escaping (String) -> Void) async throws -> HeadlessTranscription {
        guard let nativeModel = model.nativeModel else {
            throw CLIError.invalidInput("\(model.rawValue) is not an app-native transcription model.")
        }
        let text: String
        do {
            text = try await transcribeFile(wavURL, nativeModel, language?.rawValue, progress)
        } catch let error as MedASRLicenseError {
            throw CLIError.invalidInput(error.localizedDescription,
                fix: "Run muesli-cli model-terms medasr, then repeat with --accept.")
        } catch let error as NativeFileTranscriptionError {
            throw CLIError.invalidInput(error.localizedDescription,
                fix: "Choose a different --model, or use a compatible Mac and macOS version.")
        }
        // The pipeline retains the decoded source file's full duration.
        return HeadlessTranscription(text: text, durationSeconds: nil)
    }
}

actor FluidAudioCLITranscriber: AudioTranscribing {
    private var asrManager: AsrManager?
    private var loadedModel: TranscribeModel?

    func transcribe(wavURL: URL, model: TranscribeModel, language: TranscribeLanguage? = nil, progress: @escaping (String) -> Void) async throws -> HeadlessTranscription {
        try await load(model: model, progress: progress)
        guard let asrManager else {
            throw CLIError.invalidInput("FluidAudio model was not loaded.", fix: "Run the command again after the model finishes downloading.")
        }
        var decoderState = TdtDecoderState.make(decoderLayers: await asrManager.decoderLayerCount)
        let result = try await asrManager.transcribe(wavURL, decoderState: &decoderState)
        progress("transcription complete in \(String(format: "%.2f", result.processingTime))s")
        return HeadlessTranscription(
            text: result.text,
            durationSeconds: result.duration > 0 ? result.duration : nil
        )
    }

    private func load(model: TranscribeModel, progress: @escaping (String) -> Void) async throws {
        if loadedModel == model, asrManager != nil { return }
        guard let asrModelVersion = model.asrModelVersion else {
            throw CLIError.invalidInput(
                "\(model.rawValue) is a streaming model and cannot be loaded by the batch transcriber.",
                fix: "This indicates a routing bug in muesli-cli; please file an issue."
            )
        }
        progress("loading \(model.rawValue)")
        let plan: ManagedASRModelPlan
        switch model {
        case .parakeetV2: plan = ManagedASRModelPlans.parakeetV2()
        case .parakeetRedux: plan = ManagedASRModelPlans.parakeetRedux()
        case .phonon25: plan = ManagedASRModelPlans.phonon25()
        default: plan = ManagedASRModelPlans.parakeetV3()
        }
        if ParakeetRuntimePolicy.requiresMacOS15(for: plan.modelID), #unavailable(macOS 15) {
            throw CLIError.invalidInput("\(model.rawValue) requires macOS 15 or later.", fix: "Choose parakeet-v3 or parakeet-v2.")
        }
        let manager = try await ManagedASRModelDownloader.loadValidated(
            plan,
            progress: { fraction, message in
                progress(message ?? "model \(Int((fraction * 100).rounded()))%")
            }
        ) { modelDirectory in
            progress(ParakeetRuntimePolicy.preparingMessage(for: plan.modelID))
            let models: AsrModels
            if ParakeetRuntimePolicy.usesLocalComponents(for: plan.modelID) {
                models = try AsrModels.loadLocal(
                    from: modelDirectory, version: asrModelVersion,
                    encoderComputeUnits: ParakeetRuntimePolicy.encoderComputeUnits(for: plan.modelID)
                )
            } else {
                models = try await AsrModels.load(
                    from: modelDirectory, version: asrModelVersion,
                    encoderComputeUnits: ParakeetRuntimePolicy.encoderComputeUnits(for: plan.modelID)
                )
            }
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            return try await ParakeetRuntimePolicy.prepareLoadedModel(manager, for: plan.modelID) { candidate, samples in
                var state = TdtDecoderState.make(decoderLayers: await candidate.decoderLayerCount)
                _ = try await candidate.transcribe(samples, decoderState: &state)
            }
        }
        asrManager = manager
        loadedModel = model
        progress("model ready")
    }
}

/// Wraps FluidAudio's `SenseVoiceManager` directly — a thin wrapper, same shape as
/// the app's `SenseVoiceTranscriber` (`SenseVoiceBackend.swift`), reusing the app's
/// default model cache. `int8` matches the precision the app selects by default.
actor SenseVoiceCLITranscriber: AudioTranscribing {
    private var manager: SenseVoiceManager?
    private static let precision: SenseVoiceEncoderPrecision = .int8

    func transcribe(wavURL: URL, model: TranscribeModel, language: TranscribeLanguage? = nil, progress: @escaping (String) -> Void) async throws -> HeadlessTranscription {
        if manager == nil {
            progress("loading sensevoice")
            let plan = ManagedASRModelPlans.senseVoice()
            manager = try await ManagedASRModelDownloader.loadValidated(
                plan,
                progress: { fraction, message in
                    progress(message ?? "model \(Int((fraction * 100).rounded()))%")
                }
            ) { modelDirectory in
                progress("preparing model")
                let models = try SenseVoiceModels.load(from: modelDirectory, precision: Self.precision)
                return SenseVoiceManager(models: models)
            }
            progress("model ready")
        }
        guard let manager else {
            throw CLIError.invalidInput("SenseVoice model was not loaded.", fix: "Run the command again after the model finishes downloading.")
        }
        let start = CFAbsoluteTimeGetCurrent()
        let text = try await manager.transcribe(audioURL: wavURL)
        progress("transcription complete in \(String(format: "%.2f", CFAbsoluteTimeGetCurrent() - start))s")
        return HeadlessTranscription(text: text, durationSeconds: nil)
    }
}

/// Wraps the vendored `MuesliQwen3AsrManager` directly — a thin wrapper, same shape as
/// the app's `Qwen3AsrTranscriber` (`Qwen3AsrBackend.swift`), reusing the app's
/// default model cache. Requires macOS 15+ for CoreML stateful decoder support,
/// same constraint the vendored manager itself carries.
actor Qwen3AsrCLITranscriber: AudioTranscribing {
    func transcribe(wavURL: URL, model: TranscribeModel, language: TranscribeLanguage? = nil, progress: @escaping (String) -> Void) async throws -> HeadlessTranscription {
        guard #available(macOS 15, *) else {
            throw CLIError.invalidInput("qwen3-asr requires macOS 15 or later.", fix: "Run on macOS 15+, or choose a different --model.")
        }
        return try await transcribeOnSupportedOS(wavURL: wavURL, language: language, progress: progress)
    }

    @available(macOS 15, *)
    private func transcribeOnSupportedOS(wavURL: URL, language: TranscribeLanguage?, progress: @escaping (String) -> Void) async throws -> HeadlessTranscription {
        if manager == nil {
            progress("loading qwen3-asr")
            let plan = ManagedASRModelPlans.qwen3ASRInt8()
            manager = try await ManagedASRModelDownloader.loadValidated(
                plan,
                progress: { fraction, message in
                    progress(message ?? "model \(Int((fraction * 100).rounded()))%")
                }
            ) { modelDir in
                progress("preparing model")
                let mgr = MuesliQwen3AsrManager()
                try await mgr.loadModels(from: modelDir)
                return mgr
            }
            progress("model ready")
        }
        guard let manager else {
            throw CLIError.invalidInput("Qwen3 ASR model was not loaded.", fix: "Run the command again after the model finishes downloading.")
        }
        let start = CFAbsoluteTimeGetCurrent()
        let samples = try AudioConverter().resampleAudioFile(wavURL)
        guard let qwen3Manager = manager as? MuesliQwen3AsrManager else {
            throw CLIError.invalidInput("Qwen3 ASR model was not loaded.", fix: "Run the command again after the model finishes downloading.")
        }
        let text = try await qwen3Manager.transcribe(audioSamples: samples, language: language == nil ? nil : "zh")
        progress("transcription complete in \(String(format: "%.2f", CFAbsoluteTimeGetCurrent() - start))s")
        return HeadlessTranscription(text: text, durationSeconds: nil)
    }

    // Stored as Any: the vendored manager is `@available(macOS 15, *)`,
    // and a stored property of that type would force this whole actor declaration behind
    // the same guard — but `RoutingAudioTranscriber` needs to construct this actor
    // unconditionally on any deployment target, and only fail at call time on older OSes.
    private var manager: Any?
}

/// Offline-batch Parakeet Unified 0.6B (FastConformer-RNNT) via the managed
/// model directory shared with the app backend.
actor ParakeetUnifiedCLITranscriber: AudioTranscribing {
    private var manager: UnifiedAsrManager?

    func transcribe(wavURL: URL, model: TranscribeModel, language: TranscribeLanguage? = nil, progress: @escaping (String) -> Void) async throws -> HeadlessTranscription {
        if manager == nil {
            progress("loading parakeet-unified")
            let plan = ManagedASRModelPlans.parakeetUnified()
            manager = try await ManagedASRModelDownloader.loadValidated(
                plan,
                progress: { fraction, message in
                    progress(message ?? "model \(Int((fraction * 100).rounded()))%")
                }
            ) { modelDir in
                progress("preparing model")
                let mgr = UnifiedAsrManager()
                try await mgr.loadModels(from: modelDir)
                return mgr
            }
            progress("model ready")
        }
        guard let manager else {
            throw CLIError.invalidInput("Parakeet Unified model was not loaded.", fix: "Run the command again after the model finishes downloading.")
        }
        let start = CFAbsoluteTimeGetCurrent()
        let samples = try AudioConverter().resampleAudioFile(wavURL)
        let text = try await manager.transcribe(samples)
        progress("transcription complete in \(String(format: "%.2f", CFAbsoluteTimeGetCurrent() - start))s")
        return HeadlessTranscription(text: text, durationSeconds: nil)
    }
}

/// Wraps FluidAudio's public multilingual Nemotron manager using the exact
/// model directory maintained by the app's native Nemotron RNNT backend. The
/// shared store prevents the app and CLI from downloading separate copies.
actor Nemotron35CLITranscriber: AudioTranscribing {
    static let trailingSilenceSampleCount = 35_840

    private var manager: StreamingNemotronMultilingualAsrManager?

    func transcribe(wavURL: URL, model: TranscribeModel, language: TranscribeLanguage? = nil, progress: @escaping (String) -> Void) async throws -> HeadlessTranscription {
        let manager = try await loadedManager(progress: progress)
        guard let promptId = Self.resolvedPromptId(for: language) else {
            throw CLIError.invalidInput(
                "Nemotron has no prompt mapping for the selected language.",
                fix: "Choose a language supported by Nemotron."
            )
        }
        await manager.setPromptId(Int(promptId))
        let start = CFAbsoluteTimeGetCurrent()
        let samples = try AudioConverter().resampleAudioFile(wavURL)
        let chunkSampleCount = await manager.config.chunkSamples
        let text = try await Self.transcribeSamples(
            samples,
            chunkSampleCount: chunkSampleCount,
            process: { try await manager.process(samples: $0) },
            finish: { try await manager.finish() },
            reset: { await manager.reset() }
        )
        progress("transcription complete in \(String(format: "%.2f", CFAbsoluteTimeGetCurrent() - start))s")
        return HeadlessTranscription(
            text: text,
            durationSeconds: Double(samples.count) / Double(CLIWavWriter.sampleRate)
        )
    }

    static func transcribeSamples(
        _ samples: [Float],
        chunkSampleCount: Int = trailingSilenceSampleCount,
        process: @Sendable ([Float]) async throws -> String,
        finish: @Sendable () async throws -> String,
        reset: @Sendable () async -> Void
    ) async throws -> String {
        guard !samples.isEmpty else { return "" }
        _ = try await process(samples)
        if chunkSampleCount > 0 {
            // Nemotron's streaming encoder buffers trailing context; append one full chunk of
            // silence so the final word is flushed before finish().
            _ = try await process(Array(repeating: Float(0), count: chunkSampleCount))
        }
        do {
            let text = try await finish()
            await reset()
            return text
        } catch {
            await reset()
            throw error
        }
    }

    private func loadedManager(progress: @escaping (String) -> Void) async throws -> StreamingNemotronMultilingualAsrManager {
        if let manager { return manager }
        progress("loading nemotron35")
        let modelDirectory = try await Nemotron35ModelStore.ensureDownloaded { fraction, message in
            if let message {
                progress(message)
            } else {
                progress("model \(Int((fraction * 100).rounded()))%")
            }
        }
        let shared = try await StreamingNemotronMultilingualAsrManager.preloadShared(from: modelDirectory)
        let newManager = StreamingNemotronMultilingualAsrManager()
        try await newManager.loadFromShared(shared)
        manager = newManager
        progress("model ready")
        return newManager
    }

    static func resolvedPromptId(for language: TranscribeLanguage?) -> Int32? {
        guard let language else { return Nemotron35Language.defaultLanguage.promptId }
        return Nemotron35Language(rawValue: language.rawValue)?.promptId
    }
}

/// Wraps the same WhisperKit API and model cache used by the app's Whisper backend.
actor WhisperCLITranscriber: AudioTranscribing {
    private var whisperKit: WhisperKit?
    private var loadedModel: String?

    func transcribe(wavURL: URL, model: TranscribeModel, language: TranscribeLanguage? = nil, progress: @escaping (String) -> Void) async throws -> HeadlessTranscription {
        guard let modelName = model.whisperKitModelName else {
            throw CLIError.invalidInput(
                "\(model.rawValue) is not a Whisper model.",
                fix: "This indicates a routing bug in muesli-cli; please file an issue."
            )
        }
        try await load(modelName: modelName, progress: progress)
        guard let whisperKit else {
            throw CLIError.invalidInput("WhisperKit model was not loaded.", fix: "Run the command again after the model finishes downloading.")
        }
        let start = CFAbsoluteTimeGetCurrent()
        let promptTokens = language == .chineseTraditional
            ? whisperKit.tokenizer?.encode(text: ChineseTranscriptionOutput.whisperPrompt) : nil
        let decodeOptions = Self.makeDecodeOptions(modelName: modelName, language: language, promptTokens: promptTokens)
        let results = try await whisperKit.transcribe(audioPath: wavURL.path, decodeOptions: decodeOptions)
        let text = results.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        progress("transcription complete in \(String(format: "%.2f", CFAbsoluteTimeGetCurrent() - start))s")
        return HeadlessTranscription(text: text, durationSeconds: nil)
    }

    nonisolated static func makeDecodeOptions(
        modelName: String, language: TranscribeLanguage?, promptTokens: [Int]? = nil
    ) -> DecodingOptions {
        if modelName.hasSuffix(".en") { return DecodingOptions(skipSpecialTokens: true) }
        guard let language else { return DecodingOptions(detectLanguage: true, skipSpecialTokens: true) }
        var options = DecodingOptions(language: "zh", skipSpecialTokens: true)
        if language == .chineseTraditional { options.promptTokens = promptTokens }
        return options
    }

    private func load(modelName: String, progress: @escaping (String) -> Void) async throws {
        if loadedModel == modelName, whisperKit != nil { return }
        progress("loading \(modelName)")

        let plan = ManagedASRModelPlans.whisperKit(modelName: modelName)
        whisperKit = try await ManagedASRModelDownloader.loadValidated(
            plan,
            progress: { fraction, message in
                progress(message ?? "model \(Int((fraction * 100).rounded()))%")
            }
        ) { modelFolder in
            progress("preparing model")
            return try await WhisperKit(WhisperKitConfig(
                modelFolder: modelFolder.path,
                computeOptions: ModelComputeOptions(
                    audioEncoderCompute: .cpuAndNeuralEngine,
                    textDecoderCompute: .cpuAndNeuralEngine
                )
            ))
        }
        loadedModel = modelName
        progress("model ready")
    }
}

/// Feeds a WAV file through FluidAudio's Parakeet EOU streaming encoder in fixed
/// 320ms chunks, simulating how the live meeting-caption path consumes audio in
/// the app. This is the same model, chunk size, and cache directory as
/// `MeetingLiveCaptionModelStore`/`ParakeetEOUMeetingPartialEngine` in the app
/// target (`MeetingStreamingPartialSession.swift`). File replay uses the call
/// pattern directly against FluidAudio's public streaming API rather than
/// duplicating the app's internal session/tail-state machinery, which the CLI
/// does not need. If a user already downloaded the model via the app's live
/// captions setting, this reuses that same download.
actor StreamingEouCLITranscriber: AudioTranscribing {
    private static let chunkSize = StreamingChunkSize.ms320

    private var manager: StreamingEouAsrManager?

    func transcribe(wavURL: URL, model: TranscribeModel, language: TranscribeLanguage? = nil, progress: @escaping (String) -> Void) async throws -> HeadlessTranscription {
        let manager = try await loadedManager(progress: progress)
        let samples = try CLIWavReader.readMonoFloatSamples(url: wavURL)
        guard !samples.isEmpty else {
            return HeadlessTranscription(text: "", durationSeconds: 0)
        }

        let chunkSamples = Self.chunkSize.chunkSamples
        var chunkCount = 0
        var offset = 0
        while offset < samples.count {
            try Task.checkCancellation()
            let end = min(offset + chunkSamples, samples.count)
            var chunk = Array(samples[offset..<end])
            if chunk.count < chunkSamples {
                chunk.append(contentsOf: repeatElement(Float(0), count: chunkSamples - chunk.count))
            }
            guard let buffer = Self.makeBuffer(samples: chunk) else {
                throw CLIError.invalidInput("Could not allocate a streaming audio buffer.", fix: "Try a shorter audio file.")
            }
            chunkCount += 1
            _ = try await manager.process(audioBuffer: buffer)
            offset = end
        }

        let finalText = try await manager.finish()
        progress("streaming transcription complete (\(chunkCount) chunks of \(Self.chunkSize.durationMs)ms)")
        return HeadlessTranscription(
            text: finalText,
            durationSeconds: Double(samples.count) / Double(CLIWavWriter.sampleRate)
        )
    }

    private func loadedManager(progress: @escaping (String) -> Void) async throws -> StreamingEouAsrManager {
        if let manager { return manager }
        let plan = ManagedASRModelPlans.parakeetRealtimeEOU320()
        if !plan.isAvailableLocally() { progress("downloading parakeet-eou-320ms (~430 MB)") }
        progress("loading parakeet-eou-320ms")
        let newManager = try await ManagedASRModelDownloader.loadValidated(
            plan,
            progress: { fraction, message in
                progress(message ?? "model \(Int((fraction * 100).rounded()))%")
            }
        ) { directory in
            let candidate = StreamingEouAsrManager(chunkSize: Self.chunkSize)
            try await candidate.loadModels(from: directory)
            return candidate
        }
        manager = newManager
        progress("model ready")
        return newManager
    }

    private static func makeBuffer(samples: [Float]) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ), let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
            let channel = buffer.floatChannelData?[0] else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        channel.update(from: samples, count: samples.count)
        return buffer
    }
}

/// Reads a prepared CLI WAV (always 16kHz mono, written by `CLIWavWriter`) back into
/// Float32 samples for chunked streaming feed. `AVAudioFile`'s default processing
/// format decodes PCM16 to Float32 automatically, so no manual byte parsing is needed.
enum CLIWavReader {
    static func readMonoFloatSamples(url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(file.length)
        ) else {
            throw CLIError.invalidInput("Could not allocate a read buffer for streaming audio.", fix: "Ensure the prepared audio file is a valid WAV.")
        }
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }
}

enum CLIWavWriter {
    static let sampleRate: UInt32 = 16_000
    static let channels: UInt16 = 1
    static let bitsPerSample: UInt16 = 16

    static func temporaryWAVURL(directoryName: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
    }

    static func writeTemporaryWAV(samples: [Float], directoryName: String) throws -> URL {
        let url = try temporaryWAVURL(directoryName: directoryName)
        try writeWAV(samples: samples, to: url)
        return url
    }

    static func writeWAV(samples: [Float], to url: URL) throws {
        _ = try writeWAV(to: url) { handle in
            try append(samples: samples, to: handle)
        }
    }

    @discardableResult
    static func writeWAV(to url: URL, writeSamples: (FileHandle) throws -> Int) throws -> Int {
        _ = FileManager.default.createFile(atPath: url.path, contents: header(dataSize: 0))
        let handle = try FileHandle(forWritingTo: url)
        do {
            try handle.seekToEnd()
            let sampleCount = try writeSamples(handle)
            let dataSize = UInt32(sampleCount * Int(bitsPerSample / 8))
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: header(dataSize: dataSize))
            try handle.close()
            return sampleCount
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    @discardableResult
    static func append(samples: [Float], to handle: FileHandle) throws -> Int {
        guard !samples.isEmpty else { return 0 }
        var data = Data()
        data.reserveCapacity(samples.count * 2)
        for sample in samples {
            var value = Int16(max(-1.0, min(1.0, sample)) * 32767).littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        try handle.write(contentsOf: data)
        return samples.count
    }

    private static func header(dataSize: UInt32) -> Data {
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        var header = Data()
        header.append(contentsOf: "RIFF".utf8)
        header.append(contentsOf: withUnsafeBytes(of: (dataSize + 36).littleEndian) { Array($0) })
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        header.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: channels.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: sampleRate.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: byteRate.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: blockAlign.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: bitsPerSample.littleEndian) { Array($0) })
        header.append(contentsOf: "data".utf8)
        header.append(contentsOf: withUnsafeBytes(of: dataSize.littleEndian) { Array($0) })
        return header
    }
}

struct ConfiguredCLIMeetingSummarizer: MeetingSummarizing {
    func summarize(transcript: String, title: String, supportDirectory: URL) async throws -> String {
        let config = CLISummaryConfig.load(from: supportDirectory)
        return try await CLISummaryClient.summarize(transcript: transcript, title: title, config: config)
    }
}

struct CLISummaryConfig: Decodable {
    var meetingSummaryReasoningEffort: ReasoningEffort?
    var meetingSummaryBackend = "chatgpt"
    var meetingSummaryMaxOutputTokens: Int? = nil
    var openAIAPIKey = ""
    var anthropicAPIKey = ""
    var anthropicWorkspaceID = ""
    var geminiAPIKey = ""
    var openRouterAPIKey = ""
    var openAIModel = ""
    var anthropicModel = ""
    var geminiModel = ""
    var openRouterModel = ""
    var openRouterDictationModel = ""
    var ollamaURL = "http://localhost:11434"
    var ollamaModel = "qwen3.5"
    var lmStudioURL = "http://localhost:1234"
    var lmStudioModel = ""
    var customLLMURL = ""
    var customLLMAPIKey = ""
    var customLLMHeaders: [CustomLLMRequestHeader] = []
    var customLLMModel = ""
    var customLLMFormat = "openai"
    var claudeCodeModel = ""
    var claudeCodeExecutablePath = ""

    enum CodingKeys: String, CodingKey {
        case meetingSummaryReasoningEffort = "meeting_summary_reasoning_effort"
        case meetingSummaryBackend = "meeting_summary_backend"
        case meetingSummaryMaxOutputTokens = "meeting_summary_max_output_tokens"
        case openAIAPIKey = "openai_api_key"
        case anthropicAPIKey = "anthropic_api_key"
        case anthropicWorkspaceID = "anthropic_workspace_id"
        case geminiAPIKey = "gemini_api_key"
        case openRouterAPIKey = "openrouter_api_key"
        case openAIModel = "openai_model"
        case anthropicModel = "anthropic_model"
        case geminiModel = "gemini_model"
        case openRouterModel = "openrouter_model"
        case openRouterDictationModel = "openrouter_dictation_model"
        case ollamaURL = "ollama_url"
        case ollamaModel = "ollama_model"
        case lmStudioURL = "lmstudio_url"
        case lmStudioModel = "lmstudio_model"
        case customLLMURL = "custom_llm_url"
        case customLLMAPIKey = "custom_llm_api_key"
        case customLLMHeaders = "custom_llm_headers"
        case customLLMModel = "custom_llm_model"
        case customLLMFormat = "custom_llm_format"
        case claudeCodeModel = "claude_code_model"
        case claudeCodeExecutablePath = "claude_code_executable_path"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        meetingSummaryReasoningEffort = try? container.decode(ReasoningEffort.self, forKey: .meetingSummaryReasoningEffort)
        meetingSummaryBackend = try container.decodeIfPresent(String.self, forKey: .meetingSummaryBackend) ?? meetingSummaryBackend
        meetingSummaryMaxOutputTokens = MeetingSummaryOutputPolicy.normalizedLimit(
            try? container.decode(Int.self, forKey: .meetingSummaryMaxOutputTokens)
        )
        openAIAPIKey = try container.decodeIfPresent(String.self, forKey: .openAIAPIKey) ?? openAIAPIKey
        anthropicAPIKey = try container.decodeIfPresent(String.self, forKey: .anthropicAPIKey) ?? anthropicAPIKey
        anthropicWorkspaceID = try container.decodeIfPresent(String.self, forKey: .anthropicWorkspaceID) ?? anthropicWorkspaceID
        geminiAPIKey = (try? container.decodeIfPresent(String.self, forKey: .geminiAPIKey)) ?? geminiAPIKey
        openRouterAPIKey = try container.decodeIfPresent(String.self, forKey: .openRouterAPIKey) ?? openRouterAPIKey
        openAIModel = try container.decodeIfPresent(String.self, forKey: .openAIModel) ?? openAIModel
        anthropicModel = try container.decodeIfPresent(String.self, forKey: .anthropicModel) ?? anthropicModel
        geminiModel = (try? container.decodeIfPresent(String.self, forKey: .geminiModel)) ?? geminiModel
        openRouterModel = try container.decodeIfPresent(String.self, forKey: .openRouterModel) ?? openRouterModel
        openRouterDictationModel = (try? container.decodeIfPresent(String.self, forKey: .openRouterDictationModel)) ?? openRouterDictationModel
        ollamaURL = try container.decodeIfPresent(String.self, forKey: .ollamaURL) ?? ollamaURL
        ollamaModel = try container.decodeIfPresent(String.self, forKey: .ollamaModel) ?? ollamaModel
        lmStudioURL = try container.decodeIfPresent(String.self, forKey: .lmStudioURL) ?? lmStudioURL
        lmStudioModel = try container.decodeIfPresent(String.self, forKey: .lmStudioModel) ?? lmStudioModel
        customLLMURL = try container.decodeIfPresent(String.self, forKey: .customLLMURL) ?? customLLMURL
        customLLMAPIKey = try container.decodeIfPresent(String.self, forKey: .customLLMAPIKey) ?? customLLMAPIKey
        customLLMHeaders = try container.decodeIfPresent([CustomLLMRequestHeader].self, forKey: .customLLMHeaders) ?? customLLMHeaders
        customLLMModel = try container.decodeIfPresent(String.self, forKey: .customLLMModel) ?? customLLMModel
        customLLMFormat = try container.decodeIfPresent(String.self, forKey: .customLLMFormat) ?? customLLMFormat
        claudeCodeModel = try container.decodeIfPresent(String.self, forKey: .claudeCodeModel) ?? claudeCodeModel
        claudeCodeExecutablePath = try container.decodeIfPresent(String.self, forKey: .claudeCodeExecutablePath) ?? claudeCodeExecutablePath
    }

    static func load(from supportDirectory: URL, vault: (any CredentialReader)? = nil) -> CLISummaryConfig {
        let url = supportDirectory.appendingPathComponent("config.json")
        var config = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(CLISummaryConfig.self, from: $0) } ?? CLISummaryConfig()
        let vault = vault ?? KeychainCredentialVault(supportDirectory: supportDirectory)
        if let data = try? vault.read(ConfigCredentials.account),
           let secrets = try? JSONDecoder().decode(ConfigCredentials.self, from: data) {
            config.openAIAPIKey = secrets.openAI; config.anthropicAPIKey = secrets.anthropic; config.geminiAPIKey = secrets.gemini
            config.customLLMAPIKey = secrets.custom; config.customLLMHeaders = secrets.customHeaders
        }
        if config.openRouterAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            struct StoredOpenRouterCredential: Decodable {
                let apiKey: String

                enum CodingKeys: String, CodingKey {
                    case apiKey = "api_key"
                }
            }
            let credentialURL = supportDirectory.appendingPathComponent("openrouter-auth.json")
            let credential: StoredOpenRouterCredential? = {
                // Only the app migrates credentials. CLI reads preserve both stores.
                if let data = try? vault.read("openrouter-auth"),
                   let stored = try? JSONDecoder().decode(StoredOpenRouterCredential.self, from: data) { return stored }
                guard let data = try? Data(contentsOf: credentialURL) else { return nil }
                return try? JSONDecoder().decode(StoredOpenRouterCredential.self, from: data)
            }()
            if let credential {
                config.openRouterAPIKey = credential.apiKey
            }
        }
        return config
    }
}

enum CLISummaryError: LocalizedError {
    case unavailable(String)
    case backendFailed(String)
    case emptyResponse(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let message), .backendFailed(let message), .emptyResponse(let message):
            return message
        }
    }
}

enum CLISummaryClient {
    private static let defaultAnthropicModel = "claude-sonnet-5-5"
    private static let defaultOpenRouterModel = "openrouter/free"

    static func resolvedOpenRouterModel(_ configuredModel: String) -> String {
        configuredModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? defaultOpenRouterModel : configuredModel
    }

    static func summarize(transcript: String, title: String, config: CLISummaryConfig) async throws -> String {
        let backend = config.meetingSummaryBackend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch backend.isEmpty ? "chatgpt" : backend {
        case "claude_code":
            return try await ClaudeCodeSummarizer.run(
                instructions: "You are a meeting notes assistant. Summarize the transcript as concise Markdown. Include decisions, action items with owners when stated, and open questions. Do not invent facts. Return only the notes.",
                input: "Meeting title: \(title)\n\nRaw transcript:\n\(transcript)",
                model: config.claudeCodeModel,
                executablePath: config.claudeCodeExecutablePath
            )
        case "openai":
            let key = OpenAIAPISettings.resolvedAPIKey(
                environmentValue: ProcessInfo.processInfo.environment["OPENAI_API_KEY"],
                savedValue: config.openAIAPIKey
            )
            guard !key.isEmpty else {
                throw CLISummaryError.unavailable("OpenAI summary settings are missing an API key.")
            }
            return try await responsesSummary(
                backend: "OpenAI",
                url: URL(string: "https://api.openai.com/v1/responses")!,
                apiKey: key,
                model: config.openAIModel.isEmpty ? OpenAIAPISettings.defaultTextModel : config.openAIModel,
                reasoningEffort: config.meetingSummaryReasoningEffort,
                transcript: transcript,
                title: title,
                maxOutputTokens: config.meetingSummaryMaxOutputTokens
            )
        case "anthropic":
            let key = AnthropicAPISettings.resolvedValue(
                environmentValue: ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"],
                savedValue: config.anthropicAPIKey
            )
            guard !key.isEmpty else {
                throw CLISummaryError.unavailable("Anthropic summary settings are missing an API key.")
            }
            let workspaceID = AnthropicAPISettings.resolvedValue(
                environmentValue: ProcessInfo.processInfo.environment["ANTHROPIC_WORKSPACE_ID"],
                savedValue: config.anthropicWorkspaceID
            )
            return try await anthropicSummary(
                url: URL(string: "https://api.anthropic.com/v1/messages")!,
                apiKey: key,
                model: config.anthropicModel.isEmpty ? defaultAnthropicModel : config.anthropicModel,
                transcript: transcript,
                title: title,
                maxOutputTokens: config.meetingSummaryMaxOutputTokens,
                backend: "Anthropic",
                workspaceID: workspaceID
            )
        case "gemini":
            let key = GeminiAPISettings.resolvedAPIKey(
                environmentValue: ProcessInfo.processInfo.environment["GEMINI_API_KEY"],
                savedValue: config.geminiAPIKey
            )
            guard !key.isEmpty else {
                throw CLISummaryError.unavailable("Gemini summary settings are missing an API key.")
            }
            return try await geminiSummary(
                apiKey: key,
                model: GeminiAPISettings.normalizedModel(config.geminiModel),
                transcript: transcript,
                title: title,
                maxOutputTokens: config.meetingSummaryMaxOutputTokens
            )
        case "openrouter":
            let key = ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"] ?? config.openRouterAPIKey
            guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CLISummaryError.unavailable("OpenRouter summary settings are missing an API key.")
            }
            return try await chatCompletionsSummary(
                backend: "OpenRouter",
                url: URL(string: "https://openrouter.ai/api/v1/chat/completions")!,
                apiKey: key,
                model: resolvedOpenRouterModel(config.openRouterModel),
                transcript: transcript,
                title: title,
                maxOutputTokens: config.meetingSummaryMaxOutputTokens
            )
        case "ollama":
            let baseURL = URL(string: config.ollamaURL.isEmpty ? "http://localhost:11434" : config.ollamaURL)
            guard let baseURL else { throw CLISummaryError.unavailable("Invalid Ollama URL.") }
            return try await ollamaSummary(
                url: baseURL.appendingPathComponent("api/chat"),
                model: config.ollamaModel.isEmpty ? "qwen3.5" : config.ollamaModel,
                reasoningEffort: config.meetingSummaryReasoningEffort,
                transcript: transcript,
                title: title,
                maxOutputTokens: config.meetingSummaryMaxOutputTokens
            )
        case "lmstudio":
            guard !config.lmStudioModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CLISummaryError.unavailable("LM Studio summary settings are missing a selected model.")
            }
            guard let url = resolveEndpointURL(config.lmStudioURL.isEmpty ? "http://localhost:1234" : config.lmStudioURL, endpointSuffix: "v1/chat/completions") else {
                throw CLISummaryError.unavailable("Invalid LM Studio URL.")
            }
            return try await chatCompletionsSummary(
                backend: "LM Studio",
                url: url,
                apiKey: "",
                model: config.lmStudioModel,
                reasoningEffort: ReasoningEffortPolicy.lmStudio.apiValue(
                    for: config.lmStudioModel,
                    preferred: config.meetingSummaryReasoningEffort
                ),
                transcript: transcript,
                title: title,
                maxOutputTokens: config.meetingSummaryMaxOutputTokens
            )
        case "custom_llm":
            guard !config.customLLMModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CLISummaryError.unavailable("Custom LLM summary settings are missing a selected model.")
            }
            let extraHeaders: [String: String]
            do {
                extraHeaders = try CustomLLMRequestHeaders.validated(config.customLLMHeaders)
            } catch {
                throw CLISummaryError.unavailable(error.localizedDescription)
            }
            let apiKey = (ProcessInfo.processInfo.environment["CUSTOM_LLM_API_KEY"]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .flatMap { $0.isEmpty ? nil : $0 }
                ?? config.customLLMAPIKey)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if config.customLLMFormat == "anthropic" {
                guard let url = resolveEndpointURL(config.customLLMURL.isEmpty ? "https://api.anthropic.com" : config.customLLMURL, endpointSuffix: "v1/messages") else {
                    throw CLISummaryError.unavailable("Invalid Custom LLM URL.")
                }
                guard !apiKey.isEmpty else {
                    throw CLISummaryError.unavailable("Custom Anthropic summary settings are missing an API key.")
                }
                return try await anthropicSummary(
                    url: url,
                    apiKey: apiKey,
                    model: config.customLLMModel,
                    transcript: transcript,
                    title: title,
                    maxOutputTokens: config.meetingSummaryMaxOutputTokens,
                    extraHeaders: extraHeaders
                )
            }
            guard let url = resolveEndpointURL(config.customLLMURL.isEmpty ? "http://localhost:8080" : config.customLLMURL, endpointSuffix: "v1/chat/completions") else {
                throw CLISummaryError.unavailable("Invalid Custom LLM URL.")
            }
            return try await chatCompletionsSummary(
                backend: "Custom LLM",
                url: url,
                apiKey: apiKey,
                model: config.customLLMModel,
                transcript: transcript,
                title: title,
                maxOutputTokens: config.meetingSummaryMaxOutputTokens,
                extraHeaders: extraHeaders
            )
        default:
            throw CLISummaryError.unavailable("The configured ChatGPT session summary backend is app-only in headless CLI mode. Select Claude Code, OpenAI, Anthropic, OpenRouter, Ollama, LM Studio, or Custom LLM in muesli settings for `muesli-cli transcribe --summarize`.")
        }
    }

    private static func systemPrompt() -> String {
        """
        You are a meeting notes assistant. Given a raw meeting transcript, produce concise, professional markdown notes.
        Do not invent facts. Prefer concrete takeaways over filler. Capture owners only when they are actually mentioned.
        If a requested section has no content, write "None noted."

        Follow this markdown template:

        ## Summary
        - Main points

        ## Decisions
        - Decisions made

        ## Action Items
        - Owner: task
        """
    }

    private static func userPrompt(transcript: String, title: String) -> String {
        "Meeting title: \(title)\n\nRaw transcript:\n\(transcript)"
    }

    private static func geminiSummary(
        apiKey: String,
        model: String,
        transcript: String,
        title: String,
        maxOutputTokens: Int?
    ) async throws -> String {
        let request = try GeminiAPIRequest.makeGenerateContent(
            model: model,
            apiKey: apiKey,
            systemInstruction: systemPrompt(),
            contents: [["role": "user", "parts": [["text": userPrompt(transcript: transcript, title: title)]]]],
            maxOutputTokens: maxOutputTokens,
            timeout: 120
        )
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let reason = HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw CLISummaryError.backendFailed("Gemini summary failed (HTTP \(http.statusCode): \(reason)).")
        }
        guard let text = try GeminiAPIRequest.extractText(from: data), !text.isEmpty else {
            throw CLISummaryError.emptyResponse("Gemini returned an empty summary response.")
        }
        return text
    }

    private static func responsesSummary(backend: String, url: URL, apiKey: String, model: String, reasoningEffort: ReasoningEffort?, transcript: String, title: String, maxOutputTokens: Int?) async throws -> String {
        var body: [String: Any] = [
            "model": model,
            "input": [
                ["role": "system", "content": systemPrompt()],
                ["role": "user", "content": userPrompt(transcript: transcript, title: title)],
            ],
            "text": ["verbosity": "low"],
        ]
        if let effort = ReasoningEffortPolicy.openAI.apiValue(for: model, preferred: reasoningEffort) {
            body["reasoning"] = ["effort": effort]
        }
        if let limit = MeetingSummaryOutputPolicy.normalizedLimit(maxOutputTokens) { body["max_output_tokens"] = limit }
        let data = try await postJSON(url: url, apiKey: apiKey, body: body, backend: backend)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = extractOpenAIText(from: json),
              !text.isEmpty else {
            throw CLISummaryError.emptyResponse("\(backend) returned an empty summary response.")
        }
        return text
    }

    private static func chatCompletionsSummary(
        backend: String,
        url: URL,
        apiKey: String,
        model: String,
        reasoningEffort: String? = nil,
        transcript: String,
        title: String,
        maxOutputTokens: Int?,
        extraHeaders: [String: String] = [:]
    ) async throws -> String {
        var body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": systemPrompt()],
                ["role": "user", "content": userPrompt(transcript: transcript, title: title)],
            ],
        ]
        if let limit = MeetingSummaryOutputPolicy.normalizedLimit(maxOutputTokens) {
            body[url.host == "api.openai.com" ? "max_completion_tokens" : "max_tokens"] = limit
        }
        if let reasoningEffort, !reasoningEffort.isEmpty {
            body["reasoning_effort"] = reasoningEffort
        }
        let data = try await postJSON(
            url: url,
            apiKey: apiKey,
            body: body,
            backend: backend,
            extraHeaders: extraHeaders,
            retryWithoutKeyOn400: reasoningEffort != nil ? ("reasoning_effort", ReasoningEffortPolicy.isUnsupportedReasoningEffortError) : nil
        )
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = extractChatCompletionsText(from: json),
              !text.isEmpty else {
            throw CLISummaryError.emptyResponse("\(backend) returned an empty summary response.")
        }
        return text
    }

    private static func ollamaSummary(
        url: URL,
        model: String,
        reasoningEffort: ReasoningEffort?,
        transcript: String,
        title: String,
        maxOutputTokens: Int?
    ) async throws -> String {
        var body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": systemPrompt()],
                ["role": "user", "content": userPrompt(transcript: transcript, title: title)],
            ],
            "stream": false,
            "options": ["num_predict": MeetingSummaryOutputPolicy.normalizedLimit(maxOutputTokens) ?? -1],
        ]
        if let think = ReasoningEffortPolicy.ollama.ollamaThinkValue(for: model, preferred: reasoningEffort) {
            body["think"] = think
        }
        let data = try await postJSON(
            url: url,
            apiKey: "",
            body: body,
            backend: "Ollama",
            retryWithoutKeyOn400: body["think"] != nil ? ("think", ReasoningEffortPolicy.isUnsupportedOllamaThinkError) : nil
        )
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = json["message"] as? [String: Any],
              let text = message["content"] as? String,
              !text.isEmpty else {
            throw CLISummaryError.emptyResponse("Ollama returned an empty summary response.")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func anthropicSummary(
        url: URL,
        apiKey: String,
        model: String,
        transcript: String,
        title: String,
        maxOutputTokens: Int?,
        backend: String = "Custom LLM",
        workspaceID: String = "",
        extraHeaders: [String: String] = [:]
    ) async throws -> String {
        let outputLimit = try await MeetingSummaryOutputPolicy.anthropicLimit(
            model: model, requested: maxOutputTokens, messagesURL: url, apiKey: apiKey,
            workspaceID: workspaceID, extraHeaders: extraHeaders,
            send: { try await URLSession.shared.data(for: $0) }
        )
        let body: [String: Any] = [
            "model": model,
            "max_tokens": outputLimit,
            "stream": MeetingSummaryOutputPolicy.anthropicRequiresStreaming(outputLimit: outputLimit),
            "system": systemPrompt(),
            "messages": [
                ["role": "user", "content": userPrompt(transcript: transcript, title: title)],
            ],
        ]
        var request = try AnthropicAPIRequest.make(
            url: url,
            apiKey: apiKey,
            workspaceID: workspaceID,
            body: body,
            timeout: 300
        )
        for (name, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let data = try await send(request: request, backend: backend)
        let text = try MeetingSummaryOutputPolicy.anthropicText(from: data, redactProviderErrors: backend == "Custom LLM")
        guard !text.isEmpty else {
            throw CLISummaryError.emptyResponse("\(backend) returned an empty summary response.")
        }
        return text
    }

    private static func postJSON(
        url: URL,
        apiKey: String,
        body: [String: Any],
        backend: String,
        extraHeaders: [String: String] = [:],
        retryWithoutKeyOn400: (key: String, shouldRetry: (Int, Data) -> Bool)? = nil
    ) async throws -> Data {
        func makeRequest(_ payload: [String: Any]) throws -> URLRequest {
            var request = URLRequest(url: url)
            request.timeoutInterval = 300
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !apiKey.isEmpty {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
            for (name, value) in extraHeaders {
                request.setValue(value, forHTTPHeaderField: name)
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: payload)
            return request
        }

        if let retry = retryWithoutKeyOn400 {
            let (data, response) = try await URLSession.shared.data(for: try makeRequest(body))
            if let http = response as? HTTPURLResponse, retry.shouldRetry(http.statusCode, data) {
                var fallbackBody = body
                fallbackBody.removeValue(forKey: retry.key)
                return try await send(request: try makeRequest(fallbackBody), backend: backend)
            }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                let message = extractErrorMessage(from: data)
                    ?? String(data: data, encoding: .utf8)
                    ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
                throw CLISummaryError.backendFailed("\(backend) summary failed with HTTP \(http.statusCode): \(String(message.prefix(500)))")
            }
            return data
        }

        return try await send(request: try makeRequest(body), backend: backend)
    }

    private static func send(request: URLRequest, backend: String) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            if backend == "Custom LLM" {
                throw CLISummaryError.backendFailed(
                    "Custom LLM summary failed with HTTP \(http.statusCode)."
                )
            }
            let message = extractErrorMessage(from: data)
                ?? String(data: data, encoding: .utf8)
                ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw CLISummaryError.backendFailed("\(backend) summary failed with HTTP \(http.statusCode): \(String(message.prefix(500)))")
        }
        return data
    }

    private static func extractOpenAIText(from payload: [String: Any]) -> String? {
        if let outputText = payload["output_text"] as? String, !outputText.isEmpty {
            return outputText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let output = payload["output"] as? [[String: Any]] ?? []
        for item in output where (item["type"] as? String) == "message" {
            let content = item["content"] as? [[String: Any]] ?? []
            for entry in content {
                if let text = entry["text"] as? String, !text.isEmpty {
                    return text.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        return nil
    }

    private static func extractChatCompletionsText(from payload: [String: Any]) -> String? {
        let choices = payload["choices"] as? [[String: Any]] ?? []
        guard let message = choices.first?["message"] as? [String: Any] else { return nil }
        if let content = message["content"] as? String, !content.isEmpty {
            return content.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let error = json["error"] as? [String: Any] {
            return error["message"] as? String ?? error["code"] as? String ?? String(describing: error)
        }
        return json["message"] as? String ?? json["detail"] as? String
    }

    private static func resolveEndpointURL(_ rawURL: String, endpointSuffix: String) -> URL? {
        guard var components = URLComponents(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme != nil,
              components.host != nil else {
            return nil
        }
        let suffixParts = endpointSuffix.split(separator: "/").map(String.init)
        var pathParts = components.path.split(separator: "/").map(String.init)
        if pathParts.isEmpty {
            pathParts = suffixParts
        } else if pathParts.last == suffixParts.first {
            pathParts = Array(pathParts.dropLast()) + suffixParts
        } else if !isCompleteEndpointPath(pathParts, endpointSuffixParts: suffixParts) {
            pathParts.append(contentsOf: suffixParts)
        }
        components.path = "/" + pathParts.joined(separator: "/")
        return components.url
    }

    private static func isCompleteEndpointPath(_ pathParts: [String], endpointSuffixParts suffixParts: [String]) -> Bool {
        if pathParts.suffix(suffixParts.count).elementsEqual(suffixParts) {
            return true
        }
        if suffixParts == ["v1", "chat", "completions"] {
            return pathParts.suffix(2).elementsEqual(["chat", "completions"])
        }
        if suffixParts == ["v1", "messages"] {
            return pathParts.count >= suffixParts.count && pathParts.last == "messages"
        }
        return false
    }
}
