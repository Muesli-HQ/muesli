import Foundation
import MuesliCore
import Testing
@testable import MuesliNativeApp

@Suite("AutoType model deletion")
struct AutoTypeModelDeletionTests {
    @Test("deleting an inactive model keeps selection and AutoType state unchanged")
    func deletingInactiveModel() {
        let plan = AutoTypeModelDeletionPlan.plan(
            deleting: .qwen35_2b,
            selectedModel: .qwen35_0_8b,
            autoTypeState: .on,
            downloadedModels: [.qwen35_0_8b, .qwen35_2b]
        )
        #expect(plan == AutoTypeModelDeletionPlan(fallbackModel: nil, shouldTurnOffAutoType: false))
    }

    @Test("deleting the selected model switches to another downloaded model when one is available")
    func deletingSelectedModelWithFallback() {
        let plan = AutoTypeModelDeletionPlan.plan(
            deleting: .qwen35_0_8b,
            selectedModel: .qwen35_0_8b,
            autoTypeState: .on,
            downloadedModels: [.qwen35_0_8b, .qwen35_2b]
        )
        #expect(plan == AutoTypeModelDeletionPlan(fallbackModel: .qwen35_2b, shouldTurnOffAutoType: false))
    }

    @Test("deleting the only downloaded selected model turns AutoType off when enabled")
    func deletingLastDownloadedModelWhileOn() {
        let planOn = AutoTypeModelDeletionPlan.plan(
            deleting: .qwen35_0_8b,
            selectedModel: .qwen35_0_8b,
            autoTypeState: .on,
            downloadedModels: [.qwen35_0_8b]
        )
        #expect(planOn == AutoTypeModelDeletionPlan(fallbackModel: nil, shouldTurnOffAutoType: true))

        let planAdding = AutoTypeModelDeletionPlan.plan(
            deleting: .qwen35_0_8b,
            selectedModel: .qwen35_0_8b,
            autoTypeState: .addingInputSource,
            downloadedModels: [.qwen35_0_8b]
        )
        #expect(planAdding == AutoTypeModelDeletionPlan(fallbackModel: nil, shouldTurnOffAutoType: true))
    }

    @Test("deleting the only downloaded selected model while AutoType is off does not toggle AutoType")
    func deletingLastDownloadedModelWhileOff() {
        let plan = AutoTypeModelDeletionPlan.plan(
            deleting: .qwen35_0_8b,
            selectedModel: .qwen35_0_8b,
            autoTypeState: .off,
            downloadedModels: [.qwen35_0_8b]
        )
        #expect(plan == AutoTypeModelDeletionPlan(fallbackModel: nil, shouldTurnOffAutoType: false))
    }

    @Test("removeDirectoryIfPresent removes an existing directory and ignores missing paths")
    func removeDirectoryIfPresent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("autotype-delete-\(UUID())")
        let modelDir = root.appendingPathComponent("qwen3.5-0.8b-base-4bit/rev")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: modelDir.appendingPathComponent("model.safetensors"))
        #expect(FileManager.default.fileExists(atPath: modelDir.path))

        try AutoTypeSetup.removeDirectoryIfPresent(at: modelDir)
        #expect(!FileManager.default.fileExists(atPath: modelDir.path))

        // Deleting an already-removed directory is a no-op.
        try AutoTypeSetup.removeDirectoryIfPresent(at: modelDir)
    }

    @Test("each AutoType model has a unique cotypist-prefixed download ID")
    func downloadIDs() {
        let ids = AutoTypeModel.allCases.map(\.downloadID)
        #expect(Set(ids).count == AutoTypeModel.allCases.count)
        #expect(ids.allSatisfy { $0.hasPrefix("cotypist-") })
    }

    @Test("pending deletions are excluded from AutoType availability and fallback planning")
    @MainActor
    func pendingDeletionsExcludedFromEligibility() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("autotype-eligibility-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try store.migrateIfNeeded()
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store,
            configStore: makeTestConfigStore(supportDirectory: directory)
        )
        let availability = SettingsModelAvailability(
            autoTypeAvailable: true,
            autoTypeModelIDs: [AutoTypeModel.qwen35_0_8b.rawValue, AutoTypeModel.qwen35_2b.rawValue]
        )

        #expect(controller.eligibleAutoTypeModels(availability: availability) == [.qwen35_0_8b, .qwen35_2b])

        // Reserving deletion of Qwen 0.8B excludes it immediately, before the background Task runs.
        let tokenA = try #require(controller.beginModelFileOperation(.deleting, modelID: AutoTypeModel.qwen35_0_8b.downloadID))
        #expect(controller.eligibleAutoTypeModels(availability: availability) == [.qwen35_2b])
        let firstPlan = AutoTypeModelDeletionPlan.plan(
            deleting: .qwen35_0_8b,
            selectedModel: .qwen35_0_8b,
            autoTypeState: .on,
            downloadedModels: Set(controller.eligibleAutoTypeModels(availability: availability))
        )
        #expect(firstPlan == AutoTypeModelDeletionPlan(fallbackModel: .qwen35_2b, shouldTurnOffAutoType: false))

        // Overlapping deletion of Qwen 2B cannot fall back to Qwen 0.8B; AutoType must turn off.
        let tokenB = try #require(controller.beginModelFileOperation(.deleting, modelID: AutoTypeModel.qwen35_2b.downloadID))
        #expect(controller.eligibleAutoTypeModels(availability: availability).isEmpty)
        let secondPlan = AutoTypeModelDeletionPlan.plan(
            deleting: .qwen35_2b,
            selectedModel: .qwen35_2b,
            autoTypeState: .on,
            downloadedModels: Set(controller.eligibleAutoTypeModels(availability: availability))
        )
        #expect(secondPlan == AutoTypeModelDeletionPlan(fallbackModel: nil, shouldTurnOffAutoType: true))

        // Live validation (availability == nil) also rejects a model whose deletion is pending.
        #expect(!controller.isAutoTypeModelAvailable(.qwen35_0_8b))
        #expect(!controller.isAutoTypeModelAvailable(.qwen35_2b))

        controller.endModelFileOperation(tokenA, modelID: AutoTypeModel.qwen35_0_8b.downloadID)
        controller.endModelFileOperation(tokenB, modelID: AutoTypeModel.qwen35_2b.downloadID)
    }
}
