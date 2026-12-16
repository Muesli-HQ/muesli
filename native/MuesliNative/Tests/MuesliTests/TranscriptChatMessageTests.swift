import Testing
import FluidAudio
@testable import MuesliNativeApp

@Suite("Transcript chat message parsing")
struct TranscriptChatMessageTests {
    @Test("uncertain recorded-audio speakers retain their explicit labels")
    func uncertainSpeakers() {
        let messages = TranscriptChatMessage.messages(from: "[00:00:01] Multiple speakers: Hello\n[00:00:06] Unknown speaker: Goodbye")
        #expect(messages.map(\.speaker) == ["Multiple speakers", "Unknown speaker"])
        #expect(messages.map(\.text) == ["Hello", "Goodbye"])
        #expect(messages.allSatisfy { !$0.isUser })
    }

    @Test("in-room microphone speakers keep their local labels")
    func localSpeakers() {
        let messages = TranscriptChatMessage.messages(from: """
        [10:00:00] Local speaker 1: Ahoj.
        [10:00:02] Local speaker 12: Dobrý den.
        [10:00:05] Local speaker: Ano.
        """)
        #expect(messages.map(\.speaker) == ["Local speaker 1", "Local speaker 12", "Local speaker"])
        #expect(messages.map(\.text) == ["Ahoj.", "Dobrý den.", "Ano."])
        #expect(messages.allSatisfy { !$0.isUser })
    }

    @Test("timestamped speaker lines become chat messages")
    func timestampedSpeakerLinesBecomeChatMessages() {
        let messages = TranscriptChatMessage.messages(from: """
        [10:00:00] You: Hello there.
        [10:00:04] Speaker 1: Hi back.
        """)

        #expect(messages.count == 2)
        #expect(messages[0].timestamp == "10:00:00")
        #expect(messages[0].speaker == "You")
        #expect(messages[0].text == "Hello there.")
        #expect(messages[0].isUser)
        #expect(messages[1].speaker == "Speaker 1")
        #expect(messages[1].text == "Hi back.")
        #expect(!messages[1].isUser)
    }

    @Test("plain transcript lines are preserved")
    func plainTranscriptLinesArePreserved() {
        let messages = TranscriptChatMessage.messages(from: """
        Product: launch timeline changed.

        This line has no speaker.
        """)

        #expect(messages.count == 2)
        #expect(messages[0].speaker == nil)
        #expect(messages[0].text == "Product: launch timeline changed.")
        #expect(messages[1].text == "This line has no speaker.")
    }

    @Test("named speakers with titles, hyphens, parentheses, and URLs in text are parsed")
    func namedSpeakers() {
        let messages = TranscriptChatMessage.messages(from: """
        [00:00:10] Alice Chen: Hello
        [00:01:05] Dr. R. Patel: Check https://example.com
        [00:02:00] Jean-Luc Picard: Engage!
        [00:03:00] Alex (Acme): Sounds good
        [00:03:30] Priya Nair: Ready to ship.
        [00:04:00] Jean-Luc: Make it so.
        [00:04:15] Mary O'Connor: On my way.
        [00:04:30] María de la Cruz: ¡Hola!
        """)

        #expect(messages.map(\.timestamp) == [
            "00:00:10", "00:01:05", "00:02:00", "00:03:00",
            "00:03:30", "00:04:00", "00:04:15", "00:04:30",
        ])
        #expect(messages.map(\.speaker) == [
            "Alice Chen", "Dr. R. Patel", "Jean-Luc Picard", "Alex (Acme)",
            "Priya Nair", "Jean-Luc", "Mary O'Connor", "María de la Cruz",
        ])
        #expect(messages.map(\.text) == [
            "Hello",
            "Check https://example.com",
            "Engage!",
            "Sounds good",
            "Ready to ship.",
            "Make it so.",
            "On my way.",
            "¡Hola!",
        ])
        #expect(messages.allSatisfy { !$0.isUser })
    }

    @Test("legacy speaker labels work with and without timestamps")
    func legacySpeakers() {
        let messages = TranscriptChatMessage.messages(from: """
        [00:00:01] You: First
        [00:00:02] Others: Second
        [00:00:03] Speaker 1: Third
        [00:00:04] Local speaker 2: Fourth
        [00:00:05] Multiple speakers: Fifth
        [00:00:06] Unknown speaker: Sixth
        You: Live mic partial
        Others: Live system partial
        Speaker 3: Plain speaker
        Local speaker 2: Plain local
        """)

        #expect(messages.map(\.speaker) == [
            "You", "Others", "Speaker 1", "Local speaker 2",
            "Multiple speakers", "Unknown speaker",
            "You", "Others", "Speaker 3", "Local speaker 2",
        ])
        #expect(messages.map(\.isUser) == [
            true, false, false, false, false, false,
            true, false, false, false,
        ])
    }

    @Test("un-timestamped prose with colons is not split as speaker labels")
    func rejectsProseFalsePositives() {
        let lines = [
            "Note: do this",
            "Action: send the deck",
            "Summary: all checks passed",
            "Decision: keep local storage",
            "Follow-up: confirm dates",
            "Agenda: Q3 roadmap",
            "Question: what is the latency?",
            "Answer: under 50ms",
            "TL;DR: works offline",
            "http://example.com",
            "https://example.com/meeting/123",
            "Check https://example.com for details",
            "This is a very long sentence with a colon: should not split",
            "10:30 meeting",
            "One quick thing: check the logs",
            "Hello world.: next part",
            "Wait what?: really",
            "Great job!: thanks",
            "\"Alice\": quoted prose",
            "'Alice': single-quoted prose",
            "- Alice: bullet list item",
            String(repeating: "A", count: 61) + ": too long",
            "One Two Three Four Five Six Seven: too many words",
        ]

        let messages = TranscriptChatMessage.messages(from: lines.joined(separator: "\n"))
        #expect(messages.count == lines.count)
        for (index, message) in messages.enumerated() {
            #expect(message.speaker == nil, "Expected nil speaker for line: \(lines[index])")
            #expect(message.text == lines[index])
            #expect(!message.isUser)
        }
    }

    @Test("isLikelySpeakerLabel validates edge cases directly")
    func isLikelySpeakerLabelEdgeCases() {
        let valid = [
            "Alice Chen",
            "Dr. R. Patel",
            "Alex (Acme)",
            "Priya Nair",
            "Jean-Luc",
            "Speaker 1",
            "Local speaker 2",
            "You",
            "Others",
            "Multiple speakers",
            "Unknown speaker",
        ]
        for label in valid {
            #expect(TranscriptChatMessage.isLikelySpeakerLabel(label), "Expected valid speaker label: \(label)")
        }

        let invalid = [
            "",
            "   ",
            "http",
            "https",
            "https://example.com",
            "10",
            "10:30",
            "Note",
            "Action",
            "Summary",
            "Decision",
            "Follow-up",
            "Agenda",
            "Question",
            "Answer",
            "TL;DR",
            "\"Alice\"",
            "(Acme)",
            "Alex ()",
            "Alex (Acme",
            "Hello world.",
            "Wait!",
            "Really?",
            "Wait a second. Really",
            String(repeating: "A", count: 61),
            "One Two Three Four Five Six Seven",
        ]
        for label in invalid {
            #expect(!TranscriptChatMessage.isLikelySpeakerLabel(label), "Expected invalid speaker label: \(label)")
        }
    }

    @Test("isUser is strictly true only for You case-insensitively")
    func isUserStrictlyYouOnly() {
        let messages = TranscriptChatMessage.messages(from: """
        [00:00:01] You: me
        [00:00:02] you: also me
        [00:00:03] YOU: shouting me
        [00:00:04] Yourself: not me
        [00:00:05] Alice Chen: colleague
        [00:00:06] Speaker 1: remote
        [00:00:07] Local speaker 1: room guest
        """)

        #expect(messages.map(\.isUser) == [true, true, true, false, false, false, false])
    }

    @Test("AudioFileImportController preserves timestamped real speaker names without re-wrapping")
    func importControllerPreservesNamedSpeakers() {
        let segments = [
            TimedSpeakerSegment(speakerId: "SPEAKER_0", embedding: [], startTimeSeconds: 0, endTimeSeconds: 5, qualityScore: 1.0),
            TimedSpeakerSegment(speakerId: "SPEAKER_1", embedding: [], startTimeSeconds: 5, endTimeSeconds: 10, qualityScore: 1.0),
        ]
        let namedTranscript = "[00:01:23] Alice Chen: Hello team\n[00:01:30] Dr. R. Patel: Good morning"
        let result = AudioFileImportController.formatTranscriptWithSpeakers(
            rawText: namedTranscript,
            diarizationSegments: segments,
            duration: 10.0
        )
        #expect(result == namedTranscript)
        #expect(AudioFileImportController.hasTimestampedSpeakerLabels("[00:01:23] Alex (Acme): Sounds good"))
        #expect(!AudioFileImportController.hasTimestampedSpeakerLabels("[00:01:23] Note: remember this"))
        #expect(!AudioFileImportController.hasTimestampedSpeakerLabels("[00:01:23] https://example.com"))
    }

    @Test("SpeakerRenameContext handles generic prefill, filtering, submission, and revert")
    func speakerRenameContextBehavior() {
        let alice = SpeakerRenameSuggestion(displayName: "Alice Chen", subtitle: "alice@acme.com", personID: "person:alice")
        let alex = SpeakerRenameSuggestion(displayName: "Alex Rivera", subtitle: "Calendar attendee", personID: "person:alex")
        let priya = SpeakerRenameSuggestion(displayName: "Priya Nair", subtitle: "priya@acme.com", personID: "person:priya")

        let genericContext = SpeakerRenameContext(
            currentLabel: "Speaker 1",
            provenanceLabel: nil,
            fallbackLabel: nil,
            canReject: false,
            suggestedParticipants: [priya, alice, alex]
        )
        #expect(genericContext.initialDraftName == "")
        #expect(!genericContext.canApply(draft: ""))
        #expect(!genericContext.canApply(draft: "   "))
        #expect(!genericContext.canApply(draft: "Speaker 1"))
        #expect(genericContext.canApply(draft: "Alice Chen"))
        #expect(!genericContext.canRevertToFallback)

        let filteredByPrefix = genericContext.filteredSuggestions(matching: "al")
        #expect(filteredByPrefix.map(\.displayName) == ["Alice Chen", "Alex Rivera"])

        let filteredBySubtitle = genericContext.filteredSuggestions(matching: "calendar")
        #expect(filteredBySubtitle.map(\.displayName) == ["Alex Rivera"])

        let matchedSubmission = genericContext.resolvedSubmission(for: "  alice chen ")
        #expect(matchedSubmission?.name == "alice chen")
        #expect(matchedSubmission?.personID == "person:alice")

        let customSubmission = genericContext.resolvedSubmission(for: "Jordan Lee")
        #expect(customSubmission?.name == "Jordan Lee")
        #expect(customSubmission?.personID == nil)

        let attributedContext = SpeakerRenameContext(
            currentLabel: "Alice Chen",
            provenanceLabel: "Matched from call screen",
            fallbackLabel: "Speaker 1",
            canReject: true,
            suggestedParticipants: [alice, priya]
        )
        #expect(attributedContext.initialDraftName == "Alice Chen")
        #expect(!attributedContext.canApply(draft: "Alice Chen"))
        #expect(attributedContext.canApply(draft: "Priya Nair"))
        #expect(attributedContext.canRevertToFallback)
    }
}
