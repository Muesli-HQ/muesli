import CoreAudio
import Foundation
import MuesliCore
import Testing
import os
@testable import MuesliNativeApp

@Suite("DictationAudioSessionManager")
struct DictationAudioSessionManagerTests {
    #if DEBUG
    @Test("manual startup simulation warns and stays pending until cancelled")
    func manualStartupSimulation() {
        let harness = Harness(routeKind: .speakerLike)
        let gate = DispatchSemaphore(value: 0), entered = DispatchSemaphore(value: 0)
        harness.manager.devFaults = DictationDevFaults(.microphoneStartup)
        harness.manager.devStartupWait = { _ in entered.signal(); gate.wait() }
        harness.manager.beginRecording(mode: "test", duckingEnabled: false, mediaPauseEnabled: false)
        defer { gate.signal() }
        #expect(entered.wait(timeout: .now() + 2) == .success)
        harness.deadlines.fire(0)
        harness.eventQueue.sync {}
        #expect(!harness.manager.isRetiringStartup)
        #expect(harness.events.contains { if case .startupWarning = $0 { return true }; return false })
        #expect(!harness.events.contains { if case .failed = $0 { return true }; return false })
        #expect(harness.recorder.startCalls == 0)
        gate.signal()
        harness.wait()
        #expect(!harness.events.contains { if case .failed = $0 { return true }; return false })
        #expect(harness.manager.hasActiveSession)
        harness.manager.cancel(reason: "user")
        harness.wait()
        #expect(!harness.manager.hasActiveSession)
    }
    #endif

    @Test("queued startup warns without starting or failing a microphone")
    func queuedStartupWarns() {
        let harness = Harness(routeKind: .speakerLike)
        harness.managerQueue.suspend()
        let id = harness.manager.beginRecording(mode: "test", duckingEnabled: false, mediaPauseEnabled: false)
        harness.deadlines.fire(0)
        harness.eventQueue.sync {}
        #expect(harness.manager.isStartupPending(id))
        #expect(harness.recorder.startCalls == 0)
        #expect(!harness.events.contains { if case .failed = $0 { return true }; return false })
        harness.manager.cancel(reason: "user")
        #expect(!harness.manager.isRetiringStartup)
        harness.managerQueue.resume()
        harness.wait()
        #expect(harness.recorder.startCalls == 0)
        #expect(!harness.manager.hasActiveSession)
    }

    @Test("blocked start warns then can become ready without restarting capture")
    func blockedStartWarnsThenRecovers() throws {
        let harness = Harness(routeKind: .speakerLike)
        let entered = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
        harness.recorder.startEntered = entered
        harness.recorder.startGate = gate
        harness.manager.beginRecording(mode: "test", duckingEnabled: false, mediaPauseEnabled: false)
        defer { gate.signal() }
        #expect(entered.wait(timeout: .now() + 2) == .success)
        let id = try #require(harness.manager.currentSessionID)
        harness.deadlines.fire(0)
        harness.eventQueue.sync {}
        #expect(harness.manager.isStartupPending(id))
        #expect(!harness.manager.isRetiringStartup)
        #expect(!harness.events.contains { if case .failed = $0 { return true }; return false })
        gate.signal()
        harness.wait()
        harness.recorder.onFirstCapturedAudioBuffer?(Date())
        harness.wait()
        #expect(harness.manager.currentState == .streamActive(id))
        #expect(!harness.manager.isStartupPending(id))
        #expect(harness.recorder.cancelCalls == 0)
    }

    @Test("Core Audio failure bypasses a blocked start, retires capture, and rejects stale events")
    func blockedStartFailsOnDeviceEvent() throws {
        let harness = Harness(routeKind: .speakerLike)
        let entered = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
        harness.recorder.startEntered = entered
        harness.recorder.startGate = gate
        harness.manager.beginRecording(mode: "test", duckingEnabled: false, mediaPauseEnabled: false)
        defer { gate.signal() }
        #expect(entered.wait(timeout: .now() + 2) == .success)
        let id = try #require(harness.manager.currentSessionID)
        let lateBuffer = harness.recorder.onFirstCapturedAudioBuffer
        let lateFailure = harness.observer.failure
        harness.observer.failure?(.deviceUnavailable)
        harness.observer.failure?(.ioStoppedAbnormally)
        harness.eventQueue.sync {}
        #expect(harness.manager.isRetiringStartup)
        #expect(harness.events.filter { if case .failed = $0 { return true }; return false }.count == 1)
        var retryIntervalClosed = false
        harness.manager.beginRecording(mode: "retry", duckingEnabled: false, mediaPauseEnabled: false) {
            retryIntervalClosed = true
        }
        #expect(retryIntervalClosed, "A refused retry must immediately release its meeting microphone exclusion")
        lateBuffer?(Date())
        gate.signal()
        harness.wait()
        #expect(!harness.manager.hasActiveSession)
        #expect(harness.recorder.cancelCalls == 1)
        harness.recorder.startGate = nil
        harness.manager.beginRecording(mode: "new", duckingEnabled: false, mediaPauseEnabled: false)
        harness.wait()
        let newID = try #require(harness.manager.currentSessionID)
        #expect(newID != id)
        lateFailure?(.deviceUnavailable)
        lateBuffer?(Date())
        harness.wait()
        #expect(harness.manager.currentSessionID == newID)
        #expect(harness.manager.currentState == .acquiringAudio(newID))
        harness.recorder.onFirstCapturedAudioBuffer?(Date())
        harness.wait()
        #expect(harness.manager.currentState == .streamActive(newID))
    }

    @Test("stop and cancel disarm synchronously while native start is blocked", arguments: [true, false])
    func blockedStartCanBeAbandoned(stop: Bool) {
        let harness = Harness(routeKind: .speakerLike)
        let entered = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        harness.recorder.startEntered = entered
        harness.recorder.startGate = gate
        harness.manager.beginRecording(mode: "test", duckingEnabled: false, mediaPauseEnabled: false)
        defer { gate.signal() }
        #expect(entered.wait(timeout: .now() + 2) == .success)
        if stop { harness.manager.stop() } else { harness.manager.cancel(reason: "user") }
        harness.deadlines.fire(0)
        harness.eventQueue.sync {}
        #expect(harness.manager.isRetiringStartup)
        #expect(!harness.events.contains { if case .failed = $0 { return true }; return false })
        gate.signal()
        harness.wait()
        #expect(!harness.manager.hasActiveSession)
    }

    @Test("first buffer inside start and duplicate activation do not rearm the deadline")
    func firstBufferDuringStart() {
        let harness = Harness(routeKind: .speakerLike)
        harness.recorder.callbackDuringStart = true
        harness.manager.beginRecording(mode: "first", duckingEnabled: false, mediaPauseEnabled: false)
        harness.wait()
        harness.manager.beginRecording(mode: "duplicate", duckingEnabled: false, mediaPauseEnabled: false)
        harness.wait()
        #expect(harness.recorder.startCalls == 1)
        #expect(harness.deadlines.count == 1)
        harness.deadlines.fire(0)
        harness.wait()
        #expect(!harness.events.contains { if case .failed = $0 { return true }; return false })
    }

    @Test("arm activates warm engine without starting capture")
    func armActivatesWarmEngineWithoutStartingCapture() {
        let harness = Harness(routeKind: .speakerLike)

        harness.manager.arm(source: "hotkey")
        harness.wait()

        #expect(harness.recorder.activateCalls == 1)
        #expect(harness.recorder.prepareCalls == 0)
        #expect(harness.recorder.startCalls == 0)
        #expect(harness.ducking.beginCalls.isEmpty)
        #expect(harness.media.beginCalls.isEmpty)
    }

    @Test("arm does not block caller while route warmup is in flight")
    func armDoesNotBlockCallerWhileRouteWarmupIsInFlight() {
        let harness = Harness(routeKind: .speakerLike)
        harness.recorder.warmUpDelay = 0.2

        harness.manager.refreshRoute(intent: .idlePrewarm(.startup), canWarmUp: true)
        let startedAt = Date()
        harness.manager.arm(source: "hotkey")
        let elapsed = Date().timeIntervalSince(startedAt)
        harness.wait()

        #expect(elapsed < 0.05)
        #expect(harness.recorder.warmUpCalls == 1)
        #expect(harness.recorder.activateCalls == 1)
    }

    @Test("begin recording starts capture and reuses duplicate activation")
    func beginRecordingReusesDuplicateActivation() {
        let harness = Harness(routeKind: .speakerLike)

        harness.manager.arm(source: "hotkey")
        harness.manager.beginRecording(mode: "prepare", duckingEnabled: true, mediaPauseEnabled: false)
        harness.manager.beginRecording(mode: "start", duckingEnabled: true, mediaPauseEnabled: false)
        harness.wait()

        #expect(harness.recorder.activateCalls == 2)
        #expect(harness.recorder.prepareCalls == 0)
        #expect(harness.recorder.startCalls == 1)
        #expect(harness.events.contains { event in
            if case .latency(let name, _) = event {
                return name == "activation_reused:start"
            }
            return false
        })
    }

    @Test("begin recording queued behind a failed arm does not restart failed session")
    func queuedBeginAfterFailedArmIsIgnored() {
        let harness = Harness(routeKind: .speakerLike)
        harness.recorder.activateError = NSError(domain: "DictationAudioSessionManagerTests", code: 1)

        harness.manager.arm(source: "hotkey")
        harness.manager.beginRecording(mode: "hold-start", duckingEnabled: true, mediaPauseEnabled: false)
        harness.wait()

        #expect(harness.recorder.activateCalls == 1)
        #expect(harness.recorder.prepareCalls == 0)
        #expect(harness.recorder.startCalls == 0)
        #expect(harness.events.contains { event in
            if case .failed = event {
                return true
            }
            return false
        })
        #expect(harness.events.contains { event in
            if case .latency(let name, _) = event {
                return name == "stale_session_ignored:hold-start"
            }
            return false
        })
    }

    @Test("headphone route skips ducking and selects built-in mic app-locally")
    func headphoneRouteSkipsDucking() {
        let harness = Harness(routeKind: .headphoneLike, preferredInputDeviceID: 82)

        harness.manager.arm(source: "hotkey")
        harness.manager.beginRecording(mode: "prepare", duckingEnabled: true, mediaPauseEnabled: false)
        harness.wait()

        #expect(harness.ducking.beginCalls.allSatisfy { $0 == false })
        #expect(harness.recorder.explicitWarmupCalls == 1)
        #expect(harness.recorder.activateCalls == 0)
        #expect(harness.recorder.startCalls == 1)
        #expect(harness.recorder.preferredInputDeviceID == 82)
    }

    @Test("unknown route ducks to avoid speaker bleed during output transitions")
    func unknownRouteDucksDuringOutputTransitions() {
        let harness = Harness(routeKind: .unknown)

        harness.manager.arm(source: "hotkey")
        harness.manager.beginRecording(mode: "prepare", duckingEnabled: true, mediaPauseEnabled: false)
        harness.wait()

        #expect(harness.ducking.beginCalls.allSatisfy { $0 == true })
        #expect(harness.ducking.ensureCalls == 1)
        #expect(harness.recorder.startCalls == 1)
    }

    @Test("headphone arm refreshes preferred input without activating app-scoped mic")
    func headphoneArmRefreshesPreferredInputWithoutActivatingMic() {
        let harness = Harness(routeKind: .headphoneLike, preferredInputDeviceID: 82)
        harness.route.cachedPreferredInputDeviceID = nil

        harness.manager.arm(source: "hotkey")
        harness.wait()

        #expect(harness.route.preferredInputCalls == 1)
        #expect(harness.recorder.explicitWarmupCalls == 1)
        #expect(harness.recorder.activateCalls == 0)
        #expect(harness.recorder.startCalls == 0)
        #expect(harness.recorder.preferredInputDeviceID == 82)
        #expect(harness.events.contains { event in
            if case .latency(let name, _) = event {
                return name == "activation_async_prepare_started:hotkey:app_scoped_route"
            }
            return false
        })
    }

    @Test("begin recording refreshes preferred input when there was no arm")
    func beginRecordingRefreshesPreferredInput() {
        let harness = Harness(routeKind: .headphoneLike, preferredInputDeviceID: 82)
        harness.route.cachedPreferredInputDeviceID = nil

        harness.manager.beginRecording(mode: "toggle", duckingEnabled: false, mediaPauseEnabled: false)
        harness.wait()

        #expect(harness.route.preferredInputCalls == 1)
        #expect(harness.recorder.activateCalls == 0)
        #expect(harness.recorder.preferredInputDeviceID == 82)
        #expect(harness.recorder.startCalls == 1)
        #expect(harness.events.contains { event in
            if case .latency(let name, _) = event {
                return name == "activation_prepare_skipped:toggle:app_scoped_route"
            }
            return false
        })
    }

    // MARK: - Start cue before muting

    @Test("a pending start cue holds the mute until the cue has played")
    func startCueHoldsMuteUntilPlayed() throws {
        let harness = Harness(routeKind: .speakerLike)
        let id = harness.manager.beginRecording(mode: "hold-start", duckingEnabled: true, mediaPauseEnabled: false,
                                                deferDuckingForStartCue: true)
        harness.wait()
        #expect(harness.ducking.beginCalls.isEmpty && harness.ducking.ensureCalls == 0, "Nothing is muted while the cue is pending")
        #expect(harness.duckTimers.delays == [DictationAudioSessionManager.startCueDuckingDeadline])

        harness.manager.releaseDeferredDucking(sessionID: id, after: 0.3)
        harness.wait()
        #expect(harness.ducking.beginCalls.isEmpty, "The cue is still sounding")
        try #require(harness.duckTimers.delays == [DictationAudioSessionManager.startCueDuckingDeadline, 0.3])

        harness.duckTimers.fire(0) // The deadline does not cut a cue that has played.
        harness.wait()
        #expect(harness.ducking.beginCalls.isEmpty)

        harness.duckTimers.fire(1) // The cue has finished.
        harness.wait()
        #expect(harness.ducking.beginCalls == [true])
        #expect(harness.ducking.ensureCalls == 1)

        harness.manager.releaseDeferredDucking(sessionID: id, after: 0) // A repeated signal changes nothing.
        harness.duckTimers.fire(1)
        harness.wait()
        #expect(harness.ducking.beginCalls == [true])
        #expect(harness.ducking.ensureCalls == 1)
    }

    @Test("the mute begins at the deadline when the start cue never plays")
    func startCueDeadlineMutes() throws {
        let harness = Harness(routeKind: .speakerLike)
        harness.manager.beginRecording(mode: "toggle", duckingEnabled: true, mediaPauseEnabled: false,
                                       deferDuckingForStartCue: true)
        harness.wait()
        #expect(harness.ducking.beginCalls.isEmpty)
        try #require(harness.duckTimers.count == 1)
        harness.duckTimers.fire(0)
        harness.wait()
        #expect(harness.ducking.beginCalls == [true])
        #expect(harness.ducking.ensureCalls == 1)
    }

    @Test("a skipped start cue mutes at once")
    func skippedStartCueMutesAtOnce() {
        let harness = Harness(routeKind: .speakerLike)
        let id = harness.manager.beginRecording(mode: "toggle", duckingEnabled: true, mediaPauseEnabled: false,
                                                deferDuckingForStartCue: true)
        harness.wait()
        harness.manager.releaseDeferredDucking(sessionID: id, after: 0)
        harness.wait()
        #expect(harness.ducking.beginCalls == [true])
        #expect(harness.ducking.ensureCalls == 1)
    }

    @Test("without a start cue, or on a route that is never ducked, ducking begins as before",
          arguments: [(AudioOutputRouteKind.speakerLike, false), (.headphoneLike, true)])
    func duckingWithoutStartCue(route: AudioOutputRouteKind, cue: Bool) {
        let harness = Harness(routeKind: route)
        harness.manager.beginRecording(mode: "toggle", duckingEnabled: true, mediaPauseEnabled: false,
                                       deferDuckingForStartCue: cue)
        harness.wait()
        #expect(harness.ducking.beginCalls == [route == .speakerLike])
        #expect(harness.ducking.ensureCalls == 1)
        #expect(harness.duckTimers.count == 0)
    }

    @Test("ending before the deferred mute never mutes and still restores",
          arguments: ["stop", "cancel", "stop-awaiting-cue", "failure"])
    func endBeforeDeferredMute(ending: String) throws {
        let harness = Harness(routeKind: .speakerLike)
        if ending == "failure" { harness.recorder.startError = NSError(domain: "synthetic", code: 1) }
        let id = harness.manager.beginRecording(mode: "hold-start", duckingEnabled: true, mediaPauseEnabled: true,
                                                deferDuckingForStartCue: true)
        harness.wait()
        if ending == "stop" || ending == "cancel" {
            harness.manager.releaseDeferredDucking(sessionID: id, after: 0.3)
            harness.wait()
        }
        if ending.hasPrefix("stop") { harness.manager.stop() }
        if ending == "cancel" { harness.manager.cancel(reason: "user-cancel") }
        harness.wait()
        harness.manager.releaseDeferredDucking(sessionID: id, after: 0) // A late cue signal.
        harness.wait()
        for index in 0..<harness.duckTimers.count { harness.duckTimers.fire(index) }
        harness.wait()
        #expect(harness.ducking.beginCalls.isEmpty && harness.ducking.ensureCalls == 0, "The device is never muted")
        #expect(harness.ducking.restoreCalls == 1)
        #expect(harness.media.restoreCalls == 1)
        if ending.hasPrefix("stop") {
            #expect(harness.events.contains { if case .audioRestored(let restored) = $0 { return restored == id }; return false })
        }
    }

    @Test("a route change or repeated start while the cue is pending does not mute early")
    func reDuckWaitsForStartCue() throws {
        let harness = Harness(routeKind: .speakerLike)
        harness.manager.beginRecording(mode: "hold-start", duckingEnabled: true, mediaPauseEnabled: false,
                                       deferDuckingForStartCue: true)
        harness.wait()
        harness.route.routeKind = .unknown
        harness.manager.refreshRoute(intent: .idlePrewarm(.routeChange), canWarmUp: false)
        harness.manager.beginRecording(mode: "toggle", duckingEnabled: true, mediaPauseEnabled: false)
        harness.wait()
        #expect(harness.ducking.beginCalls.isEmpty && harness.ducking.ensureCalls == 0)
        try #require(harness.duckTimers.count == 1)
        harness.duckTimers.fire(0)
        harness.wait()
        #expect(harness.ducking.beginCalls == [true])
        #expect(harness.ducking.ensureCalls == 1)
    }

    @Test("Nemotron's external session mutes only after its start cue", arguments: [false, true])
    func externalSessionStartCue(endsEarly: Bool) throws {
        let harness = Harness(routeKind: .speakerLike)
        harness.manager.beginExternalSession(source: "nemotron-toggle", duckingEnabled: true, mediaPauseEnabled: false,
                                             duckingDelay: 0.3)
        harness.wait()
        #expect(harness.ducking.beginCalls.isEmpty && harness.ducking.ensureCalls == 0)
        try #require(harness.duckTimers.delays == [0.3])
        if endsEarly {
            harness.manager.endExternalSession(reason: "nemotron-stop")
            harness.wait()
        }
        harness.duckTimers.fire(0)
        harness.wait()
        #expect(harness.ducking.beginCalls == (endsEarly ? [] : [true]))
        #expect(harness.ducking.restoreCalls == (endsEarly ? 1 : 0))
    }

    @Test("an external session can defer muting until its start cue plays on the sound queue", arguments: [false, true])
    func externalSessionDefersUntilStartCuePlayback(endsEarly: Bool) throws {
        let harness = Harness(routeKind: .speakerLike)
        let id = UUID()
        harness.manager.beginExternalSession(source: "nemotron-toggle", duckingEnabled: true, mediaPauseEnabled: false,
                                             deferDuckingSessionID: id)
        harness.wait()
        #expect(harness.ducking.beginCalls.isEmpty)
        try #require(harness.duckTimers.delays == [DictationAudioSessionManager.startCueDuckingDeadline])
        if endsEarly {
            harness.manager.endExternalSession(reason: "nemotron-stop")
            harness.wait()
            harness.manager.releaseDeferredDucking(sessionID: id, after: 0.1)
            harness.wait()
            harness.duckTimers.fire(0)
            harness.wait()
            #expect(harness.ducking.beginCalls.isEmpty)
            #expect(harness.ducking.restoreCalls == 1)
            return
        }
        harness.manager.releaseDeferredDucking(sessionID: id, after: 0.1)
        harness.wait()
        try #require(harness.duckTimers.delays == [DictationAudioSessionManager.startCueDuckingDeadline, 0.1])
        harness.duckTimers.fire(1)
        harness.wait()
        #expect(harness.ducking.beginCalls == [true])
        #expect(harness.ducking.ensureCalls == 1)
    }

    @Test("the start cue delays the mute by its own length, at most 0.3 s")
    func startCueDuckingDelay() {
        #expect(DictationAudioSessionManager.duckingDelay(forStartCueDuration: 0.12) == 0.12)
        #expect(DictationAudioSessionManager.duckingDelay(forStartCueDuration: 0.564) == 0.3)
        for unknown: TimeInterval? in [nil, 0, -1, .nan, .infinity] {
            #expect(DictationAudioSessionManager.duckingDelay(forStartCueDuration: unknown) == 0.3)
        }
    }

    @Test("external session refreshes preferred input instead of using stale route cache")
    func externalSessionRefreshesPreferredInput() {
        let harness = Harness(routeKind: .headphoneLike, preferredInputDeviceID: 82)
        harness.route.cachedPreferredInputDeviceID = nil

        harness.manager.beginExternalSession(source: "nemotron-toggle", duckingEnabled: true, mediaPauseEnabled: false)
        harness.wait()

        #expect(harness.route.preferredInputCalls == 1)
        #expect(harness.ducking.beginCalls == [false])
    }

    @Test("begin recording refreshes route changed after arm")
    func beginRecordingRefreshesRouteChangedAfterArm() {
        let harness = Harness(routeKind: .headphoneLike, preferredInputDeviceID: 82)

        harness.manager.arm(source: "hotkey")
        harness.wait()
        harness.route.routeKind = .speakerLike
        harness.route.preferredInputDeviceID = nil
        harness.route.cachedPreferredInputDeviceID = nil

        harness.manager.beginRecording(mode: "prepare", duckingEnabled: true, mediaPauseEnabled: false)
        harness.wait()

        #expect(harness.route.preferredInputCalls == 2)
        #expect(harness.recorder.activateCalls == 1)
        #expect(harness.recorder.lastWarmInputDeviceID == nil)
        #expect(harness.recorder.preferredInputDeviceID == nil)
        #expect(harness.ducking.beginCalls == [true])
    }

    @Test("hold start refreshes route snapshot from arm path")
    func holdStartRefreshesRouteSnapshot() {
        let harness = Harness(routeKind: .headphoneLike, preferredInputDeviceID: 82)

        harness.manager.arm(source: "hotkey")
        harness.wait()
        harness.manager.beginRecording(mode: "hold-start", duckingEnabled: false, mediaPauseEnabled: false)
        harness.wait()

        #expect(harness.route.preferredInputCalls == 2)
        #expect(harness.events.contains { event in
            if case .latency(let name, _) = event {
                return name.hasPrefix("route_snapshot_refreshed:hold-start")
            }
            return false
        })
    }

    @Test("rapid toggle stop before queued startup never opens the microphone later")
    func rapidToggleStopBeforeStartup() {
        let harness = Harness(routeKind: .speakerLike)
        harness.managerQueue.suspend()
        harness.manager.beginRecording(mode: "toggle", duckingEnabled: true, mediaPauseEnabled: true)
        let sessionID = harness.manager.currentSessionID
        harness.manager.stop()
        #expect(sessionID != nil)
        #expect(harness.manager.currentSessionID == nil)
        harness.managerQueue.resume()
        harness.wait()

        #expect(harness.recorder.startCalls == 0)
        #expect(harness.manager.currentState == .idle)
        #expect(harness.events.contains { event in
            if case .stopped(let stoppedID, let url) = event {
                return stoppedID == sessionID && url == nil
            }
            return false
        })

        harness.manager.beginRecording(mode: "toggle", duckingEnabled: true, mediaPauseEnabled: true)
        harness.wait()
        #expect(harness.manager.currentSessionID != sessionID)
        #expect(harness.recorder.startCalls == 1)
        harness.manager.stop()
        harness.wait()
        #expect(harness.manager.currentState == .idle)
    }

    @Test("stop restores ducking and emits wav URL")
    func stopRestoresDuckingAndEmitsWavURL() {
        let harness = Harness(routeKind: .speakerLike)
        let wavURL = URL(fileURLWithPath: "/tmp/dictation.wav")
        harness.recorder.stopURL = wavURL

        harness.manager.beginRecording(mode: "toggle", duckingEnabled: true, mediaPauseEnabled: false)
        harness.wait()
        harness.manager.stop()
        harness.wait()

        #expect(harness.recorder.stopCalls == 1)
        #expect(!harness.recorder.keepsAudioGraphWarm)
        #expect(harness.ducking.restoreCalls == 1)
        #expect(harness.route.restoreCalls == 1)
        #expect(harness.events.contains { event in
            if case .stopped(_, let url) = event {
                return url == wavURL
            }
            return false
        })
        #expect(harness.events.contains { event in
            if case .audioRestored = event {
                return true
            }
            return false
        })
    }

    @Test("media resume waits until ducking restore completes")
    func mediaResumeWaitsUntilDuckingRestoreCompletes() {
        let harness = Harness(routeKind: .speakerLike)
        harness.ducking.completeRestoreImmediately = false

        harness.manager.beginRecording(mode: "toggle", duckingEnabled: true, mediaPauseEnabled: true)
        harness.wait()
        harness.manager.stop()
        harness.wait()

        #expect(harness.ducking.restoreCalls == 1)
        #expect(harness.media.restoreCalls == 0)
        #expect(harness.route.restoreCalls == 1)
        #expect(!harness.events.contains { event in
            if case .audioRestored = event {
                return true
            }
            return false
        })

        harness.ducking.finishPendingRestore()
        harness.wait()

        #expect(harness.media.restoreCalls == 1)
        #expect(harness.route.restoreCalls == 1)
        #expect(harness.events.contains { event in
            if case .audioRestored = event {
                return true
            }
            return false
        })
    }

    @Test("a quick restart keeps media paused when the previous take's restore finishes late")
    func quickRestartKeepsMediaPaused() {
        let harness = Harness(routeKind: .speakerLike)
        harness.ducking.completeRestoreImmediately = false
        let first = harness.manager.beginRecording(mode: "toggle", duckingEnabled: true, mediaPauseEnabled: true,
                                                   deferDuckingForStartCue: true)
        harness.wait()
        harness.manager.releaseDeferredDucking(sessionID: first, after: 0)
        harness.wait()
        harness.manager.stop() // Its restore waits for the output sample rate to settle.
        harness.wait()

        let second = harness.manager.beginRecording(mode: "toggle", duckingEnabled: true, mediaPauseEnabled: true,
                                                    deferDuckingForStartCue: true)
        harness.wait()
        #expect(harness.media.beginCalls.count == 2)
        harness.ducking.finishPendingRestore() // The first take's restore ends before the second take mutes.
        harness.wait()
        #expect(harness.media.restoreCalls == 0, "Media stays paused for the new recording")
        #expect(harness.events.contains { if case .audioRestored(let restored) = $0 { return restored == first }; return false })

        harness.manager.releaseDeferredDucking(sessionID: second, after: 0)
        harness.wait()
        harness.manager.stop()
        harness.wait()
        harness.ducking.finishPendingRestore()
        harness.wait()
        #expect(harness.media.restoreCalls == 1, "The new take resumes the media it owns")
        #expect(harness.events.contains { if case .audioRestored(let restored) = $0 { return restored == second }; return false })
    }

    @Test("stop without active session does not emit stale stopped event")
    func stopWithoutActiveSessionDoesNotEmitStoppedEvent() {
        let harness = Harness(routeKind: .speakerLike)

        harness.manager.stop()
        harness.wait()

        #expect(!harness.events.contains { event in
            if case .stopped = event {
                return true
            }
            return false
        })
    }

    @Test("speaker startup refresh warms graph without opening mic")
    func speakerStartupRefreshWarmsGraphWithoutOpeningMic() {
        let harness = Harness(routeKind: .speakerLike)

        harness.manager.refreshRoute(intent: .idlePrewarm(.startup), canWarmUp: true)
        harness.wait()

        #expect(harness.route.refreshCalls == 1)
        #expect(harness.recorder.coolDownCalls == 0)
        #expect(harness.recorder.warmUpCalls == 1)
        #expect(harness.recorder.startCalls == 0)
        #expect(harness.recorder.activateCalls == 0)
    }

    @Test("route change refresh does not touch the audio graph")
    func routeChangeRefreshDoesNotTouchAudioGraph() {
        let harness = Harness(routeKind: .speakerLike)

        harness.manager.refreshRoute(intent: .idlePrewarm(.routeChange), canWarmUp: true)
        harness.wait()

        #expect(harness.route.refreshCalls == 1)
        #expect(harness.recorder.coolDownCalls == 0)
        #expect(harness.recorder.warmUpCalls == 0)
        #expect(harness.recorder.startCalls == 0)
        #expect(harness.recorder.activateCalls == 0)
        #expect(harness.events.contains { event in
            if case .latency(let name, _) = event {
                return name == "route_refresh_ignored:idle_routeChange"
            }
            return false
        })
    }

    @Test("route callback consumes the controller cache without refreshing HAL again")
    func routeCallbackAvoidsDuplicateRouteRefresh() {
        let harness = Harness(routeKind: .speakerLike)

        harness.manager.refreshRoute(
            intent: .idlePrewarm(.routeChange),
            canWarmUp: true,
            refreshRoutingCache: false
        )
        harness.wait()

        #expect(harness.route.refreshCalls == 0)
        #expect(harness.recorder.warmUpCalls == 0)
        #expect(harness.recorder.startCalls == 0)
    }

    @Test("speaker route skips idle warmup when default input is not built in")
    func speakerRouteSkipsIdleWarmupWhenDefaultInputIsNotBuiltIn() {
        let harness = Harness(routeKind: .speakerLike)
        harness.route.systemDefaultInputIsBuiltIn = false

        harness.manager.refreshRoute(intent: .idlePrewarm(.startup), canWarmUp: true)
        harness.wait()

        #expect(harness.route.refreshCalls == 1)
        #expect(harness.recorder.coolDownCalls == 0)
        #expect(harness.recorder.warmUpCalls == 0)
        #expect(harness.recorder.startCalls == 0)
        #expect(harness.recorder.activateCalls == 0)
        #expect(!harness.recorder.keepsAudioGraphWarm)
        #expect(harness.events.contains { event in
            if case .latency(let name, _) = event {
                return name == "warmup_skipped:idle_startup:risky_default_input"
            }
            return false
        })
    }

    @Test("speaker route with non built-in default input does not arm-activate")
    func speakerRouteWithNonBuiltInDefaultInputDoesNotArmActivate() {
        let harness = Harness(routeKind: .speakerLike)
        harness.route.systemDefaultInputIsBuiltIn = false

        harness.manager.arm(source: "hotkey")
        harness.wait()

        #expect(harness.route.preferredInputCalls == 1)
        #expect(harness.recorder.activateCalls == 0)
        #expect(harness.recorder.startCalls == 0)
        #expect(!harness.recorder.keepsAudioGraphWarm)
        #expect(harness.events.contains { event in
            if case .latency(let name, _) = event {
                return name == "activation_skipped:hotkey:risky_default_input"
            }
            return false
        })
    }

    @Test("explicit speaker recording with non built-in default input still starts cold")
    func explicitSpeakerRecordingWithNonBuiltInDefaultInputStillStartsCold() {
        let harness = Harness(routeKind: .speakerLike)
        harness.route.systemDefaultInputIsBuiltIn = false

        harness.manager.beginRecording(mode: "toggle", duckingEnabled: true, mediaPauseEnabled: false)
        harness.wait()

        #expect(harness.recorder.activateCalls == 0)
        #expect(harness.recorder.startCalls == 1)
        #expect(!harness.recorder.keepsAudioGraphWarm)
        #expect(harness.events.contains { event in
            if case .latency(let name, _) = event {
                return name == "activation_prepare_skipped:toggle:risky_default_input"
            }
            return false
        })
    }

    @Test("headphone route refresh skips idle mic warmup")
    func headphoneRouteRefreshSkipsIdleMicWarmup() {
        let harness = Harness(routeKind: .headphoneLike, preferredInputDeviceID: 82)

        harness.manager.refreshRoute(intent: .idlePrewarm(.startup), canWarmUp: true)
        harness.wait()

        #expect(harness.route.refreshCalls == 1)
        #expect(harness.recorder.coolDownCalls == 0)
        #expect(harness.recorder.warmUpCalls == 0)
        #expect(harness.recorder.startCalls == 0)
        #expect(harness.recorder.activateCalls == 0)
        #expect(!harness.recorder.keepsAudioGraphWarm)
        #expect(harness.events.contains { event in
            if case .latency(let name, _) = event {
                return name == "warmup_skipped:idle_startup:risky_route"
            }
            return false
        })
    }

    @Test("unknown route refresh skips idle mic warmup")
    func unknownRouteRefreshSkipsIdleMicWarmup() {
        let harness = Harness(routeKind: .unknown)

        harness.manager.refreshRoute(intent: .idlePrewarm(.startup), canWarmUp: true)
        harness.wait()

        #expect(harness.route.refreshCalls == 1)
        #expect(harness.recorder.coolDownCalls == 0)
        #expect(harness.recorder.warmUpCalls == 0)
        #expect(harness.recorder.startCalls == 0)
        #expect(harness.recorder.activateCalls == 0)
        #expect(!harness.recorder.keepsAudioGraphWarm)
    }

    @Test("headphone post-dictation refresh skips mic warmup")
    func headphonePostDictationRefreshSkipsMicWarmup() {
        let harness = Harness(routeKind: .headphoneLike, preferredInputDeviceID: 82)

        harness.manager.refreshRoute(intent: .postDictation(.transcriptionComplete), canWarmUp: true)
        harness.wait()

        #expect(harness.route.refreshCalls == 1)
        #expect(harness.recorder.coolDownCalls == 0)
        #expect(harness.recorder.warmUpCalls == 0)
        #expect(harness.recorder.startCalls == 0)
        #expect(harness.recorder.activateCalls == 0)
    }

    @Test("delayed route refresh does not arm-activate headphone route")
    func delayedRouteRefreshDoesNotArmActivateHeadphoneRoute() {
        let harness = Harness(routeKind: .headphoneLike, preferredInputDeviceID: 82)

        let cancelled = DispatchSemaphore(value: 0)
        harness.manager.onEvent = { event in
            if case .latency("route_refresh_cancelled:idle_routeChange", _) = event {
                cancelled.signal()
            }
        }

        harness.manager.refreshRoute(intent: .idlePrewarm(.routeChange), delay: 0.2, canWarmUp: true)
        harness.manager.arm(source: "hotkey")
        harness.wait()

        #expect(harness.route.refreshCalls == 1)
        #expect(harness.recorder.activateCalls == 0)
        #expect(harness.recorder.warmUpCalls == 0)

        #expect(cancelled.wait(timeout: .now() + 5) == .success)
        harness.wait()
        #expect(harness.recorder.warmUpCalls == 0)
        #expect(harness.recorder.activateCalls == 0)
    }

    @Test("recorder callbacks emit stream active, speech detected, and no audio timeout")
    func recorderCallbacksEmitAudioStateEvents() {
        let harness = Harness(routeKind: .speakerLike)

        harness.manager.beginRecording(mode: "toggle", duckingEnabled: false, mediaPauseEnabled: false)
        harness.wait()
        let firstBufferAt = Date()
        harness.recorder.onFirstCapturedAudioBuffer?(firstBufferAt)
        harness.recorder.onFirstSpeechDetected?(firstBufferAt.addingTimeInterval(0.1))
        harness.recorder.onNoAudioTimeout?(firstBufferAt.addingTimeInterval(1.5))
        harness.wait()

        #expect(harness.events.contains { if case .streamActive = $0 { return true }; return false })
        #expect(harness.events.contains { if case .speechDetected = $0 { return true }; return false })
        #expect(harness.events.contains { if case .noAudioTimeout = $0 { return true }; return false })
    }

    @Test("no audio timeout before first buffer is advisory, not a failure")
    func noAudioTimeoutBeforeFirstBufferIsAdvisory() {
        let harness = Harness(routeKind: .speakerLike)
        harness.manager.beginRecording(mode: "toggle", duckingEnabled: true, mediaPauseEnabled: true)
        harness.wait()
        harness.recorder.onNoAudioTimeout?(Date())
        harness.wait()
        #expect(harness.recorder.cancelCalls == 0)
        #expect(harness.manager.hasActiveSession)
        #expect(!harness.events.contains { if case .failed = $0 { return true }; return false })
    }

    @Test("no audio timeout on a preferred input neither retries nor fails capture")
    func noAudioTimeoutOnHeadphonePreferredInputDoesNotRetrySystemDefault() {
        let harness = Harness(routeKind: .headphoneLike, preferredInputDeviceID: 82)
        harness.manager.beginRecording(mode: "toggle", duckingEnabled: true, mediaPauseEnabled: false)
        harness.wait()
        harness.recorder.onNoAudioTimeout?(Date())
        harness.wait()
        #expect(harness.recorder.startCalls == 1)
        #expect(harness.recorder.cancelCalls == 0)
        #expect(harness.manager.hasActiveSession)
        #expect(!harness.events.contains { if case .failed = $0 { return true }; return false })
    }

    @Test("recorder failure fails active session")
    func recorderFailureFailsActiveSession() {
        let harness = Harness(routeKind: .speakerLike)
        let error = NSError(domain: "DictationAudioSessionManagerTests", code: 42)

        harness.manager.beginRecording(mode: "toggle", duckingEnabled: true, mediaPauseEnabled: true)
        harness.wait()
        harness.recorder.onFirstCapturedAudioBuffer?(Date())
        harness.wait()
        harness.recorder.onRecordingFailed?(error, harness.recorder.activeRecordingID!)
        harness.wait()

        #expect(harness.recorder.cancelCalls == 1)
        #expect(harness.manager.currentState == .idle)
        #expect(harness.manager.currentSessionID == nil)
        #expect(harness.ducking.restoreCalls == 1)
        #expect(harness.media.restoreCalls == 1)
        #expect(harness.events.contains { if case .failed = $0 { return true }; return false })
        #expect(harness.events.contains { event in
            if case .latency(let name, _) = event {
                return name == "recorder_failed"
            }
            return false
        })
    }

    @Test("stale recorder failure does not fail newer session")
    func staleRecorderFailureDoesNotFailNewerSession() {
        let harness = Harness(routeKind: .speakerLike)
        let error = NSError(domain: "DictationAudioSessionManagerTests", code: 43)

        harness.manager.beginRecording(mode: "toggle", duckingEnabled: true, mediaPauseEnabled: true)
        harness.wait()
        let staleRunID = harness.recorder.activeRecordingID!
        harness.manager.stop()
        harness.wait()

        harness.manager.beginRecording(mode: "toggle", duckingEnabled: true, mediaPauseEnabled: true)
        harness.wait()
        harness.recorder.onRecordingFailed?(error, staleRunID)
        harness.wait()

        #expect(harness.manager.currentState == .acquiringAudio(harness.manager.currentSessionID!))
        #expect(harness.recorder.cancelCalls == 0)
        #expect(!harness.events.contains { if case .failed = $0 { return true }; return false })
    }

    @Test("media pause is requested with current route after threshold")
    func mediaPauseRequestedWithCurrentRoute() {
        let harness = Harness(routeKind: .speakerLike)

        harness.manager.arm(source: "hotkey")
        harness.wait()
        #expect(harness.media.beginCalls.isEmpty)

        harness.manager.beginRecording(mode: "hold-start", duckingEnabled: false, mediaPauseEnabled: true)
        harness.wait()

        #expect(harness.media.beginCalls == [
            .init(enabled: true, routeKind: .speakerLike),
        ])
    }

    @Test("begin recording after arm starts audio controls once")
    func beginRecordingAfterArmStartsAudioControlsOnce() {
        let harness = Harness(routeKind: .speakerLike)

        harness.manager.arm(source: "hotkey")
        harness.wait()
        #expect(harness.media.beginCalls.isEmpty)
        #expect(harness.ducking.beginCalls.isEmpty)

        harness.manager.beginRecording(mode: "hold-start", duckingEnabled: true, mediaPauseEnabled: true)
        harness.wait()

        #expect(harness.media.beginCalls.count == 1)
        #expect(harness.ducking.beginCalls == [true])
        #expect(harness.ducking.ensureCalls == 1)
    }

    @Test("short armed tap does not pause or duck audio")
    func shortArmedTapDoesNotPauseOrDuckAudio() {
        let harness = Harness(routeKind: .speakerLike)

        harness.manager.arm(source: "hotkey")
        harness.wait()
        harness.manager.cancel(reason: "short-tap")
        harness.wait()

        #expect(harness.media.beginCalls.isEmpty)
        #expect(harness.ducking.beginCalls.isEmpty)
        #expect(harness.media.restoreCalls == 1)
        #expect(harness.ducking.restoreCalls == 1)
    }

    @Test("stop restores media pause state without waiting for ducking restore completion")
    func stopRestoresMediaPauseState() {
        let harness = Harness(routeKind: .speakerLike)
        harness.ducking.completeRestoreImmediately = false

        harness.manager.beginRecording(mode: "toggle", duckingEnabled: false, mediaPauseEnabled: true)
        harness.wait()
        harness.manager.stop()
        harness.wait()

        #expect(harness.media.restoreCalls == 1)
        harness.ducking.finishPendingRestore()
        harness.wait()
        #expect(harness.media.restoreCalls == 1)
    }

    @Test("cancel tears down warm recorder graph")
    func cancelTearsDownWarmRecorderGraph() {
        let harness = Harness(routeKind: .speakerLike)

        harness.manager.arm(source: "hotkey")
        harness.wait()
        #expect(harness.recorder.keepsAudioGraphWarm)

        harness.manager.cancel(reason: "test")
        harness.wait()

        #expect(harness.recorder.cancelCalls == 1)
        #expect(!harness.recorder.keepsAudioGraphWarm)
    }

    @Test("cancel detaches ownership before queued teardown so immediate rearm gets a new session")
    func cancelThenImmediateRearmGetsNewSession() {
        let harness = Harness(routeKind: .speakerLike)
        harness.managerQueue.suspend()

        harness.manager.arm(source: "first")
        let firstSessionID = harness.manager.currentSessionID
        harness.manager.cancel(reason: "replace")

        #expect(firstSessionID != nil)
        #expect(harness.manager.currentSessionID == nil)

        harness.manager.arm(source: "second")
        let secondSessionID = harness.manager.currentSessionID

        #expect(secondSessionID != nil)
        #expect(secondSessionID != firstSessionID)

        harness.managerQueue.resume()
        harness.wait()

        #expect(harness.manager.currentSessionID == secondSessionID)
        if let secondSessionID {
            #expect(harness.manager.currentState == .armed(secondSessionID))
        }
    }
}

/// Records the start-cue ducking timers so tests choose when each one fires.
private final class DuckTimers: @unchecked Sendable {
    private let lock = NSLock()
    private var scheduled: [(delay: TimeInterval, work: @Sendable () -> Void)] = []
    var count: Int { lock.withLock { scheduled.count } }
    var delays: [TimeInterval] { lock.withLock { scheduled.map(\.delay) } }
    func schedule(_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) {
        lock.withLock { scheduled.append((delay, work)) }
    }
    func fire(_ index: Int) { lock.withLock { scheduled[index].work }() }
}

private final class Harness {
    let observer = FakeDictationInputObserver()
    let recorder = FakeDictationRecorder()
    let deadlines = StartupTestScheduler()
    let duckTimers = DuckTimers()
    let startupReports = StartupTestReports()
    let ducking = FakeDuckingManager()
    let media = FakeMediaPlaybackManager()
    let route: FakeDictationRoute
    let managerQueue = DispatchQueue(label: "test.dictation-session.manager")
    let eventQueue = DispatchQueue(label: "test.dictation-session.events")
    var events: [DictationAudioSessionEvent] = []
    lazy var manager: DictationAudioSessionManager = {
        let manager = DictationAudioSessionManager(
            recorder: recorder,
            duckingController: ducking,
            mediaPlaybackController: media,
            routingController: route,
            queue: managerQueue,
            eventQueue: eventQueue,
            inputObserver: observer,
            startupScheduler: deadlines.schedule,
            startupTelemetry: startupReports.record,
            startCueDuckingScheduler: duckTimers.schedule
        )
        manager.onEvent = { [weak self] event in
            self?.events.append(event)
        }
        return manager
    }()

    init(routeKind: AudioOutputRouteKind, preferredInputDeviceID: AudioObjectID? = nil) {
        self.route = FakeDictationRoute(
            routeKind: routeKind,
            preferredInputDeviceID: preferredInputDeviceID
        )
    }

    func wait() {
        managerQueue.sync {}
        eventQueue.sync {}
    }
}

final class FakeDictationRecorder: DictationAudioRecording {
    var preferredInputDeviceID: AudioObjectID?
    var keepsAudioGraphWarm = false
    var onFirstCapturedAudioBuffer: ((Date) -> Void)?
    var onFirstSpeechDetected: ((Date) -> Void)?
    var onNoAudioTimeout: ((Date) -> Void)?
    var onRecordingFailed: ((Error, UUID) -> Void)?
    var onLatencyEvent: ((String, Date) -> Void)?

    var prepareCalls = 0
    var explicitWarmupCalls = 0
    var warmUpCalls = 0
    var activateCalls = 0
    var coolDownCalls = 0
    private let observations = OSAllocatedUnfairLock(initialState: (start: 0, stop: 0, cancel: 0))
    var startCalls: Int { observations.withLock { $0.start } }
    var stopCalls: Int { observations.withLock { $0.stop } }
    var cancelCalls: Int { observations.withLock { $0.cancel } }
    var startError: Error?
    var onStart: (() -> Void)?
    var onActivate: (() -> Void)?
    var onStop: (() -> Void)?
    var stopURL: URL?
    var lastWarmInputDeviceID: AudioObjectID?
    var activeRecordingID: UUID?
    var warmUpDelay: TimeInterval = 0
    var activateError: Error?
    var startGate: DispatchSemaphore?
    var startEntered: DispatchSemaphore?
    var callbackDuringStart = false

    func prepare() throws {
        prepareCalls += 1
    }

    func beginExplicitWarmup(preferredInputDeviceID: AudioObjectID?) {
        explicitWarmupCalls += 1
        self.preferredInputDeviceID = preferredInputDeviceID
    }

    func warmUp(preferredInputDeviceID: AudioObjectID?) throws {
        warmUpCalls += 1
        if warmUpDelay > 0 {
            Thread.sleep(forTimeInterval: warmUpDelay)
        }
        lastWarmInputDeviceID = preferredInputDeviceID
    }

    func activateWarmEngine(preferredInputDeviceID: AudioObjectID?) throws {
        activateCalls += 1
        onActivate?()
        if let activateError {
            throw activateError
        }
        lastWarmInputDeviceID = preferredInputDeviceID
    }

    func coolDown() {
        coolDownCalls += 1
    }

    func start() throws -> UUID {
        observations.withLock { $0.start += 1 }
        if let startError { throw startError }
        onStart?()
        startEntered?.signal()
        startGate?.wait()
        if callbackDuringStart { onFirstCapturedAudioBuffer?(Date()) }
        let id = UUID()
        activeRecordingID = id
        return id
    }

    func stop() -> URL? {
        onStop?()
        observations.withLock { $0.stop += 1 }
        activeRecordingID = nil
        return stopURL
    }

    func cancel() {
        observations.withLock { $0.cancel += 1 }
        activeRecordingID = nil
    }

    func currentPower() -> Float {
        -24
    }
}

final class FakeDuckingManager: AudioDuckingManaging {
    var beginCalls: [Bool] = []
    var ensureCalls = 0
    var restoreCalls = 0
    var completeRestoreImmediately = true
    private var pendingRestoreCompletion: (() -> Void)?

    func beginDictationDucking(enabled: Bool) {
        beginCalls.append(enabled)
    }

    func ensureCurrentDefaultDucked() {
        ensureCalls += 1
    }

    func restoreDictationDucking(completion: (() -> Void)?) {
        restoreCalls += 1
        guard completeRestoreImmediately else {
            pendingRestoreCompletion = completion
            return
        }
        completion?()
    }

    func finishPendingRestore() {
        let completion = pendingRestoreCompletion
        pendingRestoreCompletion = nil
        completion?()
    }
}

private struct MediaPauseBeginCall: Equatable {
    let enabled: Bool
    let routeKind: AudioOutputRouteKind
}

private final class FakeMediaPlaybackManager: MediaPlaybackManaging {
    var beginCalls: [MediaPauseBeginCall] = []
    var restoreCalls = 0

    func beginDictationMediaPause(enabled: Bool, routeKind: AudioOutputRouteKind) {
        beginCalls.append(.init(enabled: enabled, routeKind: routeKind))
    }

    func restoreDictationMediaPause() {
        restoreCalls += 1
    }
}

final class FakeDictationRoute: DictationAudioRouting {
    var onPreferredInputDeviceChanged: ((AudioObjectID?) -> Void)?
    var selectedInputDeviceUID: String?
    var routeKind: AudioOutputRouteKind
    var preferredInputDeviceID: AudioObjectID?
    var cachedPreferredInputDeviceID: AudioObjectID?
    var systemDefaultInputIsBuiltIn = true
    var refreshCalls = 0
    var restoreCalls = 0
    var preferredInputCalls = 0

    init(routeKind: AudioOutputRouteKind, preferredInputDeviceID: AudioObjectID?) {
        self.routeKind = routeKind
        self.preferredInputDeviceID = preferredInputDeviceID
        self.cachedPreferredInputDeviceID = preferredInputDeviceID
    }

    func refreshRouteCache() {
        refreshCalls += 1
    }

    func preferredInputDeviceIDForDictation() -> AudioObjectID? {
        preferredInputCalls += 1
        cachedPreferredInputDeviceID = preferredInputDeviceID
        return preferredInputDeviceID
    }

    func cachedPreferredInputDeviceIDForDictation() -> AudioObjectID? {
        cachedPreferredInputDeviceID
    }

    func availableInputDevices() -> [AudioInputDeviceInfo] {
        []
    }

    func isDefaultOutputHeadphoneLike() -> Bool {
        routeKind == .headphoneLike
    }

    func currentOutputRouteKindForDebug() -> AudioOutputRouteKind {
        routeKind
    }

    func currentRouteDebugDescription() -> String {
        "output=\(routeKind.description) preferredInput=\(preferredInputDeviceID.map(String.init) ?? "default") defaultInputBuiltIn=\(systemDefaultInputIsBuiltIn)"
    }

    func systemDefaultInputIsBuiltInForDictation() -> Bool {
        systemDefaultInputIsBuiltIn
    }

    func refreshRouteAfterDictationSession() {
        restoreCalls += 1
    }
}

// Reuse the fake recorder to exercise the controller without opening a microphone.
extension ComputerUseRunDiagnosticsTests {
    @Test("cancelling a prepared CUA command releases ownership before the next interaction")
    @MainActor
    func cancellationReleasesPreparedSession() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try store.migrateIfNeeded()
        let harness = Harness(routeKind: .speakerLike)
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store,
            configStore: makeTestConfigStore(supportDirectory: directory)
        )
        controller.computerUseAudioSessionManager = harness.manager
        controller.handleComputerUsePrepare()
        harness.wait()
        #expect(harness.manager.hasActiveSession)
        #expect(controller.appState.dictationState == .preparing)
        #expect(!controller.canPrepareComputerUseCommand)

        controller.handleComputerUseCancel()
        harness.wait()
        #expect(!harness.manager.hasActiveSession)
        #expect(controller.appState.dictationState == .idle)
        #expect(controller.canPrepareComputerUseCommand)

        controller.handleComputerUsePrepare()
        harness.wait()
        #expect(harness.manager.hasActiveSession)
        #expect(harness.manager.hasActiveSession)
        #expect(harness.recorder.activateCalls == 2)
        controller.handleComputerUseCancel()
        harness.wait()
    }
}

private final class FakeDictationInputObserver: DictationInputObserving {
    var failure: ((DictationMicrophoneStartupError) -> Void)?
    func start(sessionID: UUID, preferredInputDeviceID: AudioObjectID?, onFailure: @escaping (DictationMicrophoneStartupError) -> Void) { failure = onFailure }
    func stop(sessionID: UUID) {}
}
