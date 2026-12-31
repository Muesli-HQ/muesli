import Foundation
import MuesliCore

/// One immutable build of a Muesli-administered cleanup model.
///
/// A cleanup *slot* (a `PostProcessorOption` id such as Cleanup Lite) keeps its
/// identity, prompt contract and runtime across releases; only the weights move.
/// Releases are ordered by `sequence`, so a new fine-tune can reach installed
/// users through the signed model catalog without an app update.
struct CleanupModelRelease: Codable, Equatable, Sendable {
    /// Inference engine a release needs. A catalog entry naming a runtime its
    /// slot does not use is ignored, so weights can never be pointed at an
    /// engine or prompt contract they were not trained for.
    enum Runtime: String, Codable, Sendable {
        case mlxQwen35 = "mlx-qwen3.5"
        case mlxLFM3 = "mlx-lfm3"
        case ggufLFM25 = "gguf-lfm2.5"

        var modelFileExtension: String {
            switch self {
            case .mlxQwen35, .mlxLFM3: "safetensors"
            case .ggufLFM25: "gguf"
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

    enum CodingKeys: String, CodingKey {
        case slot, version, sequence, runtime, repo, revision, files, notes
        case minimumAppVersion = "minimum_app_version"
    }

    init(slot: String, version: String, sequence: Int, runtime: Runtime, notes: String? = nil,
         _ repo: String, _ revision: String, _ files: [(String, Int64, String)]) {
        self.slot = slot
        self.version = version
        self.sequence = sequence
        self.runtime = runtime
        self.repo = repo
        self.revision = revision
        self.files = files.map { File(path: $0.0, size: $0.1, sha256: $0.2) }
        self.notes = notes
    }

    var artifact: ManagedCleanupModel {
        ManagedCleanupModel(repo, revision, files.map { ($0.path, $0.size, $0.sha256) })
    }

    /// Bytes that must be fetched to move from `installed` to this release.
    /// Files with an identical path and digest are reused from the installed copy.
    func downloadByteCount(replacing installed: CleanupModelRelease?) -> Int64 {
        let reusable = Set((installed?.files ?? []).map { $0.path + "\u{0}" + $0.sha256 })
        return files.filter { !reusable.contains($0.path + "\u{0}" + $0.sha256) }.reduce(0) { $0 + $1.size }
    }

    /// Rejects anything the app could not run safely: wrong runtime, mutable or
    /// foreign sources, path traversal, unpinned digests, or a newer app floor.
    func validationFailure(for slot: CleanupModelSlot, appVersion: String) -> String? {
        guard self.slot == slot.id else { return "slot mismatch" }
        guard runtime == slot.runtime else { return "runtime \(runtime.rawValue) does not match \(slot.runtime.rawValue)" }
        guard sequence > 0, !version.isEmpty else { return "missing version" }
        let repoParts = repo.split(separator: "/", omittingEmptySubsequences: false)
        guard repo.hasPrefix("Muesli-HQ/"), repoParts.count == 2,
              repo.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_./".contains($0)) }),
              repoParts[1].first.map({ $0.isLetter || $0.isNumber }) == true else {
            return "untrusted repository \(repo)"
        }
        guard revision.count == 40, revision.allSatisfy(\.isHexDigit) else { return "revision is not a commit hash" }
        // The runtime loads the slot's model file by name, so it is fixed per slot.
        guard let first = files.first, first.path == slot.bundled.files[0].path,
              (first.path as NSString).pathExtension == runtime.modelFileExtension else {
            return "first file must be \(slot.bundled.files[0].path)"
        }
        var seen = Set<String>()
        for file in files {
            guard !file.path.isEmpty, !file.path.contains("/"), !file.path.hasPrefix("."),
                  file.path.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }),
                  seen.insert(file.path).inserted else { return "invalid file path \(file.path)" }
            guard file.size > 0, file.sha256.count == 64, file.sha256.allSatisfy(\.isHexDigit),
                  file.sha256 == file.sha256.lowercased() else { return "invalid digest for \(file.path)" }
        }
        if runtime == .mlxLFM3 && !seen.contains("LICENSE") { return "missing model license" }
        if let minimumAppVersion {
            let parts = minimumAppVersion.split(separator: ".", omittingEmptySubsequences: false)
            guard !parts.isEmpty, parts.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) && Int($0) != nil }) else {
                return "invalid minimum app version \(minimumAppVersion)"
            }
            if Self.compareVersions(appVersion, minimumAppVersion) == .orderedAscending {
                return "requires app \(minimumAppVersion)"
            }
        }
        return nil
    }

    static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        func parts(_ value: String) -> [Int] {
            (value.split(separator: "-").first ?? "").split(separator: ".").map { Int($0) ?? 0 }
        }
        let a = parts(lhs), b = parts(rhs)
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0, y = index < b.count ? b[index] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
}

/// A cleanup model whose weights Muesli publishes and can update in place.
struct CleanupModelSlot: Sendable {
    let id: String
    let runtime: CleanupModelRelease.Runtime
    /// Newest release this app build knows about without the network.
    let bundled: CleanupModelRelease
    /// Releases shipped before install markers existed, identified by file sizes.
    let unmarkedLegacy: [CleanupModelRelease]

    static let liteID = "qwen35-postproc-v4"
    static let proQwenID = "qwen35-2b-cleanup-v12"
    static let proLFMID = "lfm25-cleanup-v12"

    static let all: [CleanupModelSlot] = [
        CleanupModelSlot(id: liteID, runtime: .mlxQwen35, bundled: .qwen08V16, unmarkedLegacy: [.qwen08V12]),
        CleanupModelSlot(id: proQwenID, runtime: .mlxQwen35, bundled: .qwen2BV16, unmarkedLegacy: [.qwen2BV12]),
        CleanupModelSlot(id: proLFMID, runtime: .mlxLFM3, bundled: .lfm3, unmarkedLegacy: [.lfmV12]),
    ]

    /// A saved selection keeps its slot across a runtime migration. Until the user
    /// updates, load the filename of the complete installed release.
    func runtimeModelURL(in directory: URL) -> URL {
        let release = CleanupModelInstallation.installedRelease(for: self, in: directory) ?? bundled
        return directory.appendingPathComponent(release.artifact.modelFilename)
    }

    static func slot(id: String) -> CleanupModelSlot? { all.first { $0.id == id } }
}

/// On-disk state of a managed cleanup model.
///
/// Every install is downloaded into a sibling staging folder, stamped with
/// `markerFilename`, then swapped into place, so the live folder is always a
/// complete, identified release and an update never breaks the model in use.
enum CleanupModelInstallation {
    static let markerFilename = ".muesli-cleanup-release.json"
    private static let stagingInfix = ".pending-"
    private static let retiredInfix = ".retired-"

    static func installedRelease(for slot: CleanupModelSlot, in directory: URL) -> CleanupModelRelease? {
        if let data = try? Data(contentsOf: directory.appendingPathComponent(markerFilename)),
           let release = try? JSONDecoder().decode(CleanupModelRelease.self, from: data),
           release.slot == slot.id, release.runtime == slot.runtime,
           release.artifact.isPresent(at: directory) {
            return release
        }
        return slot.unmarkedLegacy.first { $0.artifact.isPresent(at: directory) }
    }

    static func stagingDirectory(for release: CleanupModelRelease, liveDirectory: URL) -> URL {
        liveDirectory.deletingLastPathComponent()
            .appendingPathComponent(liveDirectory.lastPathComponent + stagingInfix + release.revision.prefix(12), isDirectory: true)
    }

    /// Creates the staging folder and clones unchanged files from the live install
    /// (an APFS clone costs no space), so an update fetches only what changed.
    /// Staging folders for other revisions are abandoned downloads and are removed.
    static func prepareStaging(for release: CleanupModelRelease, liveDirectory: URL,
                               installed: CleanupModelRelease?, fileManager: FileManager = .default) throws -> URL {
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
                // Safe to continue: the download fetches any file that is not reused.
                fputs("[muesli-native] cleanup update could not reuse \(file.path); downloading it: \(error.localizedDescription)\n", stderr)
            }
        }
        return staging
    }

    /// Stamps a verified staging folder and swaps it into the live location.
    /// The previous build is moved aside first and restored if the swap fails.
    static func commit(_ release: CleanupModelRelease, staging: URL, liveDirectory: URL,
                       fileManager: FileManager = .default) throws {
        guard release.artifact.isPresent(at: staging) else {
            throw NSError(domain: "CleanupModelInstallation", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "The downloaded cleanup model is incomplete."])
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(release).write(to: staging.appendingPathComponent(markerFilename), options: .atomic)
        // Leftover download bookkeeping is not part of an installed model.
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
                    // Launch-time recovery restores it; log for field debugging.
                    fputs("[muesli-native] cleanup update could not restore \(retired.lastPathComponent): \(restoreError.localizedDescription)\n", stderr)
                }
            }
            throw error
        }
        // A loaded engine keeps its open or mapped files; unlinking them is safe.
        if let retired { try? fileManager.removeItem(at: retired) }
    }

    /// Undoes a swap cut short between its two moves (the app quit or the Mac lost
    /// power): if the live folder is missing, the retired build that is still complete
    /// goes back in place. Retired folders left beside a live model are deleted.
    /// Returns true if a model was restored.
    @discardableResult
    static func recoverInterruptedSwap(for slot: CleanupModelSlot, liveDirectory: URL,
                                       fileManager: FileManager = .default) -> Bool {
        let retired = siblingDirectories(of: liveDirectory, infix: retiredInfix, fileManager: fileManager)
        guard !retired.isEmpty else { return false }
        var restored = false
        if !fileManager.fileExists(atPath: liveDirectory.path),
           let complete = retired.first(where: { installedRelease(for: slot, in: $0) != nil }) {
            restored = (try? fileManager.moveItem(at: complete, to: liveDirectory)) != nil
        }
        if fileManager.fileExists(atPath: liveDirectory.path) {
            for leftover in retired where fileManager.fileExists(atPath: leftover.path) {
                try? fileManager.removeItem(at: leftover)
            }
        }
        return restored
    }

    /// Staging and retired folders that belong to a model folder, for deletion and cleanup.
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

extension CleanupModelRelease {
    // Earlier OTA clients interpolate this field into installation errors.
    // Sequence and revision identify the build; keep the display value public.
    static let qwen08V16 = Self(slot: CleanupModelSlot.liteID, version: "Cleanup Lite", sequence: 16, runtime: .mlxQwen35,
        notes: "~26% smaller download, 4x faster load, lower RAM and faster cleanup with the same English dictation quality.",
        "Muesli-HQ/qwen35-0.8b-muesli-cleanup-v16-mlx-8bit", "0a7bb2e9beb56ba8ae69e5bee85fa35b720ef60c", [
        ("model.safetensors", 601_094_664, "83cd3117e57f49ab1c5d757b0946fac5a6178a717d6af58a7f2a584deef48028"),
        ("chat_template.jinja", 7_755, "273d8e0e683b885071fb17e08d71e5f2a5ddfb5309756181681de4f5a1822d80"),
        ("config.json", 1_925, "40e34ba3c16150b18cc08cb0d2e04a465ba5cca94ffeaeb2858d70d6bd4c0ded"),
        ("generation_config.json", 114, "2eec3ed65c8a160cdb2090fafdc3a4ce46bbc7cd5c7029c5e4dde30a98abda9d"),
        ("model.safetensors.index.json", 47_547, "541beb3dc4b1fffe7ee3dc4ef1491999f226d36c2e5e69780f6ad55539210a2e"),
        ("tokenizer.json", 2_255_580, "c1e82b1ddcaee4ec56a6f172c9071a3b59e02be68056e144b6e2ae16524933eb"),
        ("tokenizer_config.json", 1_466, "f6fdf337c2c5f4ed8190168a772c83f5c9364d225abae63223fde372e3cfb71f"),
    ])
    static let qwen08V15 = Self(slot: CleanupModelSlot.liteID, version: "Cleanup Lite", sequence: 15, runtime: .mlxQwen35,
        notes: "Formats spoken lists, email paragraphs, prices and numbers more consistently.",
        "Muesli-HQ/qwen35-0.8b-muesli-cleanup-v15-mlx-8bit", "a9f44b724f67ece8194be572c306ce00a60058cb", [
        ("model.safetensors", 799_963_376, "31dead9f43d541008aa774347bf0db665b839070ea4f799572521cdde333cf41"),
        ("chat_template.jinja", 7_755, "273d8e0e683b885071fb17e08d71e5f2a5ddfb5309756181681de4f5a1822d80"),
        ("config.json", 1_979, "6e7a421cfb63183ae494a529f209b4d35e53a459d486f3583f9e8c92d3e2841c"),
        ("generation_config.json", 116, "e1b6129cc934dbc0a6e8f5fbc279e69cbc50d116a92ceb843db9caa68d40ffd0"),
        ("model.safetensors.index.json", 48_244, "da53ed4abc2fe881f790e190725fb24d9893973f8a9ea846b4dde53ba57f1c16"),
        ("tokenizer.json", 19_989_339, "a5cd9732badce41de57e6efce8302930ded1c1188c5f81feb2bd6c24c4a1941f"),
        ("tokenizer_config.json", 1_466, "f6fdf337c2c5f4ed8190168a772c83f5c9364d225abae63223fde372e3cfb71f"),
    ])
    static let qwen08V14 = Self(slot: CleanupModelSlot.liteID, version: "v14", sequence: 14, runtime: .mlxQwen35,
        notes: "Formats spoken lists, lead-ins and numbers more consistently.",
        "Muesli-HQ/qwen35-0.8b-muesli-cleanup-v14-mlx-8bit", "11ad4d97beedb3b25cbbcc357185b7cc07945376", [
        ("model.safetensors", 799_973_748, "1ee6bf6cd9bfe657c339bd49fa882309cd89e44ba9f5789a2b5aed8959b808c4"),
        ("config.json", 2733, "84c103783b0a7401ea32ee11318677b4186eda9dd9b1b0aeca8e1989d42063a2"),
        ("generation_config.json", 116, "e1b6129cc934dbc0a6e8f5fbc279e69cbc50d116a92ceb843db9caa68d40ffd0"),
        ("model.safetensors.index.json", 60784, "6d0e74ad17103021d9748ca2279ff13a5cae9a3b3e1f9e6422d18cb39dac3150"),
        ("tokenizer.json", 19_989_339, "a5cd9732badce41de57e6efce8302930ded1c1188c5f81feb2bd6c24c4a1941f"),
        ("tokenizer_config.json", 1253, "62c19988f1acd7a4444246d3efac4092dd5d1f23b492fcefceed74d9d2f5cd27"),
        ("chat_template.jinja", 7755, "273d8e0e683b885071fb17e08d71e5f2a5ddfb5309756181681de4f5a1822d80"),
    ])
    static let qwen2BV16 = Self(slot: CleanupModelSlot.proQwenID, version: "Pro Cleanup", sequence: 16, runtime: .mlxQwen35,
        notes: "~21% smaller download, 4-5x faster load, lower RAM, faster cleanup, and more accurate edits with fewer unwanted rewrites.",
        "Muesli-HQ/qwen35-2b-muesli-cleanup-v16-mlx-8bit", "3ade86a8b74e707a25acc2184682ad868acec25d", [
        ("model.safetensors", 1_602_295_480, "96255ed8fdfd3f43e26a06072a8535a0b02b82b4f2a77122c0a43a8af40d4007"),
        ("chat_template.jinja", 7_755, "273d8e0e683b885071fb17e08d71e5f2a5ddfb5309756181681de4f5a1822d80"),
        ("config.json", 1_925, "37c1a5532332a0ce2b8cc75cbdfa75d00cfed3302fffdc23683dce8a063b2789"),
        ("generation_config.json", 114, "2eec3ed65c8a160cdb2090fafdc3a4ce46bbc7cd5c7029c5e4dde30a98abda9d"),
        ("model.safetensors.index.json", 47_548, "285c4f44c41dcb889d86b992a9b369331f64048e412d8d1a41ff8c729b141767"),
        ("tokenizer.json", 2_255_580, "c1e82b1ddcaee4ec56a6f172c9071a3b59e02be68056e144b6e2ae16524933eb"),
        ("tokenizer_config.json", 1_466, "f6fdf337c2c5f4ed8190168a772c83f5c9364d225abae63223fde372e3cfb71f"),
    ])
    static let qwen2BV15 = Self(slot: CleanupModelSlot.proQwenID, version: "Pro Cleanup", sequence: 15, runtime: .mlxQwen35,
        notes: "Formats spoken lists, email paragraphs, prices and numbers more consistently.",
        "Muesli-HQ/qwen35-2b-muesli-cleanup-v15-mlx-8bit", "22c1cc18639f4ef289cb49b67c7a1554b5f70f42", [
        ("model.safetensors", 2_000_033_219, "7ae1a3261d495681a1d0fda4eba92f478d0f72890a97fc98f9fbd4c23a0bd57c"),
        ("chat_template.jinja", 7_755, "273d8e0e683b885071fb17e08d71e5f2a5ddfb5309756181681de4f5a1822d80"),
        ("config.json", 1_979, "76ad7a8f5534b0a2dbc117db89f4dc24f4ab3bc75b914d32734d81ecfce1d83c"),
        ("generation_config.json", 116, "e1b6129cc934dbc0a6e8f5fbc279e69cbc50d116a92ceb843db9caa68d40ffd0"),
        ("model.safetensors.index.json", 48_245, "8875ef10b670a1fd491ef3e9b762dae2f140e9d3a0874471863e54caf8c0511f"),
        ("tokenizer.json", 19_989_339, "a5cd9732badce41de57e6efce8302930ded1c1188c5f81feb2bd6c24c4a1941f"),
        ("tokenizer_config.json", 1_466, "f6fdf337c2c5f4ed8190168a772c83f5c9364d225abae63223fde372e3cfb71f"),
    ])
    static let qwen2BV14 = Self(slot: CleanupModelSlot.proQwenID, version: "v14", sequence: 14, runtime: .mlxQwen35,
        notes: "Better list and number formatting, and more accurate use of screen context.",
        "Muesli-HQ/qwen35-2b-muesli-cleanup-v14-mlx-8bit", "d627bb292c62c89a1e28bb25788e97f094c01064", [
        ("model.safetensors", 2_000_043_057, "286394c25ce248eed049bc5f55d1bc2aa5f52496a09a1a037c159d78984e3a3f"),
        ("config.json", 2733, "cc0f503cbdbc753495dcdcc755a4b5f91fc1948020f5e902878658b1fb392aef"),
        ("generation_config.json", 116, "e1b6129cc934dbc0a6e8f5fbc279e69cbc50d116a92ceb843db9caa68d40ffd0"),
        ("model.safetensors.index.json", 60786, "54d94d008c07e39846c0b454f68055622bb635a0623b51bce86d724e18733aab"),
        ("tokenizer.json", 19_989_339, "a5cd9732badce41de57e6efce8302930ded1c1188c5f81feb2bd6c24c4a1941f"),
        ("tokenizer_config.json", 1253, "62c19988f1acd7a4444246d3efac4092dd5d1f23b492fcefceed74d9d2f5cd27"),
        ("chat_template.jinja", 7755, "273d8e0e683b885071fb17e08d71e5f2a5ddfb5309756181681de4f5a1822d80"),
    ])

    // v12 builds were installed without markers; their pins identify existing folders.
    static let qwen08V12 = Self(slot: CleanupModelSlot.liteID, version: "v12", sequence: 12, runtime: .mlxQwen35,
        ManagedCleanupModel.qwen08MLX.repoID, ManagedCleanupModel.qwen08MLX.revision, ManagedCleanupModel.qwen08MLX.pinnedFiles)
    static let qwen2BV12 = Self(slot: CleanupModelSlot.proQwenID, version: "v12", sequence: 12, runtime: .mlxQwen35,
        ManagedCleanupModel.qwenMLX.repoID, ManagedCleanupModel.qwenMLX.revision, ManagedCleanupModel.qwenMLX.pinnedFiles)
    static let lfm3 = Self(slot: CleanupModelSlot.proLFMID, version: "Pro Cleanup", sequence: 15, runtime: .mlxLFM3,
        notes: "Improves email layout, spoken lists and number formatting.",
        "Muesli-HQ/lfm3-1.7b-muesli-cleanup-v15-mlx-8bit", "e4c2a583212f6488fd4b9d6c55d80e9dd2611c86", [
        ("model.safetensors", 1_837_282_147, "31717c451856222dcf567ef50fe37270f1b1739a3acd2ebca9e97ba74ca4c115"),
        ("LICENSE", 10_574, "4d28ca14dedc0b3d0fcc2b3339f0e79931faa33874f3d24f522183a8fc70068c"),
        ("chat_template.jinja", 12_129, "f45005c50cd2a97329722bf3a2dee9f16c04cdf825a589b280fb7e99e6827818"),
        ("config.json", 1_697, "5c4a4fd6a8005ab9ca5fa8e9dfa2a69720c63facd9e47dac1915a5250eec6c5b"),
        ("generation_config.json", 328, "1135b5376a736315f05f4cc16f9995f2256bb4035bf17fdcf8869b139930919a"),
        ("model.safetensors.index.json", 40_000, "250f950f8d75ca3cf48ce1f18a4a44f2646e2c63bb080f50de0da2190b65c05b"),
        ("tokenizer.json", 17_908_634, "41927bd314d17d7d7fadb44e10cd0919f7b71528d7741596d8cbd15c6945ec44"),
        ("tokenizer_config.json", 1_860, "86f27a9379ad5932315ed8dd9c2b54ba83b942e4e9f6dcac19e5d75664d29637"),
    ])
    static let lfmV12 = Self(slot: CleanupModelSlot.proLFMID, version: "v12", sequence: 12, runtime: .ggufLFM25,
        ManagedCleanupModel.lfm.repoID, ManagedCleanupModel.lfm.revision, ManagedCleanupModel.lfm.pinnedFiles)
}

private extension ManagedCleanupModel {
    var pinnedFiles: [(String, Int64, String)] {
        files.map { ($0.relativePath, $0.expectedByteCount ?? 0, $0.sha256 ?? "") }
    }
}
