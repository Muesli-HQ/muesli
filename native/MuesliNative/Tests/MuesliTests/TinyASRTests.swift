import Foundation
import Testing
@testable import MuesliNativeApp

struct TinyASRTests {
    @Test func languageVariantsShareOnlyOnePack() {
        let plan = TinyASRBackend.plan()
        #expect(plan.revision.count == 40)
        #expect(plan.selections.count == 1)
        #expect(plan.selections.first?.remoteDirectory == "models")
        #expect(plan.selections.first?.includedPaths == ["en-ru-uk.tzf.gz", "silero_vad.onnx.gz"])
        let models: [NativeFileTranscriptionModel] = [.tinyASR, .tinyASRRussian, .tinyASRUkrainian]
        #expect(([NativeFileTranscriptionModel.tinyASRAuto] + models).map(\.backend) == BackendOption.tinyASRFamily)
        let auto = NativeFileTranscriptionModel.tinyASRAuto.backend
        #expect(auto.inputLanguages.map(\.id) == ["en", "ru", "uk"])
        #expect(auto.managedDownloadIDs == [plan.modelID, TinyASRBackend.detectorPlan().modelID])
        for (model, code) in zip(models, ["en", "ru", "uk"]) {
            #expect(model.modelID == "tinyasr-" + code)
            #expect(model.backend.inputLanguages.map(\.id) == [code])
            #expect(model.backend.managedDownloadIDs == [plan.modelID])
            #expect(model.backend.supportsDictation)
            #expect(model.backend.supportsMeetingTranscription)
            #expect(model.backend.supportsBufferedLiveTranscription)
            #expect(BackendOption.onboarding.contains(model.backend))
        }
    }

    @Test func rejectsDamagedPackBeforeInference() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("invalid".utf8).write(to: directory.appendingPathComponent("en-ru-uk.tzf.gz"))
        let backend = TinyASRBackend()
        await #expect(throws: CocoaError.self) { try await backend.prepare(directory: directory, modelID: TinyASRLanguage.english.modelID) }
    }
}
