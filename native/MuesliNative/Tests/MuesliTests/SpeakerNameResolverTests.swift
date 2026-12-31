import CoreGraphics
import FluidAudio
import Foundation
@testable import MuesliCore
@testable import MuesliNativeApp
import Testing

@Suite("SpeakerNameResolver")
struct SpeakerNameResolverTests {

    // MARK: - OCRNameplateParser

    @Test("filters common video call UI chrome, timers, counts, and room codes")
    func filtersUIChrome() {
        let chromeSamples = [
            "11:26",
            "00:12:34",
            "2:05 PM",
            "Mute",
            "Unmute",
            "You",
            "(You)",
            "Me",
            "(Me)",
            "Presenting",
            "You are presenting",
            "Recording",
            "Leave",
            "Leave call",
            "Chat",
            "Participants",
            "Share",
            "Share screen",
            "Reactions",
            "Raise hand",
            "More",
            "Host",
            "Co-host",
            "Meeting details",
            "+3 others",
            "5 more",
            "12 participants",
            "100%",
            "abc-defg-hij",
            "https://meet.google.com/abc-defg-hij",
            "A",
            "12345",
            "Speaker 1",
            "Local speaker 2",
            "---",
            "...",
            "What is the timeline?",
            "Great job!",
        ]
        for sample in chromeSamples {
            #expect(OCRNameplateParser.cleanNameplate(sample) == nil, "Expected chrome to be filtered: \(sample)")
        }
    }

    @Test("cleans status suffixes while keeping organization tags and real names intact")
    func cleansStatusSuffixes() {
        #expect(OCRNameplateParser.cleanNameplate("Alice Chen (Host)") == "Alice Chen")
        #expect(OCRNameplateParser.cleanNameplate("Bob Smith (Guest)") == "Bob Smith")
        #expect(OCRNameplateParser.cleanNameplate("Priya Nair (Presenting)") == "Priya Nair")
        #expect(OCRNameplateParser.cleanNameplate("Carol Wu (Co-host, Presenting)") == "Carol Wu")
        #expect(OCRNameplateParser.cleanNameplate("Pranav Hari (You)") == "Pranav Hari")
        #expect(OCRNameplateParser.cleanNameplate("Pranav Hari (Me)") == "Pranav Hari")
        #expect(OCRNameplateParser.cleanNameplate("Alex (Acme)") == "Alex (Acme)")
        #expect(OCRNameplateParser.cleanNameplate("Dr. R. Patel") == "Dr. R. Patel")
        #expect(OCRNameplateParser.cleanNameplate("Jean-Luc Picard") == "Jean-Luc Picard")

        #expect(OCRNameplateParser.isSelfTagged("You"))
        #expect(OCRNameplateParser.isSelfTagged("(You)"))
        #expect(OCRNameplateParser.isSelfTagged("Pranav Hari (You)"))
        #expect(OCRNameplateParser.isSelfTagged("Pranav Hari (Host, me)"))
        #expect(!OCRNameplateParser.isSelfTagged("Alice Chen (Host)"))
    }

    @Test("parses Zoom and Meet Talking/Speaking banners and rejects self/chrome banners")
    func parsesTalkingBanners() {
        #expect(OCRNameplateParser.extractTalkingBannerName(from: "Talking: Alice Chen") == "Alice Chen")
        #expect(OCRNameplateParser.extractTalkingBannerName(from: "Speaking: Bob Smith (Host)") == "Bob Smith")
        #expect(OCRNameplateParser.extractTalkingBannerName(from: "Now speaking: Priya Nair") == "Priya Nair")
        #expect(OCRNameplateParser.extractTalkingBannerName(from: "Talking: You") == nil)
        #expect(OCRNameplateParser.extractTalkingBannerName(from: "Talking: Pranav Hari (You)") == nil)
        #expect(OCRNameplateParser.extractTalkingBannerName(from: "Talking: Mute") == nil)
        #expect(OCRNameplateParser.extractTalkingBannerName(from: "Alice Chen") == nil)
    }

    @Test("canonicalizes names against roster with exact, unique first-name, initial, and <=1 edit-distance fuzzy match while excluding self")
    func canonicalizesAgainstRoster() {
        let roster: [SpeakerRosterCandidate] = [
            SpeakerRosterCandidate(displayName: "Pranav Hari", email: "pranav@example.com", personID: "p-self", source: .calendar, isSelf: true),
            SpeakerRosterCandidate(displayName: "Alice Chen", email: "alice@example.com", personID: "p-alice", source: .calendar),
            SpeakerRosterCandidate(displayName: "Priya Nair", email: "priya@example.com", personID: "p-priya", source: .contacts),
            SpeakerRosterCandidate(displayName: "David Kim", email: "dkim@example.com", personID: "p-david-k", source: .calendar),
            SpeakerRosterCandidate(displayName: "David Park", email: "dpark@example.com", personID: "p-david-p", source: .calendar),
            SpeakerRosterCandidate(displayName: "Bo Li", source: .calendar),
        ]

        // Exact case-insensitive match
        #expect(OCRNameplateParser.canonicalize("alice chen", against: roster)?.displayName == "Alice Chen")
        #expect(OCRNameplateParser.canonicalize("alice chen", against: roster)?.personID == "p-alice")

        // Unique first-name match
        #expect(OCRNameplateParser.canonicalize("Priya", against: roster)?.displayName == "Priya Nair")

        // Ambiguous first-name match must fail closed
        #expect(OCRNameplateParser.canonicalize("David", against: roster) == nil)

        // First name + last initial disambiguates cleanly
        #expect(OCRNameplateParser.canonicalize("David K.", against: roster)?.displayName == "David Kim")
        #expect(OCRNameplateParser.canonicalize("David P", against: roster)?.displayName == "David Park")

        // OCR typo within edit distance 1 for names >= 5 chars
        #expect(OCRNameplateParser.canonicalize("Allce Chen", against: roster)?.displayName == "Alice Chen")
        #expect(OCRNameplateParser.canonicalize("Prlya", against: roster)?.displayName == "Priya Nair")

        // Edit distance >= 2 must fail closed
        #expect(OCRNameplateParser.canonicalize("Alxxe Chen", against: roster) == nil)

        // Short name (< 5 chars) must not fuzzy-match
        #expect(OCRNameplateParser.canonicalize("Ba Li", against: roster) == nil)

        // Self must be excluded from remote attribution
        #expect(OCRNameplateParser.canonicalize("Pranav Hari", against: roster) == nil)
        #expect(OCRNameplateParser.canonicalize("Pranav", against: roster) == nil)
        #expect(OCRNameplateParser.canonicalize("Pranav Hari (You)", against: roster) == nil)

        // Ambiguous last-initial lookup must stop immediately instead of falling through to fuzzy matching another person.
        let ambiguousInitialRoster: [SpeakerRosterCandidate] = [
            SpeakerRosterCandidate(displayName: "Alice Chen", email: "achen@example.com", personID: "p-alice-c1", source: .calendar),
            SpeakerRosterCandidate(displayName: "Alice Clark", email: "aclark@example.com", personID: "p-alice-c2", source: .calendar),
            SpeakerRosterCandidate(displayName: "Alice D", email: "ad@example.com", personID: "p-alice-d", source: .calendar),
        ]
        #expect(OCRNameplateParser.canonicalize("Alice C", against: ambiguousInitialRoster) == nil)
        #expect(OCRNameplateParser.canonicalize("Alice C.", against: ambiguousInitialRoster) == nil)
        // Exact match for Alice D still resolves cleanly.
        #expect(OCRNameplateParser.canonicalize("Alice D", against: ambiguousInitialRoster)?.personID == "p-alice-d")

        // Same person duplicated across sources for a last initial still resolves unambiguously.
        let samePersonInitialRoster: [SpeakerRosterCandidate] = [
            SpeakerRosterCandidate(displayName: "Alice Chen", email: "achen@example.com", personID: "p-alice-c1", source: .calendar),
            SpeakerRosterCandidate(displayName: "Alice Chen", email: "ACHEN@EXAMPLE.COM", source: .contacts),
            SpeakerRosterCandidate(displayName: "Alice D", email: "ad@example.com", personID: "p-alice-d", source: .calendar),
        ]
        #expect(OCRNameplateParser.canonicalize("Alice C.", against: samePersonInitialRoster)?.personID == "p-alice-c1")
    }

    @Test("fails closed on exact full-name matches when distinct roster people share a displayName with conflicting emails or personIDs")
    func failsClosedOnExactNameIdentityConflict() {
        // Two distinct people with the same name and different non-empty emails (no personID).
        let emailConflictRoster: [SpeakerRosterCandidate] = [
            SpeakerRosterCandidate(displayName: "Alex Kim", email: "alex.kim@acme.com", source: .calendar),
            SpeakerRosterCandidate(displayName: "Alex Kim", email: "alex.kim@globex.com", source: .calendar),
        ]
        #expect(OCRNameplateParser.canonicalize("Alex Kim", against: emailConflictRoster) == nil)
        #expect(OCRNameplateParser.canonicalize("alex kim", against: emailConflictRoster) == nil)

        // Two distinct people with the same name and different non-empty personIDs (no email).
        let personIDConflictRoster: [SpeakerRosterCandidate] = [
            SpeakerRosterCandidate(displayName: "Alex Kim", personID: "person-1", source: .rolodex),
            SpeakerRosterCandidate(displayName: "Alex Kim", personID: "person-2", source: .rolodex),
        ]
        #expect(OCRNameplateParser.canonicalize("Alex Kim", against: personIDConflictRoster) == nil)

        // Unlinked calendar entry plus two conflicting contacts must still fail closed.
        let mixedConflictRoster: [SpeakerRosterCandidate] = [
            SpeakerRosterCandidate(displayName: "Alex Kim", source: .calendar),
            SpeakerRosterCandidate(displayName: "Alex Kim", email: "alex1@example.com", personID: "p-1", source: .contacts),
            SpeakerRosterCandidate(displayName: "Alex Kim", email: "alex2@example.com", personID: "p-2", source: .contacts),
        ]
        #expect(OCRNameplateParser.canonicalize("Alex Kim", against: mixedConflictRoster) == nil)

        // Same person across sources (matching email or matching personID, or missing email on one source) still resolves cleanly.
        let samePersonByEmail: [SpeakerRosterCandidate] = [
            SpeakerRosterCandidate(displayName: "Alex Kim", email: "alex@acme.com", personID: "p-1", source: .calendar),
            SpeakerRosterCandidate(displayName: "Alex Kim", email: "ALEX@ACME.COM", source: .contacts),
        ]
        #expect(OCRNameplateParser.canonicalize("Alex Kim", against: samePersonByEmail)?.personID == "p-1")

        let samePersonTwoEmails: [SpeakerRosterCandidate] = [
            SpeakerRosterCandidate(displayName: "Alex Kim", email: "alex@acme.com", personID: "p-1", source: .rolodex),
            SpeakerRosterCandidate(displayName: "Alex Kim", email: "alex@gmail.com", personID: "p-1", source: .contacts),
        ]
        #expect(OCRNameplateParser.canonicalize("Alex Kim", against: samePersonTwoEmails)?.personID == "p-1")

        let samePersonUnlinkedEmail: [SpeakerRosterCandidate] = [
            SpeakerRosterCandidate(displayName: "Alex Kim", personID: "p-1", source: .rolodex),
            SpeakerRosterCandidate(displayName: "Alex Kim", email: "alex@acme.com", source: .contacts),
        ]
        #expect(OCRNameplateParser.canonicalize("Alex Kim", against: samePersonUnlinkedEmail)?.personID == "p-1")

        // 1-on-1 shortcut must also abstain when two calendar attendees share a displayName with different emails.
        let segments = [SpeakerDiarizationInterval(speakerId: "1", startTimeSeconds: 0.0, endTimeSeconds: 10.0)]
        #expect(SpeakerNameResolver.resolveSpeakers(segments: segments, observations: [], roster: emailConflictRoster).isEmpty)
    }

    // MARK: - 1-on-1 Deterministic Shortcut

    @Test("1-on-1 shortcut attributes single remote speaker when exactly one non-self calendar/OCR participant exists")
    func oneOnOneDeterministicShortcut() {
        let segments = [
            SpeakerDiarizationInterval(speakerId: "1", startTimeSeconds: 0.0, endTimeSeconds: 4.5),
            SpeakerDiarizationInterval(speakerId: "1", startTimeSeconds: 8.0, endTimeSeconds: 12.0),
        ]
        let roster: [SpeakerRosterCandidate] = [
            SpeakerRosterCandidate(displayName: "Pranav Hari", source: .calendar, isSelf: true),
            SpeakerRosterCandidate(displayName: "Alice Chen", email: "alice@example.com", personID: "p-alice", source: .calendar),
            // Bulk Apple Contacts must NOT prevent 1-on-1 shortcut from firing!
            SpeakerRosterCandidate(displayName: "Bob Contact", source: .contacts),
            SpeakerRosterCandidate(displayName: "Carol Contact", source: .contacts),
        ]

        let resolved = SpeakerNameResolver.resolveSpeakers(
            segments: segments,
            observations: [],
            roster: roster
        )

        #expect(resolved.count == 1)
        let attr = resolved["1"]
        #expect(attr?.displayName == "Alice Chen")
        #expect(attr?.source == .oneOnOneRoster)
        #expect(attr?.confidence == 0.90)
        #expect(attr?.personID == "p-alice")
    }

    @Test("1-on-1 shortcut abstains when speech is below 3s or multiple non-self attendees exist")
    func oneOnOneShortcutFailsClosed() {
        let shortSegments = [
            SpeakerDiarizationInterval(speakerId: "1", startTimeSeconds: 0.0, endTimeSeconds: 2.5),
        ]
        let singleRoster = [
            SpeakerRosterCandidate(displayName: "Alice Chen", source: .calendar),
        ]
        #expect(SpeakerNameResolver.resolveSpeakers(segments: shortSegments, observations: [], roster: singleRoster).isEmpty)

        let longSegments = [
            SpeakerDiarizationInterval(speakerId: "1", startTimeSeconds: 0.0, endTimeSeconds: 10.0),
        ]
        let twoAttendeeRoster = [
            SpeakerRosterCandidate(displayName: "Alice Chen", source: .calendar),
            SpeakerRosterCandidate(displayName: "Bob Smith", source: .calendar),
        ]
        #expect(SpeakerNameResolver.resolveSpeakers(segments: longSegments, observations: [], roster: twoAttendeeRoster).isEmpty)
    }

    // MARK: - Multi-Speaker Temporal Voting & Pinned-Stage Dominance

    @Test("defeats pinned-stage dominance via prior-normalized lift (ivkiwi scenario)")
    func defeatsPinnedStageDominance() {
        // Cluster 1 = Alice (0..30s), Cluster 2 = Bob (35..65s).
        // Alice is pinned on stage for 16/20 observations (all 10 during Cluster 1, plus 6 during Cluster 2).
        // Bob only gets 4 active-speaker flashes during Cluster 2 — raw counts favor Alice (6 vs 4),
        // but prior-normalized lift resolves Cluster 2 to Bob (lift 2.0 vs 0.75, margin 2.67x)!
        let segments = [
            SpeakerDiarizationInterval(speakerId: "1", startTimeSeconds: 0.0, endTimeSeconds: 30.0),
            SpeakerDiarizationInterval(speakerId: "2", startTimeSeconds: 35.0, endTimeSeconds: 65.0),
        ]
        let roster = [
            SpeakerRosterCandidate(displayName: "Alice Chen", personID: "p-alice", source: .calendar),
            SpeakerRosterCandidate(displayName: "Bob Smith", personID: "p-bob", source: .calendar),
        ]

        var observations: [SpeakerVisualObservation] = []
        // 10 Alice observations during Cluster 1
        for i in 0..<10 {
            observations.append(SpeakerVisualObservation(
                meetingOffsetSeconds: Double(i) * 3.0 + 1.0,
                visibleNames: ["Alice Chen", "Bob Smith"],
                activeSpeakerName: "Alice Chen",
                activeConfidence: 0.9,
                platform: "googleMeet"
            ))
        }
        // 6 pinned Alice observations + 4 Bob active-border observations during Cluster 2
        for i in 0..<6 {
            observations.append(SpeakerVisualObservation(
                meetingOffsetSeconds: 36.0 + Double(i) * 3.0,
                visibleNames: ["Alice Chen", "Bob Smith"],
                activeSpeakerName: "Alice Chen",
                activeConfidence: 0.9,
                platform: "googleMeet"
            ))
        }
        for i in 0..<4 {
            observations.append(SpeakerVisualObservation(
                meetingOffsetSeconds: 54.0 + Double(i) * 2.5,
                visibleNames: ["Alice Chen", "Bob Smith"],
                activeSpeakerName: "Bob Smith",
                activeConfidence: 0.9,
                platform: "googleMeet"
            ))
        }

        let resolved = SpeakerNameResolver.resolveSpeakers(
            segments: segments,
            observations: observations,
            roster: roster
        )

        #expect(resolved["1"]?.displayName == "Alice Chen")
        #expect(resolved["1"]?.source == .ocrActiveSpeaker)
        #expect(resolved["1"]?.personID == "p-alice")

        #expect(resolved["2"]?.displayName == "Bob Smith")
        #expect(resolved["2"]?.source == .ocrActiveSpeaker)
        #expect(resolved["2"]?.personID == "p-bob")
    }

    @Test("abstains when multiple speakers exist and only one pinned solo-stage name is ever observed")
    func abstainsOnSoloStagePinnedTrap() {
        let segments = [
            SpeakerDiarizationInterval(speakerId: "1", startTimeSeconds: 0.0, endTimeSeconds: 20.0),
            SpeakerDiarizationInterval(speakerId: "2", startTimeSeconds: 25.0, endTimeSeconds: 45.0),
        ]
        let observations = [
            SpeakerVisualObservation(meetingOffsetSeconds: 5, visibleNames: ["Alice Chen"], activeSpeakerName: "Alice Chen", isSoloStageView: true),
            SpeakerVisualObservation(meetingOffsetSeconds: 12, visibleNames: ["Alice Chen"], activeSpeakerName: "Alice Chen", isSoloStageView: true),
            SpeakerVisualObservation(meetingOffsetSeconds: 30, visibleNames: ["Alice Chen"], activeSpeakerName: "Alice Chen", isSoloStageView: true),
            SpeakerVisualObservation(meetingOffsetSeconds: 38, visibleNames: ["Alice Chen"], activeSpeakerName: "Alice Chen", isSoloStageView: true),
        ]

        let resolved = SpeakerNameResolver.resolveSpeakers(segments: segments, observations: observations, roster: [])
        #expect(resolved.isEmpty)
    }

    @Test("allows split diarizer clusters to share the same resolved speaker name")
    func allowsSplitClustersToShareResolvedName() {
        // Diarizer split Alice into clusters "1" and "3"; Bob is cluster "2".
        let segments = [
            SpeakerDiarizationInterval(speakerId: "1", startTimeSeconds: 0.0, endTimeSeconds: 10.0),
            SpeakerDiarizationInterval(speakerId: "2", startTimeSeconds: 12.0, endTimeSeconds: 22.0),
            SpeakerDiarizationInterval(speakerId: "3", startTimeSeconds: 24.0, endTimeSeconds: 34.0),
        ]
        let observations = [
            SpeakerVisualObservation(meetingOffsetSeconds: 2.0, visibleNames: ["Alice Chen", "Bob Smith"], activeSpeakerName: "Alice Chen"),
            SpeakerVisualObservation(meetingOffsetSeconds: 7.0, visibleNames: ["Alice Chen", "Bob Smith"], activeSpeakerName: "Alice Chen"),
            SpeakerVisualObservation(meetingOffsetSeconds: 14.0, visibleNames: ["Alice Chen", "Bob Smith"], activeSpeakerName: "Bob Smith"),
            SpeakerVisualObservation(meetingOffsetSeconds: 19.0, visibleNames: ["Alice Chen", "Bob Smith"], activeSpeakerName: "Bob Smith"),
            SpeakerVisualObservation(meetingOffsetSeconds: 26.0, visibleNames: ["Alice Chen", "Bob Smith"], activeSpeakerName: "Alice Chen", epochID: 1),
            SpeakerVisualObservation(meetingOffsetSeconds: 31.0, visibleNames: ["Alice Chen", "Bob Smith"], activeSpeakerName: "Alice Chen", epochID: 1),
        ]

        let resolved = SpeakerNameResolver.resolveSpeakers(segments: segments, observations: observations, roster: [])
        #expect(resolved["1"]?.displayName == "Alice Chen")
        #expect(resolved["2"]?.displayName == "Bob Smith")
        #expect(resolved["3"]?.displayName == "Alice Chen")
    }

    @Test("excludes observations occurring inside overlapping multi-speaker speech")
    func excludesOverlappingSpeechObservations() {
        // Speaker 1 and Speaker 2 completely overlap on 10..20s.
        let segments = [
            SpeakerDiarizationInterval(speakerId: "1", startTimeSeconds: 10.0, endTimeSeconds: 20.0),
            SpeakerDiarizationInterval(speakerId: "2", startTimeSeconds: 10.0, endTimeSeconds: 20.0),
        ]
        let observations = [
            SpeakerVisualObservation(meetingOffsetSeconds: 12.0, visibleNames: ["Alice Chen"], activeSpeakerName: "Alice Chen"),
            SpeakerVisualObservation(meetingOffsetSeconds: 15.0, visibleNames: ["Alice Chen"], activeSpeakerName: "Alice Chen"),
            SpeakerVisualObservation(meetingOffsetSeconds: 18.0, visibleNames: ["Alice Chen"], activeSpeakerName: "Alice Chen"),
        ]

        let resolved = SpeakerNameResolver.resolveSpeakers(segments: segments, observations: observations, roster: [])
        #expect(resolved.isEmpty)
    }

    @Test("preserves manual attributions and never re-applies rejected names")
    func respectsManualPrecedenceAndRejectedNames() {
        let segments = [
            SpeakerDiarizationInterval(speakerId: "1", startTimeSeconds: 0.0, endTimeSeconds: 10.0),
            SpeakerDiarizationInterval(speakerId: "2", startTimeSeconds: 15.0, endTimeSeconds: 25.0),
        ]
        let observations = [
            SpeakerVisualObservation(meetingOffsetSeconds: 2.0, visibleNames: ["Alice Chen", "Bob Smith"], activeSpeakerName: "Alice Chen"),
            SpeakerVisualObservation(meetingOffsetSeconds: 7.0, visibleNames: ["Alice Chen", "Bob Smith"], activeSpeakerName: "Alice Chen"),
            SpeakerVisualObservation(meetingOffsetSeconds: 17.0, visibleNames: ["Alice Chen", "Bob Smith"], activeSpeakerName: "Bob Smith"),
            SpeakerVisualObservation(meetingOffsetSeconds: 22.0, visibleNames: ["Alice Chen", "Bob Smith"], activeSpeakerName: "Bob Smith"),
        ]
        let existing = [
            MeetingSpeakerAttribution(speakerKey: "1", displayName: "Dr. Alicia", source: .manual, confidence: 1.0),
            MeetingSpeakerAttribution(speakerKey: "2", displayName: "Speaker 2", source: .ocrActiveSpeaker, confidence: 0, rejectedNames: ["bob smith"]),
        ]

        let resolved = SpeakerNameResolver.resolveSpeakers(
            segments: segments,
            observations: observations,
            roster: [],
            existingAttributions: existing
        )

        #expect(resolved["1"]?.displayName == "Dr. Alicia")
        #expect(resolved["1"]?.source == .manual)
        #expect(resolved["2"] == nil) // "Bob Smith" was rejected (case-insensitive)
    }

    @Test("fails closed when observations are sparse, short, or ambiguous")
    func failsClosedOnAmbiguity() {
        let segments = [
            // Only 1 observation -> fails >= 2 gate
            SpeakerDiarizationInterval(speakerId: "sparse", startTimeSeconds: 0.0, endTimeSeconds: 10.0),
            // Short speech (2.0s) -> fails >= 3.0s gate
            SpeakerDiarizationInterval(speakerId: "short", startTimeSeconds: 15.0, endTimeSeconds: 17.0),
            // Even split 2 vs 2 -> fails margin >= 1.6x gate
            SpeakerDiarizationInterval(speakerId: "tied", startTimeSeconds: 20.0, endTimeSeconds: 40.0),
            // Clean speaker for global prior balance
            SpeakerDiarizationInterval(speakerId: "clean", startTimeSeconds: 45.0, endTimeSeconds: 60.0),
        ]
        let observations = [
            SpeakerVisualObservation(meetingOffsetSeconds: 5.0, visibleNames: ["Alice Chen"], activeSpeakerName: "Alice Chen"),
            SpeakerVisualObservation(meetingOffsetSeconds: 15.5, visibleNames: ["Bob Smith"], activeSpeakerName: "Bob Smith"),
            SpeakerVisualObservation(meetingOffsetSeconds: 16.5, visibleNames: ["Bob Smith"], activeSpeakerName: "Bob Smith"),
            SpeakerVisualObservation(meetingOffsetSeconds: 22.0, visibleNames: ["Carol Wu", "Dan Lee"], activeSpeakerName: "Carol Wu"),
            SpeakerVisualObservation(meetingOffsetSeconds: 26.0, visibleNames: ["Carol Wu", "Dan Lee"], activeSpeakerName: "Carol Wu"),
            SpeakerVisualObservation(meetingOffsetSeconds: 30.0, visibleNames: ["Carol Wu", "Dan Lee"], activeSpeakerName: "Dan Lee"),
            SpeakerVisualObservation(meetingOffsetSeconds: 34.0, visibleNames: ["Carol Wu", "Dan Lee"], activeSpeakerName: "Dan Lee"),
            SpeakerVisualObservation(meetingOffsetSeconds: 48.0, visibleNames: ["Eve Patel"], activeSpeakerName: "Eve Patel"),
            SpeakerVisualObservation(meetingOffsetSeconds: 55.0, visibleNames: ["Eve Patel"], activeSpeakerName: "Eve Patel"),
        ]

        let resolved = SpeakerNameResolver.resolveSpeakers(segments: segments, observations: observations, roster: [])
        #expect(resolved["sparse"] == nil)
        #expect(resolved["short"] == nil)
        #expect(resolved["tied"] == nil)
        #expect(resolved["clean"]?.displayName == "Eve Patel")
    }

    // MARK: - TranscriptFormatter Override Integration

    @Test("TranscriptFormatter.merge applies speakerLabelOverrides while preserving deterministic numbering for unmapped speakers")
    func transcriptFormatterSpeakerOverrides() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let diarization = [
            TimedSpeakerSegment(speakerId: "spk-a", embedding: [], startTimeSeconds: 0, endTimeSeconds: 5, qualityScore: 1),
            TimedSpeakerSegment(speakerId: "spk-b", embedding: [], startTimeSeconds: 6, endTimeSeconds: 10, qualityScore: 1),
            TimedSpeakerSegment(speakerId: "spk-c", embedding: [], startTimeSeconds: 11, endTimeSeconds: 15, qualityScore: 1),
        ]
        let system = [
            SpeechSegment(start: 1, end: 4, text: "Welcome everyone."),
            SpeechSegment(start: 7, end: 9, text: "Thanks for hosting."),
            SpeechSegment(start: 11.5, end: 14, text: "Let us begin."),
        ]

        let resolved = SpeakerNameResolver.resolveSpeakers(
            segments: diarization,
            observations: [
                SpeakerVisualObservation(meetingOffsetSeconds: 1.5, visibleNames: ["Alice Chen"], activeSpeakerName: "Alice Chen"),
                SpeakerVisualObservation(meetingOffsetSeconds: 3.5, visibleNames: ["Alice Chen"], activeSpeakerName: "Alice Chen"),
                SpeakerVisualObservation(meetingOffsetSeconds: 12.0, visibleNames: ["Alice Chen"], activeSpeakerName: "Alice Chen"),
                SpeakerVisualObservation(meetingOffsetSeconds: 13.5, visibleNames: ["Alice Chen"], activeSpeakerName: "Alice Chen"),
            ],
            roster: []
        )
        let overrides = resolved.mapValues(\.displayName)
        let transcript = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            diarizationSegments: diarization,
            meetingStart: meetingStart,
            speakerLabelOverrides: overrides
        )
        let lines = transcript.split(separator: "\n").map(String.init)
        #expect(lines.count == 3)
        #expect(lines[0].hasSuffix("Alice Chen: Welcome everyone."))
        #expect(lines[1].hasSuffix("Speaker 2: Thanks for hosting."))
        #expect(lines[2].hasSuffix("Alice Chen: Let us begin."))
    }

    // MARK: - SpeakerTranscriptRewriter

    @Test("rewrites exact speaker labels while preserving timestamps, resumed dividers, and colons in speech without backslash escaping")
    func rewritesTranscriptCleanly() {
        let transcript = """
        [00:00:05] Speaker 1: Let's meet at 10:30 or check https://example.com:8080/path.
        [00:00:12] Speaker 2: Note: Speaker 1: sounds good!
        [00:00:20] speaker 1: Lowercase label should not match case-sensitive replacement.

        — Resumed —

        [00:05:00] Speaker 1: Back again: ready to continue.
        """

        let labels = SpeakerTranscriptRewriter.extractSpeakerLabels(from: transcript)
        #expect(labels == ["Speaker 1", "Speaker 2", "speaker 1"])

        let rewritten = SpeakerTranscriptRewriter.replaceSpeakerLabel(
            in: transcript,
            from: "Speaker 1",
            to: "Alice Chen"
        )
        #expect(rewritten.contains("[00:00:05] Alice Chen: Let's meet at 10:30 or check https://example.com:8080/path."))
        #expect(rewritten.contains("[00:00:12] Speaker 2: Note: Speaker 1: sounds good!"))
        #expect(rewritten.contains("[00:00:20] speaker 1: Lowercase label should not match case-sensitive replacement."))
        #expect(rewritten.contains("— Resumed —"))
        #expect(rewritten.contains("[00:05:00] Alice Chen: Back again: ready to continue."))
        #expect(!rewritten.contains("\\:"))
    }

    @Test("extracts and rewrites untimestamped and MM:SS speaker lines without corrupting prose, colons, dividers, or CRLF endings")
    func rewritesUntimestampedAndMixedTranscriptCleanly() {
        let transcript = [
            "Speaker 1: Let's meet at 10:30 or check https://example.com:8080/path.",
            "Speaker 2: Note: Speaker 1: sounds good!",
            "Note: Speaker 1: remember the demo link.",
            "Here is the plan: Speaker 1: ship first, then test.",
            "Summary: We aligned on next steps.",
            "https://example.com:8080/status",
            "— Resumed —",
            "[05:12] Speaker 1: Back with MM:SS timestamp.",
            "Dr. R. Patel: Wrapping up now.",
            "Speaker 10: Different speaker with shared prefix.",
            "Speaker 1: Final point: all clear.",
        ].joined(separator: "\r\n")

        let labels = SpeakerTranscriptRewriter.extractSpeakerLabels(from: transcript)
        #expect(labels == ["Speaker 1", "Speaker 2", "Dr. R. Patel", "Speaker 10"])

        let rewritten = SpeakerTranscriptRewriter.replaceSpeakerLabel(
            in: transcript,
            from: "Speaker 1",
            to: "Alice Chen"
        )
        let expected = [
            "Alice Chen: Let's meet at 10:30 or check https://example.com:8080/path.",
            "Speaker 2: Note: Speaker 1: sounds good!",
            "Note: Speaker 1: remember the demo link.",
            "Here is the plan: Speaker 1: ship first, then test.",
            "Summary: We aligned on next steps.",
            "https://example.com:8080/status",
            "— Resumed —",
            "[05:12] Alice Chen: Back with MM:SS timestamp.",
            "Dr. R. Patel: Wrapping up now.",
            "Speaker 10: Different speaker with shared prefix.",
            "Alice Chen: Final point: all clear.",
        ].joined(separator: "\r\n")

        #expect(rewritten == expected)
    }

    @Test("SpeakerTranscriptRewriter extracts and rewrites untimestamped #/digit/ampersand names and [M:SS] timestamps")
    func rewriterExtractsSpecialNamesAndSingleDigitMinuteTimestamps() {
        let transcript = [
            "#28 Julie Epps: Motion seconded.",
            "13 & 36 - Harri: Thanks everyone.",
            "Cr Susan O'Regan: Moving along.",
            "[5:00] Speaker 1: Single-digit minute timestamp.",
            "# heading: Not a speaker.",
            "10:30 meeting reminder",
            "Note: Ignored prose.",
        ].joined(separator: "\n")

        let labels = SpeakerTranscriptRewriter.extractSpeakerLabels(from: transcript)
        #expect(labels == ["#28 Julie Epps", "13 & 36 - Harri", "Cr Susan O'Regan", "Speaker 1"])

        let simultaneous = SpeakerTranscriptRewriter.replaceSpeakerLabels(
            in: transcript,
            overrides: [
                "#28 Julie Epps": "Julie Epps",
                "Speaker 1": "Alex Chen",
            ]
        )
        #expect(simultaneous.contains("Julie Epps: Motion seconded."))
        #expect(simultaneous.contains("13 & 36 - Harri: Thanks everyone."))
        #expect(simultaneous.contains("[5:00] Alex Chen: Single-digit minute timestamp."))
        #expect(simultaneous.contains("# heading: Not a speaker."))
        #expect(simultaneous.contains("10:30 meeting reminder"))
        #expect(simultaneous.contains("Note: Ignored prose."))
    }

    @Test("RosterIndex deduplicates in O(N), preserves conflicting emails/personIDs, and scales cleanly to 5,000+ contacts")
    func rosterIndexDeduplicationAndLookupParity() {
        var largeRoster: [SpeakerRosterCandidate] = [
            SpeakerRosterCandidate(displayName: "Pranav Hari", email: "pranav@example.com", personID: "p-self", source: .calendar, isSelf: true),
            SpeakerRosterCandidate(displayName: "Alex Kim", email: "alex.kim@acme.com", source: .calendar),
            SpeakerRosterCandidate(displayName: "Alex Kim", email: "alex.kim@globex.com", source: .calendar),
            SpeakerRosterCandidate(displayName: "Jordan Lee", personID: "p-jordan-1", source: .rolodex),
            SpeakerRosterCandidate(displayName: "Jordan Lee", personID: "p-jordan-2", source: .rolodex),
            SpeakerRosterCandidate(displayName: "Priya Nair", email: "priya@acme.com", personID: "p-priya", source: .calendar),
            SpeakerRosterCandidate(displayName: "Priya Nair", email: "PRIYA@ACME.COM", source: .contacts),
            SpeakerRosterCandidate(displayName: "Priya Nair", source: .contacts),
            SpeakerRosterCandidate(displayName: "Zoe Patel", email: "zoe@acme.com", personID: "p-zoe", source: .contacts),
        ]
        largeRoster.reserveCapacity(5_020)
        for i in 0..<5_000 {
            largeRoster.append(SpeakerRosterCandidate(
                displayName: "Contact\(i) Member\(i)",
                email: "contact\(i)@example.org",
                personID: "p-bulk-\(i)",
                source: .contacts
            ))
        }

        let index = OCRNameplateParser.buildRosterIndex(from: largeRoster)

        // Conflicting emails and personIDs are preserved in nonSelfCandidates and fail closed on lookup.
        #expect(index.nonSelfCandidates.filter { $0.displayName == "Alex Kim" }.count == 2)
        #expect(index.nonSelfCandidates.filter { $0.displayName == "Jordan Lee" }.count == 2)
        // Same-person duplicate across calendar/contacts collapsed to a single entry.
        #expect(index.nonSelfCandidates.filter { $0.displayName == "Priya Nair" }.count == 1)

        #expect(OCRNameplateParser.canonicalize("Alex Kim", using: index) == nil)
        #expect(OCRNameplateParser.canonicalize("Jordan Lee", using: index) == nil)
        #expect(OCRNameplateParser.canonicalize("Pranav Hari", using: index) == nil)
        #expect(OCRNameplateParser.canonicalize("Pranav", using: index) == nil)
        #expect(OCRNameplateParser.canonicalize("priya nair", using: index)?.personID == "p-priya")
        #expect(OCRNameplateParser.canonicalize("Priya", using: index)?.personID == "p-priya")
        #expect(OCRNameplateParser.canonicalize("Zoe P.", using: index)?.personID == "p-zoe")
        #expect(OCRNameplateParser.canonicalize("Prlya Nair", using: index)?.personID == "p-priya")
        #expect(OCRNameplateParser.canonicalize("Contact4999 Member4999", using: index)?.personID == "p-bulk-4999")
    }

    @Test("SpeakerTranscriptRewriter allows compact separators only for built-in speaker labels and round-trips rewrites")
    func compactSeparatorsOnlyForBuiltInSpeakers() {
        let transcript = [
            "Speaker 1:Hello team.",
            "You:Hi everyone.",
            "Others:Sounds good.",
            "Local speaker 2:Checking in.",
            "[00:00:05] Speaker 1:Compact with timestamp.",
            "Alice Chen:NoSpaceAfterColonShouldBeIgnored",
            "[00:00:10] Alice Chen:NoSpaceAfterColonTimestampedIgnored",
            "https://example.com/meeting",
            "[00:00:15] https://example.com/meeting",
        ].joined(separator: "\n")

        let labels = SpeakerTranscriptRewriter.extractSpeakerLabels(from: transcript)
        #expect(labels == ["Speaker 1", "You", "Others", "Local speaker 2"])

        let rewritten = SpeakerTranscriptRewriter.replaceSpeakerLabel(
            in: transcript,
            from: "Speaker 1",
            to: "Alice Chen"
        )
        #expect(rewritten.contains("Alice Chen: Hello team."))
        #expect(rewritten.contains("[00:00:05] Alice Chen: Compact with timestamp."))
        #expect(rewritten.contains("You:Hi everyone."))
        #expect(rewritten.contains("Alice Chen:NoSpaceAfterColonShouldBeIgnored"))
        #expect(rewritten.contains("[00:00:10] Alice Chen:NoSpaceAfterColonTimestampedIgnored"))

        // Rewritten lines must round-trip cleanly through extractSpeakerLabels and subsequent rewrites.
        let extractedAfterRewrite = SpeakerTranscriptRewriter.extractSpeakerLabels(from: rewritten)
        #expect(extractedAfterRewrite == ["Alice Chen", "You", "Others", "Local speaker 2"])
        let renamedAgain = SpeakerTranscriptRewriter.replaceSpeakerLabel(
            in: rewritten,
            from: "Alice Chen",
            to: "Alicia Chen"
        )
        #expect(renamedAgain.contains("Alicia Chen: Hello team."))
        #expect(renamedAgain.contains("[00:00:05] Alicia Chen: Compact with timestamp."))
    }

    @Test("SpeakerTranscriptRewriter allows valid trailing initials and suffixes while rejecting sentence-ending prose")
    func trailingAbbreviationAndInitialPeriods() {
        let transcript = [
            "Alice C.: Quick update.",
            "Cr Grahame W.: Second the motion.",
            "John Smith Jr.: Agreed.",
            "Dr. R. Patel: Moving to item two.",
            "Jane Doe PhD.: Data looks solid.",
            "PhD.: Solo suffix.",
            "Hello world.: Lowercase prose should be ignored.",
            "Hello world: Lowercase non-period prose ignored.",
            "Good Luck.: Capitalized non-suffix trailing period ignored.",
            "Done.: Short capitalized trailing period ignored.",
        ].joined(separator: "\n")

        let labels = SpeakerTranscriptRewriter.extractSpeakerLabels(from: transcript)
        #expect(labels == [
            "Alice C.",
            "Cr Grahame W.",
            "John Smith Jr.",
            "Dr. R. Patel",
            "Jane Doe PhD.",
            "PhD.",
        ])
    }

    @Test("SpeakerTranscriptRewriter enforces 60-character max length, validation errors, and knownSpeakerLabels round-trip")
    func maxLengthValidationAndKnownLabelsRoundTrip() {
        let exact60 = String(repeating: "A", count: 60)
        let over60 = String(repeating: "A", count: 61)

        #expect(SpeakerTranscriptRewriter.sanitizeReplacementLabel(exact60) == exact60)
        #expect(SpeakerTranscriptRewriter.validateSpeakerLabel(exact60) == nil)
        #expect(SpeakerTranscriptRewriter.sanitizeReplacementLabel(over60).isEmpty)
        #expect(SpeakerTranscriptRewriter.validateSpeakerLabel(over60) != nil)
        #expect(SpeakerTranscriptRewriter.validateSpeakerLabel("   ") != nil)
        #expect(SpeakerTranscriptRewriter.validateSpeakerLabel(":::") != nil)
        #expect(SpeakerTranscriptRewriter.validateSpeakerLabel("https://example.com") != nil)
        #expect(SpeakerTranscriptRewriter.validateSpeakerLabel("www.example.com") != nil)
        #expect(SpeakerTranscriptRewriter.validateSpeakerLabel("Note") != nil)
        #expect(SpeakerTranscriptRewriter.validateSpeakerLabel("alice chen") == nil)

        // Replacement with >60-char target must be ignored rather than writing an unparseable label.
        let sample = "Speaker 1: Hello."
        #expect(SpeakerTranscriptRewriter.replaceSpeakerLabel(in: sample, from: "Speaker 1", to: over60) == sample)

        // Persisted lowercase custom label on an untimestamped transcript round-trips via knownSpeakerLabels.
        let lowercaseTranscript = [
            "alice chen: Welcome everyone.",
            "Speaker 2: Thanks for joining.",
            "Note: Follow up tomorrow.",
        ].joined(separator: "\n")

        #expect(SpeakerTranscriptRewriter.extractSpeakerLabels(from: lowercaseTranscript) == ["Speaker 2"])
        #expect(
            SpeakerTranscriptRewriter.extractSpeakerLabels(
                from: lowercaseTranscript,
                knownSpeakerLabels: ["alice chen"]
            ) == ["alice chen", "Speaker 2"]
        )

        let rewritten = SpeakerTranscriptRewriter.replaceSpeakerLabel(
            in: lowercaseTranscript,
            from: "alice chen",
            to: "Alice Chen",
            knownSpeakerLabels: ["alice chen"]
        )
        #expect(rewritten == [
            "Alice Chen: Welcome everyone.",
            "Speaker 2: Thanks for joining.",
            "Note: Follow up tomorrow.",
        ].joined(separator: "\n"))
    }

    @Test("SpeakerTranscriptRewriter rejects reserved You, leading brackets, and non-self-describing untimestamped labels")
    func validationRejectsReservedYouLeadingBracketAndUntimestampedLowercase() {
        // Reserve "You" case-insensitively for any non-You speaker.
        for candidate in ["You", "you", "YOU", "  You  "] {
            #expect(SpeakerTranscriptRewriter.validateSpeakerLabel(candidate) != nil, "Expected reserved error for \(candidate)")
            #expect(SpeakerTranscriptRewriter.speakerLabelValidationError(for: candidate, currentLabel: "Speaker 1") != nil)
            #expect(SpeakerTranscriptRewriter.speakerLabelValidationError(for: candidate, currentLabel: "You") == nil)
        }

        // Reject leading '[' labels because timestamp parsing treats leading '[' as timestamp prefixes.
        for bracketed in ["[Alex]", "  [Alex]", ":[Alex]", "[00:05]"] {
            #expect(SpeakerTranscriptRewriter.validateSpeakerLabel(bracketed) != nil, "Expected leading '[' error for \(bracketed)")
            #expect(SpeakerTranscriptRewriter.speakerLabelValidationError(for: bracketed) != nil)
        }

        // Cross-device untimestamped recognition enforcement.
        #expect(SpeakerTranscriptRewriter.isSelfDescribingUntimestampedLabel("Alice Chen"))
        #expect(SpeakerTranscriptRewriter.isSelfDescribingUntimestampedLabel("Speaker 1"))
        #expect(SpeakerTranscriptRewriter.isSelfDescribingUntimestampedLabel("Others"))
        #expect(SpeakerTranscriptRewriter.isSelfDescribingUntimestampedLabel("Dr. R. Patel"))
        #expect(!SpeakerTranscriptRewriter.isSelfDescribingUntimestampedLabel("alice chen"))
        #expect(!SpeakerTranscriptRewriter.isSelfDescribingUntimestampedLabel("Alice_1"))

        #expect(SpeakerTranscriptRewriter.speakerLabelValidationError(for: "alice chen", requiresUntimestampedRecognition: false) == nil)
        #expect(SpeakerTranscriptRewriter.speakerLabelValidationError(for: "alice chen", requiresUntimestampedRecognition: true) != nil)
        #expect(SpeakerTranscriptRewriter.speakerLabelValidationError(for: "Alice Chen", requiresUntimestampedRecognition: true) == nil)
        #expect(SpeakerTranscriptRewriter.speakerLabelValidationError(for: "Speaker 1", requiresUntimestampedRecognition: true) == nil)
    }

    @Test("SpeakerTranscriptRewriter.parseSpeakerLinePrefix preserves indentation boundaries and detects untimestamped turns")
    func parseSpeakerLinePrefixAndHasUntimestampedTurns() {
        let timestamped = SpeakerTranscriptRewriter.parseSpeakerLinePrefix("[00:00:05] Alice Chen: Hello team.")
        #expect(timestamped == SpeakerTranscriptRewriter.ParsedSpeakerLine(
            prefix: "[00:00:05] ",
            timestamp: "00:00:05",
            label: "Alice Chen",
            separator: ": ",
            suffix: " Hello team.",
            body: "Hello team."
        ))
        #expect(timestamped?.hasTimestamp == true)

        let compactBuiltIn = SpeakerTranscriptRewriter.parseSpeakerLinePrefix("Speaker 1:Hello")
        #expect(compactBuiltIn == SpeakerTranscriptRewriter.ParsedSpeakerLine(
            prefix: "",
            timestamp: nil,
            label: "Speaker 1",
            separator: ":",
            suffix: "Hello",
            body: "Hello"
        ))
        #expect(compactBuiltIn?.hasTimestamp == false)

        // Indented lines must NOT be trimmed or recognized as speaker headers.
        #expect(SpeakerTranscriptRewriter.parseSpeakerLinePrefix("  Speaker 1: Indented line") == nil)
        #expect(SpeakerTranscriptRewriter.parseSpeakerLinePrefix("\t[00:00:05] Speaker 1: Indented timestamp") == nil)
        #expect(SpeakerTranscriptRewriter.parseSpeakerLinePrefix("  Alice Chen: Indented named speaker") == nil)

        // Timestamped lowercase is recognized; untimestamped lowercase requires knownSpeakerLabels.
        #expect(SpeakerTranscriptRewriter.parseSpeakerLinePrefix("[00:00:12] alice chen: Timestamped lowercase")?.label == "alice chen")
        #expect(SpeakerTranscriptRewriter.parseSpeakerLinePrefix("alice chen: Untimestamped lowercase") == nil)
        #expect(SpeakerTranscriptRewriter.parseSpeakerLinePrefix("alice chen: Untimestamped lowercase", knownSpeakerLabels: ["alice chen"])?.label == "alice chen")

        // Timestamped prose headings are rejected to match renderer rules.
        #expect(SpeakerTranscriptRewriter.parseSpeakerLinePrefix("[00:00:15] Note: remember this") == nil)

        let mixedTranscript = [
            "[00:00:05] Speaker 1: Timestamped turn.",
            "  Speaker 1: Indented non-speaker line.",
            "Speaker 2: Untimestamped turn.",
            "[00:00:12] Speaker 3: Timestamped turn.",
            "Speaker 3: Untimestamped follow-up.",
            "alice chen: Legacy untimestamped lowercase.",
        ].joined(separator: "\n")

        #expect(!SpeakerTranscriptRewriter.hasUntimestampedTurns(for: "Speaker 1", in: mixedTranscript))
        #expect(SpeakerTranscriptRewriter.hasUntimestampedTurns(for: "Speaker 2", in: mixedTranscript))
        #expect(SpeakerTranscriptRewriter.hasUntimestampedTurns(for: "Speaker 3", in: mixedTranscript))
        #expect(!SpeakerTranscriptRewriter.hasUntimestampedTurns(for: "alice chen", in: mixedTranscript))
        #expect(SpeakerTranscriptRewriter.hasUntimestampedTurns(for: "alice chen", in: mixedTranscript, knownSpeakerLabels: ["alice chen"]))
    }
}
