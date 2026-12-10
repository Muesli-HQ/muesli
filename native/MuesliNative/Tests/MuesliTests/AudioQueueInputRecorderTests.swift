import AudioToolbox
import Darwin
import Foundation
import os
import Testing
@testable import MuesliNativeApp

@Suite("AudioQueue callback lifetime")
struct AudioQueueInputRecorderTests {
    @Test("queue notifications ignore initial stopped/unknown and explicit stop, but report unexpected stop once")
    func runningNotifications() throws {
        let driver = CallbackQueueDriver()
        let recorder = AudioQueueInputRecorder(native: driver.operations)
        let failure = DispatchSemaphore(value: 0)
        recorder.onRecordingFailed = { error in
            #expect((error as? DictationMicrophoneStartupError) == .queueStoppedUnexpectedly)
            failure.signal()
        }
        try recorder.start()
        driver.running = false
        driver.notifyRunning()
        driver.running = nil
        driver.notifyRunning()
        #expect(failure.wait(timeout: .now() + 0.05) == .timedOut)
        driver.running = true
        driver.notifyRunning()
        driver.running = false
        driver.notifyRunning()
        #expect(failure.wait(timeout: .now() + 1) == .success)
        driver.notifyRunning()
        #expect(failure.wait(timeout: .now() + 0.05) == .timedOut)
        if let url = recorder.stop() { try? FileManager.default.removeItem(at: url) }
        driver.notifyRunning()
        #expect(failure.wait(timeout: .now() + 0.05) == .timedOut)
        recorder.cancel()
    }

    @Test("a delayed property read cannot fail a replacement capture on the same warm queue")
    func staleRunningRead() throws {
        let driver = CallbackQueueDriver()
        let recorder = AudioQueueInputRecorder(native: driver.operations)
        let failure = DispatchSemaphore(value: 0)
        recorder.onRecordingFailed = { _ in failure.signal() }
        try recorder.start()
        driver.running = true
        driver.notifyRunning()
        let entered = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
        let returned = DispatchSemaphore(value: 0)
        driver.running = false
        driver.onReadRunning = { entered.signal(); gate.wait() }
        Thread.detachNewThread { driver.notifyRunning(); returned.signal() }
        defer { gate.signal(); recorder.cancel() }
        #expect(entered.wait(timeout: .now() + 1) == .success)
        if let url = recorder.stop() { try? FileManager.default.removeItem(at: url) }
        driver.onReadRunning = nil
        driver.running = true
        try recorder.start()
        driver.notifyRunning()
        gate.signal()
        #expect(returned.wait(timeout: .now() + 1) == .success)
        #expect(failure.wait(timeout: .now() + 0.05) == .timedOut)
        driver.running = false
        driver.notifyRunning()
        #expect(failure.wait(timeout: .now() + 1) == .success)
    }

    @Test("startup failure or invalidation disposes without blocking native callbacks", arguments: [false, true])
    func startupCleanup(invalidate: Bool) throws {
        let driver = CallbackQueueDriver()
        var operations = driver.operations
        weak var owner: AudioQueueInputRecorder?
        operations.start = { _ in
            if invalidate { owner?.invalidateForTeardown() }
            return invalidate ? noErr : -50
        }
        let recorder = AudioQueueInputRecorder(native: operations)
        owner = recorder
        #expect(throws: Error.self) { try recorder.start() }
        driver.callbacks.wait()
        #expect(driver.disposals == 1)
        #expect(driver.enqueueCalls == 3) // Teardown callbacks must not re-enqueue.
        recorder.cancel()
        #expect(driver.disposals == 1)
    }

    @Test("failed disposal retains ownership and prevents a replacement queue")
    func failedDisposal() throws {
        let driver = CallbackQueueDriver()
        let recorder = AudioQueueInputRecorder(native: driver.operations)
        try recorder.start()
        driver.rejectDisposal = true
        recorder.cancel()
        #expect(throws: Error.self) { try recorder.prepare() }
        #expect(driver.creations == 1)
        driver.rejectDisposal = false
        recorder.cancel()
        try recorder.prepare()
        #expect(driver.creations == 2)
        recorder.cancel()
    }

    @Test("native callback context retains its owner until explicit disposal finishes")
    func callbackOwnerLifetime() throws {
        let driver = CallbackQueueDriver()
        weak var released: AudioQueueInputRecorder?
        do {
            let recorder = AudioQueueInputRecorder(native: driver.operations)
            released = recorder
            try recorder.prepare()
        }
        #expect(released != nil)
        released?.cancel()
        #expect(released == nil)
        #expect(driver.disposals == 1)
    }

    @Test("a disk-full write reports failure and finalizes without trapping")
    func writeFailureReportsAndFinalizes() throws {
        let driver = CallbackQueueDriver()
        let failure = DispatchSemaphore(value: 0)
        let recorder = AudioQueueInputRecorder(native: driver.operations, writeData: { handle, data in
            guard data.count == 44 else {
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(ENOSPC),
                    userInfo: [NSLocalizedDescriptionKey: "No space left on device"]
                )
            }
            try handle.write(contentsOf: data)
        })
        recorder.onRecordingFailed = { error in
            #expect((error as NSError).code == Int(ENOSPC))
            failure.signal()
        }
        try recorder.start()

        let url = recorder.stop()
        #expect(failure.wait(timeout: .now() + 1) == .success)
        #expect(url == nil)
        recorder.cancel()
        #expect(driver.disposals == 1)
    }

    @Test("graceful stop delivers its final buffer before finalizing the file")
    func stopPreservesTail() throws {
        let driver = CallbackQueueDriver()
        let recorder = AudioQueueInputRecorder(native: driver.operations)
        try recorder.start()
        let url = try #require(recorder.stop())
        defer { try? FileManager.default.removeItem(at: url) }
        let data = try Data(contentsOf: url)
        #expect(data.count == 46) // WAV header plus the callback's one Int16 sample.
        #expect(driver.enqueueCalls == 3)
        recorder.cancel()
        #expect(driver.disposals == 1)
    }

    @Test("a write failure in the final stop drain is reported before stop returns")
    func stopTimeWriteFailurePublishesPartial() throws {
        let driver = CallbackQueueDriver()
        var pcmWrites = 0
        let recorder = AudioQueueInputRecorder(native: driver.operations, writeData: { handle, data in
            if data.count == 44 {
                try handle.write(contentsOf: data)
                return
            }
            pcmWrites += 1
            if pcmWrites > 1 { throw Self.diskFullError() }
            try handle.write(contentsOf: data)
        })
        let published = DispatchSemaphore(value: 0)
        let partialLock = OSAllocatedUnfairLock<PartialRecordingWriteError?>(initialState: nil)
        recorder.onRecordingFailed = { error in
            partialLock.withLock { $0 = error as? PartialRecordingWriteError }
            published.signal()
        }
        try recorder.start()
        driver.deliverOneBufferForTest()
        recorder.drainAcceptedAudio()
        #expect(published.wait(timeout: .now() + 0.05) == .timedOut)

        // stop() drains the final buffer, whose append fails. The failure must
        // reach its owner before stop() returns so the detached file is not
        // stranded when stop() has no file to return.
        #expect(recorder.stop() == nil)
        #expect(published.wait(timeout: .now() + 1) == .success)
        let partial = try #require(partialLock.withLock { $0 })
        defer { try? FileManager.default.removeItem(at: partial.recoveredAudioURL) }
        #expect(partial.headerFinalized)
        #expect(FileManager.default.fileExists(atPath: partial.recoveredAudioURL.path))
        recorder.cancel()
        #expect(FileManager.default.fileExists(atPath: partial.recoveredAudioURL.path))
    }

    @Test("a stop-time failure handler that cancels cannot deadlock stop")
    func stopFailureHandlerCancelDoesNotDeadlock() throws {
        let driver = CallbackQueueDriver()
        var pcmWrites = 0
        let recorder = AudioQueueInputRecorder(native: driver.operations, writeData: { handle, data in
            if data.count == 44 {
                try handle.write(contentsOf: data)
                return
            }
            pcmWrites += 1
            if pcmWrites > 1 { throw Self.diskFullError() }
            try handle.write(contentsOf: data)
        })
        let delivered = DispatchSemaphore(value: 0)
        let partialLock = OSAllocatedUnfairLock<URL?>(initialState: nil)
        recorder.onRecordingFailed = { [weak recorder] error in
            if let partial = error as? PartialRecordingWriteError {
                partialLock.withLock { $0 = partial.recoveredAudioURL }
            }
            // The dictation manager retires a failed session by cancelling the
            // recorder synchronously from this callback.
            recorder?.cancel()
            delivered.signal()
        }
        try recorder.start()
        driver.deliverOneBufferForTest()
        recorder.drainAcceptedAudio()

        let stopped = DispatchSemaphore(value: 0)
        Thread.detachNewThread { [recorder] in
            _ = recorder.stop()
            stopped.signal()
        }
        let didStop = stopped.wait(timeout: .now() + 2) == .success
        if didStop {
            #expect(delivered.wait(timeout: .now() + 2) == .success)
            recorder.cancel()
            if let partial = partialLock.withLock({ $0 }) {
                try? FileManager.default.removeItem(at: partial)
            }
        }
        #expect(didStop)
    }

    @Test("a failed final header rewrite reports an unfinalized, repairable partial")
    func finalHeaderFailureReportsUnfinalizedPartial() throws {
        let driver = CallbackQueueDriver()
        var headerWrites = 0
        var pcmWrites = 0
        let recorder = AudioQueueInputRecorder(native: driver.operations, writeData: { handle, data in
            if data.count == 44 {
                headerWrites += 1
                if headerWrites > 1 { throw Self.diskFullError() }
                try handle.write(contentsOf: data)
                return
            }
            pcmWrites += 1
            if pcmWrites > 1 { throw Self.diskFullError() }
            try handle.write(contentsOf: data)
        })
        let published = DispatchSemaphore(value: 0)
        let partialLock = OSAllocatedUnfairLock<PartialRecordingWriteError?>(initialState: nil)
        recorder.onRecordingFailed = { error in
            partialLock.withLock { $0 = error as? PartialRecordingWriteError }
            published.signal()
        }
        try recorder.start()
        driver.deliverOneBufferForTest()
        driver.deliverOneBufferForTest()

        #expect(published.wait(timeout: .now() + 2) == .success)
        let partial = try #require(partialLock.withLock { $0 })
        defer { try? FileManager.default.removeItem(at: partial.recoveredAudioURL) }
        #expect(!partial.headerFinalized)

        // The initial header still declares zero samples, so the caller must
        // retain the file for repair rather than transcribe it as empty audio.
        var data = try Data(contentsOf: partial.recoveredAudioURL)
        #expect(data.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 40, as: UInt32.self))
        } == 0)
        _ = try WavWriter.repairIncrementalWAV(at: partial.recoveredAudioURL)
        data = try Data(contentsOf: partial.recoveredAudioURL)
        #expect(data.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 40, as: UInt32.self))
        } == 2)
        recorder.cancel()
    }

    @Test("a mid-recording write failure retains saved PCM across the stop/cancel retire path")
    func midRecordingWriteFailureRetainsSavedPCM() throws {
        let driver = CallbackQueueDriver()
        var pcmWrites = 0
        let recorder = AudioQueueInputRecorder(native: driver.operations, writeData: { handle, data in
            if data.count == 44 {
                try handle.write(contentsOf: data)
                return
            }
            pcmWrites += 1
            if pcmWrites > 1 {
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(ENOSPC),
                    userInfo: [NSLocalizedDescriptionKey: "No space left on device"]
                )
            }
            try handle.write(contentsOf: data)
        })
        let published = DispatchSemaphore(value: 0)
        let partialLock = OSAllocatedUnfairLock<PartialRecordingWriteError?>(initialState: nil)
        recorder.onRecordingFailed = { error in
            partialLock.withLock { $0 = error as? PartialRecordingWriteError }
            published.signal()
        }
        try recorder.start()
        driver.deliverOneBufferForTest()
        driver.deliverOneBufferForTest()

        #expect(published.wait(timeout: .now() + 2) == .success)
        let partial = try #require(partialLock.withLock { $0 })
        defer { try? FileManager.default.removeItem(at: partial.recoveredAudioURL) }
        #expect(FileManager.default.fileExists(atPath: partial.recoveredAudioURL.path))
        #expect(partial.durationSeconds > 0)

        // The failure detached the file; the dictation retire path's stop and
        // cancel must not delete audio the user already spoke.
        #expect(recorder.stop() == nil)
        recorder.cancel()
        #expect(FileManager.default.fileExists(atPath: partial.recoveredAudioURL.path))
        let data = try Data(contentsOf: partial.recoveredAudioURL)
        #expect(data.count == 46)
        let headerDataSize = data.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 40, as: UInt32.self))
        }
        #expect(headerDataSize == 2)
    }

    private static func diskFullError() -> NSError {
        NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(ENOSPC),
            userInfo: [NSLocalizedDescriptionKey: "No space left on device"]
        )
    }
}

/// stop/dispose synchronously wait for a callback delivered on another thread,
/// as native AudioQueue disposal did in the captured failure. Buffers and user
/// data stay valid until all callbacks finish; no real audio device is opened.
final class CallbackQueueDriver: @unchecked Sendable {
    let queue = AudioQueueRef(bitPattern: 1)!
    let callbacks = DispatchGroup()
    var callback: AudioQueueInputCallback?
    var userData: UnsafeMutableRawPointer?
    var buffers: [AudioQueueBufferRef] = []
    var enqueueCalls = 0
    var disposals = 0
    var creations = 0
    var rejectDisposal = false
    var running: Bool? = false
    var onReadRunning: (() -> Void)?
    var runningCallback: AudioQueuePropertyListenerProc?
    var runningUserData: UnsafeMutableRawPointer?
    func notifyRunning() { runningCallback?(runningUserData, queue, kAudioQueueProperty_IsRunning) }

    var operations: AudioQueueInputRecorder.NativeOperations {
        var result = AudioQueueInputRecorder.NativeOperations()
        result.addRunningListener = { [self] _, callback, data in
            runningCallback = callback; runningUserData = data; return noErr
        }
        result.removeRunningListener = { [self] _, _, _ in runningCallback = nil }
        result.runningState = { [self] _ in
            let value = running
            onReadRunning?()
            return value
        }
        result.create = { [self] _, callback, userData, output in
            creations += 1
            self.callback = callback
            self.userData = userData
            output.pointee = queue
            return noErr
        }
        result.allocate = { [self] _, _, output in
            let data = UnsafeMutableRawPointer.allocate(byteCount: 4, alignment: 4)
            data.storeBytes(of: Float(0.25), as: Float.self)
            let buffer = AudioQueueBufferRef.allocate(capacity: 1)
            buffer.initialize(to: AudioQueueBuffer(mAudioDataBytesCapacity: 4, mAudioData: data,
                mAudioDataByteSize: 4, mUserData: nil, mPacketDescriptionCapacity: 0,
                mPacketDescriptions: nil, mPacketDescriptionCount: 0))
            buffers.append(buffer)
            output.pointee = buffer
            return noErr
        }
        result.enqueue = { [self] _, _ in enqueueCalls += 1; return noErr }
        result.start = { _ in noErr }
        result.stop = { [self] _, _ in deliverAndWait(); return noErr }
        result.dispose = { [self] _ in
            disposals += 1
            deliverAndWait()
            return rejectDisposal ? -50 : noErr
        }
        result.isRunning = { _ in false }
        return result
    }

    /// Delivers one captured buffer on a native-style callback thread.
    func deliverOneBufferForTest() { deliverAndWait() }

    private func deliverAndWait() {
        guard let callback, let buffer = buffers.first else { return }
        let done = DispatchSemaphore(value: 0)
        callbacks.enter()
        // A native callback has its own thread; do not compete for the global
        // worker pool that the full test suite can occupy with synchronous waits.
        Thread.detachNewThread { [self] in
            var timestamp = AudioTimeStamp()
            callback(userData, queue, buffer, &timestamp, 0, nil)
            done.signal()
            callbacks.leave()
        }
        #expect(done.wait(timeout: .now() + 1) == .success)
    }

    deinit {
        for buffer in buffers {
            buffer.pointee.mAudioData.deallocate()
            buffer.deinitialize(count: 1)
            buffer.deallocate()
        }
    }
}
