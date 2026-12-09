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
        var pendingMic: [Int16] = []
        var pendingSystem: [Int16] = []
        var firstFrame: Int64?
        var writeFailure: Error?
    }

    /// Maximum lead one stream may hold in memory before excess samples flush
    /// directly to disk. Bounds RAM loss to ~2 seconds if the sibling stream
    /// stalls or the process hangs before `stopRecording()`.
    static let defaultMaxPendingStreamSkewSamples = 16_000 * 2

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let synchronize: (FileHandle) throws -> Void
    private let maxPendingStreamSkewSamples: Int

    static func stagingDirectory(in supportDirectory: URL) -> URL {
        supportDirectory
            .appendingPathComponent("meeting-recordings", isDirectory: true)
            .appendingPathComponent("staging", isDirectory: true)
    }

    init(
        destination: URL? = nil,
        recoveryReference: MeetingRecordingRecoveryReference? = nil,
        maxPendingStreamSkewSamples: Int = MeetingRecordingWriter.defaultMaxPendingStreamSkewSamples,
        synchronize: @escaping (FileHandle) throws -> Void = { try $0.synchronize() }
    ) throws {
        self.synchronize = synchronize
        self.maxPendingStreamSkewSamples = max(0, maxPendingStreamSkewSamples)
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
        guard let fileHandle = FileHandle(forWritingAtPath: fileURL.path) else {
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
            writeMixedSamples(state: &state, flushAll: true)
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
            writeMixedSamples(state: &state, flushAll: true)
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
    /// and moves it into `meeting-recordings/`. Returns `nil` when the file has
    /// no recoverable PCM payload (e.g. only an empty 44-byte header).
    static func recoverStagedWAV(
        from stagedURL: URL,
        meetingTitle: String,
        startedAt: Date,
        supportDirectory: URL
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
        try FileManager.default.moveItem(at: stagedURL, to: destinationURL)
        return destinationURL
    }

    private func append(_ samples: [Int16], toMic: Bool) {
        guard !samples.isEmpty else { return }
        lock.withLock { state in
            if toMic {
                state.pendingMic.append(contentsOf: samples)
            } else {
                state.pendingSystem.append(contentsOf: samples)
            }
            writeMixedSamples(state: &state, flushAll: false)
        }
    }

    private func writeMixedSamples(state: inout State, flushAll: Bool) {
        let pairedCount = flushAll
            ? max(state.pendingMic.count, state.pendingSystem.count)
            : min(state.pendingMic.count, state.pendingSystem.count)
        if pairedCount > 0 {
            let mixedSamples = Self.mix(
                mic: Array(state.pendingMic.prefix(pairedCount)),
                system: Array(state.pendingSystem.prefix(pairedCount))
            )
            state.pendingMic.removeFirst(min(pairedCount, state.pendingMic.count))
            state.pendingSystem.removeFirst(min(pairedCount, state.pendingSystem.count))
            writePCM(mixedSamples, state: &state)
        }

        guard !flushAll else { return }
        // Bound single-stream buffering when the sibling stream stalls or lags
        // so crash/hang recovery preserves all but the trailing skew window.
        if state.pendingMic.count > maxPendingStreamSkewSamples, state.pendingSystem.isEmpty {
            let excess = state.pendingMic.count - maxPendingStreamSkewSamples
            let leading = Array(state.pendingMic.prefix(excess))
            state.pendingMic.removeFirst(excess)
            writePCM(leading, state: &state)
        } else if state.pendingSystem.count > maxPendingStreamSkewSamples, state.pendingMic.isEmpty {
            let excess = state.pendingSystem.count - maxPendingStreamSkewSamples
            let leading = Array(state.pendingSystem.prefix(excess))
            state.pendingSystem.removeFirst(excess)
            writePCM(leading, state: &state)
        }
    }

    private func writePCM(_ samples: [Int16], state: inout State) {
        guard !samples.isEmpty else { return }
        let pcmData = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        state.fileHandle?.write(pcmData)
        state.bytesWritten += pcmData.count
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

    private static func mix(mic: [Int16], system: [Int16]) -> [Int16] {
        let maxCount = max(mic.count, system.count)
        var output = [Int16]()
        output.reserveCapacity(maxCount)

        for index in 0..<maxCount {
            let hasMic = index < mic.count
            let hasSystem = index < system.count
            let micValue = hasMic ? Int(mic[index]) : 0
            let systemValue = hasSystem ? Int(system[index]) : 0
            let contributors = (hasMic ? 1 : 0) + (hasSystem ? 1 : 0)
            let averaged = contributors == 0 ? 0 : (micValue + systemValue) / contributors
            output.append(Int16(clamping: averaged))
        }

        return output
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
