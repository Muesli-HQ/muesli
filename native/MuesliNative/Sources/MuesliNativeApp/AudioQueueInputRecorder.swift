import AudioToolbox
import CoreAudio
import Foundation
import os

/// A PCM write failure that happened after audio had already reached disk.
/// The recorder detaches the partial WAV before publishing this error, so a
/// terminal cancel cannot delete the audio the user already spoke.
/// `headerFinalized == false` means the final header rewrite also failed: the
/// PCM is on disk but the declared data size is still zero, so the file must be
/// retained for repair instead of being handed to transcription.
struct PartialRecordingWriteError: LocalizedError {
    let underlying: Error
    let recoveredAudioURL: URL
    let durationSeconds: Double
    let headerFinalized: Bool

    var errorDescription: String? { underlying.localizedDescription }
}

final class AudioQueueInputRecorder: StreamingDictationRecording, StreamingDictationLatencyReporting, PausableStreamingDictationRecording, MicrophoneCaptureReporting {
    var shouldAdmitSamples: (() -> Bool)?
    var nativeStopDrainRange: (() -> Range<Int64>?)?
    var onCapturedAudio: ((MicrophoneCaptureAudio) -> Void)?
    var onAudioBuffer: (([Float]) -> Void)?
    var onRecordingFailed: ((Error) -> Void)? {
        get { callbackState.withLock { $0.failureHandler } }
        set { callbackState.withLock { $0.failureHandler = newValue } }
    }
    var onLatencyEvent: ((String, Date) -> Void)?
    private let inputDevice = OSAllocatedUnfairLock<AudioObjectID?>(initialState: nil)
    var preferredInputDeviceID: AudioObjectID? {
        get { inputDevice.withLock { $0 } }
        set { inputDevice.withLock { $0 = newValue } }
    }

    private static let sampleRate: Double = 16_000
    private static let framesPerBuffer: UInt32 = 512
    private static let bufferCount = 3

    /// Native boundary permits deterministic callback/teardown tests without HAL.
    struct NativeOperations {
        var create: (UnsafePointer<AudioStreamBasicDescription>, AudioQueueInputCallback, UnsafeMutableRawPointer, UnsafeMutablePointer<AudioQueueRef?>) -> OSStatus = {
            AudioQueueNewInput($0, $1, $2, nil, nil, 0, $3)
        }
        var allocate: (AudioQueueRef, UInt32, UnsafeMutablePointer<AudioQueueBufferRef?>) -> OSStatus = {
            AudioQueueAllocateBuffer($0, $1, $2)
        }
        var enqueue: (AudioQueueRef, AudioQueueBufferRef) -> OSStatus = { AudioQueueEnqueueBuffer($0, $1, 0, nil) }
        var start: (AudioQueueRef) -> OSStatus = { AudioQueueStart($0, nil) }
        var stop: (AudioQueueRef, Bool) -> OSStatus = { AudioQueueStop($0, $1) }
        var dispose: (AudioQueueRef) -> OSStatus = { AudioQueueDispose($0, true) }
        var addRunningListener: (AudioQueueRef, AudioQueuePropertyListenerProc, UnsafeMutableRawPointer) -> OSStatus = {
            AudioQueueAddPropertyListener($0, kAudioQueueProperty_IsRunning, $1, $2)
        }
        var removeRunningListener: (AudioQueueRef, AudioQueuePropertyListenerProc, UnsafeMutableRawPointer) -> Void = {
            AudioQueueRemovePropertyListener($0, kAudioQueueProperty_IsRunning, $1, $2)
        }
        var runningState: (AudioQueueRef) -> Bool? = {
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            guard AudioQueueGetProperty($0, kAudioQueueProperty_IsRunning, &running, &size) == noErr else { return nil }
            return running != 0
        }
        var isRunning: (AudioQueueRef) -> Bool = {
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            let status = AudioQueueGetProperty($0, kAudioQueueProperty_IsRunning, &running, &size)
            return status != noErr || running != 0
        }
    }

    private let native: NativeOperations
    private let directoryName: String
    // Serializes native commands only. Neither native callbacks nor the PCM
    // processing queue acquire this lock, including during synchronous disposal.
    private let operationLock = NSRecursiveLock()
    private struct CallbackState {
        var failureHandler: ((Error) -> Void)?
        var queue: AudioQueueRef?
        var isRunning = false
        var isDraining = false
        var isPaused = false
        var generation: UInt64 = 0
        var invalidated = false
        var pendingBuffers = 0
        var overloaded = false
        var observedRunning = false
        var reportedUnexpectedStop = false
    }
    private let callbackState = OSAllocatedUnfairLock(initialState: CallbackState())
    private let stateLock = OSAllocatedUnfairLock(initialState: FileState())
    private let processingQueue = DispatchQueue(label: "com.muesli.audio-queue-input-recorder-processing")
    private let failureCallbackQueue = DispatchQueue(label: "com.muesli.audio-queue-input-recorder-failures")

    private var audioQueue: AudioQueueRef?
    private var hasRunningListener = false
    private var queueCallbackUserData: UnsafeMutableRawPointer?
    private var buffers: [AudioQueueBufferRef] = []
    private var preparedInputDeviceID: AudioObjectID?
    private var isPrepared = false
    private struct FileState {
        var fileHandle: FileHandle?
        var fileURL: URL?
        var bytesWritten = 0
        var latestPowerDB: Float = -160
        var writeFailure: Error?
    }

    private let writeData: (FileHandle, Data) throws -> Void

    init(
        directoryName: String = "muesli-native-dictation",
        native: NativeOperations = NativeOperations(),
        writeData: @escaping (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }
    ) {
        self.native = native
        self.directoryName = directoryName
        self.writeData = writeData
    }

    deinit {
        cancel()
    }

    func prepare() throws {
        operationLock.lock()
        defer { operationLock.unlock() }
        guard !isPermanentlyInvalidated else {
            throw Self.runtimeError(code: 9, message: "Recorder was invalidated by teardown")
        }

        try prepareLocked()
        guard !isPermanentlyInvalidated else {
            disposeQueue()
            throw Self.runtimeError(code: 9, message: "Recorder was invalidated by teardown")
        }
    }

    func start() throws {
        operationLock.lock()
        defer { operationLock.unlock() }
        guard !isPermanentlyInvalidated else {
            throw Self.runtimeError(code: 9, message: "Recorder was invalidated by teardown")
        }

        guard !callbackState.withLock({ $0.isRunning }) else { return }
        try prepareLocked()
        guard !isPermanentlyInvalidated else {
            disposeQueue()
            throw Self.runtimeError(code: 9, message: "Recorder was invalidated by teardown")
        }

        guard let audioQueue else {
            throw Self.runtimeError(code: 1, message: "Audio queue was not initialized")
        }

        stateLock.withLock { $0 = FileState() }
        let fileState = try createNewFile()
        stateLock.withLock { $0 = fileState }
        callbackState.withLock {
            $0.isPaused = false
            $0.isDraining = false
            $0.generation &+= 1
            $0.isRunning = true
            $0.overloaded = false
            $0.observedRunning = false
            $0.reportedUnexpectedStop = false
        }
        for buffer in buffers {
            let status = native.enqueue(audioQueue, buffer)
            guard status == noErr else {
                cleanupAfterStartFailure()
                throw Self.runtimeError(code: 2, message: "AudioQueueEnqueueBuffer failed: \(status)")
            }
        }
        emitLatency("audio_queue_start_begin")
        let status = native.start(audioQueue)
        emitLatency("audio_queue_start_end")
        // AudioQueueStart can block while the daemon negotiates the route, and
        // teardown may land during that window. If this instance was invalidated
        // while the call was in flight, synchronously stop what just started
        // before returning — capture must not outlive teardown.
        if isPermanentlyInvalidated {
            cleanupAfterStartFailure()
            throw Self.runtimeError(code: 9, message: "Recorder was invalidated by teardown")
        }
        guard status == noErr else {
            cleanupAfterStartFailure()
            throw Self.runtimeError(code: 3, message: "AudioQueueStart failed: \(status)")
        }
    }

    func stop() -> URL? {
        operationLock.lock()
        let wasRunning = callbackState.withLock { state in
            guard state.isRunning else { return false }
            state.isRunning = false
            state.isDraining = true
            return true
        }
        guard wasRunning else {
            operationLock.unlock()
            return nil
        }
        if let audioQueue {
            emitLatency("audio_queue_stop_begin")
            native.stop(audioQueue, false)
            // Preserve the existing bounded graceful drain for the final word.
            // Native property reads and forced stop hold no callback-state lock.
            var waitedMs = 0
            while waitedMs < 500, native.isRunning(audioQueue) {
                usleep(10_000)
                waitedMs += 10
            }
            if native.isRunning(audioQueue) { native.stop(audioQueue, true) }
            emitLatency("audio_queue_stop_end")
        }
        callbackState.withLock { $0.isDraining = false }
        emitLatency("audio_queue_processing_drain_begin")
        processingQueue.sync {}
        emitLatency("audio_queue_processing_drain_end")
        callbackState.withLock {
            $0.isPaused = false
            $0.generation &+= 1
        }
        let finalState = takeFileState()
        emitLatency("audio_queue_finalize_begin")
        let url = finalizeFile(finalState)
        emitLatency("audio_queue_finalize_end")
        // A write failure detected while draining is reported asynchronously.
        // Deliver those notifications before stop() returns so the owner can
        // accept the detached partial instead of dropping both the error and
        // the recording. The handler may synchronously cancel this recorder;
        // release the command lock first so cancel is not blocked behind this
        // thread while it waits for the handler.
        operationLock.unlock()
        failureCallbackQueue.sync {}
        return url
    }

    func cancel() {
        operationLock.lock()
        defer { operationLock.unlock() }
        disposeQueue()
        processingQueue.sync {}
        discardFile()
    }

    func currentPower() -> Float {
        stateLock.withLock { $0.latestPowerDB }
    }

    /// Terminal and synchronous: after meeting teardown, this instance must
    /// never start capture again, regardless of which queue a stale worker is
    /// on. Distinct from cancel(), which disposes but permits re-prepare.
    func invalidateForTeardown() {
        callbackState.withLock { $0.invalidated = true }
    }

    private var isPermanentlyInvalidated: Bool {
        callbackState.withLock { $0.invalidated }
    }

    func pause() {
        callbackState.withLock { if $0.isRunning { $0.isPaused = true } }
        stateLock.withLock { $0.latestPowerDB = -160 }
    }

    func resume() {
        callbackState.withLock { if $0.isRunning { $0.isPaused = false } }
    }

    func drainAcceptedAudio() { processingQueue.sync {} }

    private func prepareLocked() throws {
        let targetInputDeviceID = preferredInputDeviceID
        // Reuse is safe for the default route too: a queue prepared without an
        // explicit device reports kAudioQueueProperty_CurrentDevice =
        // "AQDefaultDevice", i.e. it follows the system default input at start
        // time. Explicit-device queues are bound to a fixed UID; if that device
        // disappears, AudioQueueStart fails and the caller's failure path
        // disposes + rebuilds. Neither case needs eager rebuild here.
        if isPrepared, preparedInputDeviceID == targetInputDeviceID {
            emitLatency("audio_queue_prepare_reused")
            return
        }

        guard disposeQueue() else {
            throw Self.runtimeError(code: 10, message: "Previous audio queue did not finish disposal")
        }
        emitLatency("audio_queue_prepare_begin")

        var format = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var queue: AudioQueueRef?
        let callbackUserData = Unmanaged.passRetained(self).toOpaque()
        emitLatency("audio_queue_new_input_begin")
        let newInputStatus = native.create(&format, Self.inputCallback, callbackUserData, &queue)
        emitLatency("audio_queue_new_input_end")
        guard newInputStatus == noErr, let queue else {
            Self.releaseCallbackUserData(callbackUserData)
            throw Self.runtimeError(code: 4, message: "AudioQueueNewInput failed: \(newInputStatus)")
        }
        audioQueue = queue
        queueCallbackUserData = callbackUserData
        callbackState.withLock { $0.queue = queue }
        hasRunningListener = native.addRunningListener(queue, Self.runningCallback, callbackUserData) == noErr

        do {
            if let targetInputDeviceID {
                try applyPreferredInputDeviceID(targetInputDeviceID, to: queue)
            } else {
                emitLatency("audio_queue_preferred_input_default_route")
            }

            let bytesPerBuffer = Self.framesPerBuffer * format.mBytesPerFrame
            emitLatency("audio_queue_allocate_buffers_begin")
            for _ in 0..<Self.bufferCount {
                var buffer: AudioQueueBufferRef?
                let status = native.allocate(queue, bytesPerBuffer, &buffer)
                guard status == noErr, let buffer else {
                    throw Self.runtimeError(code: 5, message: "AudioQueueAllocateBuffer failed: \(status)")
                }
                buffers.append(buffer)
            }
            emitLatency("audio_queue_allocate_buffers_end")
        } catch {
            disposeQueue()
            throw error
        }

        preparedInputDeviceID = targetInputDeviceID
        isPrepared = true
        emitLatency("audio_queue_prepare_end")
    }

    private func applyPreferredInputDeviceID(_ deviceID: AudioObjectID, to queue: AudioQueueRef) throws {
        emitLatency("audio_queue_device_uid_lookup_begin")
        guard var deviceUID = Self.deviceUID(for: deviceID) as CFString? else {
            throw Self.runtimeError(code: 6, message: "Could not resolve device UID for \(deviceID)")
        }
        emitLatency("audio_queue_device_uid_lookup_end")

        emitLatency("audio_queue_set_current_device_begin")
        let status = withUnsafePointer(to: &deviceUID) { pointer in
            AudioQueueSetProperty(
                queue,
                kAudioQueueProperty_CurrentDevice,
                pointer,
                UInt32(MemoryLayout<CFString>.size)
            )
        }
        emitLatency("audio_queue_set_current_device_end")
        guard status == noErr else {
            throw Self.runtimeError(code: 7, message: "AudioQueueSetProperty current device failed: \(status)")
        }
    }

    private static let runningCallback: AudioQueuePropertyListenerProc = { userData, queue, _ in
        guard let userData else { return }
        Unmanaged<AudioQueueInputRecorder>.fromOpaque(userData).takeUnretainedValue().handleRunningChanged(queue)
    }

    private func handleRunningChanged(_ queue: AudioQueueRef) {
        let identity = UInt(bitPattern: queue)
        let snapshot = callbackState.withLock { state -> (UInt64, ((Error) -> Void)?)? in
            guard state.queue.map({ UInt(bitPattern: $0) }) == identity, state.isRunning else { return nil }
            return (state.generation, state.failureHandler)
        }
        guard let snapshot, let running = native.runningState(queue) else { return }
        let failed = callbackState.withLock { state in
            guard state.queue.map({ UInt(bitPattern: $0) }) == identity,
                  state.generation == snapshot.0, state.isRunning, !state.invalidated else { return false }
            if running { state.observedRunning = true; return false }
            // Initial stopped state, explicit stop/cancel, unknown reads, and
            // reads from a retired run are never evidence of capture failure.
            guard state.observedRunning, !state.reportedUnexpectedStop else { return false }
            state.reportedUnexpectedStop = true
            return true
        }
        if failed, let callback = snapshot.1 {
            failureCallbackQueue.async { callback(DictationMicrophoneStartupError.queueStoppedUnexpectedly) }
        }
    }

    private static let inputCallback: AudioQueueInputCallback = { userData, queue, buffer, time, _, _ in
        guard let userData else { return }
        let recorder = Unmanaged<AudioQueueInputRecorder>.fromOpaque(userData).takeUnretainedValue()
        recorder.handleInputBuffer(queue: queue, buffer: buffer, time: time.pointee)
    }

    private func handleInputBuffer(queue: AudioQueueRef, buffer: AudioQueueBufferRef, time: AudioTimeStamp) {
        let byteCount = Int(buffer.pointee.mAudioDataByteSize)
        let startFrame = time.mFlags.contains(.hostTimeValid)
            ? MicrophoneCaptureAudio.frame(atHostTime: time.mHostTime)
            : MicrophoneCaptureAudio.frame(atHostTime: mach_absolute_time()) - Int64(byteCount / 4)
        let result = callbackState.withLock { state -> (requeue: Bool, overflow: Bool) in
            guard state.queue == queue, state.isRunning || state.isDraining else { return (false, false) }
            // Native buffer ownership is independent of PCM admission. A live
            // queue must recycle even rejected/trimmed/paused input, including
            // the gap between logical Resume and the queued native resume.
            // Only teardown or overload retires its buffers.
            let requeue = !state.isDraining && !state.invalidated && !state.overloaded
            guard byteCount > 0, !state.overloaded else { return (requeue, false) }
            var firstFrame = startFrame
            var frameCount = byteCount / MemoryLayout<Float>.size
            if state.isPaused || state.invalidated || !(shouldAdmitSamples?() ?? true) {
                // Native stop (meeting end OR retired route child) can precede
                // delivery of already-captured PCM. The lifecycle supplies the
                // allowed capture interval; route delivery additionally clips
                // retiring audio at its cutover. This does not change native
                // buffer ownership. Untimed buffers cannot prove eligibility.
                guard time.mFlags.contains(.hostTimeValid), let range = nativeStopDrainRange?() else {
                    return (requeue, false)
                }
                firstFrame = max(startFrame, range.lowerBound)
                let end = min(startFrame + Int64(frameCount), range.upperBound)
                guard end > firstFrame else { return (requeue, false) }
                frameCount = Int(end - firstFrame)
            }
            guard state.pendingBuffers < 64, byteCount <= 65_536 else {
                state.overloaded = true
                return (false, true)
            }
            let offset = Int(firstFrame - startFrame) * MemoryLayout<Float>.size
            let data = Data(bytes: buffer.pointee.mAudioData.advanced(by: offset),
                            count: frameCount * MemoryLayout<Float>.size)
            let generation = state.generation
            state.pendingBuffers += 1
            // Queue submission and admission closure share this short lock.
            // Neither native commands nor arbitrary consumers run under it.
            processingQueue.async { [weak self] in
                guard let self else { return }
                self.processAudioData(data, generation: generation, startFrame: firstFrame)
                self.callbackState.withLock { $0.pendingBuffers -= 1 }
            }
            return (requeue, false)
        }
        if result.overflow {
            reportFailure(Self.runtimeError(code: 11, message: "Microphone processing exceeded its buffer budget"))
        }
        if result.requeue {
            let enqueueStatus = native.enqueue(queue, buffer)
            if enqueueStatus != noErr {
                reportFailure(Self.runtimeError(code: 8, message: "AudioQueueEnqueueBuffer failed: \(enqueueStatus)"))
            }
        }
    }

    private func processAudioData(_ data: Data, generation: UInt64, startFrame: Int64) {
        guard callbackState.withLock({ $0.generation == generation }) else { return }

        let sampleCount = data.count / MemoryLayout<Float>.size
        guard sampleCount > 0 else { return }

        let samples = data.withUnsafeBytes { rawBuffer -> [Float] in
            var decoded = [Float]()
            decoded.reserveCapacity(sampleCount)
            for offset in stride(from: 0, to: sampleCount * MemoryLayout<Float>.size, by: MemoryLayout<Float>.size) {
                decoded.append(rawBuffer.loadUnaligned(fromByteOffset: offset, as: Float.self))
            }
            return decoded
        }
        guard !samples.isEmpty else { return }

        var int16Samples = [Int16](repeating: 0, count: sampleCount)
        var sumSquares: Float = 0
        for index in samples.indices {
            let sample = samples[index]
            let clamped = max(-1.0, min(1.0, sample))
            int16Samples[index] = Int16(clamped * 32767)
            sumSquares += sample * sample
        }
        let rms = sqrt(sumSquares / Float(sampleCount))
        let rawDB = rms > 0.000_001 ? 20 * log10(rms) : -160
        let powerDB = max(-160, min(0, rawDB))
        let pcmData = int16Samples.withUnsafeBufferPointer { Data(buffer: $0) }

        let writeFailure = stateLock.withLock { state -> Error? in
            state.latestPowerDB = powerDB
            // A failed write (for example ENOSPC) is not recoverable for this
            // recording. Stop appending and keep the bytes that reached disk.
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
                guard state.bytesWritten > 0 else { return error }
                // Detach before publishing the failure: the dictation manager
                // retires a failed session with cancel(), which would otherwise
                // delete every sample that was written before this append.
                guard let partial = detachAndFinalizeFileLocked(&state, underlying: error) else { return error }
                return partial
            }
        }
        if let writeFailure {
            reportFailure(writeFailure)
        }
        onAudioBuffer?(samples)
        onCapturedAudio?(MicrophoneCaptureAudio(samples: int16Samples, startFrame: startFrame, admitted: true))
    }

    private func cleanupAfterStartFailure() {
        disposeQueue()
        processingQueue.sync {}
        discardFile()
    }

    private func takeFileState() -> FileState {
        stateLock.withLock { state in
            let old = state
            state = FileState()
            return old
        }
    }

    /// Finalizes and removes the file from recorder state so a later stop() or
    /// cancel() cannot delete audio that already reached disk. The header rewrite
    /// is best effort: a full disk can block it too. When it fails the recording
    /// is reported as unfinalized so the owner retains it for repair;
    /// WavWriter.repairIncrementalWAV can rebuild the header from the real length
    /// once space is available.
    private func detachAndFinalizeFileLocked(_ state: inout FileState, underlying: Error) -> PartialRecordingWriteError? {
        guard let handle = state.fileHandle, let url = state.fileURL else { return nil }
        state.fileHandle = nil
        state.fileURL = nil
        var headerFinalized = true
        do {
            try handle.seek(toOffset: 0)
            try writeData(handle, WavWriter.header(dataSize: UInt32(state.bytesWritten)))
        } catch {
            // Keep the raw PCM; finalization is recoverable later.
            headerFinalized = false
        }
        try? handle.close()
        return PartialRecordingWriteError(
            underlying: underlying,
            recoveredAudioURL: url,
            durationSeconds: Double(state.bytesWritten / 2) / Self.sampleRate,
            headerFinalized: headerFinalized
        )
    }

    private func discardFile() {
        let state = takeFileState()
        state.fileHandle?.closeFile()
        if let url = state.fileURL { try? FileManager.default.removeItem(at: url) }
    }

    /// Caller owns operationLock, which callbacks never acquire. Publish rejection
    /// before disposal and retain callback context until native disposal succeeds.
    @discardableResult
    private func disposeQueue() -> Bool {
        callbackState.withLock {
            $0.queue = nil
            $0.isRunning = false
            $0.isDraining = false
            $0.isPaused = false
            $0.generation &+= 1
        }
        isPrepared = false
        if let audioQueue {
            if hasRunningListener, let context = queueCallbackUserData {
                native.removeRunningListener(audioQueue, Self.runningCallback, context)
                hasRunningListener = false
            }
            native.stop(audioQueue, true)
            let status = native.dispose(audioQueue)
            guard status == noErr else {
                // Keep ownership for a later cleanup attempt; never free native
                // callback context or prepare a replacement while disposal failed.
                reportFailure(Self.runtimeError(code: 10, message: "AudioQueueDispose failed: \(status)"))
                return false
            }
        }
        let context = queueCallbackUserData
        audioQueue = nil
        queueCallbackUserData = nil
        buffers.removeAll()
        preparedInputDeviceID = nil
        Self.releaseCallbackUserData(context)
        return true
    }

    private func reportFailure(_ error: Error) {
        failureCallbackQueue.async { [onRecordingFailed] in
            onRecordingFailed?(error)
        }
    }

    private func emitLatency(_ event: String, at date: Date = Date()) {
        onLatencyEvent?(event, date)
    }

    private static func runtimeError(code: Int, message: String) -> NSError {
        NSError(domain: "AudioQueueInputRecorder", code: code, userInfo: [
            NSLocalizedDescriptionKey: message,
        ])
    }

    private static func releaseCallbackUserData(_ userData: UnsafeMutableRawPointer?) {
        guard let userData else { return }
        Unmanaged<AudioQueueInputRecorder>.fromOpaque(userData).release()
    }

    private static func deviceUID(for deviceID: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uid: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &uid) == noErr,
              let uid else {
            return nil
        }
        return uid.takeRetainedValue() as String
    }

    private func createNewFile() throws -> FileState {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let handle = FileHandle(forWritingAtPath: url.path) else {
            throw Self.runtimeError(code: 9, message: "Could not open file for writing")
        }
        do {
            try writeData(handle, WavWriter.header(dataSize: 0))
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        return FileState(fileHandle: handle, fileURL: url, bytesWritten: 0)
    }

    private func finalizeFile(_ state: FileState) -> URL? {
        guard let handle = state.fileHandle, let url = state.fileURL else { return nil }
        do {
            try handle.seek(toOffset: 0)
            try writeData(handle, WavWriter.header(dataSize: UInt32(state.bytesWritten)))
        } catch {
            // Best effort: keep the partial file even when the header rewrite
            // cannot complete on a full disk so its samples are not discarded.
            reportFailure(error)
        }
        try? handle.close()

        if state.bytesWritten == 0 {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return url
    }
}
