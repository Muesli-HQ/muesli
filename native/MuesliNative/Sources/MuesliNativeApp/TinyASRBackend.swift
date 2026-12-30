import CryptoKit
import Foundation
import MuesliCore
import TinyASR

actor TinyASRBackend {
    private actor InstallLock {
        private var lockedKeys: Set<String> = []
        private var waiters: [String: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)]] = [:]
        private var cancelledWaiters: Set<UUID> = []

        func withLock<T>(key: String, operation: () async throws -> T) async throws -> T {
            try await acquire(key: key)
            defer { release(key: key) }
            try Task.checkCancellation()
            return try await operation()
        }

        private func acquire(key: String) async throws {
            try Task.checkCancellation()
            if !lockedKeys.contains(key) {
                lockedKeys.insert(key)
                return
            }
            let waiterID = UUID()
            defer { cancelledWaiters.remove(waiterID) }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    enqueueWaiter(key: key, id: waiterID, continuation: continuation)
                }
            } onCancel: {
                Task { await self.cancelWaiter(key: key, id: waiterID) }
            }
        }

        private func enqueueWaiter(key: String, id: UUID, continuation: CheckedContinuation<Void, any Error>) {
            if cancelledWaiters.remove(id) != nil || Task.isCancelled {
                continuation.resume(throwing: CancellationError())
                return
            }
            if !lockedKeys.contains(key) {
                lockedKeys.insert(key)
                continuation.resume()
            } else {
                waiters[key, default: []].append((id: id, continuation: continuation))
            }
        }

        private func cancelWaiter(key: String, id: UUID) {
            guard var queue = waiters[key], let index = queue.firstIndex(where: { $0.id == id }) else {
                cancelledWaiters.insert(id)
                return
            }
            let waiter = queue.remove(at: index)
            waiters[key] = queue.isEmpty ? nil : queue
            waiter.continuation.resume(throwing: CancellationError())
        }

        private func release(key: String) {
            if var queue = waiters[key], !queue.isEmpty {
                let next = queue.removeFirst()
                waiters[key] = queue.isEmpty ? nil : queue
                next.continuation.resume()
            } else {
                lockedKeys.remove(key)
            }
        }
    }

    private static let installLock = InstallLock()

    struct UnpackedFile: Codable, Equatable, Sendable {
        let name: String
        let size: Int64
        let sha256: String
    }

    struct UnpackedManifest: Codable, Equatable, Sendable {
        let revision: String
        let files: [UnpackedFile]
    }

    static let unpackedReceiptName = ".muesli-tinyasr-unpacked.json"
    private static let managedCompletionMarkerName = ".muesli-managed-model-complete.json"

    private var runtime: TinyASRRuntime?
    private var loadedPackID: String?

    static func rootDirectory() -> URL {
        ManagedASRModelPlans.fluidAudioModelsRoot().appendingPathComponent("tinyasr", isDirectory: true)
    }

    static func sharedDirectory() -> URL {
        rootDirectory().appendingPathComponent("shared", isDirectory: true)
    }

    static func packDirectory(for pack: TinyASRPack) -> URL {
        rootDirectory()
            .appendingPathComponent("packs", isDirectory: true)
            .appendingPathComponent(pack.id, isDirectory: true)
    }

    static func sharedPlan() -> ManagedASRModelPlan {
        let files = Set(TinyASRPackCatalog.sharedCompressedFiles)
        return ManagedASRModelPlan(
            modelID: "tinyasr-shared",
            repository: TinyASRPackCatalog.repository,
            revision: TinyASRPackCatalog.revision,
            cacheDirectory: sharedDirectory(),
            selections: [.init(remoteDirectory: TinyASRPackCatalog.remoteSubPath, includedPaths: files, recursive: false)],
            requiredArtifactAlternatives: files.sorted().map { [$0] }
        )
    }

    static func packPlan(for pack: TinyASRPack) -> ManagedASRModelPlan {
        let file = pack.compressedModelFileName
        return ManagedASRModelPlan(
            modelID: "tinyasr-pack-\(pack.id)",
            repository: TinyASRPackCatalog.repository,
            revision: TinyASRPackCatalog.revision,
            cacheDirectory: packDirectory(for: pack),
            selections: [.init(remoteDirectory: TinyASRPackCatalog.remoteSubPath, includedPaths: [file], recursive: false)],
            requiredArtifactAlternatives: [[file]]
        )
    }

    static func downloadIDs(for pack: TinyASRPack) -> [String] {
        [sharedPlan().modelID, packPlan(for: pack).modelID]
    }

    static func resolveLanguageOverride(_ code: String?, for pack: TinyASRPack) -> String? {
        guard let trimmed = code?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed != TinyASRPackCatalog.autoLanguageCode,
              pack.languageCodes.contains(trimmed) else {
            return nil
        }
        return trimmed
    }

    static func isInstalled(
        in directory: URL,
        expectedFiles: [String],
        revision: String = TinyASRPackCatalog.revision,
        fileManager: FileManager = .default
    ) -> Bool {
        guard let manifest = readReceipt(in: directory, fileManager: fileManager),
              manifest.revision == revision else {
            return false
        }
        let byName = Dictionary(uniqueKeysWithValues: manifest.files.map { ($0.name, $0) })
        return expectedFiles.allSatisfy { name in
            guard let record = byName[name], record.size > 0, !record.sha256.isEmpty else {
                return false
            }
            let url = directory.appendingPathComponent(name)
            guard fileManager.fileExists(atPath: url.path),
                  let size = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value else {
                return false
            }
            return size == record.size
        }
    }

    static func isSharedInstalled(fileManager: FileManager = .default) -> Bool {
        isInstalled(
            in: sharedDirectory(),
            expectedFiles: TinyASRPackCatalog.sharedInstalledFiles,
            fileManager: fileManager
        )
    }

    static func isPackInstalled(_ pack: TinyASRPack, fileManager: FileManager = .default) -> Bool {
        isSharedInstalled(fileManager: fileManager)
            && isInstalled(
                in: packDirectory(for: pack),
                expectedFiles: [pack.modelFileName],
                fileManager: fileManager
            )
    }

    static func installedPackIDs(fileManager: FileManager = .default) -> Set<String> {
        guard isSharedInstalled(fileManager: fileManager) else { return [] }
        var result = Set<String>()
        for pack in TinyASRPackCatalog.allPacks {
            if isInstalled(in: packDirectory(for: pack), expectedFiles: [pack.modelFileName], fileManager: fileManager) {
                result.insert(pack.id)
            }
        }
        return result
    }

    static func hasAnyInstalledPack(fileManager: FileManager = .default) -> Bool {
        !installedPackIDs(fileManager: fileManager).isEmpty
    }

    static func resolvedInstalledPack(
        preferred: TinyASRPack,
        fileManager: FileManager = .default
    ) -> TinyASRPack {
        let installed = installedPackIDs(fileManager: fileManager)
        if installed.contains(preferred.id) {
            return preferred
        }
        return TinyASRPackCatalog.allPacks.first { installed.contains($0.id) } ?? preferred
    }

    /// Streams each `<name>.gz` file in `directory` into `<name>`, writes an atomic
    /// SHA-256 receipt (`.muesli-tinyasr-unpacked.json`), and removes the `.gz` sources.
    /// Safe to re-run after an interrupted unpack where some `.gz` files were already deleted.
    @discardableResult
    static func unpackArtifacts(
        in directory: URL,
        expectedFiles: [String],
        revision: String = TinyASRPackCatalog.revision,
        fileManager: FileManager = .default
    ) throws -> UnpackedManifest {
        try Task.checkCancellation()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        var records: [UnpackedFile] = []
        var gzToRemove: [URL] = []

        for name in expectedFiles {
            try Task.checkCancellation()
            let gzURL = directory.appendingPathComponent(name + ".gz")
            let plainURL = directory.appendingPathComponent(name)
            if fileManager.fileExists(atPath: gzURL.path) {
                let tempURL = directory.appendingPathComponent(".unpack-\(name)-\(UUID().uuidString).tmp")
                defer { try? fileManager.removeItem(at: tempURL) }
                let result = try TinyASRGzip.decompressFile(at: gzURL, to: tempURL)
                try Task.checkCancellation()
                if fileManager.fileExists(atPath: plainURL.path) {
                    try fileManager.removeItem(at: plainURL)
                }
                try fileManager.moveItem(at: tempURL, to: plainURL)
                records.append(UnpackedFile(name: name, size: result.bytesWritten, sha256: result.sha256))
                gzToRemove.append(gzURL)
            } else if fileManager.fileExists(atPath: plainURL.path) {
                let result = try hashFile(at: plainURL)
                guard result.bytesWritten > 0 else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                records.append(UnpackedFile(name: name, size: result.bytesWritten, sha256: result.sha256))
            } else {
                throw CocoaError(.fileNoSuchFile)
            }
        }

        let manifest = UnpackedManifest(revision: revision, files: records)
        let data = try JSONEncoder().encode(manifest)
        try data.write(to: directory.appendingPathComponent(unpackedReceiptName), options: .atomic)

        for gzURL in gzToRemove {
            try? fileManager.removeItem(at: gzURL)
        }
        try? fileManager.removeItem(at: directory.appendingPathComponent(managedCompletionMarkerName))
        return manifest
    }

    /// Recomputes SHA-256 of every unpacked file in `directory` and verifies against its receipt.
    static func verifyUnpackedIntegrity(
        in directory: URL,
        expectedFiles: [String],
        revision: String = TinyASRPackCatalog.revision,
        fileManager: FileManager = .default
    ) -> Bool {
        guard let manifest = readReceipt(in: directory, fileManager: fileManager),
              manifest.revision == revision else {
            return false
        }
        let byName = Dictionary(uniqueKeysWithValues: manifest.files.map { ($0.name, $0) })
        return expectedFiles.allSatisfy { name in
            guard let record = byName[name], record.size > 0, !record.sha256.isEmpty else {
                return false
            }
            let url = directory.appendingPathComponent(name)
            guard let actual = try? hashFile(at: url) else { return false }
            return actual.bytesWritten == record.size && actual.sha256 == record.sha256
        }
    }

    static func download(
        pack: TinyASRPack,
        progress: ((Double, String?) -> Void)? = nil,
        progressSnapshot: ModelDownloadProgressHandler? = nil
    ) async throws {
        try Task.checkCancellation()
        try await ensureArtifactInstalled(
            plan: sharedPlan(),
            expectedFiles: TinyASRPackCatalog.sharedInstalledFiles,
            progress: progress,
            progressSnapshot: progressSnapshot
        )

        try Task.checkCancellation()
        try await ensureArtifactInstalled(
            plan: packPlan(for: pack),
            expectedFiles: [pack.modelFileName],
            progress: progress,
            progressSnapshot: progressSnapshot
        )
    }

    /// Serializes download, streaming gunzip, and receipt writing per `plan.modelID` so
    /// concurrent callers cannot race on unpack/delete. If unpacking a `.gz` archive fails
    /// with a non-cancellation error, removes the cache under the deletion guard and retries once.
    private static func ensureArtifactInstalled(
        plan: ManagedASRModelPlan,
        expectedFiles: [String],
        progress: ((Double, String?) -> Void)?,
        progressSnapshot: ModelDownloadProgressHandler?
    ) async throws {
        try await installLock.withLock(key: plan.modelID) {
            try Task.checkCancellation()
            if isInstalled(in: plan.cacheDirectory, expectedFiles: expectedFiles) {
                return
            }
            _ = try await ManagedASRModelDownloader.downloadIfNeeded(
                plan, progress: progress, progressSnapshot: progressSnapshot
            )
            try Task.checkCancellation()
            do {
                try unpackArtifacts(in: plan.cacheDirectory, expectedFiles: expectedFiles)
            } catch {
                guard !(error is CancellationError) else { throw error }
                try Task.checkCancellation()
                let token = await ManagedASRModelDownloader.beginDeletion(modelID: plan.modelID)
                try? plan.delete()
                await ManagedASRModelDownloader.endDeletion(token)
                try Task.checkCancellation()
                _ = try await ManagedASRModelDownloader.downloadIfNeeded(
                    plan, progress: progress, progressSnapshot: progressSnapshot
                )
                try Task.checkCancellation()
                try unpackArtifacts(in: plan.cacheDirectory, expectedFiles: expectedFiles)
            }
        }
    }

    static func deletePack(_ pack: TinyASRPack, fileManager: FileManager = .default) throws {
        let dir = packDirectory(for: pack)
        if fileManager.fileExists(atPath: dir.path) {
            try fileManager.removeItem(at: dir)
        }
        let remaining = installedPackIDs(fileManager: fileManager)
        if remaining.isEmpty {
            let shared = sharedDirectory()
            if fileManager.fileExists(atPath: shared.path) {
                try fileManager.removeItem(at: shared)
            }
            let packsDir = rootDirectory().appendingPathComponent("packs", isDirectory: true)
            if let contents = try? fileManager.contentsOfDirectory(atPath: packsDir.path), contents.isEmpty {
                try? fileManager.removeItem(at: packsDir)
            }
            if let rootContents = try? fileManager.contentsOfDirectory(atPath: rootDirectory().path), rootContents.isEmpty {
                try? fileManager.removeItem(at: rootDirectory())
            }
        }
    }

    static func deleteAll(fileManager: FileManager = .default) throws {
        let root = rootDirectory()
        guard fileManager.fileExists(atPath: root.path) else { return }
        try fileManager.removeItem(at: root)
    }

    /// Loads `pack` from verified local files. When `allowDownload` is true, missing or
    /// corrupted caches are deleted and re-downloaded once automatically.
    func prepare(
        pack: TinyASRPack,
        allowDownload: Bool = true,
        progress: ((Double, String?) -> Void)? = nil,
        progressSnapshot: ModelDownloadProgressHandler? = nil
    ) async throws {
        try Task.checkCancellation()
        if runtime != nil, loadedPackID == pack.id { return }

        let canDownload = allowDownload && !ManagedASRModelDownloader.localOnly
        if canDownload {
            try await Self.download(pack: pack, progress: progress, progressSnapshot: progressSnapshot)
        }

        do {
            try loadVerifiedRuntime(for: pack)
        } catch {
            guard canDownload, !(error is CancellationError) else { throw error }
            try Task.checkCancellation()
            // Repair corrupt unpacked artifacts once and retry load.
            await repairCorruptArtifacts(for: pack)
            try await Self.download(pack: pack, progress: progress, progressSnapshot: progressSnapshot)
            try loadVerifiedRuntime(for: pack)
        }
    }

    func preview(
        samples: [Float],
        pack: TinyASRPack = TinyASRPackCatalog.defaultPack,
        language: String? = nil,
        customWords: [CustomWord] = [],
        timed: Bool
    ) async throws -> BufferedTranscriptionWindow {
        try Task.checkCancellation()
        if runtime == nil || loadedPackID != pack.id {
            try await prepare(pack: pack, allowDownload: false)
        }
        guard let runtime else { throw CocoaError(.fileReadUnknown) }

        let pcm = samples.map { min(1, max(-1, $0)) }
        let override = Self.resolveLanguageOverride(language, for: pack)
        let context = TinyASRContextBuilder.context(from: customWords)
        let result = try runtime.transcribeFile(
            samples: pcm,
            language: override,
            context: context,
            isCancelled: { Task.isCancelled }
        )
        try Task.checkCancellation()
        guard timed else {
            return BufferedTranscriptionWindow(text: result.text, words: [])
        }
        return try .aligned(
            text: result.text,
            words: result.words.map {
                BufferedTranscriptionWord(text: $0.text, start: $0.start, end: $0.end)
            }
        )
    }

    func transcribe(
        url: URL,
        pack: TinyASRPack = TinyASRPackCatalog.defaultPack,
        language: String? = nil,
        customWords: [CustomWord] = [],
        wordTiming: Bool = false
    ) async throws -> SpeechTranscriptionResult {
        try Task.checkCancellation()
        if runtime == nil || loadedPackID != pack.id {
            try await prepare(pack: pack, allowDownload: false)
        }
        guard let runtime else { throw CocoaError(.fileReadUnknown) }

        let reader = try DiarizationPCMWindowReader(url: url)
        let override = Self.resolveLanguageOverride(language, for: pack)
        let context = TinyASRContextBuilder.context(from: customWords)
        let transcription = try runtime.transcribeChunks(
            language: override,
            context: context,
            isCancelled: { Task.isCancelled },
            nextChunk: { try reader.next()?.samples }
        )
        try Task.checkCancellation()

        let words = Self.speechWordSegments(from: transcription.words)
        if wordTiming && !words.isEmpty {
            let text = words.map(\.text).joined(separator: " ")
            return SpeechTranscriptionResult(text: text, segments: words, words: words)
        }
        let text = transcription.text
        let segments: [SpeechSegment]
        if text.isEmpty {
            segments = []
        } else if !words.isEmpty {
            segments = words
        } else {
            segments = [SpeechSegment(start: 0, end: 0, text: text)]
        }
        return SpeechTranscriptionResult(text: text, segments: segments, words: words)
    }

    func shutdown() {
        runtime = nil
        loadedPackID = nil
    }

    /// Converts TinyASR word tokens into complete-word `SpeechSegment` records with no leading
    /// whitespace, merging `join` tokens (punctuation/subwords/CJK joins) onto the preceding word
    /// so `words.map(\.text).joined(separator: " ")` matches meeting cleanup contracts.
    static func speechWordSegments(from words: [TinyASRWord]) -> [SpeechSegment] {
        var result: [SpeechSegment] = []
        result.reserveCapacity(words.count)
        var previousEndedWithNewline = true
        for word in words {
            if word.text == "\n" || word.text == "\n\n" {
                previousEndedWithNewline = true
                continue
            }
            let trimmed = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                if word.text.hasSuffix("\n") {
                    previousEndedWithNewline = true
                }
                continue
            }
            if word.join, !previousEndedWithNewline, let last = result.popLast() {
                result.append(SpeechSegment(
                    start: last.start,
                    end: max(last.end, word.end),
                    text: last.text + trimmed,
                    isCompleteWord: true
                ))
            } else {
                result.append(SpeechSegment(
                    start: word.start,
                    end: max(word.start, word.end),
                    text: trimmed,
                    isCompleteWord: true
                ))
            }
            previousEndedWithNewline = word.text.hasSuffix("\n")
        }
        return result
    }

    private func loadVerifiedRuntime(for pack: TinyASRPack) throws {
        let sharedDir = Self.sharedDirectory()
        let packDir = Self.packDirectory(for: pack)
        guard Self.verifyUnpackedIntegrity(in: sharedDir, expectedFiles: TinyASRPackCatalog.sharedInstalledFiles),
              Self.verifyUnpackedIntegrity(in: packDir, expectedFiles: [pack.modelFileName]) else {
            throw CocoaError(.fileReadCorruptFile)
        }

        let asrURL = packDir.appendingPathComponent(pack.modelFileName)
        let vadURL = sharedDir.appendingPathComponent(TinyASRPackCatalog.vadFileName)
        let paraURL = sharedDir.appendingPathComponent(TinyASRPackCatalog.paraFileName)
        let lidURL = sharedDir.appendingPathComponent(TinyASRPackCatalog.lidFileName)
        let loaded = try TinyASRRuntime(asrURL: asrURL, vadURL: vadURL, paraURL: paraURL, lidURL: lidURL)
        runtime = loaded
        loadedPackID = pack.id
    }

    private func repairCorruptArtifacts(for pack: TinyASRPack) async {
        shutdown()
        let sharedCorrupt = !Self.verifyUnpackedIntegrity(
            in: Self.sharedDirectory(), expectedFiles: TinyASRPackCatalog.sharedInstalledFiles
        )
        let packCorrupt = !Self.verifyUnpackedIntegrity(
            in: Self.packDirectory(for: pack), expectedFiles: [pack.modelFileName]
        )
        // If integrity passed for both but TinyASRRuntime still failed to load, clear both.
        let clearShared = sharedCorrupt || !packCorrupt
        let clearPack = packCorrupt || !sharedCorrupt

        if clearShared {
            let plan = Self.sharedPlan()
            let token = await ManagedASRModelDownloader.beginDeletion(modelID: plan.modelID)
            try? plan.delete()
            await ManagedASRModelDownloader.endDeletion(token)
        }
        if clearPack {
            let plan = Self.packPlan(for: pack)
            let token = await ManagedASRModelDownloader.beginDeletion(modelID: plan.modelID)
            try? plan.delete()
            await ManagedASRModelDownloader.endDeletion(token)
        }
    }

    private static func readReceipt(in directory: URL, fileManager: FileManager) -> UnpackedManifest? {
        let url = directory.appendingPathComponent(unpackedReceiptName)
        guard fileManager.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(UnpackedManifest.self, from: data)
    }

    private static func hashFile(at url: URL) throws -> TinyASRGzipResult {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var total: Int64 = 0
        while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
            hasher.update(data: chunk)
            total += Int64(chunk.count)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return TinyASRGzipResult(bytesWritten: total, sha256: digest)
    }
}
