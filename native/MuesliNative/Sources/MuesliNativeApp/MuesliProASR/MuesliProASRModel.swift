import Foundation
import MuesliCore

enum MuesliProASRModel: String, CaseIterable {
    case pro = "Muesli-HQ/muesli-pro-asr-v1-mlx-8bit"
    case lite = "Muesli-HQ/muesli-lite-asr-v1-mlx-4bit"

    static let backendID = "muesli-pro-asr"

    static var supportsMetal4Runtime: Bool {
        #if arch(arm64)
        if #available(macOS 26, *) { return true }
        #endif
        return false
    }

    static var prefersMetal4Runtime: Bool {
        supportsMetal4Runtime
            && ProcessInfo.processInfo.environment["MUESLI_PRO_ASR_RUNTIME"]?.lowercased() != "mlx"
    }

    var option: BackendOption {
        switch self {
        case .pro:
            return BackendOption(
                backend: Self.backendID,
                model: rawValue,
                label: "Muesli Pro ASR",
                sizeLabel: "~2.0 GB",
                description: "Muesli Pro ASR (8-bit). Transcribes and cleans up English dictation in one pass with maximum accuracy.",
                recommended: true
            )
        case .lite:
            return BackendOption(
                backend: Self.backendID,
                model: rawValue,
                label: "Muesli Lite",
                sizeLabel: "~1.2 GB",
                description: "Fast, lightweight one-pass English dictation and cleanup.",
                recommended: false
            )
        }
    }

    var tierLabel: String {
        switch self {
        case .pro: return "Muesli Pro (q8)"
        case .lite: return "Muesli Lite (q4)"
        }
    }

    var cacheFolderName: String {
        switch self {
        case .pro: return "muesli-pro-asr-v1-mlx-8bit"
        case .lite: return "muesli-lite-asr-v1-mlx-4bit"
        }
    }

    var revision: String {
        switch self {
        case .pro: return "1335c569d0b8f3f8d192db7c571709e772c4e494"
        case .lite: return "21cc4eb248ce7110ccf324e261dd225853787064"
        }
    }

    var dictationSlot: DictationModelSlot {
        DictationModelSlot.slot(id: rawValue)!
    }

    var metalRepository: String {
        dictationSlot.bundled.repo
    }

    // Keep the v1 cache folder names so existing 0.8.8 caches and OTA slot paths remain valid.
    var metalCacheFolderName: String {
        switch self {
        case .pro: return "muesli-pro-asr-v1-metal-q8"
        case .lite: return "muesli-lite-asr-v1-metal-q4"
        }
    }

    var metalRevision: String {
        dictationSlot.bundled.revision
    }

    func mlxDecoderPlan(modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot()) -> ManagedASRModelPlan {
        let files = ["config.json", "model.safetensors", "tokenizer.json", "LICENSE"]
        return ManagedASRModelPlan(
            modelID: cacheFolderName,
            repository: rawValue,
            revision: revision,
            cacheDirectory: modelsRoot.appendingPathComponent(cacheFolderName, isDirectory: true),
            selections: [.init(includedPaths: Set(files))],
            requiredArtifactAlternatives: files.map { [$0] }
        )
    }

    func metalDecoderPlan(modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot()) -> ManagedASRModelPlan {
        let files = ["weights.bin", "index.json", "tokenizer.json", "LICENSE"]
        return ManagedASRModelPlan(
            modelID: metalCacheFolderName,
            repository: metalRepository,
            revision: metalRevision,
            cacheDirectory: modelsRoot.appendingPathComponent(metalCacheFolderName, isDirectory: true),
            selections: [.init(includedPaths: Set(files))],
            requiredArtifactAlternatives: files.map { [$0] }
        )
    }

    func decoderPlan(modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot()) -> ManagedASRModelPlan {
        Self.prefersMetal4Runtime ? metalDecoderPlan(modelsRoot: modelsRoot) : mlxDecoderPlan(modelsRoot: modelsRoot)
    }

    static func isMetalBundle(at directory: URL, fileManager: FileManager = .default) -> Bool {
        fileManager.fileExists(atPath: directory.appendingPathComponent("weights.bin").path)
            && fileManager.fileExists(atPath: directory.appendingPathComponent("index.json").path)
            && fileManager.fileExists(atPath: directory.appendingPathComponent("tokenizer.json").path)
    }

    func isMetalAvailableLocally(
        modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot(),
        fileManager: FileManager = .default
    ) -> Bool {
        let metalDir = metalDecoderPlan(modelsRoot: modelsRoot).cacheDirectory
        return metalDecoderPlan(modelsRoot: modelsRoot).isAvailableLocally(fileManager: fileManager)
            || DictationModelInstallation.installedRelease(
                for: dictationSlot,
                in: metalDir,
                includeLegacyMLX: false,
                fileManager: fileManager
            ) != nil
    }

    func resolvedDecoderDirectory(
        modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot(),
        fileManager: FileManager = .default
    ) -> URL? {
        if Self.prefersMetal4Runtime {
            if isMetalAvailableLocally(modelsRoot: modelsRoot, fileManager: fileManager) {
                return metalDecoderPlan(modelsRoot: modelsRoot).cacheDirectory
            }
            let fallbackMLX = mlxDecoderPlan(modelsRoot: modelsRoot)
            if fallbackMLX.isAvailableLocally(fileManager: fileManager) {
                return fallbackMLX.cacheDirectory
            }
            return nil
        }
        let preferred = mlxDecoderPlan(modelsRoot: modelsRoot)
        return preferred.isAvailableLocally(fileManager: fileManager) ? preferred.cacheDirectory : nil
    }

    private static let requiredEncoderRelativePaths = [
        "coreml/AudioEncoder-fp16.mlmodelc/coremldata.bin",
        "coreml/AudioEncoder-fp16.mlmodelc/metadata.json",
        "coreml/AudioEncoder-fp16.mlmodelc/model.mil",
        "coreml/AudioEncoder-fp16.mlmodelc/weights/weight.bin",
        "assets/config.json",
    ]

    static func encoderPlan(modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot()) -> ManagedASRModelPlan {
        let files = [
            "coreml/AudioEncoder-fp16.mlmodelc",
            "assets/config.json",
        ]
        return ManagedASRModelPlan(
            modelID: "muesli-pro-asr-encoder",
            repository: "FluidInference/lfm3-audio-2b-coreml",
            revision: "f2679c4cc5f854ab5901f6af70d163c4a95ab65c",
            cacheDirectory: modelsRoot.appendingPathComponent("muesli-pro-asr-encoder"),
            selections: [.init(includedPaths: Set(files))],
            requiredArtifactAlternatives: requiredEncoderRelativePaths.map { [$0] }
        )
    }

    private static func hasCompleteEncoder(in directory: URL, fileManager: FileManager) -> Bool {
        requiredEncoderRelativePaths.allSatisfy { rel in
            let url = directory.appendingPathComponent(rel)
            guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? NSNumber else { return false }
            return size.int64Value > 0
        }
    }

    /// Copy-on-write clone (APFS) the shared encoder from an existing verified `lfm3-audio-2b-coreml` cache
    /// into our own `muesli-pro-asr-encoder` directory so users avoid re-downloading 232 MB while remaining
    /// completely independent if LFM3 is later deleted.
    @discardableResult
    static func materializeOwnedEncoderIfPossible(
        modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot(),
        fileManager: FileManager = .default
    ) -> Bool {
        let owned = encoderPlan(modelsRoot: modelsRoot)
        if owned.isAvailableLocally(fileManager: fileManager) {
            return true
        }
        let lfm3Dir = modelsRoot.appendingPathComponent("lfm3-audio-2b-coreml")
        guard hasCompleteEncoder(in: lfm3Dir, fileManager: fileManager) else {
            return false
        }
        let staging = modelsRoot.appendingPathComponent(".muesli-pro-asr-encoder-clone-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: staging) }
        do {
            try fileManager.createDirectory(at: staging.appendingPathComponent("coreml"), withIntermediateDirectories: true)
            try fileManager.createDirectory(at: staging.appendingPathComponent("assets"), withIntermediateDirectories: true)
            try fileManager.copyItem(
                at: lfm3Dir.appendingPathComponent("coreml/AudioEncoder-fp16.mlmodelc"),
                to: staging.appendingPathComponent("coreml/AudioEncoder-fp16.mlmodelc")
            )
            try fileManager.copyItem(
                at: lfm3Dir.appendingPathComponent("assets/config.json"),
                to: staging.appendingPathComponent("assets/config.json")
            )
            guard hasCompleteEncoder(in: staging, fileManager: fileManager) else { return false }
            if fileManager.fileExists(atPath: owned.cacheDirectory.path) {
                try fileManager.removeItem(at: owned.cacheDirectory)
            }
            try fileManager.moveItem(at: staging, to: owned.cacheDirectory)
            return owned.isAvailableLocally(fileManager: fileManager)
        } catch {
            return false
        }
    }

    static func resolvedEncoderDirectory(
        modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot(),
        fileManager: FileManager = .default
    ) -> URL? {
        let owned = encoderPlan(modelsRoot: modelsRoot)
        if owned.isAvailableLocally(fileManager: fileManager) {
            return owned.cacheDirectory
        }
        return nil
    }

    func plans(
        modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot(),
        fileManager: FileManager = .default
    ) -> [ManagedASRModelPlan] {
        // Keep an already-installed MLX decoder working offline / without forcing a surprise
        // 1-2 GB Metal download during startup or dictation; fresh downloads on macOS 26+ get Metal 4.
        let activeDecoderPlan: ManagedASRModelPlan
        if Self.prefersMetal4Runtime,
           !isMetalAvailableLocally(modelsRoot: modelsRoot, fileManager: fileManager),
           mlxDecoderPlan(modelsRoot: modelsRoot).isAvailableLocally(fileManager: fileManager) {
            activeDecoderPlan = mlxDecoderPlan(modelsRoot: modelsRoot)
        } else {
            activeDecoderPlan = decoderPlan(modelsRoot: modelsRoot)
        }
        if Self.materializeOwnedEncoderIfPossible(modelsRoot: modelsRoot, fileManager: fileManager) {
            return [activeDecoderPlan]
        }
        return [activeDecoderPlan, Self.encoderPlan(modelsRoot: modelsRoot)]
    }

    private static let metalCommitLock = NSLock()

    static func prepareFreshMetalStagingIfNeeded(
        for model: MuesliProASRModel,
        release: DictationModelRelease,
        slot: DictationModelSlot,
        modelsRoot: URL,
        fileManager: FileManager = .default
    ) throws -> URL? {
        metalCommitLock.lock()
        defer { metalCommitLock.unlock() }
        if model.isMetalAvailableLocally(modelsRoot: modelsRoot, fileManager: fileManager)
            || model.mlxDecoderPlan(modelsRoot: modelsRoot).isAvailableLocally(fileManager: fileManager) {
            return nil
        }
        return try DictationModelInstallation.prepareStaging(
            for: release,
            liveDirectory: slot.liveDirectory(modelsRoot: modelsRoot),
            installed: nil,
            fileManager: fileManager
        )
    }

    static func commitMetalReleaseIfNeeded(
        _ release: DictationModelRelease,
        slot: DictationModelSlot,
        staging: URL,
        liveDirectory: URL,
        fileManager: FileManager = .default
    ) throws {
        metalCommitLock.lock()
        defer { metalCommitLock.unlock() }
        if DictationModelInstallation.installedRelease(
            for: slot,
            in: liveDirectory,
            includeLegacyMLX: false,
            fileManager: fileManager
        ) != nil {
            try? fileManager.removeItem(at: staging)
            return
        }
        try DictationModelInstallation.commit(
            release,
            staging: staging,
            liveDirectory: liveDirectory,
            fileManager: fileManager
        )
    }

    /// Downloads the shared encoder plus the active decoder. Fresh Metal 4 installs stage
    /// the release and stamp `.muesli-dictation-release.json` on commit; existing v1 Metal
    /// or legacy MLX installs are left untouched.
    func ensureDownloaded(
        modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot(),
        release preferredRelease: DictationModelRelease? = nil,
        progress: ((Double, String?) -> Void)? = nil,
        progressSnapshot: ModelDownloadProgressHandler? = nil,
        coordinator: ModelDownloadCoordinator = .shared,
        fileManager: FileManager = .default
    ) async throws {
        if !Self.materializeOwnedEncoderIfPossible(modelsRoot: modelsRoot, fileManager: fileManager) {
            try Task.checkCancellation()
            _ = try await ManagedASRModelDownloader.downloadIfNeeded(
                Self.encoderPlan(modelsRoot: modelsRoot),
                progress: progress,
                progressSnapshot: progressSnapshot,
                coordinator: coordinator
            )
        }
        if Self.prefersMetal4Runtime {
            if isMetalAvailableLocally(modelsRoot: modelsRoot, fileManager: fileManager) {
                return
            }
            if mlxDecoderPlan(modelsRoot: modelsRoot).isAvailableLocally(fileManager: fileManager) {
                return
            }
            if ManagedASRModelDownloader.localOnly {
                throw CocoaError(.fileNoSuchFile)
            }
            let slot = dictationSlot
            let release: DictationModelRelease
            if let preferredRelease,
               preferredRelease.slot == slot.id,
               preferredRelease.runtime == slot.runtime {
                release = preferredRelease
            } else {
                release = slot.bundled
            }
            let live = slot.liveDirectory(modelsRoot: modelsRoot)
            guard let staging = try Self.prepareFreshMetalStagingIfNeeded(
                for: self,
                release: release,
                slot: slot,
                modelsRoot: modelsRoot,
                fileManager: fileManager
            ) else {
                return
            }
            try await coordinator.download(
                release.manifest(id: slot.cacheFolderName),
                to: staging
            ) { snapshot in
                progressSnapshot?(snapshot)
                if let fraction = snapshot.fractionCompleted {
                    progress?(fraction, snapshot.message)
                }
            }
            try Task.checkCancellation()
            try Self.commitMetalReleaseIfNeeded(
                release,
                slot: slot,
                staging: staging,
                liveDirectory: live,
                fileManager: fileManager
            )
        } else {
            try Task.checkCancellation()
            _ = try await ManagedASRModelDownloader.downloadIfNeeded(
                mlxDecoderPlan(modelsRoot: modelsRoot),
                progress: progress,
                progressSnapshot: progressSnapshot,
                coordinator: coordinator
            )
        }
    }

    func isAvailableLocally(
        modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot(),
        fileManager: FileManager = .default
    ) -> Bool {
        resolvedDecoderDirectory(modelsRoot: modelsRoot, fileManager: fileManager) != nil
            && Self.resolvedEncoderDirectory(modelsRoot: modelsRoot, fileManager: fileManager) != nil
    }

    func deleteOwnedArtifacts(
        modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot(),
        fileManager: FileManager = .default
    ) throws {
        let metalDir = metalDecoderPlan(modelsRoot: modelsRoot).cacheDirectory
        try metalDecoderPlan(modelsRoot: modelsRoot).delete(fileManager: fileManager)
        for auxiliary in DictationModelInstallation.auxiliaryDirectories(of: metalDir, fileManager: fileManager) {
            try? fileManager.removeItem(at: auxiliary)
        }
        try mlxDecoderPlan(modelsRoot: modelsRoot).delete(fileManager: fileManager)
        // Remove the shared encoder only if no sibling Muesli Pro ASR variant remains installed
        // under either runtime format (Metal or MLX), regardless of runtime override env vars.
        let anySiblingInstalled = Self.allCases.contains { sibling in
            sibling != self && (
                sibling.isMetalAvailableLocally(modelsRoot: modelsRoot, fileManager: fileManager)
                    || sibling.mlxDecoderPlan(modelsRoot: modelsRoot).isAvailableLocally(fileManager: fileManager)
            )
        }
        if !anySiblingInstalled {
            try? Self.encoderPlan(modelsRoot: modelsRoot).delete(fileManager: fileManager)
        }
    }

    static func downloadIDs(for option: BackendOption) -> [String] {
        guard let entry = MuesliProASRModel(rawValue: option.model) else { return [option.model] }
        return [entry.decoderPlan().modelID, encoderPlan().modelID]
    }
}
