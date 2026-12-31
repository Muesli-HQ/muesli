import AppKit
import CoreAudio
import Darwin
import Foundation

protocol MediaPlaybackManaging: AnyObject {
    func beginDictationMediaPause(enabled: Bool, routeKind: AudioOutputRouteKind)
    func restoreDictationMediaPause()
}

/// Actual playback state of active system media, as opposed to raw
/// `AudioOutputActivityStatus` (`kAudioProcessPropertyIsRunningOutput`), which
/// only reflects whether an app's audio output pipeline is running. Browsers
/// and some video players keep their audio engine/IO alive while a video is
/// *paused* (outputting digital silence), so `IsRunningOutput` alone cannot be
/// used to decide whether to send a play/pause toggle (#225).
enum MediaPlaybackState: Equatable, CustomStringConvertible {
    case playing
    case notPlaying
    case unknown

    var description: String {
        switch self {
        case .playing: return "playing"
        case .notPlaying: return "not-playing"
        case .unknown: return "unknown"
        }
    }
}

struct ActiveAudioOutputProcess: Equatable {
    let objectID: AudioObjectID
    let pid: pid_t
    let bundleID: String?
}

enum MediaPlaybackDetectionPolicy {
    /// Starting in macOS 15.4, `mediaremoted` restricts direct private
    /// `MediaRemote` queries from unentitled third-party processes and returns
    /// `Operation not permitted` / `<Paused>` (`false`) even while media plays
    /// (#867). On macOS 15.4+ we bypass direct `MediaRemote` and confirm
    /// active playback via public CoreAudio process output + a brief private
    /// process-tap amplitude probe.
    static func requiresCoreAudioProbe(for version: OperatingSystemVersion) -> Bool {
        version.majorVersion > 15 || (version.majorVersion == 15 && version.minorVersion >= 4)
    }

    static var requiresAudioProbeOnCurrentOS: Bool {
        requiresCoreAudioProbe(for: ProcessInfo.processInfo.operatingSystemVersion)
    }

    private static let excludedSystemBundleIDs: Set<String> = [
        "com.apple.VoiceOver",
        "com.apple.Siri",
        "com.apple.notificationcenterui",
        "com.apple.soundpref",
        "com.apple.systemuiserver",
        "com.apple.controlcenter",
        "com.apple.AirPlayXPCHelper",
        "com.apple.TelephonyUtilities",
        "com.apple.FaceTime",
    ]

    private static let excludedSystemBundlePrefixes: [String] = [
        "com.apple.audio.",
        "com.apple.accessibility.",
        "com.apple.siri.",
        "com.muesli.",
    ]

    private static let excludedCommunicationBundleIDs: Set<String> = {
        var ids = Set(MeetingCandidateResolver.dedicatedApps.keys)
        ids.insert("com.hnc.Discord")
        return ids
    }()

    /// Filters out Muesli itself, full-duplex capture/call processes (such as
    /// browser calls on Google Meet or Zoom web), macOS audio/UI/accessibility
    /// daemons, and dedicated conferencing apps whose audio output must never
    /// trigger a global media play/pause toggle.
    static func shouldExcludeFromMediaDetection(
        bundleID: String?,
        pid: pid_t,
        currentPID: pid_t,
        selfBundleID: String? = Bundle.main.bundleIdentifier,
        isRunningInput: Bool = false
    ) -> Bool {
        guard pid > 0, pid != currentPID, !isRunningInput else { return true }
        guard let rawBundleID = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawBundleID.isEmpty else {
            return false
        }
        let normalized = rawBundleID.lowercased()
        if let selfBundleID = selfBundleID?.lowercased(), !selfBundleID.isEmpty,
           normalized == selfBundleID || normalized.hasPrefix(selfBundleID + ".") {
            return true
        }
        for prefix in excludedSystemBundlePrefixes where normalized.hasPrefix(prefix.lowercased()) {
            return true
        }
        if excludedSystemBundleIDs.contains(where: { candidate in
            let lowered = candidate.lowercased()
            return normalized == lowered || normalized.hasPrefix(lowered + ".")
        }) {
            return true
        }
        if excludedCommunicationBundleIDs.contains(where: { candidate in
            let lowered = candidate.lowercased()
            return normalized == lowered || normalized.hasPrefix(lowered + ".")
        }) {
            return true
        }
        return false
    }
}

protocol ActiveAudioOutputInspecting {
    /// Returns candidate non-excluded processes currently running CoreAudio
    /// output, or `nil` if the CoreAudio process list could not be read.
    func activeOutputProcesses() -> [ActiveAudioOutputProcess]?
}

protocol AudioOutputEnergyProbing {
    /// Samples live PCM output from `processObjectIDs` to confirm audible
    /// playback (`.playing`) versus digital silence (`.notPlaying`), or
    /// `.unknown` if System Audio permission is unavailable or probing fails.
    func probePlaybackState(
        for processObjectIDs: [AudioObjectID],
        completion: @escaping (MediaPlaybackState) -> Void
    )
}

protocol LegacyNowPlayingQuerying {
    func playbackState(completion: @escaping (MediaPlaybackState) -> Void)
}

protocol MediaPlaybackClient {
    /// Whether active media is actually producing audible sound.
    /// `.unknown` is returned when the signal cannot be obtained.
    func nowPlayingPlaybackState(completion: @escaping (MediaPlaybackState) -> Void)
    func sendMediaPlayPauseToggle()
}

final class MediaPlaybackController: MediaPlaybackManaging {
    private enum PauseState: Equatable {
        case idle
        case checkingBegin(Int)
        case paused(ContinuousClock.Instant)
        case checkingStaleBegin(Int, ContinuousClock.Instant)
        case checkingRestore(Int)
    }

    private let client: MediaPlaybackClient
    private let queue: DispatchQueue
    private let clockNow: () -> ContinuousClock.Instant
    private let stalePauseInterval: Duration
    private var pauseState: PauseState = .idle
    private var generation = 0

    init(
        client: MediaPlaybackClient = SystemMediaPlaybackClient(),
        queue: DispatchQueue = DispatchQueue(label: "com.muesli.media-playback"),
        clockNow: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
        stalePauseInterval: Duration = .seconds(1)
    ) {
        self.client = client
        self.queue = queue
        self.clockNow = clockNow
        self.stalePauseInterval = stalePauseInterval
    }

    func beginDictationMediaPause(enabled: Bool, routeKind: AudioOutputRouteKind) {
        queue.async { [self] in
            guard enabled else { return }
            guard routeKind == .speakerLike else { return }
            switch pauseState {
            case .idle:
                generation += 1
                let token = generation
                pauseState = .checkingBegin(token)
                client.nowPlayingPlaybackState { [weak self] playbackState in
                    self?.queue.async {
                        self?.handleBeginPlaybackState(playbackState, token: token)
                    }
                }
            case .checkingRestore:
                // A new dictation began before the previous restore query
                // completed. Keep the media paused and let this new session own
                // the eventual restore instead of briefly resuming playback.
                pauseState = .paused(clockNow())
            case .paused(let pausedAt):
                // Ignore duplicate begin calls within the same session, but
                // recover if an earlier session missed its restore and the user
                // manually resumed media in the meantime.
                guard pausedAt.duration(to: clockNow()) >= stalePauseInterval else { return }
                generation += 1
                let token = generation
                pauseState = .checkingStaleBegin(token, pausedAt)
                client.nowPlayingPlaybackState { [weak self] playbackState in
                    self?.queue.async {
                        self?.handleStaleBeginPlaybackState(playbackState, token: token)
                    }
                }
            case .checkingBegin, .checkingStaleBegin:
                return
            }
        }
    }

    func restoreDictationMediaPause() {
        queue.async { [self] in
            switch pauseState {
            case .checkingBegin:
                // The user released before we confirmed active playback. Cancel
                // the pending pause so a late callback cannot start media.
                pauseState = .idle
            case .paused, .checkingStaleBegin:
                generation += 1
                let token = generation
                pauseState = .checkingRestore(token)
                client.nowPlayingPlaybackState { [weak self] playbackState in
                    self?.queue.async {
                        self?.handleRestorePlaybackState(playbackState, token: token)
                    }
                }
            case .idle, .checkingRestore:
                return
            }
        }
    }

    func waitForIdle() {
        queue.sync {}
        queue.sync {}
    }

    private func handleBeginPlaybackState(_ playbackState: MediaPlaybackState, token: Int) {
        guard pauseState == .checkingBegin(token) else { return }
        // The media key is a blind global toggle: sending it to already-paused
        // media would start playback. Only pause when we can positively confirm
        // something is actually playing. Unknown is also a no-op.
        guard playbackState == .playing else {
            fputs("[media-pause] begin state=\(playbackState) action=skip\n", stderr)
            pauseState = .idle
            return
        }
        fputs("[media-pause] begin state=playing action=toggle\n", stderr)
        client.sendMediaPlayPauseToggle()
        pauseState = .paused(clockNow())
    }

    private func handleStaleBeginPlaybackState(_ playbackState: MediaPlaybackState, token: Int) {
        guard case .checkingStaleBegin(let activeToken, let originalPausedAt) = pauseState,
              activeToken == token else { return }
        if playbackState == .playing {
            fputs("[media-pause] stale-begin state=playing action=toggle\n", stderr)
            client.sendMediaPlayPauseToggle()
            pauseState = .paused(clockNow())
        } else {
            fputs("[media-pause] stale-begin state=\(playbackState) action=keep-paused\n", stderr)
            pauseState = .paused(originalPausedAt)
        }
    }

    private func handleRestorePlaybackState(_ playbackState: MediaPlaybackState, token: Int) {
        guard pauseState == .checkingRestore(token) else { return }
        pauseState = .idle
        // We only paused media we confirmed was playing, so resume it unless
        // something is actively playing again. Unknown still restores to avoid
        // leaving media stranded after Muesli paused it.
        guard playbackState != .playing else {
            fputs("[media-pause] restore state=playing action=skip\n", stderr)
            return
        }
        fputs("[media-pause] restore state=\(playbackState) action=toggle\n", stderr)
        client.sendMediaPlayPauseToggle()
    }
}

final class SystemMediaPlaybackClient: MediaPlaybackClient {
    private let outputInspector: ActiveAudioOutputInspecting
    private let energyProber: AudioOutputEnergyProbing
    private let legacyNowPlaying: LegacyNowPlayingQuerying
    private let requiresCoreAudioProbe: Bool

    init(
        outputInspector: ActiveAudioOutputInspecting = CoreAudioActiveOutputInspector(),
        energyProber: AudioOutputEnergyProbing = CoreAudioOutputEnergyProber(),
        legacyNowPlaying: LegacyNowPlayingQuerying = NowPlayingMediaRemoteClient(),
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) {
        self.outputInspector = outputInspector
        self.energyProber = energyProber
        self.legacyNowPlaying = legacyNowPlaying
        self.requiresCoreAudioProbe = MediaPlaybackDetectionPolicy.requiresCoreAudioProbe(for: osVersion)
    }

    func nowPlayingPlaybackState(completion: @escaping (MediaPlaybackState) -> Void) {
        guard let candidates = outputInspector.activeOutputProcesses() else {
            if requiresCoreAudioProbe {
                fputs("[media-pause] inspect source=coreaudio-error state=unknown\n", stderr)
                completion(.unknown)
            } else {
                legacyNowPlaying.playbackState(completion: completion)
            }
            return
        }

        guard !candidates.isEmpty else {
            fputs("[media-pause] inspect source=coreaudio-no-output state=not-playing\n", stderr)
            completion(.notPlaying)
            return
        }

        let objectIDs = candidates.map(\.objectID)
        if requiresCoreAudioProbe {
            energyProber.probePlaybackState(for: objectIDs, completion: completion)
            return
        }

        legacyNowPlaying.playbackState { [energyProber] state in
            if state == .unknown {
                energyProber.probePlaybackState(for: objectIDs, completion: completion)
            } else {
                completion(state)
            }
        }
    }

    func sendMediaPlayPauseToggle() {
        postAuxKey(keyCode: 16)
    }

    private func postAuxKey(keyCode: Int) {
        postAuxKeyEvent(keyCode: keyCode, keyState: 0xA)
        postAuxKeyEvent(keyCode: keyCode, keyState: 0xB)
    }

    private func postAuxKeyEvent(keyCode: Int, keyState: Int) {
        let data1 = (keyCode << 16) | (keyState << 8)
        guard let event = NSEvent.otherEvent(
            with: .systemDefined,
            location: .zero,
            modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(keyState << 8)),
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 8,
            data1: data1,
            data2: -1
        )?.cgEvent else { return }
        event.post(tap: .cghidEventTap)
    }
}

/// Enumerates candidate media processes currently running CoreAudio output
/// using public macOS 14.2+ CoreAudio HAL properties.
final class CoreAudioActiveOutputInspector: ActiveAudioOutputInspecting {
    private let currentProcessID: pid_t
    private let selfBundleID: String?

    init(
        currentProcessID: pid_t = ProcessInfo.processInfo.processIdentifier,
        selfBundleID: String? = Bundle.main.bundleIdentifier
    ) {
        self.currentProcessID = currentProcessID
        self.selfBundleID = selfBundleID
    }

    func activeOutputProcesses() -> [ActiveAudioOutputProcess]? {
        guard let objectIDs = processObjectIDs() else { return nil }
        var active: [ActiveAudioOutputProcess] = []
        for objectID in objectIDs {
            guard boolProperty(kAudioProcessPropertyIsRunningOutput, objectID: objectID),
                  let pid = pidProperty(objectID: objectID) else {
                continue
            }
            let isRunningInput = boolProperty(kAudioProcessPropertyIsRunningInput, objectID: objectID)
            let bundleID = stringProperty(kAudioProcessPropertyBundleID, objectID: objectID)
                ?? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
            guard !MediaPlaybackDetectionPolicy.shouldExcludeFromMediaDetection(
                bundleID: bundleID,
                pid: pid,
                currentPID: currentProcessID,
                selfBundleID: selfBundleID,
                isRunningInput: isRunningInput
            ) else {
                continue
            }
            active.append(ActiveAudioOutputProcess(objectID: objectID, pid: pid, bundleID: bundleID))
        }
        return active
    }

    private func processObjectIDs() -> [AudioObjectID]? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr else {
            return nil
        }
        guard dataSize > 0 else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &ids
        ) == noErr else {
            return nil
        }
        return ids.filter { $0 != AudioObjectID(kAudioObjectUnknown) }
    }

    private func boolProperty(_ selector: AudioObjectPropertySelector, objectID: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &value) == noErr else {
            return false
        }
        return value != 0
    }

    private func pidProperty(objectID: AudioObjectID) -> pid_t? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var dataSize = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &pid) == noErr else {
            return nil
        }
        return pid
    }

    private func stringProperty(_ selector: AudioObjectPropertySelector, objectID: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &value) == noErr,
              let string = value?.takeRetainedValue() else {
            return nil
        }
        return string as String
    }
}

enum CoreAudioPCMBufferInspector {
    /// Default peak amplitude threshold (~-60 dBFS), well above digital silence
    /// and dither noise while sensitive enough for quiet music and speech.
    static let audibleAmplitudeThreshold: Float = 0.001

    /// Returns the maximum normalized sample amplitude in `[0, 1]` across all
    /// channels in `bufferList`, or `nil` when empty or unsupported.
    static func maxAmplitude(
        in bufferList: UnsafePointer<AudioBufferList>,
        format: AudioStreamBasicDescription
    ) -> Float? {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
        guard !buffers.isEmpty else { return nil }

        let isFloat = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (format.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let bits = format.mBitsPerChannel

        var peak: Float = 0
        var sawSamples = false

        for buffer in buffers {
            guard let data = buffer.mData, buffer.mDataByteSize > 0 else { continue }
            if isFloat && bits == 32 {
                let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                guard count > 0 else { continue }
                sawSamples = true
                let samples = data.assumingMemoryBound(to: Float.self)
                for index in 0..<count {
                    let amplitude = abs(samples[index])
                    if amplitude.isFinite && amplitude > peak {
                        peak = amplitude
                    }
                }
            } else if isSignedInt && bits == 16 {
                let count = Int(buffer.mDataByteSize) / MemoryLayout<Int16>.size
                guard count > 0 else { continue }
                sawSamples = true
                let samples = data.assumingMemoryBound(to: Int16.self)
                for index in 0..<count {
                    let amplitude = Float(abs(Int32(samples[index]))) / 32768.0
                    if amplitude > peak {
                        peak = amplitude
                    }
                }
            } else if isSignedInt && bits == 32 {
                let count = Int(buffer.mDataByteSize) / MemoryLayout<Int32>.size
                guard count > 0 else { continue }
                sawSamples = true
                let samples = data.assumingMemoryBound(to: Int32.self)
                for index in 0..<count {
                    let amplitude = Float(abs(Int64(samples[index]))) / 2147483648.0
                    if amplitude > peak {
                        peak = amplitude
                    }
                }
            }
        }
        return sawSamples ? peak : nil
    }
}

/// Samples a brief stereo mixdown of active CoreAudio output processes using a
/// short-lived private process tap to distinguish genuinely audible playback
/// from paused browsers/players holding an idle silent audio pipe (#225/#867).
/// Stereo channels are inspected independently so opposite-polarity signals
/// cannot cancel out.
final class CoreAudioOutputEnergyProber: AudioOutputEnergyProbing {
    private static let primaryAggregateUID = "com.muesli.media-playback-probe"
    private static let fallbackAggregateUID = "com.muesli.media-playback-probe-fallback"

    private let probeQueue = DispatchQueue(label: "com.muesli.media-playback.audio-probe")
    private let ioQueue = DispatchQueue(label: "com.muesli.media-playback.audio-probe-io")
    private let hasSystemAudioPermission: () -> Bool
    private let probeDuration: DispatchTimeInterval
    private let amplitudeThreshold: Float

    init(
        hasSystemAudioPermission: @escaping () -> Bool = { CoreAudioSystemRecorder.checkSystemAudioPermission() },
        probeDuration: DispatchTimeInterval = .milliseconds(250),
        amplitudeThreshold: Float = CoreAudioPCMBufferInspector.audibleAmplitudeThreshold
    ) {
        self.hasSystemAudioPermission = hasSystemAudioPermission
        self.probeDuration = probeDuration
        self.amplitudeThreshold = amplitudeThreshold
    }

    func probePlaybackState(
        for processObjectIDs: [AudioObjectID],
        completion: @escaping (MediaPlaybackState) -> Void
    ) {
        guard !processObjectIDs.isEmpty else {
            completion(.notPlaying)
            return
        }
        probeQueue.async { [self] in
            let state = self.probeSynchronously(for: processObjectIDs)
            completion(state)
        }
    }

    private func probeSynchronously(for processObjectIDs: [AudioObjectID]) -> MediaPlaybackState {
        guard hasSystemAudioPermission() else {
            fputs("[media-pause] probe source=coreaudio-no-permission candidates=\(processObjectIDs.count) state=unknown\n", stderr)
            return .unknown
        }

        let tapDesc = CATapDescription(stereoMixdownOfProcesses: processObjectIDs)
        tapDesc.name = "Muesli Media Playback Probe"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .unmuted

        var tapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &tapID)
        guard tapStatus == noErr, tapID != kAudioObjectUnknown else {
            fputs("[media-pause] probe source=coreaudio-tap-create-failed status=\(tapStatus) state=unknown\n", stderr)
            return .unknown
        }
        defer {
            AudioHardwareDestroyProcessTap(tapID)
        }

        guard let format = tapStreamFormat(for: tapID) else {
            fputs("[media-pause] probe source=coreaudio-tap-format-unavailable state=unknown\n", stderr)
            return .unknown
        }

        let tapUID = tapDesc.uuid.uuidString
        var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
        var aggStatus = AudioHardwareCreateAggregateDevice(
            makeAggregateDescription(tapUID: tapUID, aggregateUID: Self.primaryAggregateUID) as CFDictionary,
            &aggregateDeviceID
        )
        if aggStatus != noErr || aggregateDeviceID == kAudioObjectUnknown {
            aggregateDeviceID = kAudioObjectUnknown
            aggStatus = AudioHardwareCreateAggregateDevice(
                makeAggregateDescription(tapUID: tapUID, aggregateUID: Self.fallbackAggregateUID) as CFDictionary,
                &aggregateDeviceID
            )
        }
        guard aggStatus == noErr, aggregateDeviceID != kAudioObjectUnknown else {
            fputs("[media-pause] probe source=coreaudio-aggregate-failed status=\(aggStatus) state=unknown\n", stderr)
            return .unknown
        }
        defer {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
        }

        final class ProbeAccumulator {
            private let lock = NSLock()
            private var audible = false
            private var observedBuffers = 0

            func record(peak: Float?, threshold: Float) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if let peak {
                    observedBuffers += 1
                    if peak >= threshold && !audible {
                        audible = true
                        return true
                    }
                }
                return false
            }

            func result() -> (audible: Bool, observedBuffers: Int) {
                lock.lock()
                defer { lock.unlock() }
                return (audible, observedBuffers)
            }
        }

        let accumulator = ProbeAccumulator()
        let audibleSignal = DispatchSemaphore(value: 0)
        let threshold = amplitudeThreshold
        let ioBlock: AudioDeviceIOBlock = { _, inputData, _, _, _ in
            let peak = CoreAudioPCMBufferInspector.maxAmplitude(in: inputData, format: format)
            if accumulator.record(peak: peak, threshold: threshold) {
                audibleSignal.signal()
            }
        }

        var ioProcID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateDeviceID, ioQueue, ioBlock)
        guard ioStatus == noErr, let ioProcID else {
            fputs("[media-pause] probe source=coreaudio-ioproc-failed status=\(ioStatus) state=unknown\n", stderr)
            return .unknown
        }
        defer {
            AudioDeviceStop(aggregateDeviceID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
            ioQueue.sync {}
        }

        let startStatus = AudioDeviceStart(aggregateDeviceID, ioProcID)
        guard startStatus == noErr else {
            fputs("[media-pause] probe source=coreaudio-start-failed status=\(startStatus) state=unknown\n", stderr)
            return .unknown
        }

        _ = audibleSignal.wait(timeout: .now() + probeDuration)
        let summary = accumulator.result()
        if summary.audible {
            fputs("[media-pause] probe source=coreaudio-tap-audible candidates=\(processObjectIDs.count) buffers=\(summary.observedBuffers) state=playing\n", stderr)
            return .playing
        }
        if summary.observedBuffers > 0 {
            fputs("[media-pause] probe source=coreaudio-tap-silent candidates=\(processObjectIDs.count) buffers=\(summary.observedBuffers) state=not-playing\n", stderr)
            return .notPlaying
        }
        fputs("[media-pause] probe source=coreaudio-tap-no-buffers candidates=\(processObjectIDs.count) state=unknown\n", stderr)
        return .unknown
    }

    private func makeAggregateDescription(tapUID: String, aggregateUID: String) -> NSDictionary {
        [
            kAudioAggregateDeviceNameKey: "Muesli Media Playback Probe",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true,
                ],
            ],
            kAudioAggregateDeviceTapAutoStartKey: false,
        ]
    }

    private func tapStreamFormat(for tapID: AudioObjectID) -> AudioStreamBasicDescription? {
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format) == noErr else {
            return nil
        }
        return format
    }
}

/// Reads the system now-playing playback state through the private MediaRemote
/// framework on macOS versions prior to 15.4 where direct queries are still
/// permitted. On macOS 15.4+, `SystemMediaPlaybackClient` uses CoreAudio
/// process output + tap energy probing instead.
private final class NowPlayingMediaRemoteClient: LegacyNowPlayingQuerying {
    private typealias MRNowPlayingIsPlayingHandler = @convention(block) (Bool) -> Void
    private typealias MRGetNowPlayingIsPlayingFn =
        @convention(c) (DispatchQueue, MRNowPlayingIsPlayingHandler) -> Void

    private let timeoutQueue = DispatchQueue(label: "com.muesli.media-playback.now-playing-timeout")
    private let queryTimeout: DispatchTimeInterval
    private let isPlayingFn: MRGetNowPlayingIsPlayingFn?

    init(queryTimeout: DispatchTimeInterval = .milliseconds(250)) {
        self.queryTimeout = queryTimeout
        // dlopen is globally refcounted by dyld, so the framework stays loaded
        // for the process lifetime; the handle does not need to be retained.
        guard let handle = dlopen(
            "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote",
            RTLD_NOW | RTLD_LOCAL
        ),
            let symbol = dlsym(handle, "MRMediaRemoteGetNowPlayingApplicationIsPlaying") else {
            self.isPlayingFn = nil
            return
        }
        self.isPlayingFn = unsafeBitCast(symbol, to: MRGetNowPlayingIsPlayingFn.self)
    }

    func playbackState(completion: @escaping (MediaPlaybackState) -> Void) {
        guard let isPlayingFn else {
            completion(.unknown)
            return
        }
        let lock = NSLock()
        var completed = false
        let finish: (MediaPlaybackState) -> Void = { state in
            lock.lock()
            guard !completed else {
                lock.unlock()
                return
            }
            completed = true
            lock.unlock()
            completion(state)
        }
        let handler: MRNowPlayingIsPlayingHandler = { value in
            finish(value ? .playing : .notPlaying)
        }
        isPlayingFn(DispatchQueue.main, handler)
        timeoutQueue.asyncAfter(deadline: .now() + queryTimeout) {
            finish(.unknown)
        }
    }
}
