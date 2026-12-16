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
}
