import FluidAudio
import Foundation
import MuesliCore

/// File-transcription models whose implementations live in the app library.
/// Stable command-line names are separate from provider repository identifiers.
public enum NativeFileTranscriptionModel: String, CaseIterable, Sendable {
    case muesliPro = "muesli-pro"
    case muesliLite = "muesli-lite"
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

    var backend: BackendOption {
        switch self {
        case .muesliPro: .muesliProASR
        case .muesliLite: .muesliLiteASR
        case .fluidSpeechPro: FluidCatalogModel.speechPro.option
        case .nemotronUnified: FluidCatalogModel.unified.option
        case .nemotronLite: FluidCatalogModel.lite.option
        case .barkClean: FluidCatalogModel.barkClean.option
        case .canary: FluidCatalogModel.canary.option
        case .lfmAudio: FluidCatalogModel.lfm.option
        case .appleSpeech: .appleSpeechAnalyzer
        case .tinyASR: .tinyASR
        case .medASR: .medASR
        case .cohere: .cohereTranscribe
        case .cohereNano: .cohereTranscribeNano
        case .bodhanCore: .bodhanCore
        case .bodhanFlex: .bodhanFlex
        case .bodhanCoreInt8: .bodhanCoreInt8
        case .bodhanFlexInt8: .bodhanFlexInt8
        case .gemma4E2B: .gemma4E2BLiteRT
        case .gemma4E4B: .gemma4E4BLiteRT
        }
    }

    public static func supportsCanaryPair(_ value: String) -> Bool { CanaryLanguagePair.parse(value) != nil }

    public static func supportsTinyASRPack(_ value: String) -> Bool { TinyASRPackCatalog.pack(id: value) != nil }

    public static func supportsTinyASRLanguage(_ value: String, inPack packID: String?) -> Bool {
        let pack = packID.flatMap { TinyASRPackCatalog.pack(id: $0) } ?? TinyASRPackCatalog.defaultPack
        return value == TinyASRPackCatalog.autoLanguageCode || pack.languageCodes.contains(value)
    }

    public var modelID: String { backend.model }

    public func unavailabilityReason(
        currentOSVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String? {
        if (self == .muesliPro || self == .muesliLite) && !MuesliProASR.isSupportedHardware {
            return "\(backend.label) requires Apple Silicon on macOS 15 or later."
        }
        if (self == .cohere || self == .cohereNano) && !CohereTranscribeModel.isSupportedHardware {
            return "\(backend.label) requires Apple Silicon on macOS 15 or later."
        }
        return backend.incompatibilityReason(currentOSVersion: currentOSVersion)
    }
}

/// Availability failures are distinct from inference, download and cancellation
/// errors so headless clients can provide actionable platform guidance.
public enum NativeFileTranscriptionError: LocalizedError, Sendable {
    case unavailable(String)

    public var errorDescription: String? {
        switch self { case .unavailable(let reason): reason }
    }
}

/// Headless access to the app's existing inference runtimes. This does not start
/// the app, load user settings, or prepare optional meeting/cleanup models.
public enum NativeFileTranscriber {
    public static func transcribe(
        wavURL: URL,
        model: NativeFileTranscriptionModel,
        progress: @escaping (String) -> Void,
        medASRLicense: MedASRLicense = .shared,
        canaryPair: String = "en-en",
        diarize: Bool = false,
        language: String? = nil,
        tinyASRPack: String? = nil,
        tinyASRLanguage: String? = nil
    ) async throws -> String {
        try Task.checkCancellation()
        if let reason = model.unavailabilityReason() {
            throw NativeFileTranscriptionError.unavailable(reason)
        }
        let report: (Double, String?) -> Void = { _, message in
            if let message { progress(message) }
        }
        switch model {
        case .muesliPro, .muesliLite:
            guard #available(macOS 15, *), MuesliProASR.isSupportedHardware,
                  let entry = MuesliProASRModel(rawValue: model.modelID) else {
                throw unsupported(model)
            }
            for plan in entry.plans() {
                try Task.checkCancellation()
                _ = try await ManagedASRModelDownloader.downloadIfNeeded(plan, progress: report)
            }
            try Task.checkCancellation()
            do {
                let text = try await MuesliProASR.transcribe(url: wavURL, model: entry, cleanup: true)
                await MuesliProASR.unload()
                return text
            } catch {
                await MuesliProASR.unload()
                throw error
            }
        case .fluidSpeechPro, .nemotronUnified, .nemotronLite, .barkClean, .canary, .lfmAudio:
            guard #available(macOS 15, *), let entry = FluidCatalogModel(rawValue: model.modelID) else {
                throw unsupported(model)
            }
            let runtime = try await ManagedASRModelDownloader.loadValidated(entry.plan, progress: report) {
                try await FluidCatalogRuntime(entry, directory: $0)
            }
            try Task.checkCancellation()
            guard entry == .lite else { return try await runtime.decode(wavURL, canaryPair).text }
            let result = try await MeetingRecordingTranscriber().transcribe(
                url: wavURL, preserveWordTimes: true, infer: { try await runtime.decode($0, canaryPair) },
                progress: { _, _ in })
            if diarize && !result.text.isEmpty {
                let speakers = try await FluidCatalogRuntime.diarize(wavURL) { _ in }
                return AudioFileImportController.formatTranscriptWithSpeakers(
                    transcription: result, diarizationSegments: speakers, meetingStart: Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 0)))
            }
            return result.text
        case .appleSpeech:
            guard #available(macOS 26, *), AppleSpeechAnalyzerTranscriber.isSupportedOnCurrentSystem else {
                throw NativeFileTranscriptionError.unavailable(AppleSpeechAnalyzerError.unavailable.localizedDescription)
            }
            let transcriber = AppleSpeechAnalyzerTranscriber.shared
            let locale = language.map { Locale(identifier: $0 == "zh" ? "zh-CN" : $0) } ?? .current
            _ = try await transcriber.prepare(requestedLocale: locale, progress: report)
            try Task.checkCancellation()
            // SpeechAnalyzer streams the file directly; don't impose the small
            // replay windows required by fixed-context transcription engines.
            return try await transcriber.transcribe(wavURL: wavURL, requestedLocale: locale).text
        case .tinyASR:
            let resolvedPack: TinyASRPack
            if let tinyASRPack {
                guard let matched = TinyASRPackCatalog.pack(id: tinyASRPack) else {
                    throw NativeFileTranscriptionError.unavailable("Unknown TinyASR pack: \(tinyASRPack)")
                }
                resolvedPack = matched
            } else {
                resolvedPack = TinyASRPackCatalog.defaultPack
            }
            if let tinyASRLanguage,
               tinyASRLanguage != TinyASRPackCatalog.autoLanguageCode,
               !resolvedPack.languageCodes.contains(tinyASRLanguage) {
                throw NativeFileTranscriptionError.unavailable(
                    "TinyASR pack '\(resolvedPack.id)' does not support language '\(tinyASRLanguage)'."
                )
            }
            let transcriber = TinyASRBackend()
            do {
                try await transcriber.prepare(pack: resolvedPack, allowDownload: true, progress: report)
                try Task.checkCancellation()
                let result = try await transcriber.transcribe(
                    url: wavURL, pack: resolvedPack, language: tinyASRLanguage
                )
                await transcriber.shutdown()
                return result.text
            } catch {
                await transcriber.shutdown()
                throw error
            }
        case .medASR:
            let transcriber = MedASRTranscriber(license: medASRLicense)
            do {
                try await transcriber.prepare(progress: report)
                let result = try await transcriber.transcribe(wavURL: wavURL)
                await transcriber.shutdown()
                return result.text
            } catch {
                await transcriber.shutdown()
                throw error
            }
        case .cohere, .cohereNano:
            guard #available(macOS 15, *), CohereTranscribeModel.isSupportedHardware else {
                throw unsupported(model)
            }
            let cohereModel = CohereTranscribeModel.resolved(model.modelID)
            return try await transcribeCohereRecording(wavURL: wavURL) { url in
                let transcriber = CohereTranscribeTranscriber()
                do {
                    try await transcriber.prepare(model: cohereModel, progress: report)
                    try Task.checkCancellation()
                    let result = try await transcriber.transcribe(
                        wavURL: url,
                        model: cohereModel,
                        language: .resolved(language)
                    )
                    await transcriber.shutdown()
                    return result.text
                } catch {
                    await transcriber.shutdown()
                    throw error
                }
            }
        case .bodhanCore, .bodhanFlex, .bodhanCoreInt8, .bodhanFlexInt8:
            guard #available(macOS 15, *) else { throw unsupported(model) }
            let transcriber = BodhanTranscriber()
            try await transcriber.prepare(modelID: model.modelID, progress: report)
            try Task.checkCancellation()
            return try await transcriber.transcribe(wavURL: wavURL, modelID: model.modelID).text
        case .gemma4E2B, .gemma4E4B:
            guard #available(macOS 15, *) else { throw unsupported(model) }
            let gemma = Gemma4LiteRTModel.resolved(model.modelID)
            try await Gemma4LiteRTTranscriber.shared.prepare(model: gemma, progress: report)
            try Task.checkCancellation()
            // The native encoder accepts at most 30 seconds. Reuse the app's
            // bounded recording replay and overlap reconciliation for long files.
            return try await transcribeGemmaRecording(wavURL: wavURL) { chunk in
                try await Gemma4LiteRTTranscriber.shared.transcribe(wavURL: chunk, model: gemma).text
            }
        }
    }

    /// Cohere can hallucinate on silence. Reject it before preparing the large
    /// ASR model; detector failures must not silently permit inference.
    static func transcribeCohereRecording(
        wavURL: URL,
        speechDetected: (URL) async throws -> Bool = containsCohereSpeech,
        infer: (URL) async throws -> String
    ) async throws -> String {
        try Task.checkCancellation()
        let hasSpeech = try await speechDetected(wavURL)
        try Task.checkCancellation()
        guard hasSpeech else { return "" }
        return try await infer(wavURL)
    }

    static func containsCohereSpeech(_ url: URL) async throws -> Bool {
        let vad = try await GemmaNativeAudioModels.loadVAD()
        return try await containsCohereSpeech(url, vad: vad)
    }

    static func containsCohereSpeech(_ url: URL, vad: VadManager) async throws -> Bool {
        // Reuse the bounded PCM reader so even long silent inputs don't need
        // to be loaded into a single in-memory sample array for this guard.
        let reader = try DiarizationPCMWindowReader(url: url)
        while let window = try reader.next() {
            if try await vad.process(window.samples).contains(where: { $0.probability > 0.5 }) {
                return true
            }
        }
        return false
    }

    /// Replay emits Float32 WAVs; Gemma's strict reader requires PCM16. Keep
    /// conversion bounded to one replay window and remove it on every exit path.
    static func transcribeGemmaRecording(
        wavURL: URL,
        infer: @escaping @Sendable (URL) async throws -> String
    ) async throws -> String {
        let result = try await MeetingRecordingTranscriber().transcribe(url: wavURL, infer: { chunk in
            let text = try await transcribeGemmaWindow(wavURL: chunk, infer: infer)
            return SpeechTranscriptionResult(text: text, segments: [])
        }, progress: { _, _ in })
        return result.text
    }

    /// Convert one bounded replay window to PCM16 without splitting it again.
    static func transcribeGemmaWindow(
        wavURL: URL,
        infer: @escaping @Sendable (URL) async throws -> String
    ) async throws -> String {
        let samples = try AudioConverter().resampleAudioFile(wavURL)
        let pcmURL = try WavWriter.writeTemporaryWAV(samples: samples)
        defer { try? FileManager.default.removeItem(at: pcmURL) }
        try Task.checkCancellation()
        return try await infer(pcmURL)
    }

    private static func unsupported(_ model: NativeFileTranscriptionModel) -> NativeFileTranscriptionError {
        .unavailable("\(model.rawValue) requires macOS 15 or later.")
    }
}
