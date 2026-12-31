import CryptoKit
import Foundation
import Testing
import MuesliCore
@testable import MuesliNativeApp

/// Checks real call sites, because the leak only shows inside a long-running task:
/// without a pool, every chunk read stays alive until the whole file is hashed.
@Suite("Model checksum memory", .serialized)
struct ModelChecksumMemoryTests {
    enum Site: String, CaseIterable, Sendable { case cleanupModel, bodhanModel, modelDownload }

    private static let megabyte = 1024 * 1024
    private static let fileMegabytes = 512

    @Test("Hashing a large model does not hold the file in memory", arguments: Site.allCases)
    func footprintStaysBounded(_ site: Site) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("model.bin")
        let bytes = Int64(Self.fileMegabytes * Self.megabyte)
        #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(bytes)) // Sparse: reads as zeros, uses no disk.
        try handle.close()
        var hasher = SHA256()
        let zeros = Data(count: Self.megabyte)
        for _ in 0..<Self.fileMegabytes { hasher.update(data: zeros) }
        let sha256 = hasher.finalize().map { String(format: "%02x", $0) }.joined()

        let sampler = FootprintSampler()
        defer { _ = sampler.stop() }
        switch site {
        case .cleanupModel:
            let model = ManagedCleanupModel("test/model", "pinned", [("model.bin", bytes, sha256)])
            try await Task.detached { try model.validate(modelURL: url) }.value
        case .bodhanModel:
            #expect(try await BodhanModel.invalidCachedArtifacts(
                [.init(path: "model.bin", bytes: bytes, sha256: sha256)], at: directory).isEmpty)
        case .modelDownload:
            // The file is already complete, so this only validates it.
            try await ModelDownloadCoordinator().download(ModelDownloadManifest(id: "checksum-memory", version: "1", files: [
                ModelDownloadFile(relativePath: "model.bin", remoteURL: URL(string: "https://example.invalid/model.bin")!,
                    expectedByteCount: bytes, sha256: sha256),
            ]), to: directory)
        }
        let growth = sampler.stop() / Self.megabyte
        print("[checksum-memory] \(site.rawValue): hashed \(Self.fileMegabytes) MB, peak footprint grew \(growth) MB")
        #expect(growth < Self.fileMegabytes / 2)
    }
}

/// Peak growth of this process's physical footprint since creation.
private final class FootprintSampler: @unchecked Sendable {
    private let lock = NSLock()
    private let start = FootprintSampler.footprint()
    private var peak = 0
    private var running = true

    init() {
        Thread.detachNewThread { [self] in
            while sample() { usleep(2_000) }
        }
    }

    func stop() -> Int {
        _ = sample()
        return lock.withLock { running = false; return max(0, peak - start) }
    }

    private func sample() -> Bool {
        let now = Self.footprint()
        return lock.withLock { peak = max(peak, now); return running }
    }

    private static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }
}
