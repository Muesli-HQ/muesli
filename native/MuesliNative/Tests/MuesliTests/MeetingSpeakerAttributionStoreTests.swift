import Foundation
@testable import MuesliCore
import SQLite3
import Testing

@Suite("MeetingSpeakerAttributionStore")
struct MeetingSpeakerAttributionStoreTests {
    private func makeStore() throws -> (DictationStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-speaker-attr-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbURL = dir.appendingPathComponent("muesli.db")
        let store = DictationStore(databaseURL: dbURL)
        try store.migrateIfNeeded()
        return (store, dir)
    }

    private func insertTestMeeting(
        in store: DictationStore,
        transcript: String = "[00:00:05] Alice Chen: Hello team.\n[00:00:12] Speaker 2: Hi Alice, meeting at 10:30."
    ) throws -> Int64 {
        let now = Date(timeIntervalSince1970: 1_785_000_000)
        return try store.insertMeeting(
            title: "Design Review",
            calendarEventID: nil,
            startTime: now,
            endTime: now.addingTimeInterval(600),
            rawTranscript: transcript,
            formattedNotes: "",
            micAudioPath: nil,
            systemAudioPath: nil
        )
    }

    @Test("migration is idempotent and creates local-only meeting_speaker_attributions table")
    func migrationIdempotence() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Running migrateIfNeeded again must succeed without error.
        try store.migrateIfNeeded()

        let meetingID = try insertTestMeeting(in: store)
        #expect(try store.listMeetingSpeakerAttributions(meetingID: meetingID).isEmpty)
    }

    @Test("saves and lists speaker attributions with person_id FK and ON DELETE SET NULL")
    func saveListAndPersonForeignKey() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let meetingID = try insertTestMeeting(in: store)
        try store.attachMeetingParticipant(
            meetingID: meetingID,
            participant: MeetingParticipantDraft(
                participantIdentifier: "calendar:alice@example.com",
                displayName: "Alice Chen",
                emailAddress: "alice@example.com"
            )
        )
        let people = try store.searchMeetingPeople(query: "Alice")
        let personID = try #require(people.first?.personID)

        let attributions = [
            MeetingSpeakerAttribution(
                speakerKey: "1",
                displayName: "Alice Chen",
                source: .ocrActiveSpeaker,
                confidence: 0.92,
                personID: personID,
                rejectedNames: ["Wrong Name"]
            ),
            MeetingSpeakerAttribution(
                speakerKey: "2",
                displayName: "Bob Smith",
                source: .oneOnOneRoster,
                confidence: 0.90,
                personID: nil,
                rejectedNames: []
            ),
        ]
        try store.saveMeetingSpeakerAttributions(meetingID: meetingID, attributions: attributions)

        let loaded = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        #expect(loaded == attributions)

        // Hard-deleting meeting cascades attribution rows.
        var db: OpaquePointer?
        #expect(sqlite3_open(store.resolvedDatabaseURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, "PRAGMA foreign_keys = ON; DELETE FROM meetings WHERE id = \(meetingID);", nil, nil, nil) == SQLITE_OK)
        #expect(try store.listMeetingSpeakerAttributions(meetingID: meetingID).isEmpty)
    }

    @Test("renameMeetingSpeaker atomically marks manual, rewrites raw_transcript, updates search/sync_dirty, and invalidates suggestions")
    func renameMeetingSpeakerRoundTrip() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let initialTranscript = "[00:00:05] Alice Chen: Hello team.\n[00:00:12] Speaker 2: Let's meet at 10:30."
        let meetingID = try insertTestMeeting(in: store, transcript: initialTranscript)
        try store.saveMeetingSpeakerAttributions(meetingID: meetingID, attributions: [
            MeetingSpeakerAttribution(
                speakerKey: "1",
                displayName: "Alice Chen",
                source: .ocrActiveSpeaker,
                confidence: 0.85,
                rejectedNames: ["Alicia Chen"]
            ),
        ])

        // Seed a participant suggestion that should be invalidated when raw_transcript changes.
        let fingerprint = DictationStore.participantEvidenceFingerprint(transcript: initialTranscript, notes: "")
        try store.saveParticipantSuggestions(meetingID: meetingID, fingerprint: fingerprint, suggestions: [
            MeetingParticipantSuggestion(id: "Alice Chen", name: "Alice Chen", source: "transcript", excerpt: "Alice Chen: Hello team."),
        ])
        #expect(try store.participantSuggestions(meetingID: meetingID).count == 1)

        // Rename auto-attributed speaker "Alice Chen" -> "Alicia Chen"
        let rewritten1 = try store.renameMeetingSpeaker(
            meetingID: meetingID,
            currentLabel: "Alice Chen",
            newLabel: "Alicia Chen"
        )
        #expect(rewritten1 == "[00:00:05] Alicia Chen: Hello team.\n[00:00:12] Speaker 2: Let's meet at 10:30.")
        #expect(try store.meeting(id: meetingID)?.rawTranscript == rewritten1)

        let attrs1 = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        #expect(attrs1.count == 1)
        #expect(attrs1[0].speakerKey == "1")
        #expect(attrs1[0].displayName == "Alicia Chen")
        #expect(attrs1[0].source == .manual)
        #expect(attrs1[0].confidence == 1.0)
        // Explicitly choosing a previously rejected name clears it from rejectedNames.
        #expect(attrs1[0].rejectedNames.isEmpty)

        // Trigger must have invalidated stale participant suggestions.
        #expect(try store.participantSuggestions(meetingID: meetingID).isEmpty)

        // Rename an unattributed speaker "Speaker 2" -> "Bob Smith"
        let rewritten2 = try store.renameMeetingSpeaker(
            meetingID: meetingID,
            currentLabel: "Speaker 2",
            newLabel: "Bob Smith"
        )
        #expect(rewritten2 == "[00:00:05] Alicia Chen: Hello team.\n[00:00:12] Bob Smith: Let's meet at 10:30.")

        // Empty rename throws invalidSpeakerLabel without mutating transcript.
        #expect(throws: DictationStoreError.self) {
            try store.renameMeetingSpeaker(meetingID: meetingID, currentLabel: "Bob Smith", newLabel: "   ")
        }
        #expect(try store.meeting(id: meetingID)?.rawTranscript == rewritten2)

        // SyncTextRecord carries only the rewritten transcript text, never local attribution metadata.
        let dirtySyncRecords = try store.textRecordsNeedingSync(limit: 10)
        let meetingSync = try #require(dirtySyncRecords.first { $0.kind == .meeting })
        #expect(meetingSync.text == rewritten2)
    }

    @Test("rejectMeetingSpeakerAttribution remembers rejected name, reverts transcript, and blocks future auto re-attribution")
    func rejectMeetingSpeakerAttributionRoundTrip() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let meetingID = try insertTestMeeting(
            in: store,
            transcript: "[00:00:05] Alice Chen: Hello team.\n[00:00:12] Speaker 2: Thanks."
        )
        try store.saveMeetingSpeakerAttributions(meetingID: meetingID, attributions: [
            MeetingSpeakerAttribution(
                speakerKey: "1",
                displayName: "Alice Chen",
                source: .ocrActiveSpeaker,
                confidence: 0.88
            ),
        ])

        let reverted = try store.rejectMeetingSpeakerAttribution(
            meetingID: meetingID,
            currentLabel: "Alice Chen",
            fallbackLabel: "Speaker 1"
        )
        #expect(reverted == "[00:00:05] Speaker 1: Hello team.\n[00:00:12] Speaker 2: Thanks.")
        #expect(try store.meeting(id: meetingID)?.rawTranscript == reverted)

        let attrs = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        #expect(attrs.count == 1)
        #expect(attrs[0].speakerKey == "1")
        #expect(attrs[0].displayName == "Speaker 1")
        #expect(attrs[0].rejectedNames == ["Alice Chen"])
        #expect(attrs[0].personID == nil)

        // Passing persisted rejected attribution back into resolver prevents re-applying "Alice Chen".
        let reResolved = SpeakerNameResolver.resolveSpeakers(
            segments: [SpeakerDiarizationInterval(speakerId: "1", startTimeSeconds: 0, endTimeSeconds: 10)],
            observations: [
                SpeakerVisualObservation(meetingOffsetSeconds: 2, visibleNames: ["Alice Chen"], activeSpeakerName: "Alice Chen"),
                SpeakerVisualObservation(meetingOffsetSeconds: 6, visibleNames: ["Alice Chen"], activeSpeakerName: "Alice Chen"),
            ],
            roster: [SpeakerRosterCandidate(displayName: "Alice Chen", source: .calendar)],
            existingAttributions: attrs
        )
        #expect(reResolved["1"]?.displayName == "Speaker 1")
    }

    @Test("soft delete and clearMeetings remove local speaker attributions")
    func softDeleteAndClearMeetingsCleanup() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let id1 = try insertTestMeeting(in: store)
        let id2 = try insertTestMeeting(in: store)
        try store.saveMeetingSpeakerAttributions(meetingID: id1, attributions: [
            MeetingSpeakerAttribution(speakerKey: "1", displayName: "Alice Chen", source: .ocrActiveSpeaker, confidence: 0.9),
        ])
        try store.saveMeetingSpeakerAttributions(meetingID: id2, attributions: [
            MeetingSpeakerAttribution(speakerKey: "1", displayName: "Bob Smith", source: .oneOnOneRoster, confidence: 0.9),
        ])

        try store.deleteMeeting(id: id1)
        #expect(try store.listMeetingSpeakerAttributions(meetingID: id1).isEmpty)
        #expect(try store.listMeetingSpeakerAttributions(meetingID: id2).count == 1)

        try store.clearMeetings()
        #expect(try store.listMeetingSpeakerAttributions(meetingID: id2).isEmpty)
    }

    @Test("renameMeetingSpeaker clears stale personID when renaming to a different unlinked person")
    func renameMeetingSpeakerClearsStalePersonID() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let meetingID = try insertTestMeeting(in: store)
        try store.attachMeetingParticipant(
            meetingID: meetingID,
            participant: MeetingParticipantDraft(
                participantIdentifier: "calendar:alice@example.com",
                displayName: "Alice Chen",
                emailAddress: "alice@example.com"
            )
        )
        try store.attachMeetingParticipant(
            meetingID: meetingID,
            participant: MeetingParticipantDraft(
                participantIdentifier: "calendar:bob@example.com",
                displayName: "Bob Smith",
                emailAddress: "bob@example.com"
            )
        )
        let people = try store.searchMeetingPeople(query: "")
        let alicePersonID = try #require(people.first(where: { $0.displayName == "Alice Chen" })?.personID)
        let bobPersonID = try #require(people.first(where: { $0.displayName == "Bob Smith" })?.personID)

        try store.saveMeetingSpeakerAttributions(meetingID: meetingID, attributions: [
            MeetingSpeakerAttribution(
                speakerKey: "1",
                displayName: "Alice Chen",
                source: .ocrActiveSpeaker,
                confidence: 0.92,
                personID: alicePersonID
            ),
        ])

        // Re-confirming the same name with nil personID preserves Alice's personID.
        _ = try store.renameMeetingSpeaker(
            meetingID: meetingID,
            currentLabel: "Alice Chen",
            newLabel: "Alice Chen",
            speakerKey: "1",
            personID: nil
        )
        let afterConfirm = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        #expect(afterConfirm.first(where: { $0.speakerKey == "1" })?.personID == alicePersonID)

        // Renaming to a different unlinked guest must clear the stale Alice personID.
        _ = try store.renameMeetingSpeaker(
            meetingID: meetingID,
            currentLabel: "Alice Chen",
            newLabel: "Charlie Park",
            speakerKey: "1",
            personID: nil
        )
        let afterUnlinkedRename = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        let charlie = try #require(afterUnlinkedRename.first(where: { $0.speakerKey == "1" }))
        #expect(charlie.displayName == "Charlie Park")
        #expect(charlie.source == .manual)
        #expect(charlie.personID == nil)

        // Renaming to a linked person attaches the new personID.
        _ = try store.renameMeetingSpeaker(
            meetingID: meetingID,
            currentLabel: "Charlie Park",
            newLabel: "Bob Smith",
            speakerKey: "1",
            personID: bobPersonID
        )
        let afterLinkedRename = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        let bob = try #require(afterLinkedRename.first(where: { $0.speakerKey == "1" }))
        #expect(bob.displayName == "Bob Smith")
        #expect(bob.personID == bobPersonID)
    }

    @Test("deleteMeetingPerson removes rolodex, FTS, manual links, merge history, clears attribution personID, and suppresses calendar rows")
    func deleteMeetingPersonCleansAllLocalTablesAndPreservesCalendarSuppression() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let meetingID = try insertTestMeeting(in: store)
        try store.attachCalendarMeetingParticipants(meetingID: meetingID, participants: [
            MeetingParticipantDraft(
                participantIdentifier: "calendar:alice@example.com",
                displayName: "Alice Chen",
                emailAddress: "alice@example.com"
            ),
        ])
        try store.attachMeetingParticipant(
            meetingID: meetingID,
            participant: MeetingParticipantDraft(
                participantIdentifier: "manual:alice-dup",
                displayName: "Alice C.",
                emailAddress: "alice@example.com"
            )
        )
        try store.attachDiscoveredMeetingParticipants(meetingID: meetingID, participants: [
            MeetingParticipantDraft(
                participantIdentifier: "ocr:name:bob-smith",
                displayName: "Bob Smith"
            ),
        ])

        let peopleBefore = try store.searchMeetingPeople(query: "")
        let aliceID = try #require(peopleBefore.first(where: { $0.displayName == "Alice Chen" })?.personID)
        let aliceDupID = try #require(peopleBefore.first(where: { $0.displayName == "Alice C." })?.personID)
        let bobID = try #require(peopleBefore.first(where: { $0.displayName == "Bob Smith" })?.personID)

        // Merge duplicate Alice C. into Alice Chen to ensure merge journal cleanup works cleanly on delete.
        try store.mergeMeetingPeople(targetID: aliceID, sourceID: aliceDupID)
        #expect(try store.meetingPeopleMergeHistory().count == 1)

        try store.saveMeetingSpeakerAttributions(meetingID: meetingID, attributions: [
            MeetingSpeakerAttribution(
                speakerKey: "Speaker 1",
                displayName: "Alice Chen",
                source: .llmSummarizer,
                confidence: 0.95,
                personID: aliceID
            ),
        ])

        // Deleting Alice removes her from People/FTS, clears merge history, clears attribution personID,
        // removes her manual participant rows, suppresses her calendar row, and leaves Bob intact.
        let didDelete = try store.deleteMeetingPerson(id: aliceID)
        #expect(didDelete == true)
        #expect(try store.deleteMeetingPerson(id: aliceID) == false)

        #expect(try store.searchMeetingPeople(query: "Alice").isEmpty)
        let remainingPeople = try store.searchMeetingPeople(query: "")
        #expect(remainingPeople.filter { $0.personID == aliceID }.isEmpty)
        #expect(remainingPeople.contains(where: { $0.personID == bobID }))
        #expect(try store.meetingPeopleMergeHistory().isEmpty)
        #expect(try store.listMeetingParticipants(meetingID: meetingID).map(\.displayName) == ["Bob Smith"])

        // Re-running calendar sync must keep Alice suppressed rather than resurrecting her.
        try store.attachCalendarMeetingParticipants(meetingID: meetingID, participants: [
            MeetingParticipantDraft(
                participantIdentifier: "calendar:alice@example.com",
                displayName: "Alice Chen",
                emailAddress: "alice@example.com"
            ),
        ])
        #expect(try store.listMeetingParticipants(meetingID: meetingID).map(\.displayName) == ["Bob Smith"])

        // Speaker attribution row remains intact (transcript unaffected) with personID cleared to nil.
        let attrsAfter = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        #expect(attrsAfter.count == 1)
        #expect(attrsAfter[0].displayName == "Alice Chen")
        #expect(attrsAfter[0].personID == nil)
    }

    @Test("applyAutomaticSpeakerAttribution commits atomically when transcript matches and aborts on stale transcript or deleted meeting")
    func applyAutomaticSpeakerAttributionCAS() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let initialTranscript = "[00:00:05] Speaker 1: Hello team.\n[00:00:12] Speaker 2: Ready to begin."
        let meetingID = try insertTestMeeting(in: store, transcript: initialTranscript)

        let fingerprint = DictationStore.participantEvidenceFingerprint(transcript: initialTranscript, notes: "")
        try store.saveParticipantSuggestions(meetingID: meetingID, fingerprint: fingerprint, suggestions: [
            MeetingParticipantSuggestion(id: "s1", name: "Speaker 1", source: "transcript", excerpt: "Speaker 1: Hello team."),
        ])

        let updatedTranscript = "[00:00:05] Alice Chen: Hello team.\n[00:00:12] Speaker 2: Ready to begin."
        let llmAttributions = [
            MeetingSpeakerAttribution(
                speakerKey: "Speaker 1",
                displayName: "Alice Chen",
                source: .llmSummarizer,
                confidence: 0.91
            ),
        ]

        // Matching expectedRawTranscript commits both attributions and transcript rewrite atomically.
        let applied = try store.applyAutomaticSpeakerAttribution(
            meetingID: meetingID,
            expectedRawTranscript: initialTranscript,
            updatedRawTranscript: updatedTranscript,
            attributions: llmAttributions
        )
        #expect(applied == true)
        #expect(try store.meeting(id: meetingID)?.rawTranscript == updatedTranscript)
        #expect(try store.listMeetingSpeakerAttributions(meetingID: meetingID) == llmAttributions)
        #expect(try store.participantSuggestions(meetingID: meetingID).isEmpty)

        // Concurrent user rename changes raw_transcript; a late automatic attribution with stale expectedRawTranscript must abort without writing.
        let userRenamed = try store.renameMeetingSpeaker(
            meetingID: meetingID,
            currentLabel: "Speaker 2",
            newLabel: "Bob Smith"
        )
        let staleApplied = try store.applyAutomaticSpeakerAttribution(
            meetingID: meetingID,
            expectedRawTranscript: updatedTranscript,
            updatedRawTranscript: "[00:00:05] Alice Chen: Hello team.\n[00:00:12] Wrong Guest: Ready to begin.",
            attributions: [
                MeetingSpeakerAttribution(
                    speakerKey: "Speaker 2",
                    displayName: "Wrong Guest",
                    source: .llmSummarizer,
                    confidence: 0.70
                ),
            ]
        )
        #expect(staleApplied == false)
        #expect(try store.meeting(id: meetingID)?.rawTranscript == userRenamed)
        let attrsAfterAbort = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        #expect(attrsAfterAbort.first(where: { $0.speakerKey == "Speaker 2" })?.displayName == "Bob Smith")
        #expect(attrsAfterAbort.first(where: { $0.speakerKey == "Speaker 2" })?.source == .manual)

        // Metadata-only update (no transcript diff) still succeeds when expectedRawTranscript matches.
        let metadataOnly = try store.applyAutomaticSpeakerAttribution(
            meetingID: meetingID,
            expectedRawTranscript: userRenamed,
            updatedRawTranscript: userRenamed,
            attributions: [
                MeetingSpeakerAttribution(
                    speakerKey: "3",
                    displayName: "Carol Wu",
                    source: .ocrActiveSpeaker,
                    confidence: 0.88
                ),
            ]
        )
        #expect(metadataOnly == true)
        #expect(try store.listMeetingSpeakerAttributions(meetingID: meetingID).contains(where: { $0.speakerKey == "3" && $0.displayName == "Carol Wu" }))

        // Soft-deleted meeting must reject automatic attribution cleanly with false and no writes.
        try store.deleteMeeting(id: meetingID)
        let deletedApplied = try store.applyAutomaticSpeakerAttribution(
            meetingID: meetingID,
            expectedRawTranscript: userRenamed,
            updatedRawTranscript: userRenamed,
            attributions: [
                MeetingSpeakerAttribution(
                    speakerKey: "4",
                    displayName: "Dan Lee",
                    source: .llmSummarizer,
                    confidence: 0.80
                ),
            ]
        )
        #expect(deletedApplied == false)
        #expect(try store.listMeetingSpeakerAttributions(meetingID: meetingID).isEmpty)
    }

    @Test("deleted meeting write guards prevent writing speaker attributions or discovered participants to soft-deleted meetings")
    func deletedMeetingWriteGuards() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let meetingID = try insertTestMeeting(in: store)
        try store.deleteMeeting(id: meetingID)

        // saveMeetingSpeakerAttributions returns cleanly without inserting rows.
        try store.saveMeetingSpeakerAttributions(meetingID: meetingID, attributions: [
            MeetingSpeakerAttribution(speakerKey: "1", displayName: "Ghost Speaker", source: .ocrActiveSpeaker, confidence: 0.9),
        ])
        #expect(try store.listMeetingSpeakerAttributions(meetingID: meetingID).isEmpty)

        // attachDiscoveredMeetingParticipants returns 0 without inserting participant or orphan people rows.
        let attachedCount = try store.attachDiscoveredMeetingParticipants(meetingID: meetingID, participants: [
            MeetingParticipantDraft(
                participantIdentifier: "ocr:name:ghost-speaker",
                displayName: "Ghost Speaker"
            ),
        ])
        #expect(attachedCount == 0)
        #expect(try store.listMeetingParticipants(meetingID: meetingID).isEmpty)
        #expect(try store.searchMeetingPeople(query: "Ghost").isEmpty)

        // renameMeetingSpeaker and rejectMeetingSpeakerAttribution throw meetingNotFound.
        #expect(throws: DictationStoreError.self) {
            try store.renameMeetingSpeaker(meetingID: meetingID, currentLabel: "Alice Chen", newLabel: "Alicia Chen")
        }
        #expect(throws: DictationStoreError.self) {
            try store.rejectMeetingSpeakerAttribution(meetingID: meetingID, currentLabel: "Alice Chen", fallbackLabel: "Speaker 1")
        }
    }

    @Test("renameMeetingSpeaker rejects collisions with existing transcript or attribution speakers and updates stale matching rows")
    func renameMeetingSpeakerPreventsCollisionsAndCleansStaleRows() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let initialTranscript = """
        [00:00:05] Alice Chen: Hello team.
        [00:00:12] Speaker 2: Sounds good.
        [00:00:20] Alice Chen: Let's continue.
        """
        let meetingID = try insertTestMeeting(in: store, transcript: initialTranscript)

        // Two split clusters attributed to "Alice Chen", plus a separate attribution row for "Bob Smith" (not yet in transcript).
        try store.saveMeetingSpeakerAttributions(meetingID: meetingID, attributions: [
            MeetingSpeakerAttribution(speakerKey: "1", displayName: "Alice Chen", source: .ocrActiveSpeaker, confidence: 0.9),
            MeetingSpeakerAttribution(speakerKey: "3", displayName: "Alice Chen", source: .ocrActiveSpeaker, confidence: 0.85),
            MeetingSpeakerAttribution(speakerKey: "4", displayName: "Bob Smith", source: .ocrActiveSpeaker, confidence: 0.80),
        ])

        // Renaming "Speaker 2" to "Alice Chen" (or case/diacritic variant) collides with another transcript speaker.
        do {
            _ = try store.renameMeetingSpeaker(meetingID: meetingID, currentLabel: "Speaker 2", newLabel: "álice chen")
            Issue.record("Expected speakerLabelCollision error")
        } catch let error as DictationStoreError {
            guard case .speakerLabelCollision = error else {
                Issue.record("Expected speakerLabelCollision, got \(error)")
                return
            }
            #expect(error.localizedDescription == "That speaker name is already used by another speaker in this transcript.")
        }
        #expect(try store.meeting(id: meetingID)?.rawTranscript == initialTranscript)

        // Renaming "Speaker 2" to "Bob Smith" collides with another attribution row (speakerKey "4").
        do {
            _ = try store.renameMeetingSpeaker(meetingID: meetingID, currentLabel: "Speaker 2", newLabel: "bob smith")
            Issue.record("Expected speakerLabelCollision error")
        } catch let error as DictationStoreError {
            guard case .speakerLabelCollision = error else {
                Issue.record("Expected speakerLabelCollision, got \(error)")
                return
            }
        }
        #expect(try store.meeting(id: meetingID)?.rawTranscript == initialTranscript)

        // Renaming "Alice Chen" -> "Alicia Chen" with explicit speakerKey "1" must update BOTH cluster "1" and stale cluster "3".
        let renamed = try store.renameMeetingSpeaker(
            meetingID: meetingID,
            currentLabel: "Alice Chen",
            newLabel: "Alicia Chen",
            speakerKey: "1"
        )
        #expect(!renamed.contains("Alice Chen:"))
        #expect(renamed.contains("[00:00:05] Alicia Chen: Hello team."))
        #expect(renamed.contains("[00:00:20] Alicia Chen: Let's continue."))
        let attrsAfterRename = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        #expect(attrsAfterRename.first(where: { $0.speakerKey == "1" })?.displayName == "Alicia Chen")
        #expect(attrsAfterRename.first(where: { $0.speakerKey == "3" })?.displayName == "Alicia Chen")
        #expect(attrsAfterRename.filter { $0.displayName == "Alice Chen" }.isEmpty)

        // Because stale cluster "3" was updated, "Alice Chen" is now free for another speaker.
        let reused = try store.renameMeetingSpeaker(
            meetingID: meetingID,
            currentLabel: "Speaker 2",
            newLabel: "Alice Chen"
        )
        #expect(reused.contains("[00:00:12] Alice Chen: Sounds good."))

        // Untimestamped transcript rename and collision guard also work end-to-end.
        let untimestampedID = try insertTestMeeting(
            in: store,
            transcript: "Speaker 1: Hello.\nSpeaker 2: Hi there."
        )
        let untimestampedRenamed = try store.renameMeetingSpeaker(
            meetingID: untimestampedID,
            currentLabel: "Speaker 1",
            newLabel: "Priya Nair"
        )
        #expect(untimestampedRenamed == "Priya Nair: Hello.\nSpeaker 2: Hi there.")
        do {
            _ = try store.renameMeetingSpeaker(
                meetingID: untimestampedID,
                currentLabel: "Speaker 2",
                newLabel: "Priya Nair"
            )
            Issue.record("Expected speakerLabelCollision error on untimestamped transcript")
        } catch let error as DictationStoreError {
            guard case .speakerLabelCollision = error else {
                Issue.record("Expected speakerLabelCollision, got \(error)")
                return
            }
        }
    }

    @Test("applyAutomaticSpeakerAttribution aborts cleanly when any incoming automatic attribution conflicts with a manual attribution")
    func applyAutomaticSpeakerAttributionAbortsOnManualConflict() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let initialTranscript = """
        [00:00:05] Speaker 1: Welcome everyone.
        [00:00:12] Speaker 2: Glad to be here.
        """
        let meetingID = try insertTestMeeting(in: store, transcript: initialTranscript)

        // User manually confirms "Speaker 1" without changing raw_transcript while LLM is running.
        let confirmedTranscript = try store.renameMeetingSpeaker(
            meetingID: meetingID,
            currentLabel: "Speaker 1",
            newLabel: "Speaker 1"
        )
        #expect(confirmedTranscript == initialTranscript)

        let attemptedTranscript = """
        [00:00:05] Alice Chen: Welcome everyone.
        [00:00:12] Bob Smith: Glad to be here.
        """
        let conflicted = try store.applyAutomaticSpeakerAttribution(
            meetingID: meetingID,
            expectedRawTranscript: initialTranscript,
            updatedRawTranscript: attemptedTranscript,
            attributions: [
                MeetingSpeakerAttribution(
                    speakerKey: "Speaker 1",
                    displayName: "Alice Chen",
                    source: .llmSummarizer,
                    confidence: 0.95
                ),
                MeetingSpeakerAttribution(
                    speakerKey: "Speaker 2",
                    displayName: "Bob Smith",
                    source: .llmSummarizer,
                    confidence: 0.95
                ),
            ]
        )
        #expect(conflicted == false)
        // Zero writes to raw_transcript or meeting_speaker_attributions so transcript and rows never disagree.
        #expect(try store.meeting(id: meetingID)?.rawTranscript == initialTranscript)
        let attrsAfterConflict = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        #expect(attrsAfterConflict.count == 1)
        #expect(attrsAfterConflict[0].speakerKey == "Speaker 1")
        #expect(attrsAfterConflict[0].displayName == "Speaker 1")
        #expect(attrsAfterConflict[0].source == .manual)

        // Manual row keyed by diarizer ID ("1") with displayName "Speaker 1" also blocks an LLM attribution keyed by "Speaker 1".
        let meetingID2 = try insertTestMeeting(in: store, transcript: initialTranscript)
        try store.saveMeetingSpeakerAttributions(meetingID: meetingID2, attributions: [
            MeetingSpeakerAttribution(
                speakerKey: "1",
                displayName: "Speaker 1",
                source: .manual,
                confidence: 1.0
            ),
        ])
        let labelKeyConflict = try store.applyAutomaticSpeakerAttribution(
            meetingID: meetingID2,
            expectedRawTranscript: initialTranscript,
            updatedRawTranscript: attemptedTranscript,
            attributions: [
                MeetingSpeakerAttribution(
                    speakerKey: "Speaker 1",
                    displayName: "Alice Chen",
                    source: .llmSummarizer,
                    confidence: 0.95
                ),
            ]
        )
        #expect(labelKeyConflict == false)
        #expect(try store.meeting(id: meetingID2)?.rawTranscript == initialTranscript)

        // Non-conflicting automatic attribution for Speaker 2 still succeeds alongside Speaker 1's manual row,
        // and unchanged non-manual attributions also accept automatic updates normally.
        let nonConflictingTranscript = """
        [00:00:05] Speaker 1: Welcome everyone.
        [00:00:12] Bob Smith: Glad to be here.
        """
        try store.saveMeetingSpeakerAttributions(meetingID: meetingID, attributions: [
            MeetingSpeakerAttribution(
                speakerKey: "Speaker 2",
                displayName: "Speaker 2",
                source: .ocrActiveSpeaker,
                confidence: 0.70
            ),
        ])
        let allowed = try store.applyAutomaticSpeakerAttribution(
            meetingID: meetingID,
            expectedRawTranscript: initialTranscript,
            updatedRawTranscript: nonConflictingTranscript,
            attributions: [
                MeetingSpeakerAttribution(
                    speakerKey: "Speaker 2",
                    displayName: "Bob Smith",
                    source: .llmSummarizer,
                    confidence: 0.94
                ),
            ]
        )
        #expect(allowed == true)
        #expect(try store.meeting(id: meetingID)?.rawTranscript == nonConflictingTranscript)
        let finalAttrs = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        #expect(finalAttrs.first(where: { $0.speakerKey == "Speaker 1" })?.source == .manual)
        #expect(finalAttrs.first(where: { $0.speakerKey == "Speaker 2" })?.displayName == "Bob Smith")
        #expect(finalAttrs.first(where: { $0.speakerKey == "Speaker 2" })?.source == .llmSummarizer)
    }

    @Test("rejectMeetingSpeakerAttribution throws speakerLabelCollision when fallback collides with transcript or attribution rows")
    func rejectMeetingSpeakerAttributionPreventsFallbackCollisions() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let initialTranscript = """
        [00:00:05] Alice Chen: Hello team.
        [00:00:12] Speaker 2: Thanks Alice.
        """
        let meetingID = try insertTestMeeting(in: store, transcript: initialTranscript)
        try store.saveMeetingSpeakerAttributions(meetingID: meetingID, attributions: [
            MeetingSpeakerAttribution(
                speakerKey: "1",
                displayName: "Alice Chen",
                source: .ocrActiveSpeaker,
                confidence: 0.90
            ),
            MeetingSpeakerAttribution(
                speakerKey: "3",
                displayName: "Bob Smith",
                source: .ocrActiveSpeaker,
                confidence: 0.85
            ),
        ])

        // Colliding with another transcript speaker ("Speaker 2") throws speakerLabelCollision with zero writes.
        do {
            _ = try store.rejectMeetingSpeakerAttribution(
                meetingID: meetingID,
                currentLabel: "Alice Chen",
                fallbackLabel: "Speaker 2"
            )
            Issue.record("Expected speakerLabelCollision when fallback matches transcript speaker")
        } catch let error as DictationStoreError {
            guard case .speakerLabelCollision = error else {
                Issue.record("Expected speakerLabelCollision, got \(error)")
                return
            }
        }
        #expect(try store.meeting(id: meetingID)?.rawTranscript == initialTranscript)
        let attrsAfterTranscriptCollision = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        #expect(attrsAfterTranscriptCollision.first(where: { $0.speakerKey == "1" })?.displayName == "Alice Chen")
        #expect(attrsAfterTranscriptCollision.first(where: { $0.speakerKey == "1" })?.rejectedNames.isEmpty == true)

        // Colliding with another attribution row ("Bob Smith", case/diacritic insensitive) throws speakerLabelCollision.
        do {
            _ = try store.rejectMeetingSpeakerAttribution(
                meetingID: meetingID,
                currentLabel: "Alice Chen",
                fallbackLabel: "bób smith"
            )
            Issue.record("Expected speakerLabelCollision when fallback matches another attribution row")
        } catch let error as DictationStoreError {
            guard case .speakerLabelCollision = error else {
                Issue.record("Expected speakerLabelCollision, got \(error)")
                return
            }
        }
        #expect(try store.meeting(id: meetingID)?.rawTranscript == initialTranscript)

        // Unoccupied fallback ("Speaker 1") records rejected name, updates row, and rewrites transcript normally.
        let reverted = try store.rejectMeetingSpeakerAttribution(
            meetingID: meetingID,
            currentLabel: "Alice Chen",
            fallbackLabel: "Speaker 1"
        )
        #expect(reverted.contains("[00:00:05] Speaker 1: Hello team."))
        #expect(reverted.contains("[00:00:12] Speaker 2: Thanks Alice."))
        let attrsAfterRevert = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        let speaker1Row = try #require(attrsAfterRevert.first(where: { $0.speakerKey == "1" }))
        #expect(speaker1Row.displayName == "Speaker 1")
        #expect(speaker1Row.rejectedNames == ["Alice Chen"])
        #expect(speaker1Row.source == .manual)
    }

    @Test("renameMeetingSpeaker rejects >60-char, invalid, and non-self-describing untimestamped labels while allowing timestamped lowercase round-trips")
    func renameMeetingSpeakerMaxLengthAndLowercaseRoundTrip() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let untimestampedTranscript = "Speaker 1: Hello.\nSpeaker 2: Hi there."
        let meetingID = try insertTestMeeting(in: store, transcript: untimestampedTranscript)

        let over60 = String(repeating: "A", count: 61)
        do {
            _ = try store.renameMeetingSpeaker(
                meetingID: meetingID,
                currentLabel: "Speaker 1",
                newLabel: over60
            )
            Issue.record("Expected invalidSpeakerLabel for >60-char label")
        } catch let error as DictationStoreError {
            guard case .invalidSpeakerLabel = error else {
                Issue.record("Expected invalidSpeakerLabel, got \(error)")
                return
            }
        }
        #expect(try store.meeting(id: meetingID)?.rawTranscript == untimestampedTranscript)

        do {
            _ = try store.renameMeetingSpeaker(
                meetingID: meetingID,
                currentLabel: "Speaker 1",
                newLabel: "https://example.com"
            )
            Issue.record("Expected invalidSpeakerLabel for URL label")
        } catch let error as DictationStoreError {
            guard case .invalidSpeakerLabel = error else {
                Issue.record("Expected invalidSpeakerLabel, got \(error)")
                return
            }
        }

        // Untimestamped speakers must use a self-describing label so synced devices without local attributions still recognize them.
        do {
            _ = try store.renameMeetingSpeaker(
                meetingID: meetingID,
                currentLabel: "Speaker 1",
                newLabel: "alice chen"
            )
            Issue.record("Expected invalidSpeakerLabel for lowercase untimestamped speaker label")
        } catch let error as DictationStoreError {
            guard case .invalidSpeakerLabel = error else {
                Issue.record("Expected invalidSpeakerLabel, got \(error)")
                return
            }
        }
        #expect(try store.meeting(id: meetingID)?.rawTranscript == untimestampedTranscript)

        // Legacy persisted lowercase untimestamped speakers can still be upgraded to a self-describing label.
        let legacyMeetingID = try insertTestMeeting(
            in: store,
            transcript: "alice chen: Hello.\nSpeaker 2: Hi there."
        )
        try store.saveMeetingSpeakerAttributions(meetingID: legacyMeetingID, attributions: [
            MeetingSpeakerAttribution(
                speakerKey: "Speaker 1",
                displayName: "alice chen",
                source: .manual,
                confidence: 1.0
            ),
        ])
        let upgradedLegacy = try store.renameMeetingSpeaker(
            meetingID: legacyMeetingID,
            currentLabel: "alice chen",
            newLabel: "Alice Chen"
        )
        #expect(upgradedLegacy == "Alice Chen: Hello.\nSpeaker 2: Hi there.")

        // Timestamped turns continue to accept lowercase labels, enforce collisions, and round-trip cleanly.
        let timestampedID = try insertTestMeeting(
            in: store,
            transcript: "[00:00:05] Speaker 1: Hello.\n[00:00:12] Speaker 2: Hi there."
        )
        let lowered = try store.renameMeetingSpeaker(
            meetingID: timestampedID,
            currentLabel: "Speaker 1",
            newLabel: "alice chen"
        )
        #expect(lowered == "[00:00:05] alice chen: Hello.\n[00:00:12] Speaker 2: Hi there.")

        do {
            _ = try store.renameMeetingSpeaker(
                meetingID: timestampedID,
                currentLabel: "Speaker 2",
                newLabel: "Alice Chen"
            )
            Issue.record("Expected speakerLabelCollision against persisted lowercase timestamped speaker")
        } catch let error as DictationStoreError {
            guard case .speakerLabelCollision = error else {
                Issue.record("Expected speakerLabelCollision, got \(error)")
                return
            }
        }

        let roundTripped = try store.renameMeetingSpeaker(
            meetingID: timestampedID,
            currentLabel: "alice chen",
            newLabel: "Alice Chen"
        )
        #expect(roundTripped == "[00:00:05] Alice Chen: Hello.\n[00:00:12] Speaker 2: Hi there.")

        // Mixed transcript: timestamped-only speaker accepts lowercase, while untimestamped speaker requires self-describing label.
        let mixedID = try insertTestMeeting(
            in: store,
            transcript: "[00:00:05] Speaker 1: Timestamped.\nSpeaker 2: Untimestamped."
        )
        let mixedTimestampedLower = try store.renameMeetingSpeaker(
            meetingID: mixedID,
            currentLabel: "Speaker 1",
            newLabel: "alice chen"
        )
        #expect(mixedTimestampedLower == "[00:00:05] alice chen: Timestamped.\nSpeaker 2: Untimestamped.")
        do {
            _ = try store.renameMeetingSpeaker(
                meetingID: mixedID,
                currentLabel: "Speaker 2",
                newLabel: "bob smith"
            )
            Issue.record("Expected invalidSpeakerLabel for untimestamped Speaker 2 in mixed transcript")
        } catch let error as DictationStoreError {
            guard case .invalidSpeakerLabel = error else {
                Issue.record("Expected invalidSpeakerLabel, got \(error)")
                return
            }
        }
        let mixedUntimestampedValid = try store.renameMeetingSpeaker(
            meetingID: mixedID,
            currentLabel: "Speaker 2",
            newLabel: "Bob Smith"
        )
        #expect(mixedUntimestampedValid == "[00:00:05] alice chen: Timestamped.\nBob Smith: Untimestamped.")
    }

    @Test("applyAutomaticSpeakerAttribution union-merges resumed distinct speakerKeys even when returning speaker matches an earlier manual displayName")
    func applyAutomaticSpeakerAttributionResumedUnionMerge() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let initialTranscript = """
        [00:00:05] Alice: Opening remarks.

        — Resumed —

        [00:05:00] Speaker 1: Back for part two.
        [00:05:10] Speaker 2: Happy to join.
        """
        let meetingID = try insertTestMeeting(in: store, transcript: initialTranscript)
        try store.saveMeetingSpeakerAttributions(meetingID: meetingID, attributions: [
            MeetingSpeakerAttribution(
                speakerKey: "Speaker 1",
                displayName: "Alice",
                source: .manual,
                confidence: 1.0
            ),
        ])

        // Re-attributing the already-manually-named label ("Alice") as a new automatic speakerKey must still abort.
        let reattributeManualLabel = try store.applyAutomaticSpeakerAttribution(
            meetingID: meetingID,
            expectedRawTranscript: initialTranscript,
            updatedRawTranscript: initialTranscript,
            attributions: [
                MeetingSpeakerAttribution(
                    speakerKey: "Alice",
                    displayName: "Wrong Name",
                    source: .llmSummarizer,
                    confidence: 0.90
                ),
            ]
        )
        #expect(reattributeManualLabel == false)

        // Distinct resumed speakerKeys (including returning speaker Alice!) union-merge cleanly alongside earlier manual Alice.
        let updatedTranscript = """
        [00:00:05] Alice: Opening remarks.

        — Resumed —

        [00:05:00] Alice: Back for part two.
        [00:05:10] Bob: Happy to join.
        """
        let merged = try store.applyAutomaticSpeakerAttribution(
            meetingID: meetingID,
            expectedRawTranscript: initialTranscript,
            updatedRawTranscript: updatedTranscript,
            attributions: [
                MeetingSpeakerAttribution(
                    speakerKey: "resume-1:Speaker 1",
                    displayName: "Alice",
                    source: .llmSummarizer,
                    confidence: 0.92
                ),
                MeetingSpeakerAttribution(
                    speakerKey: "resume-1:Speaker 2",
                    displayName: "Bob",
                    source: .llmSummarizer,
                    confidence: 0.94
                ),
            ]
        )
        #expect(merged == true)
        #expect(try store.meeting(id: meetingID)?.rawTranscript == updatedTranscript)

        let attrs = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        #expect(attrs.count == 3)
        let manualAlice = try #require(attrs.first(where: { $0.speakerKey == "Speaker 1" }))
        #expect(manualAlice.displayName == "Alice")
        #expect(manualAlice.source == .manual)
        #expect(manualAlice.confidence == 1.0)

        let resumedAlice = try #require(attrs.first(where: { $0.speakerKey == "resume-1:Speaker 1" }))
        #expect(resumedAlice.displayName == "Alice")
        #expect(resumedAlice.source == .llmSummarizer)

        let resumedBob = try #require(attrs.first(where: { $0.speakerKey == "resume-1:Speaker 2" }))
        #expect(resumedBob.displayName == "Bob")
        #expect(resumedBob.source == .llmSummarizer)
    }

    @Test("renameMeetingSpeaker and rejectMeetingSpeakerAttribution reserve You (even without You turns) and reject leading bracket labels")
    func renameAndRejectReserveYouAndRejectLeadingBracket() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Transcript intentionally has ZERO "You" turns.
        let initialTranscript = """
        [00:00:05] Alice Chen: Hello team.
        [00:00:12] Speaker 2: Sounds good.
        """
        let meetingID = try insertTestMeeting(in: store, transcript: initialTranscript)
        try store.saveMeetingSpeakerAttributions(meetingID: meetingID, attributions: [
            MeetingSpeakerAttribution(
                speakerKey: "1",
                displayName: "Alice Chen",
                source: .ocrActiveSpeaker,
                confidence: 0.90
            ),
        ])

        for forbidden in ["You", "you", "YOU", "[Alex]", "  [Alex]"] {
            do {
                _ = try store.renameMeetingSpeaker(
                    meetingID: meetingID,
                    currentLabel: "Speaker 2",
                    newLabel: forbidden
                )
                Issue.record("Expected invalidSpeakerLabel when renaming to \(forbidden)")
            } catch let error as DictationStoreError {
                guard case .invalidSpeakerLabel = error else {
                    Issue.record("Expected invalidSpeakerLabel for \(forbidden), got \(error)")
                    return
                }
            }

            do {
                _ = try store.rejectMeetingSpeakerAttribution(
                    meetingID: meetingID,
                    currentLabel: "Alice Chen",
                    fallbackLabel: forbidden
                )
                Issue.record("Expected invalidSpeakerLabel when rejecting with fallback \(forbidden)")
            } catch let error as DictationStoreError {
                guard case .invalidSpeakerLabel = error else {
                    Issue.record("Expected invalidSpeakerLabel for fallback \(forbidden), got \(error)")
                    return
                }
            }
        }

        #expect(try store.meeting(id: meetingID)?.rawTranscript == initialTranscript)
        let attrs = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        #expect(attrs.count == 1)
        #expect(attrs[0].displayName == "Alice Chen")
        #expect(attrs[0].rejectedNames.isEmpty)
    }

    @Test("renameMeetingSpeaker and rejectMeetingSpeakerAttribution do not overwrite occupied attribution keys after Edit Transcript")
    func editTranscriptDoesNotOverwriteOccupiedAttributionKey() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let initialTranscript = "[00:00:05] Speaker 1: Welcome everyone."
        let meetingID = try insertTestMeeting(in: store, transcript: initialTranscript)

        // Step 1: User renames Speaker 1 -> Alice Chen (creates speakerKey = "Speaker 1", displayName = "Alice Chen").
        let afterAlice = try store.renameMeetingSpeaker(
            meetingID: meetingID,
            currentLabel: "Speaker 1",
            newLabel: "Alice Chen"
        )
        #expect(afterAlice == "[00:00:05] Alice Chen: Welcome everyone.")

        // Step 2: User edits transcript to add a new Speaker 1 turn while keeping Alice Chen's turn.
        let editedTranscript = """
        [00:00:05] Alice Chen: Welcome everyone.
        [00:00:12] Speaker 1: Hello from edited turn.
        """
        try store.updateMeetingTranscript(id: meetingID, rawTranscript: editedTranscript)

        // Step 3: User renames the new Speaker 1 turn -> Bob Smith (without explicit speakerKey).
        let afterBob = try store.renameMeetingSpeaker(
            meetingID: meetingID,
            currentLabel: "Speaker 1",
            newLabel: "Bob Smith"
        )
        #expect(afterBob == """
        [00:00:05] Alice Chen: Welcome everyone.
        [00:00:12] Bob Smith: Hello from edited turn.
        """)

        let attrsAfterBob = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        #expect(attrsAfterBob.count == 2)
        let aliceRow = try #require(attrsAfterBob.first(where: { $0.speakerKey == "Speaker 1" }))
        #expect(aliceRow.displayName == "Alice Chen")
        #expect(aliceRow.source == .manual)

        let bobRow = try #require(attrsAfterBob.first(where: { $0.displayName == "Bob Smith" }))
        #expect(bobRow.speakerKey != "Speaker 1")
        #expect(bobRow.source == .manual)

        // Step 4: Even if a stale explicit speakerKey ("Speaker 1") is passed when renaming another edited-in Speaker 1 turn,
        // Alice's row must STILL remain untouched and a fresh non-colliding key must be allocated.
        let editedAgain = """
        [00:00:05] Alice Chen: Welcome everyone.
        [00:00:12] Bob Smith: Hello from edited turn.
        [00:00:20] Speaker 1: Third person added.
        """
        try store.updateMeetingTranscript(id: meetingID, rawTranscript: editedAgain)

        let afterCarol = try store.renameMeetingSpeaker(
            meetingID: meetingID,
            currentLabel: "Speaker 1",
            newLabel: "Carol Wu",
            speakerKey: "Speaker 1"
        )
        #expect(afterCarol.contains("[00:00:05] Alice Chen: Welcome everyone."))
        #expect(afterCarol.contains("[00:00:12] Bob Smith: Hello from edited turn."))
        #expect(afterCarol.contains("[00:00:20] Carol Wu: Third person added."))

        let attrsAfterCarol = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        #expect(attrsAfterCarol.count == 3)
        #expect(attrsAfterCarol.first(where: { $0.speakerKey == "Speaker 1" })?.displayName == "Alice Chen")
        #expect(attrsAfterCarol.first(where: { $0.speakerKey == bobRow.speakerKey })?.displayName == "Bob Smith")
        let carolRow = try #require(attrsAfterCarol.first(where: { $0.displayName == "Carol Wu" }))
        #expect(carolRow.speakerKey != "Speaker 1")
        #expect(carolRow.speakerKey != bobRow.speakerKey)

        // Step 5: Rejecting an unattributed edited-in label with fallback "Speaker 1" (Alice's occupied key)
        // also allocates a fresh non-colliding key instead of overwriting Alice's row.
        let editedWithWrongGuess = """
        [00:00:05] Alice Chen: Welcome everyone.
        [00:00:12] Bob Smith: Hello from edited turn.
        [00:00:20] Carol Wu: Third person added.
        [00:00:28] Wrong Guess: Mystery speaker.
        """
        try store.updateMeetingTranscript(id: meetingID, rawTranscript: editedWithWrongGuess)

        let afterReject = try store.rejectMeetingSpeakerAttribution(
            meetingID: meetingID,
            currentLabel: "Wrong Guess",
            fallbackLabel: "Speaker 1",
            speakerKey: "Speaker 1"
        )
        #expect(afterReject.contains("[00:00:05] Alice Chen: Welcome everyone."))
        #expect(afterReject.contains("[00:00:28] Speaker 1: Mystery speaker."))

        let attrsAfterReject = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        #expect(attrsAfterReject.count == 4)
        #expect(attrsAfterReject.first(where: { $0.speakerKey == "Speaker 1" })?.displayName == "Alice Chen")
        let rejectedRow = try #require(attrsAfterReject.first(where: { $0.displayName == "Speaker 1" }))
        #expect(rejectedRow.speakerKey != "Speaker 1")
        #expect(rejectedRow.rejectedNames == ["Wrong Guess"])
    }

    @Test("attachDiscoveredMeetingParticipants enforces expectedRawTranscript CAS and keeps removed or deleted OCR attendees suppressed")
    func attachDiscoveredParticipantsCASSuppressionAndNoResurrection() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let originalTranscript = "[00:00:05] Speaker 1: Hello.\n[00:00:10] Speaker 2: Hi."
        let meetingID = try insertTestMeeting(in: store, transcript: originalTranscript)

        // Stale expectedRawTranscript aborts without attaching anything.
        let staleCount = try store.attachDiscoveredMeetingParticipants(
            meetingID: meetingID,
            participants: [
                MeetingParticipantDraft(
                    participantIdentifier: "ocr:meeting:\(meetingID):name:alice-chen",
                    displayName: "Alice Chen"
                ),
            ],
            expectedRawTranscript: "[00:00:05] Speaker 1: Edited."
        )
        #expect(staleCount == 0)
        #expect(try store.listMeetingParticipants(meetingID: meetingID).isEmpty)

        // Matching expectedRawTranscript attaches both OCR-discovered participants.
        let freshCount = try store.attachDiscoveredMeetingParticipants(
            meetingID: meetingID,
            participants: [
                MeetingParticipantDraft(
                    participantIdentifier: "ocr:meeting:\(meetingID):name:alice-chen",
                    displayName: "Alice Chen"
                ),
                MeetingParticipantDraft(
                    participantIdentifier: "ocr:email:bob@acme.test",
                    displayName: "Bob Smith",
                    emailAddress: "bob@acme.test"
                ),
            ],
            expectedRawTranscript: originalTranscript
        )
        #expect(freshCount == 2)
        #expect(try store.listMeetingParticipants(meetingID: meetingID).map(\.displayName) == ["Alice Chen", "Bob Smith"])

        // Removing an OCR participant suppresses it so re-summarization cannot resurrect it.
        try store.removeMeetingParticipant(
            meetingID: meetingID,
            participantIdentifier: "ocr:meeting:\(meetingID):name:alice-chen"
        )
        #expect(try store.listMeetingParticipants(meetingID: meetingID).map(\.displayName) == ["Bob Smith"])
        #expect(try store.searchMeetingPeople(query: "Alice").isEmpty)

        // Deleting an OCR-discovered person from People also suppresses their OCR row on the meeting.
        let bobID = try #require(store.searchMeetingPeople(query: "Bob Smith").first?.personID)
        #expect(try store.deleteMeetingPerson(id: bobID) == true)
        #expect(try store.listMeetingParticipants(meetingID: meetingID).isEmpty)
        #expect(try store.searchMeetingPeople(query: "Bob").isEmpty)

        // Re-summarization discovering Alice, Bob, and a new attendee Carol attaches ONLY Carol.
        let resummaryAttached = try store.attachDiscoveredMeetingParticipants(
            meetingID: meetingID,
            participants: [
                MeetingParticipantDraft(
                    participantIdentifier: "ocr:meeting:\(meetingID):name:alice-chen",
                    displayName: "Alice Chen"
                ),
                MeetingParticipantDraft(
                    participantIdentifier: "ocr:email:bob@acme.test",
                    displayName: "Bob Smith",
                    emailAddress: "bob@acme.test"
                ),
                MeetingParticipantDraft(
                    participantIdentifier: "ocr:meeting:\(meetingID):name:carol-diaz",
                    displayName: "Carol Diaz"
                ),
            ],
            expectedRawTranscript: originalTranscript
        )
        #expect(resummaryAttached == 1)
        #expect(try store.listMeetingParticipants(meetingID: meetingID).map(\.displayName) == ["Carol Diaz"])
    }

    @Test("renameMeetingSpeaker does not claim a case-variant attribution row whose exact label still owns turns")
    func renameCaseVariantPreservesDistinctAttributionRow() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let meetingID = try insertTestMeeting(
            in: store,
            transcript: "[00:00:05] Alice: First turn.\n[00:00:10] ALICE: Edited-in turn."
        )
        try store.attachMeetingParticipant(
            meetingID: meetingID,
            participant: MeetingParticipantDraft(
                participantIdentifier: "contact:alice",
                displayName: "Alice"
            )
        )
        let alicePersonID = try #require(try store.listMeetingParticipants(meetingID: meetingID).first?.personID)
        try store.applyAutomaticSpeakerAttribution(
            meetingID: meetingID,
            expectedRawTranscript: "[00:00:05] Alice: First turn.\n[00:00:10] ALICE: Edited-in turn.",
            updatedRawTranscript: "[00:00:05] Alice: First turn.\n[00:00:10] ALICE: Edited-in turn.",
            attributions: [
                MeetingSpeakerAttribution(
                    speakerKey: "Speaker 1",
                    displayName: "Alice",
                    source: .manual,
                    confidence: 1.0,
                    personID: alicePersonID
                ),
            ]
        )

        let rewritten = try store.renameMeetingSpeaker(
            meetingID: meetingID,
            currentLabel: "ALICE",
            newLabel: "Beth",
            speakerKey: "Speaker 1"
        )
        #expect(rewritten == "[00:00:05] Alice: First turn.\n[00:00:10] Beth: Edited-in turn.")

        let rows = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        let aliceRow = try #require(rows.first { $0.speakerKey == "Speaker 1" })
        #expect(aliceRow.displayName == "Alice")
        #expect(aliceRow.personID == alicePersonID)

        let bethRow = try #require(rows.first { $0.displayName == "Beth" })
        #expect(bethRow.speakerKey != "Speaker 1")
        #expect(bethRow.source == .manual)
    }

    @Test("renameMeetingSpeaker rejects 1-character timestamped labels that cannot round-trip across devices")
    func renameRejectsSingleCharTimestampedLabel() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let meetingID = try insertTestMeeting(
            in: store,
            transcript: "[00:00:05] Speaker 1: Hello."
        )
        var didThrowInvalidLabel = false
        do {
            _ = try store.renameMeetingSpeaker(
                meetingID: meetingID,
                currentLabel: "Speaker 1",
                newLabel: "Q"
            )
        } catch DictationStoreError.invalidSpeakerLabel {
            didThrowInvalidLabel = true
        }
        #expect(didThrowInvalidLabel)
        // Multi-character lowercase timestamped labels remain valid.
        let rewritten = try store.renameMeetingSpeaker(
            meetingID: meetingID,
            currentLabel: "Speaker 1",
            newLabel: "alice chen"
        )
        #expect(rewritten == "[00:00:05] alice chen: Hello.")
    }

    @Test("renameMeetingSpeaker with addToPeople attaches local People entry and links personID atomically")
    func renameSpeakerWithAddToPeopleLinksMeetingParticipant() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let meetingID = try insertTestMeeting(
            in: store,
            transcript: "[00:00:05] Speaker 1: Hello.\n[00:00:10] Speaker 2: Welcome."
        )

        // Default addToPeople == false stays transcript-only.
        _ = try store.renameMeetingSpeaker(
            meetingID: meetingID,
            currentLabel: "Speaker 1",
            newLabel: "Interviewer"
        )
        #expect(try store.listMeetingParticipants(meetingID: meetingID).isEmpty)

        // Opt-in addToPeople == true creates/attaches local person & links attribution personID.
        _ = try store.renameMeetingSpeaker(
            meetingID: meetingID,
            currentLabel: "Speaker 2",
            newLabel: "Priya Nair",
            addToPeople: true
        )
        let participants = try store.listMeetingParticipants(meetingID: meetingID)
        try #require(participants.count == 1)
        #expect(participants[0].displayName == "Priya Nair")
        let linkedPersonID = try #require(participants[0].personID)

        let attributions = try store.listMeetingSpeakerAttributions(meetingID: meetingID)
        let priyaAttr = try #require(attributions.first { $0.displayName == "Priya Nair" })
        #expect(priyaAttr.personID == linkedPersonID)
        #expect(priyaAttr.source == .manual)
    }

    @Test("applyAutomaticSpeakerAttribution aborts transcript rewrite when meeting is actively recording")
    func automaticAttributionDoesNotClobberActiveResumedRecording() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let meetingID = try insertTestMeeting(
            in: store,
            transcript: "[00:00:05] Speaker 1: Before resume."
        )
        _ = try store.prepareMeetingForResume(id: meetingID)

        let applied = try store.applyAutomaticSpeakerAttribution(
            meetingID: meetingID,
            expectedRawTranscript: "[00:00:05] Speaker 1: Before resume.",
            updatedRawTranscript: "[00:00:05] Alice Chen: Before resume.",
            attributions: [
                MeetingSpeakerAttribution(
                    speakerKey: "Speaker 1",
                    displayName: "Alice Chen",
                    source: .llmSummarizer,
                    confidence: 0.95
                ),
            ]
        )
        #expect(!applied)
        #expect(try store.meeting(id: meetingID)?.rawTranscript == "[00:00:05] Speaker 1: Before resume.")
    }

    @Test("completeLiveMeeting with preserveExistingVisualContext keeps prior visual_context untouched")
    func completeLiveMeetingPreservesExistingVisualContextWhenRequested() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let meetingID = try store.insertMeeting(
            title: "Resumed Context Preserve",
            calendarEventID: nil,
            startTime: Date(timeIntervalSince1970: 1_789_000_000),
            endTime: Date(timeIntervalSince1970: 1_789_000_600),
            rawTranscript: "[00:00:05] Speaker 1: Part 1.",
            formattedNotes: "## Notes",
            micAudioPath: nil,
            systemAudioPath: nil,
            visualContext: "Prior Session Screen Context"
        )
        _ = try store.prepareMeetingForResume(id: meetingID)
        try store.completeLiveMeeting(
            id: meetingID,
            title: "Resumed Context Preserve",
            calendarEventID: nil,
            startTime: Date(timeIntervalSince1970: 1_789_000_000),
            endTime: Date(timeIntervalSince1970: 1_789_001_200),
            rawTranscript: "[00:00:05] Speaker 1: Part 1.\n\n— Resumed —\n\n[00:00:03] Speaker 1: Part 2.",
            formattedNotes: "## Updated Notes",
            micAudioPath: nil,
            systemAudioPath: nil,
            visualContext: nil,
            preserveExistingVisualContext: true
        )
        #expect(try store.meeting(id: meetingID)?.visualContext == "Prior Session Screen Context")
    }
}
