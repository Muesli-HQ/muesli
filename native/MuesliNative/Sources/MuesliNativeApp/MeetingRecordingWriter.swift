import AVFoundation
import Foundation
import os

/// Local-only recovery metadata stored beside retained audio until database
/// finalization succeeds. No transcript or meeting title is duplicated here.
struct MeetingRecordingRecoveryReference: Codable {
    let meetingID: Int64
    let startTime: String
    let databasePath: String
    /// Older references omit this field and retain their original behavior.
    var pendingRetentionDecision: Bool? = nil

    init(meetingID: Int64, startTime: String, databasePath: String, pendingRetentionDecision: Bool? = nil) {
        self.meetingID = meetingID
        self.startTime = startTime
        self.databasePath = databasePath
        self.pendingRetentionDecision = pendingRetentionDecision
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        meetingID = try values.decode(Int64.self, forKey: .meetingID)
        startTime = try values.decode(String.self, forKey: .startTime)
        databasePath = try values.decode(String.self, forKey: .databasePath)
        if !values.contains(.pendingRetentionDecision) {
            pendingRetentionDecision = nil
        } else if try values.decodeNil(forKey: .pendingRetentionDecision) {
            pendingRetentionDecision = nil
        } else {
            // A malformed optional value must not discard recovery or silently
            // assume the user approved retention; ask for a decision again.
            pendingRetentionDecision = (try? values.decode(Bool.self, forKey: .pendingRetentionDecision)) ?? true
        }
    }

    static let suffix = ".recovery.json"

    static func url(for recording: URL) -> URL {
        URL(fileURLWithPath: recording.path + suffix)
    }

    func write(beside recording: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.url(for: recording), options: .atomic)
    }
}

/// Durable recovery ownership for meeting chunks whose writes failed. The
/// default recording policy keeps no separate copy, so ordinary stop must not
/// delete the only surviving audio. Retained chunks move out of the temporary
/// directory into a per-meeting folder under the meeting recordings area.
/// Deleting the meeting or clearing meeting history removes that folder.
enum MeetingChunkRecoveryStore {
    /// A damaged chunk can hold the full meeting audio, and a cross-volume
    /// fallback copies it. Keep that IO off the main actor.
    private static let transferQueue = DispatchQueue(
        label: "com.muesli.meeting-chunk-recovery",
        qos: .utility
    )

    #if DEBUG
    /// Test seam: runs on the transfer queue before the file move/copy.
    nonisolated(unsafe) static var testingTransferProbe: (@Sendable () -> Void)?
    #endif

    static func directory(in supportDirectory: URL, meetingID: Int64) -> URL {
        supportDirectory
            .appendingPathComponent("meeting-recordings", isDirectory: true)
            .appendingPathComponent("chunk-recovery", isDirectory: true)
            .appendingPathComponent("meeting-\(meetingID)", isDirectory: true)
    }

    /// Moves each existing chunk into recovery ownership and returns the files
    /// that were retained. A chunk that cannot be moved stays at its original
    /// location instead of being lost.
    @discardableResult
    static func retain(_ urls: [URL], meetingID: Int64, supportDirectory: URL) async -> [URL] {
        guard !urls.isEmpty else { return [] }
        return await withCheckedContinuation { (continuation: CheckedContinuation<[URL], Never>) in
            transferQueue.async {
                #if DEBUG
                testingTransferProbe?()
                #endif
                continuation.resume(returning: retainSynchronously(
                    urls,
                    meetingID: meetingID,
                    supportDirectory: supportDirectory
                ))
            }
        }
    }

    private static func retainSynchronously(_ urls: [URL], meetingID: Int64, supportDirectory: URL) -> [URL] {
        guard !urls.isEmpty else { return [] }
        let files = FileManager.default
        let directory = directory(in: supportDirectory, meetingID: meetingID)
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
        } catch {
            fputs("[meeting] could not create chunk recovery directory: \(error)\n", stderr)
            return []
        }

        var retained: [URL] = []
        for url in urls where files.fileExists(atPath: url.path) {
            let destination = directory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(url.pathExtension)
            do {
                try files.moveItem(at: url, to: destination)
                retained.append(destination)
            } catch {
                // A cross-volume move can still be completed by copying.
                do {
                    try files.copyItem(at: url, to: destination)
                    try? files.removeItem(at: url)
                    retained.append(destination)
                } catch {
                    fputs("[meeting] could not retain damaged chunk \(url.path): \(error)\n", stderr)
                }
            }
        }
        return retained
    }

    /// Throws removal failures so callers do not report a deleted meeting while
    /// its recovery audio survives. An absent directory is already clean.
    static func removeAll(meetingID: Int64, supportDirectory: URL) throws {
        let directory = directory(in: supportDirectory, meetingID: meetingID)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.removeItem(at: directory)
    }
}

enum MeetingRecordingFileFormat: String, CaseIterable, Sendable {
    case m4a
    case wav

    var displayName: String {
        switch self {
        case .m4a:
            return "M4A (AAC, smaller)"
        case .wav:
            return "WAV (lossless)"
        }
    }

    var fileExtension: String {
        switch self {
        case .m4a:
            return "m4a"
        case .wav:
            return "wav"
        }
    }

    static func resolved(_ rawValue: String) -> MeetingRecordingFileFormat {
        MeetingRecordingFileFormat(rawValue: rawValue) ?? .m4a
    }
}

struct MeetingRecordingStopResult {
    let recordingURL: URL?
    let error: Error?
}

final class MeetingRecordingWriter: FeedbackCaptureAudioWriting {
    private final class ExportSessionBox: @unchecked Sendable {
        let session: AVAssetExportSession

        init(_ session: AVAssetExportSession) {
            self.session = session
        }
    }

    private struct State {
        var fileHandle: FileHandle?
        var fileURL: URL?
        var bytesWritten: Int = 0
        var micSampleOffset: Int = 0
        var systemSampleOffset: Int = 0
        var firstFrame: Int64?
        var writeFailure: Error?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let synchronize: (FileHandle) throws -> Void

    static func stagingDirectory(in supportDirectory: URL) -> URL {
        supportDirectory
            .appendingPathComponent("meeting-recordings", isDirectory: true)
            .appendingPathComponent("staging", isDirectory: true)
    }

    init(
        destination: URL? = nil,
        recoveryReference: MeetingRecordingRecoveryReference? = nil,
        synchronize: @escaping (FileHandle) throws -> Void = { try $0.synchronize() }
    ) throws {
        self.synchronize = synchronize
        let fileURL: URL
        if let destination {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            fileURL = destination
        } else {
            let tempDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("muesli-meeting-recordings", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
            fileURL = tempDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        }
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        guard let fileHandle = FileHandle(forUpdatingAtPath: fileURL.path) else {
            throw NSError(
                domain: "MeetingRecordingWriter",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Could not open retained meeting recording file for writing."]
            )
        }
        try fileHandle.write(contentsOf: WavWriter.header(dataSize: 0))
        if let recoveryReference {
            do {
                try recoveryReference.write(beside: fileURL)
            } catch {
                try? fileHandle.close()
                try? FileManager.default.removeItem(at: fileURL)
                throw error
            }
        }
        lock.withLock {
            $0 = State(fileHandle: fileHandle, fileURL: fileURL)
        }
    }

    /// Sets sample zero before feedback capture's first microphone block arrives.
    func setMicrophoneOrigin(at frame: Int64) {
        lock.withLock { state in
            guard state.firstFrame == nil, state.bytesWritten == 0 else { return }
            state.firstFrame = frame
        }
    }

    /// Incremental microphone-only path; meeting mixing retains its existing defaults.
    func appendMicrophone(_ samples: [Int16], startFrame: Int64) throws {
        try lock.withLock { state in
            guard let handle = state.fileHandle else { throw ScreenVideoRecorder.error("Narration writer is closed") }
            if let failure = state.writeFailure { throw failure }
            guard !samples.isEmpty else { return }
            if state.firstFrame == nil { state.firstFrame = startFrame }
            let position = startFrame - state.firstFrame!
            let written = Int64(state.bytesWritten / 2)
            let overlap = Int(max(0, written - position))
            guard overlap < samples.count else { return }
            do {
                var gap = max(0, position - written)
                guard gap <= 16_000 * 600 else { throw ScreenVideoRecorder.error("Invalid narration clock gap") }
                while gap > 0 {
                    let count = Int(min(gap, 16_000))
                    try handle.write(contentsOf: Data(count: count * 2))
                    state.bytesWritten += count * 2; gap -= Int64(count)
                }
                let block = Array(samples.dropFirst(overlap))
                try block.withUnsafeBufferPointer { try handle.write(contentsOf: Data(buffer: $0)) }
                state.bytesWritten += block.count * 2
            } catch { state.writeFailure = error; throw error }
        }
    }

    func finishMicrophone() throws -> URL? {
        try lock.withLock { state in
            guard let result = closeFile(state: &state) else { return nil }
            if let failure = result.failure { throw failure }
            return result.bytes > 0 ? result.url : nil
        }
    }

    func appendMic(_ samples: [Int16]) {
        append(samples, toMic: true)
    }

    func appendSystem(_ samples: [Int16]) {
        append(samples, toMic: false)
    }

    func stopRecording() -> MeetingRecordingStopResult {
        lock.withLock { state in
            let result = closeFile(state: &state)
            guard let result else { return MeetingRecordingStopResult(recordingURL: nil, error: nil) }
            if result.bytes == 0 {
                try? FileManager.default.removeItem(at: result.url)
                try? FileManager.default.removeItem(at: MeetingRecordingRecoveryReference.url(for: result.url))
                return MeetingRecordingStopResult(recordingURL: nil, error: result.failure)
            }
            return MeetingRecordingStopResult(recordingURL: result.url, error: result.failure)
        }
    }

    func stop() -> URL? {
        stopRecording().recordingURL
    }

    private func closeFile(state: inout State) -> (url: URL, bytes: Int, failure: Error?)? {
        guard let handle = state.fileHandle, let url = state.fileURL else { return nil }
        defer { state = State() }
        var failure: Error?
        do {
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: WavWriter.header(dataSize: UInt32(state.bytesWritten)))
            try synchronize(handle)
        } catch {
            failure = error
        }
        do {
            try handle.close()
        } catch {
            failure = failure ?? error
        }
        return (url, state.bytesWritten, failure ?? state.writeFailure)
    }

    func markPauseBoundary() {
        lock.withLock { state in
            let aligned = max(state.micSampleOffset, state.systemSampleOffset)
            state.micSampleOffset = aligned
            state.systemSampleOffset = aligned
        }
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
            try? FileManager.default.removeItem(at: MeetingRecordingRecoveryReference.url(for: tempURL))
        }
    }

    static func persistTemporaryRecordingAsync(
        from tempURL: URL,
        meetingTitle: String,
        startedAt: Date,
        supportDirectory: URL,
        fileFormat: MeetingRecordingFileFormat = .m4a
    ) async throws -> URL {
        _ = try WavWriter.repairIncrementalWAV(at: tempURL)
        guard let source = try? AVAudioFile(forReading: tempURL),
              source.length > 0,
              source.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM else {
            throw NSError(
                domain: "MeetingRecordingWriter",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Could not validate the retained meeting WAV file."]
            )
        }

        let recordingsDirectory = supportDirectory
            .appendingPathComponent("meeting-recordings", isDirectory: true)
        try FileManager.default.createDirectory(
            at: recordingsDirectory,
            withIntermediateDirectories: true
        )

        let destinationURL = recordingsDirectory.appendingPathComponent(
            "\(fileNamePrefix(for: startedAt, title: meetingTitle)).\(fileFormat.fileExtension)"
        )
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        switch fileFormat {
        case .m4a:
            do {
                try await transcodeWAVToM4AAsync(sourceURL: tempURL, destinationURL: destinationURL)
                try FileManager.default.removeItem(at: tempURL)
                try? FileManager.default.removeItem(at: MeetingRecordingRecoveryReference.url(for: tempURL))
            } catch {
                try? FileManager.default.removeItem(at: destinationURL)
                throw error
            }
        case .wav:
            try FileManager.default.moveItem(at: tempURL, to: destinationURL)
            try? FileManager.default.removeItem(at: MeetingRecordingRecoveryReference.url(for: tempURL))
        }
        return destinationURL
    }

    /// Synchronously repairs an unclosed staged WAV from a crashed/hung meeting
    /// and moves it into `meeting-recordings/`. `beforeMove` runs with the
    /// resolved destination URL *before* the file is moved so callers can persist
    /// a crash-safe destination recovery sidecar first. Returns `nil` when the
    /// file has no recoverable PCM payload (e.g. only an empty 44-byte header).
    static func recoverStagedWAV(
        from stagedURL: URL,
        meetingTitle: String,
        startedAt: Date,
        supportDirectory: URL,
        beforeMove: (URL) throws -> Void = { _ in }
    ) throws -> URL? {
        guard try WavWriter.repairIncrementalWAV(at: stagedURL) != nil else {
            return nil
        }
        guard let source = try? AVAudioFile(forReading: stagedURL),
              source.length > 0,
              source.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM else {
            return nil
        }

        let recordingsDirectory = supportDirectory
            .appendingPathComponent("meeting-recordings", isDirectory: true)
        try FileManager.default.createDirectory(
            at: recordingsDirectory,
            withIntermediateDirectories: true
        )

        let baseName = fileNamePrefix(for: startedAt, title: meetingTitle)
        var destinationURL = recordingsDirectory.appendingPathComponent("\(baseName).wav")
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            destinationURL = recordingsDirectory.appendingPathComponent("\(baseName)-\(UUID().uuidString.prefix(8)).wav")
        }
        try beforeMove(destinationURL)
        do {
            try FileManager.default.moveItem(at: stagedURL, to: destinationURL)
        } catch {
            try? FileManager.default.removeItem(at: MeetingRecordingRecoveryReference.url(for: destinationURL))
            throw error
        }
        return destinationURL
    }

    /// Writes samples directly to disk at this stream's timeline cursor.
    /// If the sibling stream already wrote ahead at those offsets, mixes in place
    /// so delayed catch-up stays sample-aligned with zero duration stretch and
    /// zero audio held in RAM across a hang or crash.
    private func append(_ samples: [Int16], toMic: Bool) {
        guard !samples.isEmpty else { return }
        lock.withLock { state in
            guard let handle = state.fileHandle, state.writeFailure == nil else { return }
            var currentOffset = toMic ? state.micSampleOffset : state.systemSampleOffset
            let otherOffset = toMic ? state.systemSampleOffset : state.micSampleOffset
            let overlapCount = currentOffset < otherOffset ? min(samples.count, otherOffset - currentOffset) : 0

            do {
                if overlapCount > 0 {
                    let byteOffset = UInt64(44 + currentOffset * MemoryLayout<Int16>.size)
                    let byteCount = overlapCount * MemoryLayout<Int16>.size
                    try handle.seek(toOffset: byteOffset)
                    let existingData = try handle.read(upToCount: byteCount) ?? Data()
                    let existingCount = existingData.count / MemoryLayout<Int16>.size
                    var mixed = [Int16]()
                    mixed.reserveCapacity(overlapCount)
                    existingData.withUnsafeBytes { rawBuffer in
                        let existing = rawBuffer.bindMemory(to: Int16.self)
                        for index in 0..<overlapCount {
                            if index < existingCount {
                                let prior = Int(Int16(littleEndian: existing[index]))
                                let incoming = Int(samples[index])
                                mixed.append(Int16(clamping: (prior + incoming) / 2).littleEndian)
                            } else {
                                mixed.append(samples[index].littleEndian)
                            }
                        }
                    }
                    try handle.seek(toOffset: byteOffset)
                    try mixed.withUnsafeBufferPointer { try handle.write(contentsOf: Data(buffer: $0)) }
                    currentOffset += overlapCount
                }

                if overlapCount < samples.count {
                    let tailOffset = UInt64(44 + currentOffset * MemoryLayout<Int16>.size)
                    let tail = samples[overlapCount...].map(\.littleEndian)
                    try handle.seek(toOffset: tailOffset)
                    try tail.withUnsafeBufferPointer { try handle.write(contentsOf: Data(buffer: $0)) }
                    currentOffset += tail.count
                }

                if toMic {
                    state.micSampleOffset = currentOffset
                } else {
                    state.systemSampleOffset = currentOffset
                }
                state.bytesWritten = max(state.bytesWritten, currentOffset * MemoryLayout<Int16>.size)
            } catch {
                state.writeFailure = error
            }
        }
    }

    private static func fileNamePrefix(for date: Date, title: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd-HH-mm-ss"
        let timestamp = formatter.string(from: date)

        let allowed = CharacterSet.alphanumerics.union(.whitespaces)
        let normalized = title.unicodeScalars.map { allowed.contains($0) ? String($0) : " " }.joined()
        let slug = normalized
            .split(whereSeparator: \.isWhitespace)
            .prefix(6)
            .joined(separator: "-")
            .lowercased()

        return slug.isEmpty ? timestamp : "\(timestamp)-\(slug)"
    }

    private static func transcodeWAVToM4AAsync(sourceURL: URL, destinationURL: URL) async throws {
        let asset = AVURLAsset(url: sourceURL)
        guard let exportSession = AVAssetExportSession(
            asset: asset,
            presetName: AVAssetExportPresetAppleM4A
        ) else {
            throw NSError(
                domain: "MeetingRecordingWriter",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Could not create M4A export session for meeting recording."]
            )
        }

        exportSession.outputURL = destinationURL
        exportSession.outputFileType = .m4a
        let exportSessionBox = ExportSessionBox(exportSession)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            exportSessionBox.session.exportAsynchronously {
                guard exportSessionBox.session.status == .completed else {
                    continuation.resume(throwing: exportSessionBox.session.error ?? NSError(
                        domain: "MeetingRecordingWriter",
                        code: 3,
                        userInfo: [NSLocalizedDescriptionKey: "Could not export meeting recording as M4A."]
                    ))
                    return
                }
                continuation.resume(returning: ())
            }
        }
    }

}
