import Foundation
import os

final class PCMChunkRecorder {
    /// A persisted write failure. The recorder stops accepting samples for the
    /// chunk once this is produced; `fileURL` is the chunk holding every sample
    /// that did reach disk, so the owner can retain it for repair.
    struct WriteFailure: Error {
        let underlying: Error
        let fileURL: URL?
    }

    /// A completed chunk file. `headerFinalized == false` means the final WAV
    /// header rewrite failed (for example ENOSPC); the PCM bytes are on disk but
    /// the declared data size is still the initial zero, so the caller must
    /// retain the file for repair instead of transcribing and deleting it.
    /// `writeFailed` marks a chunk whose earlier append hit ENOSPC: its audio
    /// prefix is complete but the chunk must still be retained, not deleted.
    struct Chunk: Equatable {
        let url: URL
        let headerFinalized: Bool
        let writeFailed: Bool
    }

    private struct State {
        var fileHandle: FileHandle?
        var fileURL: URL?
        var bytesWritten = 0
        var writeFailure: Error?
    }

    private let directoryName: String
    private let writeData: (FileHandle, Data) throws -> Void
    private let lock = OSAllocatedUnfairLock(initialState: State())

    init(
        directoryName: String,
        writeData: @escaping (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }
    ) throws {
        self.directoryName = directoryName
        self.writeData = writeData
        let initialState = try createFileState()
        lock.withLock {
            $0 = initialState
        }
    }

    /// Returns the failure exactly once: the first append that cannot reach the
    /// disk, after which the recorder stops writing this chunk. Callers must
    /// surface it to the recording owner; silently advancing chunk timing would
    /// present a dead recording as healthy.
    @discardableResult
    func append(_ samples: [Int16]) -> WriteFailure? {
        guard !samples.isEmpty else { return nil }
        let pcmData = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        let failure = lock.withLock { state -> WriteFailure? in
            // A failed write (for example ENOSPC) is not recoverable for this
            // chunk. Stop appending and keep the bytes that reached disk.
            guard let fileHandle = state.fileHandle, state.writeFailure == nil else { return nil }
            do {
                try writeData(fileHandle, pcmData)
                state.bytesWritten += pcmData.count
                return nil
            } catch {
                // A failed write may still have stored a prefix. Count the
                // complete samples on disk so finalization does not hide them
                // behind a shorter header.
                if let saved = WavWriter.savedPCMByteCount(in: fileHandle) {
                    state.bytesWritten = max(state.bytesWritten, saved)
                }
                state.writeFailure = error
                return WriteFailure(underlying: error, fileURL: state.fileURL)
            }
        }
        if let failure {
            fputs("[pcm-chunk-recorder] failed to write chunk audio: \(failure.underlying)\n", stderr)
        }
        return failure
    }

    var writeFailure: Error? {
        lock.withLock { $0.writeFailure }
    }

    var currentFileURL: URL? {
        lock.withLock { $0.fileURL }
    }

    func rotateFile() -> Chunk? {
        rotateFileReportingSwap().chunk
    }

    /// Rotates the chunk file and reports whether a new file was installed.
    /// `installedNewFile == false` means the current chunk file is still
    /// active because the new one could not be created, so callers that mirror
    /// file boundaries in a timing tracker must not advance it.
    func rotateFileReportingSwap() -> (chunk: Chunk?, installedNewFile: Bool) {
        let newState: State
        do {
            newState = try createFileState()
        } catch {
            fputs("[pcm-chunk-recorder] failed to rotate file: \(error)\n", stderr)
            return (nil, false)
        }

        let completedState = lock.withLock { state -> State in
            let oldState = state
            state = newState
            return oldState
        }

        return (finalizeFile(completedState), true)
    }

    func stop() -> Chunk? {
        let finalState = lock.withLock { state -> State in
            let completedState = state
            state = State()
            return completedState
        }
        return finalizeFile(finalState)
    }

    func cancel() {
        let tempURL = lock.withLock { state -> URL? in
            state.fileHandle?.closeFile()
            let fileURL = state.fileURL
            state = State()
            return fileURL
        }
        if let tempURL {
            try? FileManager.default.removeItem(at: tempURL)
        }
    }

    private func createFileState() throws -> State {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        guard let fileHandle = FileHandle(forWritingAtPath: fileURL.path) else {
            try? FileManager.default.removeItem(at: fileURL)
            throw NSError(
                domain: "PCMChunkRecorder",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Could not open chunk recorder file for writing."]
            )
        }
        do {
            try writeData(fileHandle, WavWriter.header(dataSize: 0))
        } catch {
            try? fileHandle.close()
            try? FileManager.default.removeItem(at: fileURL)
            throw error
        }
        return State(fileHandle: fileHandle, fileURL: fileURL, bytesWritten: 0)
    }

    private func finalizeFile(_ state: State) -> Chunk? {
        guard let fileHandle = state.fileHandle, let fileURL = state.fileURL else { return nil }

        var headerFinalized = true
        do {
            try fileHandle.seek(toOffset: 0)
            try writeData(fileHandle, WavWriter.header(dataSize: UInt32(state.bytesWritten)))
        } catch {
            // The PCM bytes are already on disk. Report an explicitly
            // unfinalized chunk so the caller retains it for repair instead of
            // handing a zero-length WAV to transcription and deleting it.
            headerFinalized = false
            fputs("[pcm-chunk-recorder] failed to finalize chunk header: \(error)\n", stderr)
        }
        try? fileHandle.close()

        guard state.bytesWritten > 0 else {
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }
        return Chunk(url: fileURL, headerFinalized: headerFinalized, writeFailed: state.writeFailure != nil)
    }

}
