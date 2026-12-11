import CoreAudio
import Testing
@testable import MuesliNativeApp

@Suite("CoreAudioSystemRecorder", .serialized)
struct CoreAudioSystemRecorderTests {

    @Test("global tap description captures process mix except Muesli")
    func globalTapDescriptionExcludesSelfAudio() {
        let tapDescription = CoreAudioSystemRecorder.makeGlobalTapDescription(
            excludingProcessID: 123,
            name: "Muesli Global Test Tap"
        )

        #expect(tapDescription.name == "Muesli Global Test Tap")
        #expect(tapDescription.deviceUID == nil)
        #expect(tapDescription.stream == nil)
        #expect(tapDescription.processes == [123])
        #expect(tapDescription.isPrivate)
        #expect(tapDescription.muteBehavior == .unmuted)
    }

    @Test("primary and fallback aggregates start explicitly without waiting for tap audio", arguments: [
        "com.muesli.system-audio-tap",
        "com.muesli.system-audio-tap-fallback",
    ])
    func aggregateDeviceDescriptionStartsIndependently(aggregateUID: String) throws {
        let description = CoreAudioSystemRecorder.makeAggregateDeviceDescription(
            tapUID: "tap-uid",
            aggregateUID: aggregateUID
        )

        #expect(description[kAudioAggregateDeviceNameKey] as? String == "Muesli System Audio")
        #expect(description[kAudioAggregateDeviceUIDKey] as? String == aggregateUID)
        #expect(description[kAudioAggregateDeviceIsPrivateKey] as? Bool == true)
        // A present, explicit false prevents restoring HAL's tap-dependent
        // autostart path, which reproduced Zoom's AudioDeviceStart hang (#600).
        #expect(description[kAudioAggregateDeviceTapAutoStartKey] as? Bool == false)
        #expect(description[kAudioAggregateDeviceSubDeviceListKey] == nil)

        let taps = try #require(description[kAudioAggregateDeviceTapListKey] as? [[String: Any]])
        #expect(taps.count == 1)
        let tap = try #require(taps.first)
        #expect(tap[kAudioSubTapUIDKey] as? String == "tap-uid")
        #expect(tap[kAudioSubTapDriftCompensationKey] as? Bool == true)
    }

    @Test("rebuild retry policy backs off then exhausts")
    func rebuildRetryPolicyBackoff() {
        let policy = RebuildRetryPolicy.default
        #expect(policy.nextDelay(afterFailures: 0) == 2)
        #expect(policy.nextDelay(afterFailures: 1) == 5)
        #expect(policy.nextDelay(afterFailures: 2) == nil)
        #expect(policy.nextDelay(afterFailures: 10) == nil)
    }

    @Test("route notifications never rebuild; they only timestamp the transition")
    func routeChangeIsRecordOnly() async throws {
        let recorder = CoreAudioSystemRecorder()
        recorder.testing_setRecording(true)
        var attempts = 0
        var routeChanges = 0
        recorder.onRouteChange = { routeChanges += 1 }
        recorder.createAndStartForTesting = { attempts += 1 }

        CoreAudioSystemRecorder.routeSettleDelay = 0.05
        defer { CoreAudioSystemRecorder.routeSettleDelay = 1.5 }

        #expect(!recorder.isRouteSettling)
        recorder.restartTapForDefaultOutputDeviceChange()
        recorder.restartTapForDefaultOutputDeviceChange()
        #expect(recorder.isRouteSettling)
        #expect(routeChanges == 2)

        // The tap is route-independent (global process mix): no rebuild ever.
        try await Task.sleep(for: .milliseconds(150))
        #expect(attempts == 0)
    }

    @Test("health recovery requested during route churn defers until settle, sharing one slot")
    func healthRecoveryDefersDuringRouteSettle() async throws {
        let recorder = CoreAudioSystemRecorder()
        recorder.testing_setRecording(true)
        var attempts = 0
        recorder.createAndStartForTesting = { attempts += 1 }

        CoreAudioSystemRecorder.routeSettleDelay = 0.08
        defer { CoreAudioSystemRecorder.routeSettleDelay = 1.5 }

        // Route notification lands, then the watchdog's health rebuild fires
        // inside the settle window: one shared slot, one attempt total.
        recorder.restartTapForDefaultOutputDeviceChange()
        #expect(recorder.rebuildForHealthRecovery(reason: "test"))
        #expect(attempts == 0) // deferred, not immediate
        try await waitForCondition { attempts == 1 }
        try await Task.sleep(for: .milliseconds(120))
        #expect(attempts == 1)
    }

    @Test("capture-dead state requires positive recorder failure evidence")
    func captureDeadDefaultsToFalse() {
        #expect(!CoreAudioSystemRecorder().captureIsDead)
        #expect(!SystemAudioRecorder().captureIsDead)
        #expect(CoreAudioSystemRecorder().supportsFailureRecovery)
        #expect(!SystemAudioRecorder().supportsFailureRecovery)
    }

    @Test("failed rebuild retries then succeeds without a terminal failure")
    func rebuildRetriesThenSucceeds() async throws {
        let recorder = CoreAudioSystemRecorder()
        recorder.testing_setRecording(true)
        var attempts = 0
        recorder.createAndStartForTesting = {
            attempts += 1
            if attempts < 3 { throw NSError(domain: "test", code: 1) }
        }
        var failures = 0
        recorder.onCaptureFailure = { _ in failures += 1 }

        let fast = RebuildRetryPolicy(delays: [0.02, 0.05, 0.05])
        CoreAudioSystemRecorder.rebuildRetryPolicy = fast
        defer { CoreAudioSystemRecorder.rebuildRetryPolicy = .default }

        recorder.attemptTapRebuild(reason: "test")
        try await waitForCondition { attempts == 3 && !recorder.isRebuilding }

        #expect(attempts == 3)
        #expect(failures == 0)
        #expect(!recorder.captureIsDead)
    }

    @Test("exhausted rebuild stays recoverable: watchdog rebuild after terminal failure succeeds")
    func terminalFailureRemainsRecoverable() async throws {
        let recorder = CoreAudioSystemRecorder()
        recorder.testing_setRecording(true)
        var shouldFail = true
        var attempts = 0
        recorder.createAndStartForTesting = {
            attempts += 1
            if shouldFail { throw NSError(domain: "test", code: 1) }
        }
        var failures = 0
        recorder.onCaptureFailure = { _ in failures += 1 }

        let fast = RebuildRetryPolicy(delays: [0.02, 0.02, 0.02])
        CoreAudioSystemRecorder.rebuildRetryPolicy = fast
        defer { CoreAudioSystemRecorder.rebuildRetryPolicy = .default }

        recorder.attemptTapRebuild(reason: "test")
        try await waitForCondition { failures == 1 }
        #expect(recorder.captureIsDead)
        // Terminal state must remain recoverable (isRecording stays alive).
        #expect(recorder.rebuildForHealthRecovery(reason: "watchdog"))

        shouldFail = false
        try await waitForCondition { !recorder.captureIsDead && !recorder.isRebuilding }
        #expect(attempts >= 4)
    }

    @Test("dynamic tap format change reconfigures resampler for AirPods A2DP to HFP transition")
    func dynamicTapFormatChangeUpdatesResampler() throws {
        let recorder = CoreAudioSystemRecorder()
        recorder.testing_setRecording(true)

        let a2dpFormat = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        #expect(recorder.handleTapFormatChange(a2dpFormat))
        #expect(recorder.diagnosticsSnapshot.sourceSampleRate == 48_000)
        #expect(recorder.diagnosticsSnapshot.sourceChannels == 2)

        let stereoSamples = [Float](repeating: 0.25, count: 480 * 2)
        let firstOutput = try #require(recorder.testing_processFloatBuffer(stereoSamples, channels: 2))
        #expect(!firstOutput.isEmpty)
        #expect(recorder.diagnosticsSnapshot.unsupportedFormatCount == 0)

        let hfpFormat = AudioStreamBasicDescription(
            mSampleRate: 16_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        #expect(recorder.handleTapFormatChange(hfpFormat))
        #expect(!recorder.handleTapFormatChange(hfpFormat))
        #expect(recorder.diagnosticsSnapshot.sourceSampleRate == 16_000)
        #expect(recorder.diagnosticsSnapshot.sourceChannels == 1)

        let monoSamples = [Float](repeating: 0.5, count: 160)
        let secondOutput = try #require(recorder.testing_processFloatBuffer(monoSamples, channels: 1))
        #expect(secondOutput.count == 160)
        #expect(secondOutput.allSatisfy { $0 > 15_000 })
        #expect(recorder.diagnosticsSnapshot.unsupportedFormatCount == 0)
        #expect(recorder.diagnosticsSnapshot.postConversion.peak > 0)

        // An old-format stereo buffer arriving after switching to mono is dropped
        // rather than decoded with the wrong channel layout.
        let mismatchedOutput = recorder.testing_processFloatBuffer(stereoSamples, channels: 2)
        #expect(mismatchedOutput == nil)
    }

    @Test("system audio diagnostics snapshot classifies privacy-safe analytics status")
    func systemAudioAnalyticsStatusClassification() {
        let silentStats = AudioSampleStatsSnapshot(sampleCount: 160, zeroSampleCount: 160, rms: 0, peak: 0)
        let activeStats = AudioSampleStatsSnapshot(sampleCount: 160, zeroSampleCount: 0, rms: 0.25, peak: 0.5)

        let noCallbacks = SystemAudioCaptureDiagnosticsSnapshot(
            backend: "CoreAudioTapIOProc", callbackCount: 0, bufferCount: 0, emptyBufferCount: 0,
            unsupportedFormatCount: 0, inputByteCount: 0, bytesWritten: 0,
            sourceSampleRate: 48_000, sourceChannels: 2, preConversion: silentStats, postConversion: silentStats
        )
        #expect(noCallbacks.analyticsStatus == .no_callbacks)

        let formatError = SystemAudioCaptureDiagnosticsSnapshot(
            backend: "CoreAudioTapIOProc", callbackCount: 10, bufferCount: 10, emptyBufferCount: 0,
            unsupportedFormatCount: 10, inputByteCount: 1024, bytesWritten: 0,
            sourceSampleRate: 48_000, sourceChannels: 2, preConversion: activeStats, postConversion: silentStats
        )
        #expect(formatError.analyticsStatus == .format_error)

        let silent = SystemAudioCaptureDiagnosticsSnapshot(
            backend: "CoreAudioTapIOProc", callbackCount: 10, bufferCount: 10, emptyBufferCount: 0,
            unsupportedFormatCount: 0, inputByteCount: 1024, bytesWritten: 320,
            sourceSampleRate: 48_000, sourceChannels: 2, preConversion: silentStats, postConversion: silentStats
        )
        #expect(silent.analyticsStatus == .silent)

        let active = SystemAudioCaptureDiagnosticsSnapshot(
            backend: "CoreAudioTapIOProc", callbackCount: 10, bufferCount: 10, emptyBufferCount: 0,
            unsupportedFormatCount: 0, inputByteCount: 1024, bytesWritten: 320,
            sourceSampleRate: 48_000, sourceChannels: 2, preConversion: activeStats, postConversion: activeStats
        )
        #expect(active.analyticsStatus == .active)
    }

    private func waitForCondition(
        timeout: Duration = .seconds(5),
        condition: @escaping () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() {
            guard clock.now < deadline else {
                Issue.record("Timed out waiting for recorder state")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
