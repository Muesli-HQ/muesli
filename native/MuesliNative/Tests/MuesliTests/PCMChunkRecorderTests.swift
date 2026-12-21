import Foundation
import Testing
@testable import MuesliNativeApp

@Suite("PCMChunkRecorder")
struct PCMChunkRecorderTests {

    @Test("rotateFile finalizes the current chunk and starts a new one")
    func rotatesChunks() throws {
        let recorder = try PCMChunkRecorder(directoryName: "pcm-chunk-recorder-tests")
        recorder.append([100, 200, 300])

        let firstChunkURL = try #require(recorder.rotateFile())
        recorder.append([400, 500])
        let secondChunkURL = try #require(recorder.stop())

        #expect(try readMonoPCM16WAVSamples(from: firstChunkURL) == [100, 200, 300])
        #expect(try readMonoPCM16WAVSamples(from: secondChunkURL) == [400, 500])
    }

    @Test("cancel removes the in-progress chunk file")
    func cancelRemovesTempFile() throws {
        let recorder = try PCMChunkRecorder(directoryName: "pcm-chunk-recorder-tests")
        recorder.append([100, 200, 300])

        recorder.cancel()
        #expect(recorder.stop() == nil)
    }

    @Test("append handles ENOSPC without trapping, reports once, and reconciles partial prefix")
    func appendHandlesENOSPCAndReconcilesPartialPrefix() throws {
        let enospc = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        var writeCount = 0
        let recorder = try PCMChunkRecorder(directoryName: "pcm-chunk-recorder-tests") { handle, data in
            writeCount += 1
            if writeCount == 3 {
                // Simulate a partial write of 3 bytes (1 complete Int16 sample + 1 trailing byte) before ENOSPC.
                try handle.write(contentsOf: data.prefix(3))
                throw enospc
            }
            try handle.write(contentsOf: data)
        }

        #expect(recorder.append([100, 200]) == nil)
        let firstFailure = recorder.append([300, 400])
        #expect((firstFailure as NSError?)?.code == Int(ENOSPC))
        #expect((recorder.writeFailure as NSError?)?.code == Int(ENOSPC))
        // Subsequent appends are no-ops and do not re-report.
        #expect(recorder.append([500, 600]) == nil)

        let url = try #require(recorder.stop())
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try readDeclaredWAVDataSize(from: url) == 6)
        let samples = try readMonoPCM16WAVSamples(from: url)
        #expect(Array(samples.prefix(3)) == [100, 200, 300])
    }

    @Test("init throws cleanly when initial header write fails")
    func initThrowsOnHeaderWriteFailure() {
        let enospc = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        #expect(throws: NSError.self) {
            _ = try PCMChunkRecorder(directoryName: "pcm-chunk-recorder-tests") { _, _ in
                throw enospc
            }
        }
    }

    @Test("stop does not trap when final WAV header rewrite fails")
    func stopSurvivesHeaderFinalizationFailure() throws {
        let enospc = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        var failHeaderRewrite = false
        let recorder = try PCMChunkRecorder(directoryName: "pcm-chunk-recorder-tests") { handle, data in
            if failHeaderRewrite { throw enospc }
            try handle.write(contentsOf: data)
        }
        #expect(recorder.append([111, 222]) == nil)
        failHeaderRewrite = true

        let url = try #require(recorder.stop())
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try readMonoPCM16WAVSamples(from: url) == [111, 222])
    }

    @Test("rotateFileReportingSwap reports false when replacement file cannot be created")
    func rotateFileReportingSwapFailsCleanly() throws {
        let enospc = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        var failNextCreate = false
        let recorder = try PCMChunkRecorder(directoryName: "pcm-chunk-recorder-tests") { handle, data in
            if failNextCreate { throw enospc }
            try handle.write(contentsOf: data)
        }
        #expect(recorder.append([10, 20]) == nil)
        let originalURL = recorder.currentFileURL

        failNextCreate = true
        let rotation = recorder.rotateFileReportingSwap()
        #expect(!rotation.installedNewFile)
        #expect(rotation.url == nil)
        #expect(recorder.currentFileURL == originalURL)

        failNextCreate = false
        let stoppedURL = try #require(recorder.stop())
        defer { try? FileManager.default.removeItem(at: stoppedURL) }
        #expect(try readMonoPCM16WAVSamples(from: stoppedURL) == [10, 20])
    }

    private func readDeclaredWAVDataSize(from url: URL) throws -> UInt32 {
        let data = try Data(contentsOf: url)
        return data.subdata(in: 40..<44).withUnsafeBytes {
            $0.load(as: UInt32.self).littleEndian
        }
    }

    private func readMonoPCM16WAVSamples(from url: URL) throws -> [Int16] {
        let data = try Data(contentsOf: url)
        let sampleBytes = data.subdata(in: 44..<data.count)
        return sampleBytes.withUnsafeBytes { rawBuffer in
            Array(rawBuffer.bindMemory(to: Int16.self)).map(Int16.init(littleEndian:))
        }
    }
}
