import CoreAudio
import Foundation
import Testing
@testable import MuesliNativeApp

@Suite("MediaPlaybackController")
struct MediaPlaybackControllerTests {
    @Test("disabled setting is a no-op")
    func disabledSettingIsNoOp() {
        let client = FakeMediaPlaybackClient(playbackState: .playing)
        let controller = makeController(client: client)

        controller.beginDictationMediaPause(enabled: false, routeKind: .speakerLike)
        controller.restoreDictationMediaPause()
        controller.waitForIdle()

        #expect(client.toggleCalls == 0)
    }

    @Test("already-paused media is left alone throughout")
    func alreadyPausedMediaIsLeftAlone() {
        // Paused video reports "not playing" via now-playing state, even though
        // IsRunningOutput would (incorrectly) read active. The press must be a
        // no-op so the blind play/pause key does not start the paused media,
        // and the release must not toggle either.
        let client = FakeMediaPlaybackClient(playbackState: .notPlaying)
        let controller = makeController(client: client)

        controller.beginDictationMediaPause(enabled: true, routeKind: .speakerLike)
        controller.waitForIdle()
        controller.restoreDictationMediaPause()
        controller.waitForIdle()

        #expect(client.toggleCalls == 0)
    }

    @Test("unknown playback state is a no-op on press")
    func unknownPlaybackStateIsNoOpOnPress() {
        // If we cannot positively confirm audio is playing, do not risk
        // un-pausing already-paused media.
        let client = FakeMediaPlaybackClient(playbackState: .unknown)
        let controller = makeController(client: client)

        controller.beginDictationMediaPause(enabled: true, routeKind: .speakerLike)
        controller.waitForIdle()
        controller.restoreDictationMediaPause()
        controller.waitForIdle()

        #expect(client.toggleCalls == 0)
    }

    @Test("headphone output is skipped")
    func headphoneOutputIsSkipped() {
        let client = FakeMediaPlaybackClient(playbackState: .playing)
        let controller = makeController(client: client)

        controller.beginDictationMediaPause(enabled: true, routeKind: .headphoneLike)
        controller.waitForIdle()

        #expect(client.toggleCalls == 0)
    }

    @Test("playing media pauses and restores")
    func playingMediaPausesAndRestores() {
        let client = FakeMediaPlaybackClient(playbackState: .playing)
        let controller = makeController(client: client)

        controller.beginDictationMediaPause(enabled: true, routeKind: .speakerLike)
        controller.waitForIdle()
        #expect(client.toggleCalls == 1)

        // After pausing, now-playing reports not playing; the resume toggle fires.
        client.playbackState = .notPlaying
        controller.restoreDictationMediaPause()
        controller.waitForIdle()

        #expect(client.toggleCalls == 2)
    }

    @Test("begin does not block while playback state is pending")
    func beginDoesNotBlockWhilePlaybackStateIsPending() {
        let client = FakeMediaPlaybackClient(playbackState: .playing, completesImmediately: false)
        let controller = makeController(client: client)

        controller.beginDictationMediaPause(enabled: true, routeKind: .speakerLike)
        controller.waitForIdle()

        #expect(client.pendingQueryCount == 1)
        #expect(client.toggleCalls == 0)

        client.completeNext(with: .playing)
        controller.waitForIdle()

        #expect(client.toggleCalls == 1)
    }

    @Test("restore does not block while playback state is pending")
    func restoreDoesNotBlockWhilePlaybackStateIsPending() {
        let client = FakeMediaPlaybackClient(playbackState: .playing)
        let controller = makeController(client: client)

        controller.beginDictationMediaPause(enabled: true, routeKind: .speakerLike)
        controller.waitForIdle()
        #expect(client.toggleCalls == 1)

        client.completesImmediately = false
        controller.restoreDictationMediaPause()
        controller.waitForIdle()

        #expect(client.pendingQueryCount == 1)
        #expect(client.toggleCalls == 1)

        client.completeNext(with: .notPlaying)
        controller.waitForIdle()

        #expect(client.toggleCalls == 2)
    }

    @Test("restore does not toggle if user already resumed playback")
    func restoreDoesNotToggleResumedPlayback() {
        let client = FakeMediaPlaybackClient(playbackState: .playing)
        let controller = makeController(client: client)

        controller.beginDictationMediaPause(enabled: true, routeKind: .speakerLike)
        controller.waitForIdle()
        // The user resumed/started playback during the session; resuming again
        // would instead pause it, so the restore must be skipped.
        controller.restoreDictationMediaPause()
        controller.waitForIdle()

        #expect(client.toggleCalls == 1)
    }

    @Test("restore resumes when playback state is unknown")
    func restoreResumesWhenPlaybackStateIsUnknown() {
        let client = FakeMediaPlaybackClient(playbackState: .playing)
        let controller = makeController(client: client)

        controller.beginDictationMediaPause(enabled: true, routeKind: .speakerLike)
        controller.waitForIdle()
        client.playbackState = .unknown
        controller.restoreDictationMediaPause()
        controller.waitForIdle()

        #expect(client.toggleCalls == 2)
    }

    @Test("release before playback query completes does not toggle")
    func releaseBeforePlaybackQueryCompletesDoesNotToggle() {
        let client = FakeMediaPlaybackClient(playbackState: .playing, completesImmediately: false)
        let controller = makeController(client: client)

        controller.beginDictationMediaPause(enabled: true, routeKind: .speakerLike)
        controller.restoreDictationMediaPause()
        controller.waitForIdle()

        client.completeNext(with: .playing)
        controller.waitForIdle()

        #expect(client.toggleCalls == 0)
    }

    @Test("new begin during restore keeps media paused for next session")
    func newBeginDuringRestoreKeepsMediaPausedForNextSession() {
        let client = FakeMediaPlaybackClient(playbackState: .playing)
        let controller = makeController(client: client)

        controller.beginDictationMediaPause(enabled: true, routeKind: .speakerLike)
        controller.waitForIdle()
        #expect(client.toggleCalls == 1)

        client.completesImmediately = false
        controller.restoreDictationMediaPause()
        controller.waitForIdle()
        #expect(client.pendingQueryCount == 1)

        controller.beginDictationMediaPause(enabled: true, routeKind: .speakerLike)
        controller.waitForIdle()

        client.completeNext(with: .notPlaying)
        controller.waitForIdle()

        #expect(client.toggleCalls == 1)

        controller.restoreDictationMediaPause()
        controller.waitForIdle()
        #expect(client.pendingQueryCount == 1)

        client.completeNext(with: .notPlaying)
        controller.waitForIdle()

        #expect(client.toggleCalls == 2)
    }

    @Test("duplicate begin only pauses once")
    func duplicateBeginOnlyPausesOnce() {
        let client = FakeMediaPlaybackClient(playbackState: .playing)
        let controller = makeController(client: client)

        controller.beginDictationMediaPause(enabled: true, routeKind: .speakerLike)
        controller.beginDictationMediaPause(enabled: true, routeKind: .speakerLike)
        controller.waitForIdle()

        #expect(client.toggleCalls == 1)
    }

    @Test("stale latched pause recovers on a later session after user manually resumed")
    func staleLatchedPauseRecoversAfterStaleInterval() {
        let client = FakeMediaPlaybackClient(playbackState: .playing)
        var now = ContinuousClock.now
        let controller = MediaPlaybackController(
            client: client,
            queue: DispatchQueue(label: "test.media-playback.stale"),
            clockNow: { now },
            stalePauseInterval: .seconds(1)
        )

        // Session 1 pauses media, then misses its restore.
        controller.beginDictationMediaPause(enabled: true, routeKind: .speakerLike)
        controller.waitForIdle()
        #expect(client.toggleCalls == 1)

        // Duplicate begin within the debounce window stays a no-op.
        now = now.advanced(by: .milliseconds(250))
        controller.beginDictationMediaPause(enabled: true, routeKind: .speakerLike)
        controller.waitForIdle()
        #expect(client.toggleCalls == 1)

        // Later session after the user manually resumed media re-checks and pauses again.
        now = now.advanced(by: .seconds(2))
        client.playbackState = .playing
        controller.beginDictationMediaPause(enabled: true, routeKind: .speakerLike)
        controller.waitForIdle()
        #expect(client.toggleCalls == 2)

        // Releasing that session restores playback.
        client.playbackState = .notPlaying
        controller.restoreDictationMediaPause()
        controller.waitForIdle()
        #expect(client.toggleCalls == 3)
    }

    @Test("stale latched pause keeps restore obligation when media is still paused")
    func staleLatchedPauseKeepsRestoreObligationWhenStillPaused() {
        let client = FakeMediaPlaybackClient(playbackState: .playing)
        var now = ContinuousClock.now
        let controller = MediaPlaybackController(
            client: client,
            queue: DispatchQueue(label: "test.media-playback.stale-paused"),
            clockNow: { now },
            stalePauseInterval: .seconds(1)
        )

        controller.beginDictationMediaPause(enabled: true, routeKind: .speakerLike)
        controller.waitForIdle()
        #expect(client.toggleCalls == 1)

        // Media stayed paused when a later session begins: do not unpause on begin,
        // and still resume on restore.
        now = now.advanced(by: .seconds(2))
        client.playbackState = .notPlaying
        controller.beginDictationMediaPause(enabled: true, routeKind: .speakerLike)
        controller.waitForIdle()
        #expect(client.toggleCalls == 1)

        controller.restoreDictationMediaPause()
        controller.waitForIdle()
        #expect(client.toggleCalls == 2)
    }

    @Test("detection policy requires CoreAudio probe on macOS 15.4+ and filters non-media processes")
    func detectionPolicyVersionAndProcessFiltering() {
        #expect(!MediaPlaybackDetectionPolicy.requiresCoreAudioProbe(for: OperatingSystemVersion(majorVersion: 14, minorVersion: 2, patchVersion: 0)))
        #expect(!MediaPlaybackDetectionPolicy.requiresCoreAudioProbe(for: OperatingSystemVersion(majorVersion: 15, minorVersion: 3, patchVersion: 2)))
        #expect(MediaPlaybackDetectionPolicy.requiresCoreAudioProbe(for: OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)))
        #expect(MediaPlaybackDetectionPolicy.requiresCoreAudioProbe(for: OperatingSystemVersion(majorVersion: 26, minorVersion: 6, patchVersion: 2)))
        #expect(MediaPlaybackDetectionPolicy.requiresCoreAudioProbe(for: OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 1)))

        let currentPID: pid_t = 4242
        let selfBundle = "com.muesli.app"
        #expect(MediaPlaybackDetectionPolicy.shouldExcludeFromMediaDetection(bundleID: "com.zarz.mornye", pid: currentPID, currentPID: currentPID, selfBundleID: selfBundle))
        #expect(MediaPlaybackDetectionPolicy.shouldExcludeFromMediaDetection(bundleID: "com.muesli.dev.b", pid: 100, currentPID: currentPID, selfBundleID: selfBundle))
        #expect(MediaPlaybackDetectionPolicy.shouldExcludeFromMediaDetection(bundleID: "com.apple.audio.DriverHelper", pid: 101, currentPID: currentPID, selfBundleID: selfBundle))
        #expect(MediaPlaybackDetectionPolicy.shouldExcludeFromMediaDetection(bundleID: "us.zoom.xos", pid: 102, currentPID: currentPID, selfBundleID: selfBundle))
        #expect(MediaPlaybackDetectionPolicy.shouldExcludeFromMediaDetection(bundleID: "com.tinyspeck.slackmacgap.helper", pid: 103, currentPID: currentPID, selfBundleID: selfBundle))
        #expect(MediaPlaybackDetectionPolicy.shouldExcludeFromMediaDetection(bundleID: "com.hnc.Discord.helper", pid: 104, currentPID: currentPID, selfBundleID: selfBundle))

        #expect(!MediaPlaybackDetectionPolicy.shouldExcludeFromMediaDetection(bundleID: "com.zarz.mornye", pid: 200, currentPID: currentPID, selfBundleID: selfBundle))
        #expect(!MediaPlaybackDetectionPolicy.shouldExcludeFromMediaDetection(bundleID: "com.spotify.client", pid: 201, currentPID: currentPID, selfBundleID: selfBundle))
        #expect(!MediaPlaybackDetectionPolicy.shouldExcludeFromMediaDetection(bundleID: "com.apple.Music", pid: 202, currentPID: currentPID, selfBundleID: selfBundle))
        #expect(!MediaPlaybackDetectionPolicy.shouldExcludeFromMediaDetection(bundleID: "com.google.Chrome.helper", pid: 203, currentPID: currentPID, selfBundleID: selfBundle))
        // Full-duplex browser calls (e.g. Google Meet / Zoom web) run input + output and must be excluded.
        #expect(MediaPlaybackDetectionPolicy.shouldExcludeFromMediaDetection(bundleID: "com.google.Chrome.helper", pid: 203, currentPID: currentPID, selfBundleID: selfBundle, isRunningInput: true))
        #expect(!MediaPlaybackDetectionPolicy.shouldExcludeFromMediaDetection(bundleID: "com.apple.WebKit.GPU", pid: 204, currentPID: currentPID, selfBundleID: selfBundle))
        #expect(!MediaPlaybackDetectionPolicy.shouldExcludeFromMediaDetection(bundleID: nil, pid: 205, currentPID: currentPID, selfBundleID: selfBundle))
    }

    @Test("system client short-circuits to notPlaying when no candidate process runs output")
    func systemClientShortCircuitsWhenNoActiveOutput() {
        let inspector = FakeActiveOutputInspector(processes: [])
        let prober = FakeAudioEnergyProber(result: .playing)
        let legacy = FakeLegacyNowPlayingClient(result: .playing)
        let client = SystemMediaPlaybackClient(
            outputInspector: inspector,
            energyProber: prober,
            legacyNowPlaying: legacy,
            osVersion: OperatingSystemVersion(majorVersion: 26, minorVersion: 6, patchVersion: 2)
        )

        var resolved: MediaPlaybackState?
        client.nowPlayingPlaybackState { resolved = $0 }

        #expect(resolved == .notPlaying)
        #expect(prober.calls.isEmpty)
        #expect(legacy.calls == 0)
    }

    @Test("system client uses CoreAudio energy probe on macOS 15.4+ instead of restricted MediaRemote")
    func systemClientUsesEnergyProbeOnMacOS154Plus() {
        let candidate = ActiveAudioOutputProcess(objectID: 77, pid: 500, bundleID: "com.zarz.mornye")
        let inspector = FakeActiveOutputInspector(processes: [candidate])
        let prober = FakeAudioEnergyProber(result: .playing)
        // Simulates macOS 15.4+ mediaremoted returning false (<Paused>) while audio plays.
        let legacy = FakeLegacyNowPlayingClient(result: .notPlaying)
        let client = SystemMediaPlaybackClient(
            outputInspector: inspector,
            energyProber: prober,
            legacyNowPlaying: legacy,
            osVersion: OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 1)
        )

        var audible: MediaPlaybackState?
        client.nowPlayingPlaybackState { audible = $0 }
        #expect(audible == .playing)
        #expect(prober.calls == [[77]])
        #expect(legacy.calls == 0)

        // Paused browser holding an open silent output pipe resolves to .notPlaying (#225 guard).
        prober.result = .notPlaying
        var silent: MediaPlaybackState?
        client.nowPlayingPlaybackState { silent = $0 }
        #expect(silent == .notPlaying)

        // Missing System Audio permission resolves conservatively to .unknown.
        prober.result = .unknown
        var unpermitted: MediaPlaybackState?
        client.nowPlayingPlaybackState { unpermitted = $0 }
        #expect(unpermitted == .unknown)
    }

    @Test("system client prefers MediaRemote on macOS < 15.4 and falls back to energy probe on unknown")
    func systemClientUsesLegacyMediaRemoteBeforeMacOS154() {
        let candidate = ActiveAudioOutputProcess(objectID: 88, pid: 501, bundleID: "com.apple.Music")
        let inspector = FakeActiveOutputInspector(processes: [candidate])
        let prober = FakeAudioEnergyProber(result: .playing)
        let legacy = FakeLegacyNowPlayingClient(result: .notPlaying)
        let client = SystemMediaPlaybackClient(
            outputInspector: inspector,
            energyProber: prober,
            legacyNowPlaying: legacy,
            osVersion: OperatingSystemVersion(majorVersion: 15, minorVersion: 3, patchVersion: 0)
        )

        var resolved: MediaPlaybackState?
        client.nowPlayingPlaybackState { resolved = $0 }
        #expect(resolved == .notPlaying)
        #expect(legacy.calls == 1)
        #expect(prober.calls.isEmpty)

        legacy.result = .unknown
        var fallback: MediaPlaybackState?
        client.nowPlayingPlaybackState { fallback = $0 }
        #expect(fallback == .playing)
        #expect(legacy.calls == 2)
        #expect(prober.calls == [[88]])
    }

    @Test("PCM buffer inspector detects audible float32 and int16 audio while rejecting silence and NaN")
    func pcmBufferInspectorDetectsEnergySafely() {
        let floatFormat = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var silentFloats: [Float] = [0, 0, -0.0001, 0.0002, .nan, .infinity]
        let silentPeak = silentFloats.withUnsafeMutableBytes { raw -> Float? in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return withUnsafePointer(to: &list) {
                CoreAudioPCMBufferInspector.maxAmplitude(in: $0, format: floatFormat)
            }
        }
        #expect(silentPeak != nil)
        #expect((silentPeak ?? 1) < CoreAudioPCMBufferInspector.audibleAmplitudeThreshold)

        var audibleFloats: [Float] = [0, 0, -0.15, 0.02]
        let audiblePeak = audibleFloats.withUnsafeMutableBytes { raw -> Float? in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return withUnsafePointer(to: &list) {
                CoreAudioPCMBufferInspector.maxAmplitude(in: $0, format: floatFormat)
            }
        }
        #expect(audiblePeak != nil)
        #expect((audiblePeak ?? 0) >= 0.149)

        // Stereo opposite-polarity channels (+0.25 L, -0.25 R) remain audible when inspected per channel.
        let stereoFloatFormat = AudioStreamBasicDescription(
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
        var stereoOppositePolarity: [Float] = [0.25, -0.25, 0.25, -0.25]
        let stereoPeak = stereoOppositePolarity.withUnsafeMutableBytes { raw -> Float? in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return withUnsafePointer(to: &list) {
                CoreAudioPCMBufferInspector.maxAmplitude(in: $0, format: stereoFloatFormat)
            }
        }
        #expect(stereoPeak != nil)
        #expect((stereoPeak ?? 0) >= 0.249)

        let int16Format = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var int16Samples: [Int16] = [0, Int16.min]
        let int16Peak = int16Samples.withUnsafeMutableBytes { raw -> Float? in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return withUnsafePointer(to: &list) {
                CoreAudioPCMBufferInspector.maxAmplitude(in: $0, format: int16Format)
            }
        }
        #expect(int16Peak == 1.0)
    }

    private func makeController(client: FakeMediaPlaybackClient) -> MediaPlaybackController {
        MediaPlaybackController(
            client: client,
            queue: DispatchQueue(label: "test.media-playback")
        )
    }
}

private final class FakeMediaPlaybackClient: MediaPlaybackClient {
    var playbackState: MediaPlaybackState
    var completesImmediately: Bool
    var toggleCalls = 0
    private var pendingCompletions: [(MediaPlaybackState) -> Void] = []

    init(playbackState: MediaPlaybackState, completesImmediately: Bool = true) {
        self.playbackState = playbackState
        self.completesImmediately = completesImmediately
    }

    var pendingQueryCount: Int {
        pendingCompletions.count
    }

    func nowPlayingPlaybackState(completion: @escaping (MediaPlaybackState) -> Void) {
        guard completesImmediately else {
            pendingCompletions.append(completion)
            return
        }
        completion(playbackState)
    }

    func sendMediaPlayPauseToggle() {
        toggleCalls += 1
    }

    func completeNext(with playbackState: MediaPlaybackState) {
        let completion = pendingCompletions.removeFirst()
        completion(playbackState)
    }
}

private final class FakeActiveOutputInspector: ActiveAudioOutputInspecting {
    var processes: [ActiveAudioOutputProcess]?

    init(processes: [ActiveAudioOutputProcess]?) {
        self.processes = processes
    }

    func activeOutputProcesses() -> [ActiveAudioOutputProcess]? {
        processes
    }
}

private final class FakeAudioEnergyProber: AudioOutputEnergyProbing {
    var result: MediaPlaybackState
    var calls: [[AudioObjectID]] = []

    init(result: MediaPlaybackState) {
        self.result = result
    }

    func probePlaybackState(
        for processObjectIDs: [AudioObjectID],
        completion: @escaping (MediaPlaybackState) -> Void
    ) {
        calls.append(processObjectIDs)
        completion(result)
    }
}

private final class FakeLegacyNowPlayingClient: LegacyNowPlayingQuerying {
    var result: MediaPlaybackState
    var calls = 0

    init(result: MediaPlaybackState) {
        self.result = result
    }

    func playbackState(completion: @escaping (MediaPlaybackState) -> Void) {
        calls += 1
        completion(result)
    }
}
