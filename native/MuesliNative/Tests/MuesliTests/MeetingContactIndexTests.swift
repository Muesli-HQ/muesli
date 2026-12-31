import Contacts
import CoreGraphics
import Foundation
import MuesliCore
import os
import Testing
import Vision
@testable import MuesliNativeApp

// MARK: - Test Doubles

private final class FakeAuthorizedContactsReader: AuthorizedContactsDirectoryReading, @unchecked Sendable {
    struct SimulatedError: Error {}

    private struct State {
        var status: CNAuthorizationStatus
        var records: [AuthorizedContactRecord]
        var remainingErrors: Int = 0
        var enumerateCalls: Int = 0
        var lastMaxCount: Int?
        var onEnumerateStarted: (@Sendable () -> Void)?
        var enumerateReleaseGate: DispatchSemaphore?
    }

    private let state: OSAllocatedUnfairLock<State>

    init(status: CNAuthorizationStatus, records: [AuthorizedContactRecord] = []) {
        self.state = OSAllocatedUnfairLock(initialState: State(status: status, records: records))
    }

    var enumerateCalls: Int { state.withLock { $0.enumerateCalls } }
    var lastMaxCount: Int? { state.withLock { $0.lastMaxCount } }

    func setStatus(_ status: CNAuthorizationStatus) {
        state.withLock { $0.status = status }
    }

    func setRecords(_ records: [AuthorizedContactRecord]) {
        state.withLock { $0.records = records }
    }

    func setRemainingErrors(_ count: Int) {
        state.withLock { $0.remainingErrors = count }
    }

    func setEnumerationHook(
        onStarted: (@Sendable () -> Void)?,
        releaseGate: DispatchSemaphore?
    ) {
        state.withLock {
            $0.onEnumerateStarted = onStarted
            $0.enumerateReleaseGate = releaseGate
        }
    }

    func authorizationStatus() -> CNAuthorizationStatus {
        state.withLock { $0.status }
    }

    func enumerateAuthorizedContacts(maxCount: Int) throws -> [AuthorizedContactRecord] {
        let (onStarted, releaseGate) = state.withLock { state -> ((@Sendable () -> Void)?, DispatchSemaphore?) in
            state.enumerateCalls += 1
            state.lastMaxCount = maxCount
            return (state.onEnumerateStarted, state.enumerateReleaseGate)
        }
        onStarted?()
        if let releaseGate {
            _ = releaseGate.wait(timeout: .now() + 5)
        }
        return try state.withLock { state in
            if state.remainingErrors > 0 {
                state.remainingErrors -= 1
                throw SimulatedError()
            }
            return Array(state.records.prefix(maxCount))
        }
    }
}

private final class FakeClock: @unchecked Sendable {
    private let current: OSAllocatedUnfairLock<Date>

    init(start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.current = OSAllocatedUnfairLock(initialState: start)
    }

    func now() -> Date {
        current.withLock { $0 }
    }

    func advance(by seconds: TimeInterval) {
        current.withLock { $0 = $0.addingTimeInterval(seconds) }
    }
}

private func makeCollectorTestImage(
    width: Int = 320,
    height: Int = 180,
    background: (UInt8, UInt8, UInt8),
    highlightBox: CGRect? = nil,
    highlightColor: (UInt8, UInt8, UInt8) = (46, 204, 113)
) -> CGImage {
    let bytesPerRow = width * 4
    var pixels = [UInt8](repeating: 255, count: bytesPerRow * height)
    for y in 0..<height {
        for x in 0..<width {
            let offset = y * bytesPerRow + x * 4
            pixels[offset] = background.0
            pixels[offset + 1] = background.1
            pixels[offset + 2] = background.2
            pixels[offset + 3] = 255
        }
    }

    if let box = highlightBox {
        let left = max(0, Int(floor(box.minX * Double(width))) - 5)
        let right = min(width - 1, Int(ceil(box.maxX * Double(width))) + 5)
        let top = max(0, Int(floor((1.0 - box.maxY) * Double(height))) - 5)
        let bottom = min(height - 1, Int(ceil((1.0 - box.minY) * Double(height))) + 5)
        for t in 0..<3 {
            for x in left...right {
                for y in [min(height - 1, top + t), max(0, bottom - t)] {
                    let offset = y * bytesPerRow + x * 4
                    pixels[offset] = highlightColor.0
                    pixels[offset + 1] = highlightColor.1
                    pixels[offset + 2] = highlightColor.2
                }
            }
            for y in top...bottom {
                for x in [min(width - 1, left + t), max(0, right - t)] {
                    let offset = y * bytesPerRow + x * 4
                    pixels[offset] = highlightColor.0
                    pixels[offset + 1] = highlightColor.1
                    pixels[offset + 2] = highlightColor.2
                }
            }
        }
    }

    let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    return pixels.withUnsafeMutableBytes { rawBuffer in
        let ctx = CGContext(
            data: rawBuffer.baseAddress!,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        )!
        return ctx.makeImage()!
    }
}

private func makeTemporaryDatabaseURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("muesli-contact-index-\(UUID().uuidString)")
        .appendingPathComponent("muesli.sqlite")
}

private func makeZoomCandidate() -> MeetingCandidate {
    MeetingCandidate(
        id: "zoom:test",
        platform: .zoom,
        appName: "Zoom",
        url: nil,
        evidence: [.micActive, .dedicatedApp],
        startedAt: Date(timeIntervalSince1970: 1_700_000_000),
        meetingTitle: "Design Review",
        sourceBundleID: "us.zoom.xos",
        sourcePID: 4242
    )
}

// MARK: - MeetingContactIndex Tests

@Suite("Meeting contact index and observation collector")
struct MeetingContactIndexTests {
    @Test(
        "unauthorized contacts statuses never call enumerateContacts or prompt",
        arguments: [CNAuthorizationStatus.notDetermined, .denied, .restricted]
    )
    func unauthorizedContactsNeverEnumerate(status: CNAuthorizationStatus) async {
        let reader = FakeAuthorizedContactsReader(
            status: status,
            records: [AuthorizedContactRecord(displayName: "Alice Chen", emails: ["alice@acme.test"])]
        )
        let index = MeetingContactIndex(
            contactsReader: reader,
            selfFullNameProvider: { "Pranav Hari" }
        )

        let entries = await index.loadRosterSnapshot(meetingID: nil, store: nil, selfNameHints: [])

        #expect(entries.isEmpty)
        #expect(reader.enumerateCalls == 0)
    }

    @Test("authorized contacts build deduplicated roster, upgrade calendar email fallback, cache contacts, and tag self")
    func authorizedRosterMergesAndTagsSelf() async throws {
        let dbURL = makeTemporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }
        let store = DictationStore(databaseURL: dbURL)
        try store.migrateIfNeeded()

        let start = Date(timeIntervalSince1970: 1_775_000_000)
        let meetingID = try store.insertMeeting(
            title: "Weekly Sync",
            calendarEventID: nil,
            startTime: start,
            endTime: start.addingTimeInterval(1800),
            rawTranscript: "",
            formattedNotes: "",
            micAudioPath: nil,
            systemAudioPath: nil
        )
        // Calendar attendee with email-only display name + manual attendee
        try store.attachCalendarMeetingParticipants(
            meetingID: meetingID,
            participants: [
                MeetingParticipantDraft(
                    participantIdentifier: "email:alice@acme.test",
                    displayName: "alice@acme.test",
                    emailAddress: "alice@acme.test"
                ),
            ]
        )
        try store.attachMeetingParticipant(
            meetingID: meetingID,
            participant: MeetingParticipantDraft(
                participantIdentifier: "manual:dana",
                displayName: "Dana Park",
                emailAddress: "dana@acme.test"
            )
        )

        let reader = FakeAuthorizedContactsReader(
            status: .authorized,
            records: [
                AuthorizedContactRecord(displayName: "Alice Chen", emails: ["ALICE@ACME.TEST"]),
                AuthorizedContactRecord(displayName: "Pranav Hari", emails: ["pranav@acme.test"]),
                AuthorizedContactRecord(displayName: "Bob Rivera", emails: ["bob@acme.test"]),
                AuthorizedContactRecord(displayName: "You", emails: []),
            ]
        )
        let index = MeetingContactIndex(
            contactsReader: reader,
            selfFullNameProvider: { "Pranav Hari" }
        )

        let firstRoster = await index.loadRosterSnapshot(
            meetingID: meetingID,
            store: store,
            selfNameHints: ["pranav@acme.test"]
        )
        // Second call reuses in-memory cache without re-enumerating Apple Contacts.
        _ = await index.loadRosterSnapshot(meetingID: meetingID, store: store)
        #expect(reader.enumerateCalls == 1)

        // After invalidateCache(), a reload re-enumerates contacts.
        await index.invalidateCache()
        _ = await index.loadRosterSnapshot(meetingID: meetingID, store: store)
        #expect(reader.enumerateCalls == 2)

        // Alice should appear once, upgraded from email fallback to "Alice Chen", preserving calendar source and personID.
        let aliceEntries = firstRoster.filter { $0.email == "alice@acme.test" }
        #expect(aliceEntries.count == 1)
        #expect(aliceEntries.first?.displayName == "Alice Chen")
        #expect(aliceEntries.first?.source == "calendar")
        #expect(aliceEntries.first?.personID != nil)
        #expect(aliceEntries.first?.isSelf == false)

        // Dana from manual participant + Bob from Contacts + Pranav / You tagged as self.
        let dana = firstRoster.first { $0.displayName == "Dana Park" }
        #expect(dana?.source == "manual")
        #expect(dana?.isSelf == false)

        let bob = firstRoster.first { $0.displayName == "Bob Rivera" }
        #expect(bob?.source == "contacts")
        #expect(bob?.isSelf == false)

        let pranav = firstRoster.first { $0.displayName == "Pranav Hari" }
        #expect(pranav?.isSelf == true)

        let you = firstRoster.first { $0.displayName == "You" }
        #expect(you?.isSelf == true)
    }

    @Test("roster deduplication preserves same-name people with conflicting emails or personIDs")
    func rosterPreservesConflictingEmailsAndPersonIDs() async throws {
        let dbURL = makeTemporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }
        let store = DictationStore(databaseURL: dbURL)
        try store.migrateIfNeeded()

        let start = Date(timeIntervalSince1970: 1_785_500_000)
        let meetingID = try store.insertMeeting(
            title: "All Hands",
            calendarEventID: nil,
            startTime: start,
            endTime: start.addingTimeInterval(1800),
            rawTranscript: "",
            formattedNotes: "",
            micAudioPath: nil,
            systemAudioPath: nil
        )

        // Two distinct people who share the display name "Alex Lee" with different emails.
        try store.attachCalendarMeetingParticipants(
            meetingID: meetingID,
            participants: [
                MeetingParticipantDraft(
                    participantIdentifier: "email:alex.one@acme.test",
                    displayName: "Alex Lee",
                    emailAddress: "alex.one@acme.test"
                ),
                MeetingParticipantDraft(
                    participantIdentifier: "email:alex.two@acme.test",
                    displayName: "Alex Lee",
                    emailAddress: "alex.two@acme.test"
                ),
            ]
        )

        // Two distinct email-less people in Rolodex who share the display name "Sam Patel"
        // with different personIDs (inserted in prior meetings).
        let earlierMeetingID = try store.insertMeeting(
            title: "Earlier Sync",
            calendarEventID: nil,
            startTime: start.addingTimeInterval(-3600),
            endTime: start.addingTimeInterval(-3000),
            rawTranscript: "",
            formattedNotes: "",
            micAudioPath: nil,
            systemAudioPath: nil
        )
        try store.attachMeetingParticipant(
            meetingID: earlierMeetingID,
            participant: MeetingParticipantDraft(
                participantIdentifier: "manual:sam-1",
                displayName: "Sam Patel",
                personID: "person:sam-1"
            )
        )
        try store.attachMeetingParticipant(
            meetingID: earlierMeetingID,
            participant: MeetingParticipantDraft(
                participantIdentifier: "manual:sam-2",
                displayName: "Sam Patel",
                personID: "person:sam-2"
            )
        )

        // Contacts adds a third distinct "Alex Lee" with a third email, plus a matching email
        // for alex.one@acme.test (which MUST still deduplicate) and a single email-less match
        // for Jordan Kim.
        let reader = FakeAuthorizedContactsReader(
            status: .authorized,
            records: [
                AuthorizedContactRecord(displayName: "Alex Lee", emails: ["alex.one@acme.test"]),
                AuthorizedContactRecord(displayName: "Alex Lee", emails: ["alex.three@partner.test"]),
                AuthorizedContactRecord(displayName: "Jordan Kim", emails: ["jordan@acme.test"]),
                AuthorizedContactRecord(displayName: "Jordan Kim", emails: []),
            ]
        )
        let index = MeetingContactIndex(
            contactsReader: reader,
            selfFullNameProvider: { "Pranav Hari" }
        )

        let roster = await index.loadRosterSnapshot(meetingID: meetingID, store: store)

        let alexEntries = roster.filter { $0.displayName == "Alex Lee" }
        let alexEmails = Set(alexEntries.compactMap(\.email))
        #expect(alexEntries.count == 3)
        #expect(alexEmails == ["alex.one@acme.test", "alex.two@acme.test", "alex.three@partner.test"])

        let samEntries = roster.filter { $0.displayName == "Sam Patel" }
        let samIDs = Set(samEntries.compactMap(\.personID))
        #expect(samEntries.count == 2)
        #expect(samIDs.count == 2)

        // Single compatible email-less entry still merges cleanly with its email-bearing twin.
        let jordanEntries = roster.filter { $0.displayName == "Jordan Kim" }
        #expect(jordanEntries.count == 1)
        #expect(jordanEntries.first?.email == "jordan@acme.test")
    }

    // MARK: - MeetingSpeakerObservationCollector Tests

    @Test("pause and resume preserve active meeting clock continuity and increment epochID")
    func pauseResumeClockContinuityAndEpochIncrement() async {
        let clock = FakeClock()
        let box = CGRect(x: 0.1, y: 0.15, width: 0.25, height: 0.08)
        let frameIndex = OSAllocatedUnfairLock(initialState: 0)

        let collector = MeetingSpeakerObservationCollector(
            captureWindowImage: { _ in
                let i = frameIndex.withLock { value -> Int in
                    value += 1
                    return value
                }
                // Vary background color so fingerprint changes between captures.
                let shade = UInt8((i * 50) % 220)
                return makeCollectorTestImage(background: (shade, shade, shade), highlightBox: box)
            },
            recognizeText: { _, _ in
                [OCRTextObservation(text: "Alice Chen", normalizedBox: box, confidence: 0.95)]
            },
            hasScreenPermission: { true },
            thermalStateProvider: { .nominal },
            contentPrivacyPermits: { true },
            nowProvider: { clock.now() }
        )

        await collector.start(candidate: makeZoomCandidate(), useCoreAudioTap: true, startBackgroundLoop: false)

        clock.advance(by: 2.0)
        #expect(await collector.pollOnce() == true)

        // Pause at t=5s and stay paused for 60 wall-clock seconds.
        clock.advance(by: 3.0)
        await collector.pause()
        clock.advance(by: 60.0)
        collector.noteRemoteSpeechActivity()
        #expect(await collector.pollOnce() == false)

        // Resume at t=65s; 3 active seconds later offset should be 5 + 3 = 8s with epochID = 1.
        await collector.resume()
        clock.advance(by: 3.0)
        collector.noteRemoteSpeechActivity()
        #expect(await collector.pollOnce() == true)

        let drained = await collector.stopAndDrain()
        #expect(drained.count == 2)
        #expect(abs(drained[0].meetingOffsetSeconds - 2.0) < 0.001)
        #expect(drained[0].epochID == 0)
        #expect(abs(drained[1].meetingOffsetSeconds - 8.0) < 0.001)
        #expect(drained[1].epochID == 1)
        #expect(drained[1].nameplates.first?.text == "Alice Chen")
        #expect(drained[1].nameplates.first?.hasActiveSpeakerHighlight == false)
        #expect(await collector.currentFrames().isEmpty)
    }

    @Test("hard frame cap evicts oldest frames in FIFO order and bounds default cap at 300")
    func frameCapEvictsNonHighlightedFirst() async {
        let clock = FakeClock()
        let box = CGRect(x: 0.1, y: 0.15, width: 0.25, height: 0.08)
        let counter = OSAllocatedUnfairLock(initialState: 0)

        let collector = MeetingSpeakerObservationCollector(
            captureWindowImage: { _ in
                let step = counter.withLock { value -> Int in
                    value += 1
                    return value
                }
                let shade = UInt8((step * 37) % 240)
                return makeCollectorTestImage(
                    background: (shade, shade, shade),
                    highlightBox: nil
                )
            },
            recognizeText: { _, _ in
                let step = counter.withLock { $0 }
                return [OCRTextObservation(text: "Speaker \(step)", normalizedBox: box, confidence: 0.9)]
            },
            hasScreenPermission: { true },
            thermalStateProvider: { .nominal },
            contentPrivacyPermits: { true },
            nowProvider: { clock.now() },
            maxFrames: 4
        )

        await collector.start(candidate: makeZoomCandidate(), useCoreAudioTap: true, startBackgroundLoop: false)

        for _ in 0..<6 {
            clock.advance(by: 2.0)
            collector.noteRemoteSpeechActivity()
            _ = await collector.pollOnce()
        }

        let frames = await collector.stopAndDrain()
        #expect(frames.count == 4)
        let names = frames.compactMap { $0.nameplates.first?.text }
        #expect(names == ["Speaker 3", "Speaker 4", "Speaker 5", "Speaker 6"])
        #expect(MeetingSpeakerObservationCollector.defaultMaxFrames == 300)
    }

    @Test("strict 1-in-flight guard drops overlapping poll requests while a capture is running")
    func oneInFlightBackpressure() async {
        struct BackpressureSyncState {
            var hasEntered: Bool = false
            var waiter: CheckedContinuation<Void, Never>?
            var releaseGate: CheckedContinuation<Void, Never>?
        }

        let clock = FakeClock()
        let box = CGRect(x: 0.1, y: 0.15, width: 0.25, height: 0.08)
        let captureCount = OSAllocatedUnfairLock(initialState: 0)
        let syncState = OSAllocatedUnfairLock(initialState: BackpressureSyncState())

        let collector = MeetingSpeakerObservationCollector(
            captureWindowImage: { _ in
                let callIndex = captureCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                // Only suspend on the first call so an unexpected overlapping second call returns
                // immediately and fails the #expect checks instead of deadlocking the test.
                if callIndex == 1 {
                    await withCheckedContinuation { continuation in
                        let waiterToResume = syncState.withLock { state -> CheckedContinuation<Void, Never>? in
                            state.hasEntered = true
                            state.releaseGate = continuation
                            let pending = state.waiter
                            state.waiter = nil
                            return pending
                        }
                        waiterToResume?.resume()
                    }
                }
                return makeCollectorTestImage(background: (30, 30, 30), highlightBox: box)
            },
            recognizeText: { _, _ in
                [OCRTextObservation(text: "Alice Chen", normalizedBox: box, confidence: 0.95)]
            },
            hasScreenPermission: { true },
            thermalStateProvider: { .nominal },
            contentPrivacyPermits: { true },
            nowProvider: { clock.now() }
        )

        await collector.start(candidate: makeZoomCandidate(), useCoreAudioTap: true, startBackgroundLoop: false)
        collector.noteRemoteSpeechActivity()

        let enteredCapture = Task {
            await withCheckedContinuation { continuation in
                let shouldResumeImmediately = syncState.withLock { state -> Bool in
                    if state.hasEntered {
                        return true
                    }
                    state.waiter = continuation
                    return false
                }
                if shouldResumeImmediately {
                    continuation.resume()
                }
            }
        }

        let firstPoll = Task { await collector.pollOnce() }
        await enteredCapture.value

        // Trigger overlapping poll while first capture is suspended inside captureWindowImage.
        let secondResult = await collector.pollOnce()
        #expect(secondResult == false)
        #expect(captureCount.withLock { $0 } == 1)

        // Release first capture and confirm it completes cleanly.
        let gateToResume = syncState.withLock { state -> CheckedContinuation<Void, Never>? in
            let pending = state.releaseGate
            state.releaseGate = nil
            return pending
        }
        gateToResume?.resume()

        let firstResult = await firstPoll.value
        #expect(firstResult == true)
        #expect(captureCount.withLock { $0 } == 1)
    }

    @Test("respects useCoreAudioTap, permission, privacy, thermal throttling, initial-window, and fingerprint skip")
    func guardrailsAndFingerprintSkip() async {
        let clock = FakeClock()
        let box = CGRect(x: 0.1, y: 0.15, width: 0.25, height: 0.08)
        let thermal = OSAllocatedUnfairLock<ProcessInfo.ThermalState>(initialState: .nominal)
        let permitted = OSAllocatedUnfairLock(initialState: true)
        let privacyOK = OSAllocatedUnfairLock(initialState: true)
        let ocrCalls = OSAllocatedUnfairLock(initialState: 0)
        let observedLevels = OSAllocatedUnfairLock<[VNRequestTextRecognitionLevel]>(initialState: [])
        let imageShade = OSAllocatedUnfairLock<UInt8>(initialState: 30)

        let collector = MeetingSpeakerObservationCollector(
            captureWindowImage: { _ in
                let s = imageShade.withLock { $0 }
                return makeCollectorTestImage(background: (s, s, s), highlightBox: box)
            },
            recognizeText: { _, level in
                ocrCalls.withLock { $0 += 1 }
                observedLevels.withLock { $0.append(level) }
                return [OCRTextObservation(text: "Alice Chen", normalizedBox: box, confidence: 0.96)]
            },
            hasScreenPermission: { permitted.withLock { $0 } },
            thermalStateProvider: { thermal.withLock { $0 } },
            contentPrivacyPermits: { privacyOK.withLock { $0 } },
            nowProvider: { clock.now() }
        )

        // 1. Legacy SCStream fallback (useCoreAudioTap == false) never captures.
        await collector.start(candidate: makeZoomCandidate(), useCoreAudioTap: false, startBackgroundLoop: false)
        #expect(await collector.pollOnce() == false)
        #expect(ocrCalls.withLock { $0 } == 0)

        // 2. CoreAudio tap active: initial 2 captures within first 10s work even before remote speech.
        await collector.start(candidate: makeZoomCandidate(), useCoreAudioTap: true, startBackgroundLoop: false)
        clock.advance(by: 1.0)
        #expect(await collector.pollOnce() == true)
        #expect(ocrCalls.withLock { $0 } == 1)
        #expect(observedLevels.withLock { $0.last } == .accurate)

        // 3. Unchanged image skips OCR and does not emit without remote speech.
        clock.advance(by: 2.0)
        #expect(await collector.pollOnce() == false)
        #expect(ocrCalls.withLock { $0 } == 1)

        // 4. After 2 initial captures and no remote speech, polling stays idle.
        imageShade.withLock { $0 = 140 }
        clock.advance(by: 2.0)
        #expect(await collector.pollOnce() == false)
        #expect(ocrCalls.withLock { $0 } == 1)

        // 5. Thermal .serious / .critical, privacy disabled, or missing screen permission block capture.
        collector.noteRemoteSpeechActivity()
        thermal.withLock { $0 = .serious }
        #expect(await collector.pollOnce() == false)
        thermal.withLock { $0 = .critical }
        #expect(await collector.pollOnce() == false)
        thermal.withLock { $0 = .fair }
        permitted.withLock { $0 = false }
        #expect(await collector.pollOnce() == false)
        permitted.withLock { $0 = true }
        privacyOK.withLock { $0 = false }
        #expect(await collector.pollOnce() == false)
        privacyOK.withLock { $0 = true }

        // 6. Thermal .fair runs OCR using .fast recognition level.
        #expect(await collector.pollOnce() == true)
        #expect(ocrCalls.withLock { $0 } == 2)
        #expect(observedLevels.withLock { $0.last } == .fast)

        // 7. Identical frame during active remote speech skips OCR (ocrCalls stays 2)
        //    but carries forward continuity frame at the new offset.
        clock.advance(by: 3.0)
        collector.noteRemoteSpeechActivity()
        #expect(await collector.pollOnce() == true)
        #expect(ocrCalls.withLock { $0 } == 2)

        let frames = await collector.currentFrames()
        #expect(frames.count == 3)
        await collector.discard()
        #expect(await collector.currentFrames().isEmpty)
    }

    @Test("MeetingContactIndex classifies ocr: participants as ocr source rather than calendar")
    func ocrParticipantsClassifiedAsOcrSource() async throws {
        let dbURL = makeTemporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }
        let store = DictationStore(databaseURL: dbURL)
        try store.migrateIfNeeded()

        let now = Date(timeIntervalSince1970: 1_785_100_000)
        let meetingID = try store.insertMeeting(
            title: "Resumed Call",
            calendarEventID: nil,
            startTime: now,
            endTime: now.addingTimeInterval(600),
            rawTranscript: "",
            formattedNotes: "",
            micAudioPath: nil,
            systemAudioPath: nil
        )

        try store.attachCalendarMeetingParticipants(meetingID: meetingID, participants: [
            MeetingParticipantDraft(
                participantIdentifier: "calendar:alice@acme.com",
                displayName: "Alice Chen",
                emailAddress: "alice@acme.com"
            ),
        ])
        try store.attachDiscoveredMeetingParticipants(meetingID: meetingID, participants: [
            MeetingParticipantDraft(
                participantIdentifier: "ocr:name:dana-park",
                displayName: "Dana Park"
            ),
            MeetingParticipantDraft(
                participantIdentifier: "ocr:email:bob@acme.com",
                displayName: "Bob Smith",
                emailAddress: "bob@acme.com"
            ),
        ])

        let reader = FakeAuthorizedContactsReader(status: .denied, records: [])
        let index = MeetingContactIndex(contactsReader: reader, selfFullNameProvider: { "Pranav Hari" })
        let entries = await index.loadRosterSnapshot(meetingID: meetingID, store: store)

        let alice = try #require(entries.first(where: { $0.displayName == "Alice Chen" }))
        let dana = try #require(entries.first(where: { $0.displayName == "Dana Park" }))
        let bob = try #require(entries.first(where: { $0.displayName == "Bob Smith" }))

        #expect(alice.source == "calendar")
        #expect(dana.source == "ocr")
        #expect(bob.source == "ocr")

        let pipelineCandidates = MeetingSpeakerAttributionPipeline.rosterCandidates(from: entries)
        #expect(pipelineCandidates.first(where: { $0.displayName == "Alice Chen" })?.source == SpeakerRosterSource.calendar)
        #expect(pipelineCandidates.first(where: { $0.displayName == "Dana Park" })?.source == SpeakerRosterSource.ocrDiscovered)
        #expect(pipelineCandidates.first(where: { $0.displayName == "Bob Smith" })?.source == SpeakerRosterSource.ocrDiscovered)
    }

    @Test("window selection skips apps without a PID and still respects exclusions")
    func windowSelectionSkipsMissingPIDs() {
        let pid = MeetingSpeakerObservationCollector.resolveTopNonExcludedWindowPID(
            windows: [-1, 0, 10, 20, 30, 40].map(windowInfo),
            applications: [(-1, "a"), (-1, "b"), (0, "c"), (10, ""), (20, "excluded"), (30, "call"), (40, "other")],
            excludedBundleIDs: ["excluded"]
        )
        #expect(pid == 30)
    }

    @Test("conflicting owners of a positive PID cannot bypass window exclusions")
    func windowSelectionSkipsAmbiguousPIDs() {
        let apps: [(pid_t, String)] = [(10, "excluded"), (10, "other"), (20, "call")]
        for entries in [apps, Array(apps.reversed())] {
            let pid = MeetingSpeakerObservationCollector.resolveTopNonExcludedWindowPID(
                windows: [10, 20].map(windowInfo),
                applications: entries,
                excludedBundleIDs: ["excluded"]
            )
            #expect(pid == 20)
        }
    }

    private func windowInfo(_ pid: pid_t) -> [String: Any] {
        [
            kCGWindowLayer as String: 0,
            kCGWindowBounds as String: ["Width": 800.0, "Height": 600.0],
            kCGWindowOwnerPID as String: NSNumber(value: pid)
        ]
    }

    @Test("window selector picks browser Google Meet over idle WhatsApp when candidate is nil")
    func windowSelectorPicksBrowserCallOverIdleWhatsApp() {
        let windows = [
            SpeakerWindowDescriptor(
                windowID: 1,
                bundleID: "net.whatsapp.WhatsApp",
                processID: 100,
                title: "WhatsApp",
                frame: CGRect(x: 0, y: 0, width: 1400, height: 900),
                windowLayer: 0
            ),
            SpeakerWindowDescriptor(
                windowID: 2,
                bundleID: "com.google.Chrome",
                processID: 200,
                title: "Meet - abc-defg-hij - Google Chrome",
                frame: CGRect(x: 0, y: 0, width: 1280, height: 800),
                windowLayer: 0
            ),
        ]

        let selected = MeetingSpeakerObservationCollector.selectTargetWindowDescriptor(
            from: windows,
            candidate: nil,
            frontmostPID: 200,
            excludedBundleIDs: []
        )

        #expect(selected?.window.windowID == 2)
        #expect(selected?.inferredPlatform == .googleMeet)
    }

    @Test("window selector picks frontmost browser playback over idle WhatsApp and skips idle chat")
    func windowSelectorPicksFrontmostBrowserPlaybackOverIdleChat() {
        let windows = [
            SpeakerWindowDescriptor(
                windowID: 10,
                bundleID: "net.whatsapp.WhatsApp",
                processID: 100,
                title: "WhatsApp",
                frame: CGRect(x: 0, y: 0, width: 1400, height: 900),
                windowLayer: 0
            ),
            SpeakerWindowDescriptor(
                windowID: 11,
                bundleID: "com.google.Chrome",
                processID: 200,
                title: "Sample Zoom Meeting Recording - YouTube - Google Chrome",
                frame: CGRect(x: 0, y: 0, width: 1512, height: 900),
                windowLayer: 0
            ),
        ]

        let selected = MeetingSpeakerObservationCollector.selectTargetWindowDescriptor(
            from: windows,
            candidate: nil,
            frontmostPID: 200,
            excludedBundleIDs: []
        )
        #expect(selected?.window.windowID == 11)
        #expect(selected?.inferredPlatform == .zoom)

        // Generic browser video title without call-platform keywords is skipped by default
        // (allowGenericBrowserFallback == false) so silent initial polls never capture unrelated tabs.
        let genericBrowser = [
            SpeakerWindowDescriptor(
                windowID: 12,
                bundleID: "com.google.Chrome",
                processID: 200,
                title: "Team Sync Playback - YouTube - Google Chrome",
                frame: CGRect(x: 0, y: 0, width: 1512, height: 900),
                windowLayer: 0
            ),
            windows[0],
        ]
        let genericDisallowed = MeetingSpeakerObservationCollector.selectTargetWindowDescriptor(
            from: genericBrowser,
            candidate: nil,
            frontmostPID: 200,
            excludedBundleIDs: []
        )
        #expect(genericDisallowed == nil)

        // Once confirmed remote speech enables Tier 5, frontmost Chrome is selected with nil platform.
        let genericAllowed = MeetingSpeakerObservationCollector.selectTargetWindowDescriptor(
            from: genericBrowser,
            candidate: nil,
            frontmostPID: 200,
            excludedBundleIDs: [],
            allowGenericBrowserFallback: true
        )
        #expect(genericAllowed?.window.windowID == 12)
        #expect(genericAllowed?.inferredPlatform == nil)

        // Idle background WhatsApp/Slack alone without frontmost or Call/Huddle title is skipped.
        let idleOnly = [windows[0]]
        let idleSelected = MeetingSpeakerObservationCollector.selectTargetWindowDescriptor(
            from: idleOnly,
            candidate: nil,
            frontmostPID: 999,
            excludedBundleIDs: []
        )
        #expect(idleSelected == nil)
    }

    @Test("pollOnce gates Tier 5 generic browser fallback on confirmed remote speech rather than initial window")
    func pollOnceGatesGenericBrowserFallbackOnRemoteSpeech() async {
        let clock = FakeClock()
        let box = CGRect(x: 0.1, y: 0.15, width: 0.25, height: 0.08)
        let observedFallbackFlags = OSAllocatedUnfairLock<[Bool]>(initialState: [])

        let genericChromeWindow = SpeakerWindowDescriptor(
            windowID: 30,
            bundleID: "com.google.Chrome",
            processID: 200,
            title: "Quarterly Roadmap - Docs - Google Chrome",
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            windowLayer: 0
        )

        let collector = MeetingSpeakerObservationCollector(
            captureWindowPayload: { candidate, allowGenericBrowserFallback in
                observedFallbackFlags.withLock { $0.append(allowGenericBrowserFallback) }
                guard let selected = MeetingSpeakerObservationCollector.selectTargetWindowDescriptor(
                    from: [genericChromeWindow],
                    candidate: candidate,
                    frontmostPID: 200,
                    excludedBundleIDs: [],
                    allowGenericBrowserFallback: allowGenericBrowserFallback
                ) else {
                    return nil
                }
                return MeetingSpeakerObservationCollector.CapturedWindowPayload(
                    image: makeCollectorTestImage(background: (40, 40, 40), highlightBox: box),
                    platform: selected.inferredPlatform,
                    bundleID: selected.window.bundleID
                )
            },
            recognizeText: { _, _ in
                [OCRTextObservation(text: "Alice Chen", normalizedBox: box, confidence: 0.95)]
            },
            hasScreenPermission: { true },
            thermalStateProvider: { .nominal },
            contentPrivacyPermits: { true },
            nowProvider: { clock.now() }
        )

        await collector.start(candidate: nil, useCoreAudioTap: true, startBackgroundLoop: false)

        // Silent initial startup poll: inInitialWindow == true, recentRemoteSpeech == false -> Tier 5 blocked!
        clock.advance(by: 1.0)
        #expect(await collector.pollOnce() == false)
        #expect(observedFallbackFlags.withLock { $0 } == [false])

        // Once remote speech arrives, recentRemoteSpeech == true -> Tier 5 enabled and frame captured!
        clock.advance(by: 2.0)
        collector.noteRemoteSpeechActivity()
        #expect(await collector.pollOnce() == true)
        #expect(observedFallbackFlags.withLock { $0 } == [false, true])
    }

    @Test("window selector prefers dedicated Zoom desktop over browser and skips private browser windows")
    func windowSelectorPrefersZoomDesktopAndSkipsPrivateWindows() {
        let windows = [
            SpeakerWindowDescriptor(
                windowID: 20,
                bundleID: "com.google.Chrome",
                processID: 200,
                title: "Incognito - Meet - abc-defg-hij",
                frame: CGRect(x: 0, y: 0, width: 1280, height: 800),
                windowLayer: 0
            ),
            SpeakerWindowDescriptor(
                windowID: 21,
                bundleID: "us.zoom.xos",
                processID: 300,
                title: "Zoom Meeting",
                frame: CGRect(x: 0, y: 0, width: 1200, height: 750),
                windowLayer: 0
            ),
        ]

        let selected = MeetingSpeakerObservationCollector.selectTargetWindowDescriptor(
            from: windows,
            candidate: nil,
            frontmostPID: 200,
            excludedBundleIDs: []
        )
        #expect(selected?.window.windowID == 21)
        #expect(selected?.inferredPlatform == .zoom)
    }

    @Test("contacts enumeration errors are never cached, and cache refreshes on TTL, forceRefresh, and CNContactStoreDidChange")
    func contactsCacheRetriesErrorsAndRefreshesOnTTLForceAndNotification() async {
        let clock = FakeClock()
        let notificationCenter = NotificationCenter()
        let reader = FakeAuthorizedContactsReader(
            status: .authorized,
            records: [AuthorizedContactRecord(displayName: "Alice Chen", emails: ["alice@acme.test"])]
        )
        reader.setRemainingErrors(1)

        let index = MeetingContactIndex(
            contactsReader: reader,
            selfFullNameProvider: { "Pranav Hari" },
            cacheMaxAge: 300,
            nowProvider: { clock.now() },
            notificationCenter: notificationCenter
        )

        // 1. First load fails -> returns empty contacts without caching `[]`.
        let failedRoster = await index.loadRosterSnapshot(meetingID: nil, store: nil)
        #expect(failedRoster.isEmpty)
        #expect(reader.enumerateCalls == 1)

        // 2. Immediate next load retries because the error was not cached.
        let recoveredRoster = await index.loadRosterSnapshot(meetingID: nil, store: nil)
        #expect(recoveredRoster.map(\.displayName) == ["Alice Chen"])
        #expect(reader.enumerateCalls == 2)

        // 3. Within TTL, cache is reused.
        clock.advance(by: 120)
        _ = await index.loadRosterSnapshot(meetingID: nil, store: nil)
        #expect(reader.enumerateCalls == 2)

        // 4. CNContactStoreDidChange invalidates immediately.
        reader.setRecords([AuthorizedContactRecord(displayName: "Alice Renamed", emails: ["alice@acme.test"])])
        notificationCenter.post(name: .CNContactStoreDidChange, object: nil)
        let afterChange = await index.loadRosterSnapshot(meetingID: nil, store: nil)
        #expect(afterChange.map(\.displayName) == ["Alice Renamed"])
        #expect(reader.enumerateCalls == 3)

        // 5. forceRefreshContacts bypasses warm cache.
        reader.setRecords([AuthorizedContactRecord(displayName: "Bob Rivera", emails: ["bob@acme.test"])])
        let afterForce = await index.loadRosterSnapshot(
            meetingID: nil,
            store: nil,
            forceRefreshContacts: true
        )
        #expect(afterForce.map(\.displayName) == ["Bob Rivera"])
        #expect(reader.enumerateCalls == 4)

        // 6. Advancing past cacheMaxAge (300s) triggers TTL refresh.
        reader.setRecords([AuthorizedContactRecord(displayName: "Carol Diaz", emails: ["carol@acme.test"])])
        clock.advance(by: 301)
        let afterTTL = await index.loadRosterSnapshot(meetingID: nil, store: nil)
        #expect(afterTTL.map(\.displayName) == ["Carol Diaz"])
        #expect(reader.enumerateCalls == 5)
    }

    @Test("contacts revocation while enumeration is in flight clears cache and returns zero Apple Contacts")
    func contactsRevocationMidEnumerationClearsCacheAndReturnsEmpty() async {
        let reader = FakeAuthorizedContactsReader(
            status: .authorized,
            records: [
                AuthorizedContactRecord(displayName: "Alice Chen", emails: ["alice@acme.test"]),
                AuthorizedContactRecord(displayName: "Bob Smith", emails: ["bob@acme.test"]),
            ]
        )
        let index = MeetingContactIndex(
            contactsReader: reader,
            selfFullNameProvider: { "Pranav Hari" }
        )

        // Warm the cache first so we also prove mid-flight revocation clears any previously cached entries.
        let initialRoster = await index.loadRosterSnapshot(meetingID: nil, store: nil)
        #expect(initialRoster.count == 2)
        #expect(reader.enumerateCalls == 1)

        struct GateState {
            var started = false
            var waiter: CheckedContinuation<Void, Never>?
        }
        let gateState = OSAllocatedUnfairLock(initialState: GateState())
        let releaseSemaphore = DispatchSemaphore(value: 0)
        reader.setEnumerationHook(
            onStarted: {
                let waiter = gateState.withLock { state -> CheckedContinuation<Void, Never>? in
                    state.started = true
                    let pending = state.waiter
                    state.waiter = nil
                    return pending
                }
                waiter?.resume()
            },
            releaseGate: releaseSemaphore
        )

        let refreshTask = Task {
            await index.loadRosterSnapshot(
                meetingID: nil,
                store: nil,
                forceRefreshContacts: true
            )
        }

        // Wait until enumerateAuthorizedContacts is actively running in flight.
        await withCheckedContinuation { continuation in
            let alreadyStarted = gateState.withLock { state -> Bool in
                if state.started { return true }
                state.waiter = continuation
                return false
            }
            if alreadyStarted { continuation.resume() }
        }

        // Revoke Contacts authorization before enumeration returns.
        reader.setStatus(.denied)
        releaseSemaphore.signal()

        let revokedRoster = await refreshTask.value
        #expect(revokedRoster.isEmpty)
        #expect(reader.enumerateCalls == 2)

        // Re-authorizing later with new records must re-enumerate rather than serving stale pre-revocation cache.
        reader.setEnumerationHook(onStarted: nil, releaseGate: nil)
        reader.setRecords([AuthorizedContactRecord(displayName: "Dana Park", emails: ["dana@acme.test"])])
        reader.setStatus(.authorized)
        let postReauthRoster = await index.loadRosterSnapshot(meetingID: nil, store: nil)
        #expect(postReauthRoster.map(\.displayName) == ["Dana Park"])
        #expect(reader.enumerateCalls == 3)
    }

    @Test("collector respects initiallyPaused, monotonic pause/resume sequences, and authoritative audioOffsetProvider")
    func collectorOrderedPauseSequenceAndAudioOffsetAlignment() async {
        let clock = FakeClock()
        let audioOffset = OSAllocatedUnfairLock<TimeInterval>(initialState: 42.5)
        let box = CGRect(x: 0.1, y: 0.15, width: 0.25, height: 0.08)
        let frameIndex = OSAllocatedUnfairLock(initialState: 0)

        let collector = MeetingSpeakerObservationCollector(
            captureWindowImage: { _ in
                let i = frameIndex.withLock { value -> Int in
                    value += 1
                    return value
                }
                let shade = UInt8((i * 45) % 230)
                return makeCollectorTestImage(background: (shade, shade, shade), highlightBox: box)
            },
            recognizeText: { _, _ in
                [OCRTextObservation(text: "Alice Chen", normalizedBox: box, confidence: 0.95)]
            },
            hasScreenPermission: { true },
            thermalStateProvider: { .nominal },
            contentPrivacyPermits: { true },
            nowProvider: { clock.now() }
        )

        // 1. Pause-during-startup: initiallyPaused == true blocks captures until resumed.
        await collector.start(
            candidate: makeZoomCandidate(),
            useCoreAudioTap: true,
            initiallyPaused: true,
            startBackgroundLoop: false,
            audioOffsetProvider: { audioOffset.withLock { $0 } }
        )
        clock.advance(by: 1.0)
        #expect(await collector.pollOnce() == false)

        // Resume at sequence 1 -> frame uses authoritative audioOffset (42.5s), not wall clock (1.0s).
        await collector.resume(sequence: 1)
        #expect(await collector.pollOnce() == true)

        // 2. Reordered pause/resume: resume(sequence: 3) arrives BEFORE stale pause(sequence: 2).
        //    The stale pause(sequence: 2) MUST be ignored so the collector stays unpaused.
        await collector.resume(sequence: 3)
        await collector.pause(sequence: 2)
        clock.advance(by: 2.0)
        audioOffset.withLock { $0 = 47.25 }
        collector.noteRemoteSpeechActivity()
        #expect(await collector.pollOnce() == true)

        // 3. Opposite reorder: pause(sequence: 5) arrives BEFORE stale resume(sequence: 4).
        //    The stale resume(sequence: 4) MUST be ignored so the collector stays paused.
        await collector.pause(sequence: 5)
        await collector.resume(sequence: 4)
        clock.advance(by: 10.0)
        audioOffset.withLock { $0 = 47.25 }
        collector.noteRemoteSpeechActivity()
        #expect(await collector.pollOnce() == false)

        // 4. Higher-sequence resume(sequence: 6) unpauses and aligns to post-pause audio clock.
        await collector.resume(sequence: 6)
        clock.advance(by: 3.0)
        audioOffset.withLock { $0 = 51.0 }
        collector.noteRemoteSpeechActivity()
        #expect(await collector.pollOnce() == true)

        let frames = await collector.stopAndDrain()
        #expect(frames.count == 3)
        #expect(abs(frames[0].meetingOffsetSeconds - 42.5) < 0.001)
        #expect(frames[0].epochID == 1)
        #expect(abs(frames[1].meetingOffsetSeconds - 47.25) < 0.001)
        #expect(frames[1].epochID == 2)
        #expect(abs(frames[2].meetingOffsetSeconds - 51.0) < 0.001)
        #expect(frames[2].epochID == 3)

        // 5. Delayed pre-start pause(sequence: 1) arriving after start(initiallyPaused: false, initialTransitionSequence: 2)
        //    must be ignored so it cannot permanently pause the collector, whereas pause(sequence: 3) takes effect.
        await collector.start(
            candidate: makeZoomCandidate(),
            useCoreAudioTap: true,
            initiallyPaused: false,
            initialTransitionSequence: 2,
            startBackgroundLoop: false
        )
        await collector.pause(sequence: 1)
        clock.advance(by: 1.0)
        #expect(await collector.pollOnce() == true)

        await collector.pause(sequence: 3)
        clock.advance(by: 2.0)
        collector.noteRemoteSpeechActivity()
        #expect(await collector.pollOnce() == false)
        await collector.discard()
    }
}
