import CryptoKit
import Foundation
import zlib

public struct TinyASRGzipResult: Equatable, Sendable {
    public let bytesWritten: Int64
    public let sha256: String

    public init(bytesWritten: Int64, sha256: String) {
        self.bytesWritten = bytesWritten
        self.sha256 = sha256
    }
}

public enum TinyASRGzip {
    private static let chunkSize = 65_536

    /// Streams a gzip-compressed file to `destinationURL`, returning the uncompressed
    /// byte count and SHA-256 hex digest without holding the file in memory.
    public static func decompressFile(at sourceURL: URL, to destinationURL: URL) throws -> TinyASRGzipResult {
        let input = try FileHandle(forReadingFrom: sourceURL)
        defer { try? input.close() }

        let fm = FileManager.default
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        guard fm.createFile(atPath: destinationURL.path, contents: nil) else {
            throw TinyASRError.gzipFailed("Could not create \(destinationURL.lastPathComponent)")
        }
        let output = try FileHandle(forWritingTo: destinationURL)
        var succeeded = false
        defer {
            try? output.close()
            if !succeeded {
                try? fm.removeItem(at: destinationURL)
            }
        }

        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream,
            MAX_WBITS + 16,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw TinyASRError.gzipFailed("inflateInit2 failed with status \(initStatus)")
        }
        defer { inflateEnd(&stream) }

        var outBuffer = [UInt8](repeating: 0, count: chunkSize)
        var hasher = SHA256()
        var totalWritten: Int64 = 0
        var reachedStreamEnd = false

        while !reachedStreamEnd {
            try Task.checkCancellation()
            guard let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty else {
                throw TinyASRError.gzipFailed("Unexpected end of gzip stream in \(sourceURL.lastPathComponent)")
            }

            try chunk.withUnsafeBytes { rawInput in
                guard let base = rawInput.bindMemory(to: Bytef.self).baseAddress else { return }
                stream.next_in = UnsafeMutablePointer(mutating: base)
                stream.avail_in = uInt(chunk.count)

                while stream.avail_in > 0 || !reachedStreamEnd {
                    let status: Int32 = outBuffer.withUnsafeMutableBytes { rawOutput in
                        guard let outBase = rawOutput.bindMemory(to: Bytef.self).baseAddress else {
                            return Z_MEM_ERROR
                        }
                        stream.next_out = outBase
                        stream.avail_out = uInt(chunkSize)
                        return inflate(&stream, Z_NO_FLUSH)
                    }

                    let produced = chunkSize - Int(stream.avail_out)
                    if produced > 0 {
                        let data = Data(outBuffer[0..<produced])
                        try output.write(contentsOf: data)
                        hasher.update(data: data)
                        totalWritten += Int64(produced)
                    }

                    if status == Z_STREAM_END {
                        reachedStreamEnd = true
                        break
                    }
                    if status == Z_BUF_ERROR && stream.avail_in == 0 {
                        break
                    }
                    guard status == Z_OK else {
                        throw TinyASRError.gzipFailed("inflate failed with status \(status)")
                    }
                    if stream.avail_in == 0 && stream.avail_out > 0 {
                        break
                    }
                }
            }
        }

        guard totalWritten > 0 else {
            throw TinyASRError.gzipFailed("Decompressed file \(destinationURL.lastPathComponent) was empty")
        }

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        succeeded = true
        return TinyASRGzipResult(bytesWritten: totalWritten, sha256: digest)
    }
}
