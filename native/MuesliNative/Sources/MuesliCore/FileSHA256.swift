import CryptoKit
import Foundation

/// SHA-256 of a file of any size. Each chunk is released before the next is read: inside a detached
/// task nothing drains `FileHandle`'s autoreleased buffers, so hashing a model held all of it in memory.
public enum FileSHA256 {
    /// Lowercase hex digest. `beforeChunk` runs before each chunk is hashed and can throw to stop early.
    public static func hexDigest(of url: URL, beforeChunk: () throws -> Void = {}) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while try autoreleasepool(invoking: {
            guard let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty else { return false }
            try beforeChunk()
            hasher.update(data: data)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
