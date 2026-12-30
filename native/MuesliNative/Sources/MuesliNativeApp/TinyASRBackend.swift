import CTinyASR
import CryptoKit
import Foundation
import MuesliCore
import TinyASR
import zlib

enum TinyASRLanguage: String, CaseIterable {
    case auto, english = "en", russian = "ru", ukrainian = "uk"

    var name: String {
        switch self {
        case .auto: "Auto Detect"
        case .english: "English"
        case .russian: "Russian"
        case .ukrainian: "Ukrainian"
        }
    }

    var modelID: String { "tinyasr-" + rawValue }

    var option: BackendOption {
        BackendOption(backend: "tinyasr", model: modelID, label: "TinyASR · \(name)",
                      sizeLabel: self == .auto ? "~39 MB" : "~35 MB",
                      description: self == .auto
                        ? "Automatically identify English, Russian or Ukrainian on device with TinyLID."
                        : "Offline \(name) dictation, live captions and meeting transcripts. One download covers English, Russian and Ukrainian.",
                      recommended: false)
    }
}

actor TinyASRBackend {
    private var detector: TinyLanguageDetector?
    private var model: TinyASR.Model?
    private static let pack = "en-ru-uk.tzf"
    private static let vad = "silero_vad.onnx"

    static func plan() -> ManagedASRModelPlan {
        let files = [pack, vad].map { $0 + ".gz" }
        return ManagedASRModelPlan(
            modelID: "tinyasr-en-ru-uk", repository: "TelegramMessenger/TinyASR",
            revision: "0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239",
            cacheDirectory: ManagedASRModelPlans.fluidAudioModelsRoot().appendingPathComponent("tinyasr-en-ru-uk"),
            selections: [.init(remoteDirectory: "models", includedPaths: Set(files), recursive: false)],
            requiredArtifactAlternatives: files.map { [$0] }
        )
    }

    static func detectorPlan() -> ManagedASRModelPlan {
        let file = "tinylid.bin.gz"
        return ManagedASRModelPlan(
            modelID: "tinyasr-lid", repository: plan().repository, revision: plan().revision,
            cacheDirectory: ManagedASRModelPlans.fluidAudioModelsRoot().appendingPathComponent("tinyasr-lid"),
            selections: [.init(remoteDirectory: "models", includedPaths: [file], recursive: false)],
            requiredArtifactAlternatives: [[file]]
        )
    }

    static func plans(for modelID: String) -> [ManagedASRModelPlan] {
        modelID == TinyASRLanguage.auto.modelID ? [plan(), detectorPlan()] : [plan()]
    }

    static func download(modelID: String, progress: ((Double, String?) -> Void)?,
                         progressSnapshot: ModelDownloadProgressHandler? = nil) async throws {
        for asset in plans(for: modelID) {
            try Task.checkCancellation()
            _ = try await ManagedASRModelDownloader.downloadIfNeeded(
                asset, progress: progress, progressSnapshot: progressSnapshot)
        }
    }

    static func extract(_ name: String, from directory: URL, size: Int, digest: String) throws -> Data {
        try Task.checkCancellation()
        let source = directory.appendingPathComponent(name + ".gz")
        guard let file = gzopen(source.path, "rb") else { throw CocoaError(.fileReadUnknown) }
        defer { gzclose(file) }
        var data = Data(count: size)
        let count = data.withUnsafeMutableBytes { gzread(file, $0.baseAddress, UInt32(size)) }
        guard count == size, gzgetc(file) == -1, gzeof(file) != 0,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest
        else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    // Keep only compressed assets in the managed cache. The runtime reads both
    // files during initialization, so concurrent CLI and app loads can stage independently.
    static func load(directory: URL) throws -> TinyASR.Model {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }

        let asrURL = staging.appendingPathComponent(pack)
        let vadURL = staging.appendingPathComponent(vad)
        try extract(pack, from: directory, size: 38_257_705,
            digest: "78ab8bfdf294829dcc804ec9403283bb9ce4e69483ea59812c49ea5934b7ee69").write(to: asrURL)
        try extract(vad, from: directory, size: 2_204_103,
            digest: "f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31").write(to: vadURL)
        return try TinyASR.Model(asrURL: asrURL, vadURL: vadURL, threads: 4)
    }

    func prepare(directory: URL, modelID: String) throws {
        if model == nil { model = try Self.load(directory: directory) }
        if modelID == TinyASRLanguage.auto.modelID, detector == nil {
            let data = try Self.extract("tinylid.bin", from: Self.detectorPlan().cacheDirectory, size: 4_443_098,
                digest: "fd4535843d26625a3267b5ca269e145007c62188da718672930bb409653e64bc")
            let vad = try Self.extract(Self.vad, from: directory, size: 2_204_103,
                digest: "f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31")
            detector = try TinyLanguageDetector(data: data, vad: vad)
        }
    }

    private func readyModel(_ modelID: String) throws -> (TinyASR.Model, TinyASRLanguage) {
        try Task.checkCancellation()
        guard let model, let language = TinyASRLanguage.allCases.first(where: { $0.modelID == modelID }) else {
            throw CocoaError(.fileReadUnknown)
        }
        return (model, language)
    }

    // Muesli owns the rolling window and overlap. Each snapshot needs an
    // independent recognizer so overlapping audio is never appended twice.
    func preview(samples: [Float], modelID: String, timed: Bool) throws -> BufferedTranscriptionWindow {
        let (model, language) = try readyModel(modelID)
        let pcm = samples.map { min(1, max(-1, $0)) }
        let code = language == .auto ? try detect(pcm) : language.rawValue
        guard let code else { return .init(text: "", words: []) }
        let decoder = try model.makeFileRecognizer(language: code)
        let words = try decoder.push(pcm) + decoder.finish()
        try Task.checkCancellation()
        let text = Word.render(words)
        guard timed else { return BufferedTranscriptionWindow(text: text, words: []) }
        return try .aligned(text: text, words: words.map {
            BufferedTranscriptionWord(text: $0.text, start: $0.start, end: $0.end)
        })
    }

    func transcribe(url: URL, modelID: String) throws -> String {
        let (model, language) = try readyModel(modelID)
        var code = language.rawValue
        if language == .auto {
            let reader = try DiarizationPCMWindowReader(url: url)
            var detected: String?
            while detected == nil, let window = try reader.next() {
                try Task.checkCancellation()
                detected = try detect(window.samples)
            }
            guard let detected else { return "" }
            code = detected
        }
        let words = try model.transcribe(fileURL: url, language: code)
        try Task.checkCancellation()
        return Word.render(words)
    }

    private func detect(_ samples: [Float]) throws -> String? {
        guard let detector else { throw CocoaError(.fileReadUnknown) }
        return try detector.detect(samples)
    }

    func shutdown() {
        model = nil
        detector = nil
    }
}

private final class TinyLanguageDetector {
    private let handle: OpaquePointer

    init(data: Data, vad: Data) throws {
        guard let model = data.withUnsafeBytes({ tinylid_load($0.bindMemory(to: UInt8.self).baseAddress, $0.count) })
        else { throw CocoaError(.fileReadCorruptFile) }
        guard vad.withUnsafeBytes({ tinylid_set_vad(model, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }) == 0 else {
            tinylid_free(model)
            throw CocoaError(.fileReadCorruptFile)
        }
        tinylid_set_threads(model, 4)
        handle = model
    }

    deinit { tinylid_free(handle) }

    func detect(_ samples: [Float]) throws -> String? {
        guard !samples.isEmpty else { return nil }
        var code = [CChar](repeating: 0, count: 32)
        switch tinylid_detect(handle, samples, samples.count, "en,ru,uk", &code, code.count, nil) {
        case 0: return nil
        case 1: return String(cString: code)
        default: throw CocoaError(.fileReadCorruptFile)
        }
    }
}
