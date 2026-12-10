import Foundation
import Testing
@testable import MuesliNativeApp

@Suite("MeetingMicHealthTracker")
struct MeetingMicHealthTrackerTests {
    @Test("all-zero raw mic with active system audio raises degraded warning")
    func allZeroRawMicWithActiveSystemAudioRaisesWarning() {
        let tracker = MeetingMicHealthTracker()
        let now = Date()

        _ = tracker.noteRawMicSamples(Array(repeating: 0, count: 16_000), now: now)
        var snapshot = tracker.noteSystemSamples(Array(repeating: 6_000, count: 16_000), now: now.addingTimeInterval(1))
        #expect(snapshot.state == .waitingForAudio)

        snapshot = tracker.noteSystemSamples(Array(repeating: 6_000, count: 16_000), now: now.addingTimeInterval(2))
        #expect(snapshot.state == .waitingForAudio)

        snapshot = tracker.noteSystemSamples(Array(repeating: 6_000, count: 16_000), now: now.addingTimeInterval(3))
        #expect(snapshot.state == .micAllZeroWhileSystemActive)
        #expect(snapshot.warningMessage != nil)
    }

    @Test("system audio without mic callbacks is distinguishable from all-zero mic")
    func systemAudioWithoutMicCallbacksIsMissingCallbacks() {
        let tracker = MeetingMicHealthTracker()
        let now = Date()

        _ = tracker.noteSystemSamples(Array(repeating: 6_000, count: 16_000), now: now)
        _ = tracker.noteSystemSamples(Array(repeating: 6_000, count: 16_000), now: now.addingTimeInterval(1))
        let snapshot = tracker.noteSystemSamples(Array(repeating: 6_000, count: 16_000), now: now.addingTimeInterval(2))

        #expect(snapshot.state == .micCallbacksMissing)
        #expect(snapshot.warningMessage != nil)
    }

    @Test("mid-meeting mic callback loss after healthy input raises warning")
    func midMeetingMicCallbackLossRaisesWarning() {
        let tracker = MeetingMicHealthTracker()
        let now = Date()

        _ = tracker.noteRawMicSamples(Array(repeating: 400, count: 1_000), now: now)
        _ = tracker.noteSystemSamples(Array(repeating: 6_000, count: 16_000), now: now.addingTimeInterval(2))
        _ = tracker.noteSystemSamples(Array(repeating: 6_000, count: 16_000), now: now.addingTimeInterval(3))
        let snapshot = tracker.noteSystemSamples(Array(repeating: 6_000, count: 16_000), now: now.addingTimeInterval(4))

        #expect(snapshot.state == .micCallbacksMissing)
        #expect(snapshot.warningMessage != nil)
    }

    @Test("mid-meeting mic callback loss still warns when system audio starts during grace window")
    func midMeetingMicCallbackLossWithGraceWindowRaisesWarning() {
        let tracker = MeetingMicHealthTracker()
        let now = Date()

        _ = tracker.noteRawMicSamples(Array(repeating: 400, count: 1_000), now: now)
        _ = tracker.noteSystemSamples(Array(repeating: 6_000, count: 1_600), now: now.addingTimeInterval(0.5))
        _ = tracker.noteSystemSamples(Array(repeating: 6_000, count: 16_000), now: now.addingTimeInterval(2))
        _ = tracker.noteSystemSamples(Array(repeating: 6_000, count: 16_000), now: now.addingTimeInterval(3))
        let snapshot = tracker.noteSystemSamples(Array(repeating: 6_000, count: 16_000), now: now.addingTimeInterval(4))

        #expect(snapshot.state == .micCallbacksMissing)
        #expect(snapshot.warningMessage != nil)
    }

    @Test("silence without active system audio does not warn")
    func silenceWithoutActiveSystemAudioDoesNotWarn() {
        let tracker = MeetingMicHealthTracker()

        _ = tracker.noteRawMicSamples(Array(repeating: 0, count: 16_000))
        _ = tracker.noteSystemSamples(Array(repeating: 0, count: 16_000))
        _ = tracker.noteSystemSamples(Array(repeating: 0, count: 16_000))
        let snapshot = tracker.noteSystemSamples(Array(repeating: 0, count: 16_000))

        #expect(snapshot.state == .waitingForAudio)
        #expect(snapshot.warningMessage == nil)
    }

    @Test("non-zero raw mic clears degraded warning")
    func nonZeroRawMicClearsWarning() {
        let tracker = MeetingMicHealthTracker()

        _ = tracker.noteRawMicSamples(Array(repeating: 0, count: 16_000))
        _ = tracker.noteSystemSamples(Array(repeating: 6_000, count: 16_000))
        _ = tracker.noteSystemSamples(Array(repeating: 6_000, count: 16_000))
        _ = tracker.noteSystemSamples(Array(repeating: 6_000, count: 16_000))
        let recovered = tracker.noteRawMicSamples(Array(repeating: 400, count: 1_000))

        #expect(recovered.state == .healthy)
        #expect(recovered.warningMessage == nil)
        #expect(recovered.firstNonZeroMicAt != nil)
    }
}

extension MeetingMicHealthTrackerTests {
    @Test("a saved disk-write warning stays visible while a microphone warning is present")
    func writeFailureOutranksMicHealthWarning() {
        var warnings = ActiveMeetingAudioWarningState()
        let meetingID: Int64 = 7
        warnings.noteWriteFailure(.init(meetingID: meetingID, message: "The disk is full"))
        warnings.noteHealth(meetingID: meetingID, health: Self.snapshot(.micCallbacksMissing))
        #expect(warnings.displayed?.message == "The disk is full")

        // Mic recovery must not hide that new audio is still not reaching disk.
        warnings.noteHealth(meetingID: meetingID, health: Self.snapshot(.healthy))
        #expect(warnings.displayed?.message == "The disk is full")

        // Without a saved write failure, microphone health is shown normally.
        warnings.endCapture(meetingID: meetingID)
        warnings.noteHealth(meetingID: meetingID, health: Self.snapshot(.micCallbacksMissing))
        #expect(warnings.displayed?.message == Self.snapshot(.micCallbacksMissing).warningMessage)
    }

    @Test("a resumed capture does not restore the previous session's disk warning")
    func resumedCaptureClearsSavedWriteFailure() {
        var warnings = ActiveMeetingAudioWarningState()
        let meetingID: Int64 = 9
        warnings.noteWriteFailure(.init(meetingID: meetingID, message: "The disk is full"))
        warnings.noteHealth(meetingID: meetingID, health: Self.snapshot(.micCallbacksMissing))
        #expect(warnings.displayed?.message == "The disk is full")

        // Resume reuses the same meeting row but starts a fresh capture.
        warnings.beginCapture(meetingID: meetingID)
        #expect(warnings.displayed == nil)
        warnings.noteHealth(meetingID: meetingID, health: Self.snapshot(.micCallbacksMissing))
        #expect(warnings.displayed?.message == Self.snapshot(.micCallbacksMissing).warningMessage)

        // Once the new capture recovers, the old disk warning does not return.
        warnings.noteHealth(meetingID: meetingID, health: Self.snapshot(.healthy))
        #expect(warnings.displayed == nil)
    }

    private static func snapshot(_ state: MeetingMicHealthState) -> MeetingMicHealthSnapshot {
        let stats = AudioSampleStatsSnapshot(sampleCount: 0, zeroSampleCount: 0, rms: 0, peak: 0)
        return MeetingMicHealthSnapshot(
            state: state,
            rawMic: stats,
            systemAudio: stats,
            firstRawMicCallbackAt: nil,
            firstNonZeroMicAt: nil,
            firstSystemAudioAt: nil,
            lastRawMicCallbackAt: nil,
            lastNonZeroMicAt: nil,
            lastSystemAudioAt: nil,
            transitions: []
        )
    }

    @Test("route callback loss is visible without playback and a fresh callback cancels the warning")
    func routeCallbackLossWithoutPlayback() {
        let tracker = MeetingMicHealthTracker()
        let now = Date(timeIntervalSince1970: 1000)
        _ = tracker.noteRawMicSamples([1000, -1000], now: now)
        #expect(tracker.noteRouteCallbackLoss(now: now.addingTimeInterval(4))?.state == .micCallbacksMissing)
        _ = tracker.noteRawMicSamples([1000, -1000], now: now.addingTimeInterval(5))
        #expect(tracker.noteRouteCallbackLoss(now: now.addingTimeInterval(5)) == nil)
        #expect(tracker.snapshot().state == .healthy)
    }
}
