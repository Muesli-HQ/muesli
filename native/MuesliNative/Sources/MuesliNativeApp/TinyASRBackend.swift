import CryptoKit
import Foundation
import MuesliCore
import TinyASR
import zlib

enum TinyASRLanguage: String, CaseIterable {
    case english = "en", russian = "ru", ukrainian = "uk"

    var name: String {
        switch self {
        case .english: "English"
        case .russian: "Russian"
        case .ukrainian: "Ukrainian"
        }
    }

    var modelID: String { "tinyasr-" + rawValue }

    var option: BackendOption {
        BackendOption(backend: "tinyasr", model: modelID, label: "TinyASR · \(name)",
                      sizeLabel: "~35 MB", description: "Offline \(name) dictation, live captions and meeting transcripts. One download covers English, Russian and Ukrainian.",
                      recommended: false)
    }
}

actor TinyASRBackend {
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

    // Keep only compressed assets in the managed cache. The runtime reads both
    // files during initialization, so concurrent CLI and app loads can stage independently.
    static func load(directory: URL) throws -> TinyASR.Model {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }

        func extract(_ name: String, size: Int, digest: String) throws -> URL {
            try Task.checkCancellation()
            let source = directory.appendingPathComponent(name + ".gz")
            guard let file = gzopen(source.path, "rb") else { throw CocoaError(.fileReadUnknown) }
            defer { gzclose(file) }
            var data = Data(count: size)
            let count = data.withUnsafeMutableBytes { gzread(file, $0.baseAddress, UInt32(size)) }
            guard count == size, gzgetc(file) == -1, gzeof(file) != 0,
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest
            else { throw CocoaError(.fileReadCorruptFile) }
            let url = staging.appendingPathComponent(name)
            try data.write(to: url)
            return url
        }

        let asrURL = try extract(pack, size: 38_257_705,
            digest: "78ab8bfdf294829dcc804ec9403283bb9ce4e69483ea59812c49ea5934b7ee69")
        let vadURL = try extract(vad, size: 2_204_103,
            digest: "f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31")
        return try TinyASR.Model(asrURL: asrURL, vadURL: vadURL, threads: 4)
    }

    func prepare(directory: URL) throws {
        if model == nil { model = try Self.load(directory: directory) }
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
        let decoder = try model.makeFileRecognizer(language: language.rawValue)
        let pcm = samples.map { min(1, max(-1, $0)) }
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
        let words = try model.transcribe(fileURL: url, language: language.rawValue)
        try Task.checkCancellation()
        return Word.render(words)
    }

    func shutdown() { model = nil }
}
