import Darwin
import Foundation
import Testing
@testable import MuesliNativeApp

@Suite("PCMChunkRecorder")
struct PCMChunkRecorderTests {

    @Test("rotateFile finalizes the current chunk and starts a new one")
    func rotatesChunks() throws {
        let recorder = try PCMChunkRecorder(directoryName: "pcm-chunk-recorder-tests")
        recorder.append([100, 200, 300])

        let firstChunkURL = try #require(recorder.rotateFile()?.url)
        recorder.append([400, 500])
        let secondChunkURL = try #require(recorder.stop()?.url)

        #expect(try readMonoPCM16WAVSamples(from: firstChunkURL) == [100, 200, 300])
        #expect(try readMonoPCM16WAVSamples(from: secondChunkURL) == [400, 500])
    }

    @Test("a failed append keeps earlier audio and finalizes the chunk header")
    func appendFailureStopsWriting() throws {
        var pcmWrites = 0
        let recorder = try PCMChunkRecorder(
            directoryName: "pcm-chunk-recorder-tests",
            writeData: { handle, data in
                if data.count == 44 {
                    try handle.write(contentsOf: data)
                    return
                }
                pcmWrites += 1
                if pcmWrites > 1 {
                    throw Self.diskFullError()
                }
                try handle.write(contentsOf: data)
            }
        )

        recorder.append([100, 200, 300])
        recorder.append([400, 500])
        recorder.append([600])

        #expect(recorder.writeFailure != nil)
        let chunk = try #require(recorder.stop())
        defer { try? FileManager.default.removeItem(at: chunk.url) }
        #expect(chunk.writeFailed)
        let chunkURL = chunk.url

        let data = try Data(contentsOf: chunkURL)
        let headerDataSize = data.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 40, as: UInt32.self))
        }
        #expect(headerDataSize == 6)
        #expect(try readMonoPCM16WAVSamples(from: chunkURL) == [100, 200, 300])
    }

    @Test("a write that saves a prefix before failing keeps the complete samples")
    func partialWriteKeepsCompleteSamples() throws {
        let recorder = try PCMChunkRecorder(
            directoryName: "pcm-chunk-recorder-tests",
            writeData: { handle, data in
                if data.count == 44 {
                    try handle.write(contentsOf: data)
                    return
                }
                // One complete sample plus half of the next, then ENOSPC.
                try handle.write(contentsOf: data.prefix(3))
                throw Self.diskFullError()
            }
        )

        recorder.append([100, 200, 300])
        #expect(recorder.writeFailure != nil)
        let chunkURL = try #require(recorder.stop()?.url)
        defer { try? FileManager.default.removeItem(at: chunkURL) }

        let data = try Data(contentsOf: chunkURL)
        let headerDataSize = data.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 40, as: UInt32.self))
        }
        #expect(headerDataSize == 2)
        #expect(try readMonoPCM16WAVSamples(from: chunkURL) == [100])
    }

    @Test("a failed final header rewrite returns an unfinalized chunk that can be repaired")
    func finalHeaderFailureRetainsChunkForRepair() throws {
        var headerWrites = 0
        let recorder = try PCMChunkRecorder(
            directoryName: "pcm-chunk-recorder-tests",
            writeData: { handle, data in
                if data.count == 44 {
                    headerWrites += 1
                    if headerWrites > 1 { throw Self.diskFullError() }
                }
                try handle.write(contentsOf: data)
            }
        )

        recorder.append([100, 200, 300])
        let chunk = try #require(recorder.stop())
        defer { try? FileManager.default.removeItem(at: chunk.url) }

        #expect(!chunk.headerFinalized)
        let data = try Data(contentsOf: chunk.url)
        #expect(data.count == 50)
        let headerDataSize = data.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 40, as: UInt32.self))
        }
        #expect(headerDataSize == 0, "the initial header is left in place; the caller must not transcribe it yet")

        // Once the header can be written again, the retained PCM is recoverable.
        _ = try WavWriter.repairIncrementalWAV(at: chunk.url)
        #expect(try readMonoPCM16WAVSamples(from: chunk.url) == [100, 200, 300])
    }

    @Test("setup throws instead of trapping when the header write fails")
    func setupFailureThrows() {
        let directoryName = "pcm-chunk-recorder-setup-failure-\(UUID().uuidString)"
        #expect(throws: Error.self) {
            _ = try PCMChunkRecorder(directoryName: directoryName, writeData: { _, _ in
                throw Self.diskFullError()
            })
        }
    }

    @Test("a failed rotation keeps the current file active and reports no swap")
    func failedRotationRetainsCurrentFile() throws {
        var headerWrites = 0
        let recorder = try PCMChunkRecorder(
            directoryName: "pcm-chunk-recorder-tests",
            writeData: { handle, data in
                if data.count == 44 {
                    headerWrites += 1
                    if headerWrites == 2 { throw Self.diskFullError() }
                }
                try handle.write(contentsOf: data)
            }
        )

        recorder.append([100, 200, 300])
        let failed = recorder.rotateFileReportingSwap()
        #expect(!failed.installedNewFile)
        #expect(failed.chunk == nil)

        // The same file keeps accepting audio after the failed swap.
        recorder.append([400, 500])
        let chunk = try #require(recorder.stop())
        defer { try? FileManager.default.removeItem(at: chunk.url) }
        #expect(try readMonoPCM16WAVSamples(from: chunk.url) == [100, 200, 300, 400, 500])
    }

    @Test("cancel removes the in-progress chunk file")
    func cancelRemovesTempFile() throws {
        let recorder = try PCMChunkRecorder(directoryName: "pcm-chunk-recorder-tests")
        recorder.append([100, 200, 300])

        recorder.cancel()
        #expect(recorder.stop() == nil)
    }

    private static func diskFullError() -> NSError {
        NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(ENOSPC),
            userInfo: [NSLocalizedDescriptionKey: "No space left on device"]
        )
    }

    private func readMonoPCM16WAVSamples(from url: URL) throws -> [Int16] {
        let data = try Data(contentsOf: url)
        let sampleBytes = data.subdata(in: 44..<data.count)
        return sampleBytes.withUnsafeBytes { rawBuffer in
            Array(rawBuffer.bindMemory(to: Int16.self)).map(Int16.init(littleEndian:))
        }
    }
}
