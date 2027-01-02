import Foundation
import MuesliCore

/// One immutable build of a Muesli-administered dictation model.
///
/// A dictation *slot* (a `BackendOption.model` id such as Cohere Transcribe 2)
/// keeps its user-facing selection across releases; only the weights move.
/// Releases are ordered by `sequence`, so a new quantization or weight export
/// can reach installed users through the Sparkle-signed model catalog without
/// shipping a new app.
struct DictationModelRelease: Codable, Equatable, Sendable {
    /// Inference runtime a release targets. A catalog entry naming a runtime its
    /// slot does not use is ignored so weights can never be pointed at the wrong engine.
    enum Runtime: String, Codable, Sendable {
        case cohereMetal4 = "cohere-metal4"
        case muesliProMetal4 = "muesli-pro-metal4"

        var requiredFilenames: Set<String> {
            switch self {
            case .cohereMetal4:
                return ["weights.bin", "index.json", "vocab.json", "alignment.json"]
            case .muesliProMetal4:
                return ["weights.bin", "index.json", "tokenizer.json", "LICENSE"]
            }
        }

        var backendReservationKey: String {
            switch self {
            case .cohereMetal4:
                return CohereTranscribeModel.backendID
            case .muesliProMetal4:
                return MuesliProASRModel.backendID
            }
        }
    }

    struct File: Codable, Equatable, Sendable {
        let path: String
        let size: Int64
        let sha256: String
    }

    let slot: String
    let version: String
    let sequence: Int
    let runtime: Runtime
    let repo: String
    let revision: String
    let files: [File]
    var notes: String?
    var minimumAppVersion: String?
    var minimumMacOSVersion: Int?

    enum CodingKeys: String, CodingKey {
        case slot, version, sequence, runtime, repo, revision, files, notes
        case minimumAppVersion = "minimum_app_version"
        case minimumMacOSVersion = "minimum_macos_version"
    }

    init(
        slot: String,
        version: String,
        sequence: Int,
        runtime: Runtime,
        notes: String? = nil,
        minimumAppVersion: String? = nil,
        minimumMacOSVersion: Int? = nil,
        _ repo: String,
        _ revision: String,
        _ files: [(String, Int64, String)]
    ) {
        self.slot = slot
        self.version = version
        self.sequence = sequence
        self.runtime = runtime
        self.repo = repo
        self.revision = revision
        self.files = files.map { File(path: $0.0, size: $0.1, sha256: $0.2) }
        self.notes = notes
        self.minimumAppVersion = minimumAppVersion
        self.minimumMacOSVersion = minimumMacOSVersion
    }

    /// Bytes that must be fetched to move from `installed` to this release.
    /// Files with an identical path and digest are APFS-cloned from the live install.
    func downloadByteCount(replacing installed: DictationModelRelease?) -> Int64 {
        let reusable = Set((installed?.files ?? []).map { $0.path + "\u{0}" + $0.sha256 })
        return files
            .filter { !reusable.contains($0.path + "\u{0}" + $0.sha256) }
            .reduce(0) { $0 + $1.size }
    }

    /// Checks that every file in this release exists at `directory` with its expected size.
    func isPresent(at directory: URL, fileManager: FileManager = .default) -> Bool {
        for file in files {
            let url = directory.appendingPathComponent(file.path)
            guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value,
                  size == file.size else {
                return false
            }
        }
        return true
    }

    /// Builds a `ModelDownloadManifest` for `ModelDownloadCoordinator` with full SHA-256 verification.
    func manifest(id: String) -> ModelDownloadManifest {
        let entries = files.map { file in
            let encodedPath = file.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file.path
            let url = URL(string: "https://huggingface.co/\(repo)/resolve/\(revision)/\(encodedPath)")!
            return ModelDownloadFile(
                relativePath: file.path,
                remoteURL: url,
                expectedByteCount: file.size,
                sha256: file.sha256
            )
        }
        return ModelDownloadManifest(id: id, version: revision, files: entries)
    }

    /// Rejects anything the app could not run safely: wrong runtime, foreign repo,
    /// path traversal, unpinned digests, or an unmet app / macOS version floor.
    func validationFailure(
        for slot: DictationModelSlot,
        appVersion: String,
        macOSMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    ) -> String? {
        guard self.slot == slot.id else { return "slot mismatch" }
        guard runtime == slot.runtime else { return "runtime \(runtime.rawValue) does not match \(slot.runtime.rawValue)" }
        guard sequence > 0, !version.isEmpty else { return "missing version" }
        let repoParts = repo.split(separator: "/", omittingEmptySubsequences: false)
        guard repo.hasPrefix("Muesli-HQ/"), repoParts.count == 2,
              repo.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_./".contains($0)) }),
              repoParts[1].first.map({ $0.isLetter || $0.isNumber }) == true else {
            return "untrusted repository \(repo)"
        }
        guard revision.count == 40, revision.allSatisfy(\.isHexDigit) else {
            return "revision is not a commit hash"
        }
        var seen = Set<String>()
        for file in files {
            guard !file.path.isEmpty, !file.path.contains("/"), !file.path.hasPrefix("."),
                  file.path.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }),
                  seen.insert(file.path).inserted else {
                return "invalid file path \(file.path)"
            }
            guard file.size > 0, file.sha256.count == 64, file.sha256.allSatisfy(\.isHexDigit),
                  file.sha256 == file.sha256.lowercased() else {
                return "invalid digest for \(file.path)"
            }
        }
        let missingRequired = runtime.requiredFilenames.subtracting(seen)
        guard missingRequired.isEmpty else {
            return "missing required files: \(missingRequired.sorted().joined(separator: ", "))"
        }
        if let minimumMacOSVersion {
            guard minimumMacOSVersion >= 14 else {
                return "invalid minimum macOS version \(minimumMacOSVersion)"
            }
            if macOSMajorVersion < minimumMacOSVersion {
                return "requires macOS \(minimumMacOSVersion)"
            }
        }
        if let minimumAppVersion {
            let parts = minimumAppVersion.split(separator: ".", omittingEmptySubsequences: false)
            guard !parts.isEmpty, parts.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) && Int($0) != nil }) else {
                return "invalid minimum app version \(minimumAppVersion)"
            }
            if CleanupModelRelease.compareVersions(appVersion, minimumAppVersion) == .orderedAscending {
                return "requires app \(minimumAppVersion)"
            }
        }
        return nil
    }
}

/// A dictation model whose weights Muesli publishes and can update in place via the signed catalog.
struct DictationModelSlot: Sendable {
    let id: String
    let runtime: DictationModelRelease.Runtime
    /// Newest release this app build knows about without the network.
    let bundled: DictationModelRelease
    /// Releases shipped before dictation release markers existed, matched by file sizes.
    let unmarkedLegacy: [DictationModelRelease]
    let cacheFolderName: String

    static let cohereStandardID = CohereTranscribeModel.standard.rawValue
    static let cohereNanoID = CohereTranscribeModel.nano.rawValue
    static let muesliProID = MuesliProASRModel.pro.rawValue
    static let muesliLiteID = MuesliProASRModel.lite.rawValue

    static let all: [DictationModelSlot] = [
        DictationModelSlot(
            id: cohereStandardID,
            runtime: .cohereMetal4,
            bundled: .cohereStandardMetalV2,
            unmarkedLegacy: [.cohereStandardMetalV2, .cohereStandardMetalV1],
            cacheFolderName: CohereTranscribeModel.standard.metalCacheFolderName
        ),
        DictationModelSlot(
            id: cohereNanoID,
            runtime: .cohereMetal4,
            bundled: .cohereNanoMetalV2,
            unmarkedLegacy: [.cohereNanoMetalV2, .cohereNanoMetalV1],
            cacheFolderName: CohereTranscribeModel.nano.metalCacheFolderName
        ),
        DictationModelSlot(
            id: muesliProID,
            runtime: .muesliProMetal4,
            bundled: .muesliProMetalV2,
            unmarkedLegacy: [.muesliProMetalV1],
            cacheFolderName: MuesliProASRModel.pro.metalCacheFolderName
        ),
        DictationModelSlot(
            id: muesliLiteID,
            runtime: .muesliProMetal4,
            bundled: .muesliLiteMetalV2,
            unmarkedLegacy: [.muesliLiteMetalV1],
            cacheFolderName: MuesliProASRModel.lite.metalCacheFolderName
        ),
    ]

    /// Whether this slot's catalog runtime is runnable on the current hardware/OS.
    var isSupportedOnCurrentOS: Bool {
        switch runtime {
        case .cohereMetal4:
            return CohereTranscribeModel.prefersMetal4Runtime
        case .muesliProMetal4:
            return MuesliProASRModel.prefersMetal4Runtime
        }
    }

    static var supported: [DictationModelSlot] {
        all.filter(\.isSupportedOnCurrentOS)
    }

    func liveDirectory(modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot()) -> URL {
        modelsRoot.appendingPathComponent(cacheFolderName, isDirectory: true)
    }

    /// True when the user has a complete legacy MLX install for this slot on disk
    /// (and no Metal 4 bundle yet), so the Models UI can offer an opt-in upgrade.
    func hasLegacyMLXInstall(
        modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot(),
        fileManager: FileManager = .default
    ) -> Bool {
        switch runtime {
        case .cohereMetal4:
            guard let model = CohereTranscribeModel(rawValue: id) else { return false }
            return model.mlxPlan(modelsRoot: modelsRoot).isAvailableLocally(fileManager: fileManager)
        case .muesliProMetal4:
            guard let model = MuesliProASRModel(rawValue: id) else { return false }
            return model.mlxDecoderPlan(modelsRoot: modelsRoot).isAvailableLocally(fileManager: fileManager)
                && MuesliProASRModel.resolvedEncoderDirectory(modelsRoot: modelsRoot, fileManager: fileManager) != nil
        }
    }

    static func slot(id: String) -> DictationModelSlot? {
        all.first { $0.id == id }
    }
}

/// On-disk state of a managed dictation model.
///
/// Every OTA update downloads into a sibling staging folder, stamps `markerFilename`,
/// then atomically swaps into place so the live folder is always complete and dictation
/// keeps working until the swap finishes.
enum DictationModelInstallation {
    static let markerFilename = ".muesli-dictation-release.json"
    private static let stagingInfix = ".pending-"
    private static let retiredInfix = ".retired-"

    static func installedRelease(
        for slot: DictationModelSlot,
        in directory: URL,
        includeLegacyMLX: Bool = false,
        fileManager: FileManager = .default
    ) -> DictationModelRelease? {
        if let data = try? Data(contentsOf: directory.appendingPathComponent(markerFilename)),
           let release = try? JSONDecoder().decode(DictationModelRelease.self, from: data),
           release.slot == slot.id, release.runtime == slot.runtime,
           release.isPresent(at: directory, fileManager: fileManager) {
            return release
        }
        // Recognize an initial Metal 4 install downloaded before marker stamping existed
        // using `unmarkedLegacy` so same-size v1 installs still offer the v2 update instead
        // of being misidentified as `slot.bundled`. Refuse folders with active download state.
        if !fileManager.fileExists(atPath: directory.appendingPathComponent(".muesli-download-state.json").path),
           let legacy = slot.unmarkedLegacy.first(where: { $0.isPresent(at: directory, fileManager: fileManager) }) {
            return legacy
        }
        // Recognize a legacy MLX install on macOS 26+ as sequence 0 so the Models UI
        // offers an explicit opt-in upgrade to Metal 4 without auto-downloading at launch.
        if includeLegacyMLX {
            let modelsRoot = directory.deletingLastPathComponent()
            if slot.hasLegacyMLXInstall(modelsRoot: modelsRoot, fileManager: fileManager) {
                return DictationModelRelease.legacyMLXPlaceholder(for: slot)
            }
        }
        return nil
    }

    static func stagingDirectory(for release: DictationModelRelease, liveDirectory: URL) -> URL {
        liveDirectory.deletingLastPathComponent()
            .appendingPathComponent(liveDirectory.lastPathComponent + stagingInfix + release.revision.prefix(12), isDirectory: true)
    }

    /// Creates the staging folder and APFS-clones unchanged files from the live install
    /// so an update fetches only what changed.
    static func prepareStaging(
        for release: DictationModelRelease,
        liveDirectory: URL,
        installed: DictationModelRelease?,
        fileManager: FileManager = .default
    ) throws -> URL {
        let staging = stagingDirectory(for: release, liveDirectory: liveDirectory)
        for stale in siblingDirectories(of: liveDirectory, infix: stagingInfix, fileManager: fileManager) where stale != staging {
            try? fileManager.removeItem(at: stale)
        }
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        guard let installed else { return staging }
        let installedDigests = Dictionary(installed.files.map { ($0.path, $0.sha256) }, uniquingKeysWith: { first, _ in first })
        for file in release.files where installedDigests[file.path] == file.sha256 {
            let target = staging.appendingPathComponent(file.path)
            guard !fileManager.fileExists(atPath: target.path) else { continue }
            do {
                try fileManager.copyItem(at: liveDirectory.appendingPathComponent(file.path), to: target)
            } catch {
                fputs("[muesli-native] dictation update could not reuse \(file.path); downloading it: \(error.localizedDescription)\n", stderr)
            }
        }
        return staging
    }

    /// Stamps a verified staging folder and atomically swaps it into the live location.
    /// Restores the previous build if the swap fails.
    static func commit(
        _ release: DictationModelRelease,
        staging: URL,
        liveDirectory: URL,
        fileManager: FileManager = .default
    ) throws {
        guard release.isPresent(at: staging, fileManager: fileManager) else {
            throw NSError(
                domain: "DictationModelInstallation",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "The downloaded dictation model is incomplete."]
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(release).write(to: staging.appendingPathComponent(markerFilename), options: .atomic)
        try? fileManager.removeItem(at: staging.appendingPathComponent(".muesli-download-state.json"))

        var retired: URL?
        if fileManager.fileExists(atPath: liveDirectory.path) {
            let aside = liveDirectory.deletingLastPathComponent()
                .appendingPathComponent(liveDirectory.lastPathComponent + retiredInfix + UUID().uuidString, isDirectory: true)
            try fileManager.moveItem(at: liveDirectory, to: aside)
            retired = aside
        }
        do {
            try fileManager.moveItem(at: staging, to: liveDirectory)
        } catch {
            if let retired {
                do {
                    try fileManager.moveItem(at: retired, to: liveDirectory)
                } catch let restoreError {
                    fputs("[muesli-native] dictation update could not restore \(retired.lastPathComponent): \(restoreError.localizedDescription)\n", stderr)
                }
            }
            throw error
        }
        if let retired { try? fileManager.removeItem(at: retired) }
    }

    /// Undoes a swap cut short between its two moves; returns true if a model was restored.
    @discardableResult
    static func recoverInterruptedSwap(
        for slot: DictationModelSlot,
        liveDirectory: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let retired = siblingDirectories(of: liveDirectory, infix: retiredInfix, fileManager: fileManager)
        guard !retired.isEmpty else { return false }
        var restored = false
        if !fileManager.fileExists(atPath: liveDirectory.path),
           let complete = retired.first(where: {
               installedRelease(for: slot, in: $0, includeLegacyMLX: false, fileManager: fileManager) != nil
           }) {
            restored = (try? fileManager.moveItem(at: complete, to: liveDirectory)) != nil
        }
        if fileManager.fileExists(atPath: liveDirectory.path) {
            for leftover in retired where fileManager.fileExists(atPath: leftover.path) {
                try? fileManager.removeItem(at: leftover)
            }
        }
        return restored
    }

    static func auxiliaryDirectories(of liveDirectory: URL, fileManager: FileManager = .default) -> [URL] {
        siblingDirectories(of: liveDirectory, infix: stagingInfix, fileManager: fileManager)
            + siblingDirectories(of: liveDirectory, infix: retiredInfix, fileManager: fileManager)
    }

    private static func siblingDirectories(of liveDirectory: URL, infix: String, fileManager: FileManager) -> [URL] {
        let parent = liveDirectory.deletingLastPathComponent()
        let prefix = liveDirectory.lastPathComponent + infix
        let names = (try? fileManager.contentsOfDirectory(atPath: parent.path)) ?? []
        return names.filter { $0.hasPrefix(prefix) }.map { parent.appendingPathComponent($0, isDirectory: true) }
    }
}

// MARK: - Releases known to this build

extension DictationModelRelease {
    /// Synthetic sequence-0 release representing a cached legacy MLX install on macOS 26+.
    /// Its empty file list ensures `downloadByteCount` reports the full Metal 4 bundle size
    /// and `prepareStaging` downloads every Metal file fresh without disturbing MLX until swap.
    static func legacyMLXPlaceholder(for slot: DictationModelSlot) -> Self {
        Self(
            slot: slot.id,
            version: "Legacy (MLX)",
            sequence: 0,
            runtime: slot.runtime,
            slot.bundled.repo,
            String(repeating: "0", count: 40),
            []
        )
    }

    static let cohereStandardMetalV2 = Self(
        slot: DictationModelSlot.cohereStandardID,
        version: "Cohere Transcribe 2",
        sequence: 2,
        runtime: .cohereMetal4,
        notes: "Adds DFlash 2 speculative decoding (~31 MB download) — ~43% faster overall (~3.3× faster decoding) with identical output quality and minimal memory overhead (macOS 26+).",
        minimumAppVersion: "0.8.10",
        minimumMacOSVersion: 26,
        "Muesli-HQ/cohere-transcribe-2.0-metal-q8q4",
        "323f5b652fa17c6ceb2b2ae5d0b3f01020d8fa8f",
        [
            ("weights.bin", 2_192_146_432, "86679bb806e381f26bdfd236b4a13e85e1845bccf8cea9a63557d2a0a9503a36"),
            ("index.json", 181_231, "2d61820cee343bec6c8cc7f587ccc87dd4fb8d1ba2fa9dd4dc4095bdf3ce2838"),
            ("vocab.json", 170_589, "71fdbd5e26b07d5310d59ab46e3dda6e2bc9f143e9ed21a4c47b14ab1604517e"),
            ("alignment.json", 599_106, "8d9588869cf05c4244e33fd797fafb38677d30ff9fc18f27f50a805d228551f3"),
            ("draft.bin", 32_079_872, "147754eb8c917cf9b5c8058518691926150bdffa702e5ef09fa30a379cf5520d"),
            ("draft_index.json", 9_939, "425a4732974296ba2c1f72df76fd3e172642122223c1832fd8724f971c9c5378"),
        ]
    )

    static let cohereStandardMetalV1 = Self(
        slot: DictationModelSlot.cohereStandardID,
        version: "Cohere Transcribe 2",
        sequence: 1,
        runtime: .cohereMetal4,
        notes: "Native Metal 4 engine with 10 ms word timestamps — 2× faster on Apple Silicon (macOS 26+).",
        minimumAppVersion: "0.8.7",
        minimumMacOSVersion: 26,
        "Muesli-HQ/cohere-transcribe-2.0-metal-q8q4",
        "28653b354d35fb964ddb6d894d9990d6422f0dc0",
        [
            ("weights.bin", 2_192_146_432, "86679bb806e381f26bdfd236b4a13e85e1845bccf8cea9a63557d2a0a9503a36"),
            ("index.json", 181_231, "2d61820cee343bec6c8cc7f587ccc87dd4fb8d1ba2fa9dd4dc4095bdf3ce2838"),
            ("vocab.json", 170_589, "71fdbd5e26b07d5310d59ab46e3dda6e2bc9f143e9ed21a4c47b14ab1604517e"),
            ("alignment.json", 599_106, "8d9588869cf05c4244e33fd797fafb38677d30ff9fc18f27f50a805d228551f3"),
        ]
    )

    static let cohereNanoMetalV2 = Self(
        slot: DictationModelSlot.cohereNanoID,
        version: "Cohere Transcribe 2 Nano",
        sequence: 2,
        runtime: .cohereMetal4,
        notes: "Adds DFlash 2 speculative decoding (~30 MB download) — ~64% faster overall (~2.5× faster decoding) with minimal memory overhead (macOS 26+).",
        minimumAppVersion: "0.8.10",
        minimumMacOSVersion: 26,
        "Muesli-HQ/cohere-transcribe-2.0-nano-metal-q8q4",
        "262ababaf0dff0075d39f9aee99b7442644d8aca",
        [
            ("weights.bin", 484_884_480, "c32f944353bd0b442c26bc0d7d7488d3707e336854e6038283236fb64047bd91"),
            ("index.json", 93_690, "de8e0889760a76b8f28f29ce78341ef1bde7f123b2ca338f1ef4935d7de87bb3"),
            ("vocab.json", 170_589, "71fdbd5e26b07d5310d59ab46e3dda6e2bc9f143e9ed21a4c47b14ab1604517e"),
            ("alignment.json", 599_106, "8d9588869cf05c4244e33fd797fafb38677d30ff9fc18f27f50a805d228551f3"),
            ("draft.bin", 31_424_512, "aae620b1e180b3e71adb729a43bfa36d1035a225dc133464974214a7b635cfab"),
            ("draft_index.json", 9_675, "31841632415b0fcad0d30fc9bba903c388dcdbbdd6b229ea9213d4e30abe5a95"),
        ]
    )

    static let cohereNanoMetalV1 = Self(
        slot: DictationModelSlot.cohereNanoID,
        version: "Cohere Transcribe 2 Nano",
        sequence: 1,
        runtime: .cohereMetal4,
        notes: "Native Metal 4 engine with 10 ms word timestamps — 2.3× faster on Apple Silicon (macOS 26+).",
        minimumAppVersion: "0.8.7",
        minimumMacOSVersion: 26,
        "Muesli-HQ/cohere-transcribe-2.0-nano-metal-q8q4",
        "042544cad3afbb6f2a87b1b892d0ca0bb5d420c8",
        [
            ("weights.bin", 484_884_480, "c32f944353bd0b442c26bc0d7d7488d3707e336854e6038283236fb64047bd91"),
            ("index.json", 93_690, "de8e0889760a76b8f28f29ce78341ef1bde7f123b2ca338f1ef4935d7de87bb3"),
            ("vocab.json", 170_589, "71fdbd5e26b07d5310d59ab46e3dda6e2bc9f143e9ed21a4c47b14ab1604517e"),
            ("alignment.json", 599_106, "8d9588869cf05c4244e33fd797fafb38677d30ff9fc18f27f50a805d228551f3"),
        ]
    )

    static let muesliProMetalV2 = Self(
        slot: DictationModelSlot.muesliProID,
        version: "Muesli Pro ASR v2",
        sequence: 2,
        runtime: .muesliProMetal4,
        notes: "Higher accuracy in noisy environments, plus improved casual self-corrections, coding terms, lists, and global English emails/currencies (Metal 4, macOS 26+).",
        minimumAppVersion: "0.8.7",
        minimumMacOSVersion: 26,
        "Muesli-HQ/muesli-pro-asr-v2-metal-q8",
        "16a35862598eb0cb99fdf6f68bca756ebb5b5f1f",
        [
            ("weights.bin", 1_732_804_608, "314cf38496a80f59fe24c0c8a6e35d4cc621e2a532e5df87cc35d9c2d274042c"),
            ("index.json", 41_341, "6f6fb230641f572f6ee910e6110e43246d053b9076af9b597e008fcd33f34c4f"),
            ("tokenizer.json", 17_908_634, "41927bd314d17d7d7fadb44e10cd0919f7b71528d7741596d8cbd15c6945ec44"),
            ("LICENSE", 10_574, "4d28ca14dedc0b3d0fcc2b3339f0e79931faa33874f3d24f522183a8fc70068c"),
        ]
    )

    static let muesliProMetalV1 = Self(
        slot: DictationModelSlot.muesliProID,
        version: "Muesli Pro ASR",
        sequence: 1,
        runtime: .muesliProMetal4,
        notes: "Native Metal 4 engine — faster dictation and 5× lower RAM (~500 MB vs ~2.5 GB) with identical accuracy (macOS 26+).",
        minimumAppVersion: "0.8.7",
        minimumMacOSVersion: 26,
        "Muesli-HQ/muesli-pro-asr-v1-metal-q8",
        "238d5fe9677c49c6a971d067ae0cc3e7171cf356",
        [
            ("weights.bin", 1_732_804_608, "82148c31ce556b87706702135554308d7464ab6085c1df88dd97923517dfa48a"),
            ("index.json", 41_341, "6f6fb230641f572f6ee910e6110e43246d053b9076af9b597e008fcd33f34c4f"),
            ("tokenizer.json", 17_908_634, "41927bd314d17d7d7fadb44e10cd0919f7b71528d7741596d8cbd15c6945ec44"),
            ("LICENSE", 10_574, "4d28ca14dedc0b3d0fcc2b3339f0e79931faa33874f3d24f522183a8fc70068c"),
        ]
    )

    static let muesliLiteMetalV2 = Self(
        slot: DictationModelSlot.muesliLiteID,
        version: "Muesli Lite v2",
        sequence: 2,
        runtime: .muesliProMetal4,
        notes: "Higher accuracy in noisy environments, plus improved casual self-corrections, coding terms, lists, and global English emails/currencies in a compact ~1 GB Metal 4 bundle (macOS 26+).",
        minimumAppVersion: "0.8.7",
        minimumMacOSVersion: 26,
        "Muesli-HQ/muesli-lite-asr-v2-metal-q4",
        "31bf996c58091e5050e831e903bd0028d5f2cadc",
        [
            ("weights.bin", 973_799_424, "0bfce240cfcc441370f42a1786ebecd07ebbd2d3d68b8dd7d452904cc3993ad9"),
            ("index.json", 44_916, "1e8fcaf6618c409cb669dca2c663af3331e8b6152c092ac1403bfc9be2ccea69"),
            ("tokenizer.json", 17_908_634, "41927bd314d17d7d7fadb44e10cd0919f7b71528d7741596d8cbd15c6945ec44"),
            ("LICENSE", 10_574, "4d28ca14dedc0b3d0fcc2b3339f0e79931faa33874f3d24f522183a8fc70068c"),
        ]
    )

    static let muesliLiteMetalV1 = Self(
        slot: DictationModelSlot.muesliLiteID,
        version: "Muesli Lite",
        sequence: 1,
        runtime: .muesliProMetal4,
        notes: "Native Metal 4 engine — ~1.7× faster dictation and ~3× lower RAM (~580 MB) with identical accuracy (macOS 26+).",
        minimumAppVersion: "0.8.7",
        minimumMacOSVersion: 26,
        "Muesli-HQ/muesli-lite-asr-v1-metal-q4",
        "37dc1995272658c42c59e2066adf24b6bdd38a0d",
        [
            ("weights.bin", 973_799_424, "da632c9e5ec01946dc98107a927e5479e6768deb2765aa36fcf3ffc09cd7e360"),
            ("index.json", 44_916, "1e8fcaf6618c409cb669dca2c663af3331e8b6152c092ac1403bfc9be2ccea69"),
            ("tokenizer.json", 17_908_634, "41927bd314d17d7d7fadb44e10cd0919f7b71528d7741596d8cbd15c6945ec44"),
            ("LICENSE", 10_574, "4d28ca14dedc0b3d0fcc2b3339f0e79931faa33874f3d24f522183a8fc70068c"),
        ]
    )
}
