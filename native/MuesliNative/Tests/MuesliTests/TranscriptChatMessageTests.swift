import Testing
import FluidAudio
import MuesliCore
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

    @Test("SpeakerRenameContext rejects colliding speaker names across transcript and attributions")
    func speakerRenameContextRejectsCollisions() {
        let alice = SpeakerRenameSuggestion(displayName: "Alice Chen", subtitle: "alice@acme.com", personID: "person:alice")
        let bob = SpeakerRenameSuggestion(displayName: "Bob Smith", subtitle: "bob@acme.com", personID: "person:bob")

        let context = SpeakerRenameContext(
            currentLabel: "Speaker 1",
            suggestedParticipants: [alice, bob],
            otherSpeakerLabels: ["Alice Chen", "Speaker 2"]
        )

        #expect(context.collisionMessage(for: "Alice Chen") == SpeakerRenameContext.collisionErrorMessage)
        #expect(context.collisionMessage(for: "  alice   chen ") == SpeakerRenameContext.collisionErrorMessage)
        #expect(context.collisionMessage(for: "Álice Chen") == SpeakerRenameContext.collisionErrorMessage)
        #expect(!context.canApply(draft: "Alice Chen"))
        #expect(!context.canApply(draft: "alice chen"))
        #expect(context.resolvedSubmission(for: "Alice Chen") == nil)

        #expect(context.collisionMessage(for: "Bob Smith") == nil)
        #expect(context.canApply(draft: "Bob Smith"))
        #expect(context.resolvedSubmission(for: "Bob Smith")?.name == "Bob Smith")

        // Case-only tweak on the current speaker itself is NOT a collision with another speaker.
        let selfCaseContext = SpeakerRenameContext(
            currentLabel: "alice chen",
            otherSpeakerLabels: ["alice chen", "Bob Smith"]
        )
        #expect(selfCaseContext.collisionMessage(for: "Alice Chen") == nil)
        #expect(selfCaseContext.canApply(draft: "Alice Chen"))
        #expect(selfCaseContext.collisionMessage(for: "Bob Smith") == SpeakerRenameContext.collisionErrorMessage)

        // MeetingSpeakerPresentation wires otherSpeakerLabels excluding the speaker being edited.
        let (wiredContext, _) = MeetingSpeakerPresentation.renameContext(
            for: "Speaker 2",
            attributions: [
                MeetingSpeakerAttribution(speakerKey: "Speaker 1", displayName: "Alice Chen", source: .manual, confidence: 1.0),
            ],
            suggestions: [alice, bob],
            existingLabels: ["Alice Chen", "Speaker 2", "You"]
        )
        #expect(wiredContext.collisionMessage(for: "Alice Chen") == SpeakerRenameContext.collisionErrorMessage)
        #expect(wiredContext.collisionMessage(for: "Speaker 2") == nil)
        #expect(wiredContext.canApply(draft: "Bob Smith"))
    }

    @Test("Saved real names with leading #/digits, ampersands, titles, and apostrophes keep speaker controls")
    func savedRealNamesRetainSpeakerControls() {
        let validNames = [
            "#28 Julie Epps",
            "13 & 36 - Harri",
            "Cr Susan O'Regan",
            "Dr. R. Patel",
        ]
        for name in validNames {
            #expect(TranscriptChatMessage.isLikelySpeakerLabel(name), "Expected valid speaker label: \(name)")
        }

        let transcript = """
        [00:00:05] #28 Julie Epps: Motion seconded.
        [00:00:12] 13 & 36 - Harri: Thanks everyone.
        [00:00:20] Cr Susan O'Regan: Moving to item three.
        [00:00:28] Dr. R. Patel: Budget looks solid.
        #28 Julie Epps: Untimestamped follow up.
        13 & 36 - Harri: Untimestamped reply.
        Cr Susan O'Regan: Adjourned.
        """
        let messages = TranscriptChatMessage.messages(from: transcript)
        #expect(messages.map(\.speaker) == [
            "#28 Julie Epps",
            "13 & 36 - Harri",
            "Cr Susan O'Regan",
            "Dr. R. Patel",
            "#28 Julie Epps",
            "13 & 36 - Harri",
            "Cr Susan O'Regan",
        ])

        let rejected = [
            "# heading",
            "#",
            "10:30",
            "10",
            "https://example.com",
            "Note",
            "Action",
            "Hello world.",
            "Wait!",
            "Really?",
            String(repeating: "A", count: 61),
            "One Two Three Four Five Six Seven",
        ]
        for label in rejected {
            #expect(!TranscriptChatMessage.isLikelySpeakerLabel(label), "Expected invalid speaker label: \(label)")
        }
    }

    @Test("Trailing initial and credential periods, compact built-in colons, and knownSpeakerLabels round-trip cleanly")
    func trailingPeriodsCompactBuiltInsAndKnownLabels() {
        // #4: Valid trailing initial / credential periods match SpeakerTranscriptRewriter.
        let validPeriodLabels = [
            "Alice C.",
            "John Smith Jr.",
            "Cr Grahame W.",
            "Dr. R. Patel",
            "PhD.",
        ]
        for label in validPeriodLabels {
            #expect(TranscriptChatMessage.isLikelySpeakerLabel(label), "Expected valid period label: \(label)")
            #expect(SpeakerTranscriptRewriter.isLikelyUntimestampedSpeakerLabel(label), "Expected rewriter parity for: \(label)")
        }

        let invalidPeriodLabels = [
            "Hello world.",
            "Good Luck.",
        ]
        for label in invalidPeriodLabels {
            #expect(!TranscriptChatMessage.isLikelySpeakerLabel(label), "Expected rejected prose period label: \(label)")
            #expect(!SpeakerTranscriptRewriter.isLikelyUntimestampedSpeakerLabel(label), "Expected rewriter rejection for: \(label)")
        }

        let periodTranscript = """
        [00:00:05] Alice C.: Opening update.
        John Smith Jr.: Untimestamped response.
        Cr Grahame W.: Seconded.
        Hello world.: This is prose.
        """
        let periodMessages = TranscriptChatMessage.messages(from: periodTranscript)
        #expect(periodMessages.map(\.speaker) == ["Alice C.", "John Smith Jr.", "Cr Grahame W.", nil])

        // #19: Compact separators without space after colon work for built-in labels only.
        let compactTranscript = """
        Speaker 1:Hello
        [00:00:05] Speaker 2:Hi there
        You:Confirmed
        Others:Thanks
        Local speaker 1:In the room
        Alice:NoSpaceShouldNotSplit
        http://example.com
        """
        let compactMessages = TranscriptChatMessage.messages(from: compactTranscript)
        #expect(compactMessages.map(\.speaker) == [
            "Speaker 1",
            "Speaker 2",
            "You",
            "Others",
            "Local speaker 1",
            nil,
            nil,
        ])
        #expect(compactMessages[0].text == "Hello")
        #expect(compactMessages[1].text == "Hi there")

        // #20: Persisted knownSpeakerLabels preserve speaker headers for lowercase/custom untimestamped labels.
        let customTranscript = """
        alice chen: Untimestamped lowercase speaker.
        unknown lowercase: Not a speaker.
        """
        let withoutKnown = TranscriptChatMessage.messages(from: customTranscript)
        #expect(withoutKnown.map(\.speaker) == [nil, nil])

        let withKnown = TranscriptChatMessage.messages(
            from: customTranscript,
            knownSpeakerLabels: ["alice chen"]
        )
        #expect(withKnown.map(\.speaker) == ["alice chen", nil])
        #expect(withKnown[0].text == "Untimestamped lowercase speaker.")
    }

    @Test("SpeakerRenameContext validates typed drafts and suggestions against length, URL, and reserved-heading rules")
    func speakerRenameContextValidatesTypedDraftsAndSuggestions() {
        let over60 = String(repeating: "A", count: SpeakerTranscriptRewriter.maxSpeakerLabelLength + 1)
        let context = SpeakerRenameContext(
            currentLabel: "Speaker 1",
            suggestedParticipants: [
                SpeakerRenameSuggestion(displayName: over60),
                SpeakerRenameSuggestion(displayName: "https://evil.test/steal"),
                SpeakerRenameSuggestion(displayName: "www.example.com"),
                SpeakerRenameSuggestion(displayName: "Note"),
                SpeakerRenameSuggestion(displayName: "Summary"),
                SpeakerRenameSuggestion(displayName: "Alice C."),
            ],
            otherSpeakerLabels: ["Bob Smith"]
        )

        // Empty/whitespace draft produces no inline error while still disabling Apply.
        #expect(context.validationMessage(for: "") == nil)
        #expect(context.validationMessage(for: "   ") == nil)
        #expect(!context.canApply(draft: ""))
        #expect(!context.canApply(draft: "   "))

        // Invalid drafts and suggestions surface clear validation errors and cannot be applied.
        for invalid in [over60, "https://evil.test/steal", "www.example.com", "Note", "Summary", "http", ":::"] {
            #expect(context.validationMessage(for: invalid) != nil, "Expected validation error for: \(invalid)")
            #expect(!context.canApply(draft: invalid), "Expected canApply == false for: \(invalid)")
            #expect(context.resolvedSubmission(for: invalid) == nil, "Expected nil submission for: \(invalid)")
        }

        // Valid names including trailing initial periods pass validation.
        #expect(context.validationMessage(for: "Alice C.") == nil)
        #expect(context.canApply(draft: "Alice C."))
        #expect(context.resolvedSubmission(for: "Alice C.")?.name == "Alice C.")

        // Colliding names still surface collisionErrorMessage.
        #expect(context.validationMessage(for: "Bob Smith") == SpeakerRenameContext.collisionErrorMessage)
        #expect(!context.canApply(draft: "Bob Smith"))
    }

    @Test("Indented speaker lines do not render as editable speaker messages, preserving parity with SpeakerTranscriptRewriter")
    func indentedSpeakerLinesMatchRewriterParity() {
        let transcript = """
          Speaker 1: Indented untimestamped line
        \tSpeaker 2: Tab-indented untimestamped line
          [00:00:05] Speaker 1: Indented timestamped line
        [00:00:08]Speaker 1: Missing space after bracket
        Speaker 1: Unindented untimestamped line
        [00:00:10] Speaker 2: Unindented timestamped line
        """
        let messages = TranscriptChatMessage.messages(from: transcript)
        #expect(messages.count == 6)
        #expect(messages[0].speaker == nil)
        #expect(messages[0].text == "Speaker 1: Indented untimestamped line")
        #expect(messages[1].speaker == nil)
        #expect(messages[1].text == "Speaker 2: Tab-indented untimestamped line")
        #expect(messages[2].speaker == nil)
        #expect(messages[3].speaker == nil)
        #expect(messages[4].speaker == "Speaker 1")
        #expect(messages[4].text == "Unindented untimestamped line")
        #expect(messages[5].speaker == "Speaker 2")
        #expect(messages[5].timestamp == "00:00:10")
        #expect(messages[5].text == "Unindented timestamped line")

        let extracted = SpeakerTranscriptRewriter.extractSpeakerLabels(from: transcript)
        #expect(extracted == ["Speaker 1", "Speaker 2"])
    }

    @Test("MeetingSpeakerPresentation.matchingAttribution matches displayName only and never hijacks another speaker's key")
    func matchingAttributionMatchesDisplayNameOnly() {
        let attributions = [
            MeetingSpeakerAttribution(
                speakerKey: "Speaker 1",
                displayName: "Alice Chen",
                source: .llmSummarizer,
                confidence: 0.95
            ),
        ]

        // Editing Alice Chen resolves Alice's attribution row and enables Revert.
        let aliceResult = MeetingSpeakerPresentation.renameContext(
            for: "Alice Chen",
            attributions: attributions,
            suggestions: [],
            existingLabels: ["Alice Chen", "Speaker 1"]
        )
        #expect(aliceResult.attribution?.speakerKey == "Speaker 1")
        #expect(aliceResult.context.canReject)
        #expect(aliceResult.context.provenanceLabel == "Identified from call & notes")

        // After Speaker 1 is manually edited back into the transcript alongside Alice Chen,
        // Speaker 1 must NOT claim Alice's attribution row by speakerKey.
        let speaker1Result = MeetingSpeakerPresentation.renameContext(
            for: "Speaker 1",
            attributions: attributions,
            suggestions: [],
            existingLabels: ["Alice Chen", "Speaker 1"]
        )
        #expect(speaker1Result.attribution == nil)
        #expect(!speaker1Result.context.canReject)
        #expect(speaker1Result.context.provenanceLabel == nil)
    }

    @Test("SpeakerRenameContext enforces reserved You, leading bracket, and untimestamped self-describing rules")
    func renameContextValidatesYouBracketsAndUntimestampedRules() {
        let timestampedTranscript = "[00:00:05] Speaker 1: Hello there."
        let (timestampedContext, _) = MeetingSpeakerPresentation.renameContext(
            for: "Speaker 1",
            attributions: [],
            suggestions: [],
            existingLabels: ["Speaker 1"],
            rawTranscript: timestampedTranscript
        )
        #expect(!timestampedContext.requiresUntimestampedRecognition)
        #expect(timestampedContext.validationMessage(for: "You") != nil)
        #expect(timestampedContext.validationMessage(for: "you") != nil)
        #expect(timestampedContext.validationMessage(for: "YOU") != nil)
        #expect(!timestampedContext.canApply(draft: "you"))
        #expect(timestampedContext.validationMessage(for: "[Alice]") != nil)
        #expect(!timestampedContext.canApply(draft: "[Alice]"))
        // Lowercase names remain allowed when all turns for this speaker are timestamped.
        #expect(timestampedContext.validationMessage(for: "alice chen") == nil)
        #expect(timestampedContext.canApply(draft: "alice chen"))

        let untimestampedTranscript = "Speaker 1: Hello without timestamp."
        let (untimestampedContext, _) = MeetingSpeakerPresentation.renameContext(
            for: "Speaker 1",
            attributions: [],
            suggestions: [],
            existingLabels: ["Speaker 1"],
            rawTranscript: untimestampedTranscript
        )
        #expect(untimestampedContext.requiresUntimestampedRecognition)
        // Untimestamped turns require a self-describing label for cross-device sync compatibility.
        #expect(untimestampedContext.validationMessage(for: "alice chen") != nil)
        #expect(!untimestampedContext.canApply(draft: "alice chen"))
        #expect(untimestampedContext.validationMessage(for: "Alice Chen") == nil)
        #expect(untimestampedContext.canApply(draft: "Alice Chen"))
    }

    @Test("SpeakerRenameContext disables exact current-label suggestions while keeping case-only edits selectable")
    func suggestionStatusMatchesCanApplyAndMarksCurrentLabel() {
        let exactAlice = SpeakerRenameSuggestion(displayName: "Alice Chen", subtitle: "alice@acme.com", personID: "p:alice")
        let bob = SpeakerRenameSuggestion(displayName: "Bob Smith", subtitle: "bob@acme.com", personID: "p:bob")
        let carol = SpeakerRenameSuggestion(displayName: "Carol Diaz", subtitle: "carol@acme.com", personID: "p:carol")
        let bracketed = SpeakerRenameSuggestion(displayName: "[Guest]", subtitle: "In this meeting", personID: nil)
        let lowercase = SpeakerRenameSuggestion(displayName: "dan park", subtitle: "In this meeting", personID: nil)

        let currentAliceContext = SpeakerRenameContext(
            currentLabel: "Alice Chen",
            suggestedParticipants: [exactAlice, bob, carol, bracketed, lowercase],
            otherSpeakerLabels: ["Bob Smith"],
            requiresUntimestampedRecognition: true
        )

        #expect(currentAliceContext.suggestionStatus(for: exactAlice) == .current)
        #expect(currentAliceContext.suggestionStatus(for: exactAlice).badgeText == "Current")
        #expect(!currentAliceContext.suggestionStatus(for: exactAlice).isSelectable)
        #expect(!currentAliceContext.canApply(draft: exactAlice.displayName))

        #expect(currentAliceContext.suggestionStatus(for: bob) == .conflicting(SpeakerRenameContext.collisionErrorMessage))
        #expect(currentAliceContext.suggestionStatus(for: bob).badgeText == "In use")
        #expect(!currentAliceContext.suggestionStatus(for: bob).isSelectable)
        #expect(!currentAliceContext.canApply(draft: bob.displayName))

        #expect(currentAliceContext.suggestionStatus(for: carol) == .selectable)
        #expect(currentAliceContext.suggestionStatus(for: carol).badgeText == nil)
        #expect(currentAliceContext.canApply(draft: carol.displayName))

        #expect(currentAliceContext.suggestionStatus(for: bracketed).badgeText == "Invalid")
        #expect(!currentAliceContext.suggestionStatus(for: bracketed).isSelectable)
        #expect(!currentAliceContext.canApply(draft: bracketed.displayName))

        #expect(currentAliceContext.suggestionStatus(for: lowercase).badgeText == "Invalid")
        #expect(!currentAliceContext.suggestionStatus(for: lowercase).isSelectable)
        #expect(!currentAliceContext.canApply(draft: lowercase.displayName))

        // Valid case-only edit on the current speaker stays selectable!
        let lowercaseCurrentContext = SpeakerRenameContext(
            currentLabel: "alice chen",
            suggestedParticipants: [exactAlice],
            otherSpeakerLabels: ["Bob Smith"],
            requiresUntimestampedRecognition: true
        )
        #expect(lowercaseCurrentContext.suggestionStatus(for: exactAlice) == .selectable)
        #expect(lowercaseCurrentContext.canApply(draft: exactAlice.displayName))
    }
}
