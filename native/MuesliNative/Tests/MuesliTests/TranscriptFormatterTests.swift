import FluidAudio
import Testing
import Foundation
import MuesliCore
@testable import MuesliNativeApp

@Suite("TranscriptFormatter")
struct TranscriptFormatterTests {
    @Test("finalized transcripts correct exact vocabulary only in speech")
    func vocabularyInFinalTranscript() {
        let words = [
            CustomWord(word: "Rolf", aliases: ["Wolf"]),
            CustomWord(word: "Jerry", replacement: "Jeri"),
            CustomWord(word: "muesli", aliases: ["Musli"]),
            CustomWord(word: "Internationalism"),
            CustomWord(word: "my email", replacement: "demo@example.org", kind: .shortcut),
        ]
        let transcript = "[10:34:56] Wolf: Wolf’s email is my email.\r\n\nJerry met ROLF in New Delhi.\nMusli, international trade, and Wolfpack."
        let expected = "[10:34:56] Wolf: Rolf’s email is my email.\r\n\nJeri met Rolf in New Delhi.\nmuesli, international trade, and Wolfpack."
        var config = AppConfig()
        config.customWords = words
        #expect(TranscriptFormatter.applyingVocabulary(to: transcript, words: config.meetingTranscriptVocabulary) == transcript)
        config.useVocabularyInMeetingTranscripts = true
        #expect(TranscriptFormatter.applyingVocabulary(to: transcript, words: config.meetingTranscriptVocabulary) == expected)
        config.customWords = []
        #expect(TranscriptFormatter.applyingVocabulary(to: transcript, words: config.meetingTranscriptVocabulary) == transcript)
        config.customWords = [words[4]]
        #expect(TranscriptFormatter.applyingVocabulary(to: "my email", words: config.meetingTranscriptVocabulary) == "my email")
    }

    @Test("a comma separates exact aliases while URLs, emails and embedded words stay intact")
    func commaSeparatedVocabulary() {
        let words = [CustomWord(word: "Rolf", aliases: ["Wolf"]),
                     CustomWord(word: "Jerry", aliases: ["Jeri"])]
        let text = #"Wolf,Jeri Wolf’s,"Jeri" Wolfpack,JeriCode https://example.org/Wolf,Jeri "Wolf,Jeri"@example.org Wolf.test"#
        let expected = #"Rolf,Jerry Rolf’s,"Jerry" Wolfpack,JeriCode https://example.org/Wolf,Jeri "Wolf,Jeri"@example.org Wolf.test"#
        #expect(TranscriptFormatter.applyingVocabulary(to: text, words: words) == expected)
    }

    @Test("meeting vocabulary preserves Unicode delimiters and punctuation inside saved terms")
    func unicodeVocabularyBoundaries() {
        let words = [CustomWord(word: "muesli", aliases: ["Musli"]),
                     CustomWord(word: "Example.org", aliases: ["eksample.org"]),
                     CustomWord(word: "New York City", aliases: ["nyc"])]
        let transcript = "「Musli」。 Musli… Musli’s！ （eksample.org） Musli.org Musli—work New nyc。"
        let expected = "「muesli」。 muesli… muesli’s！ （Example.org） Musli.org Musli—work New New York City。"
        var config = AppConfig()
        config.customWords = words
        config.useVocabularyInMeetingTranscripts = true
        #expect(TranscriptFormatter.applyingVocabulary(to: transcript, words: config.meetingTranscriptVocabulary) == expected)
        let shortcut = CustomWord(word: "my email", replacement: "demo@example.org", kind: .shortcut)
        #expect(CustomWordMatcher.apply(text: "my email。", customWords: [shortcut]) == "my email。")
    }

    @Test("malformed preferred spellings cannot truncate a saved transcript")
    func ignoresNullInPreferredSpelling() throws {
        let json = #"""
        [
            {"word":"Ro\u0000lf","aliases":["Wolf"]},
            {"word":"Jerry","replacement":"Je\u0000ri"},
            {"word":"muesli","aliases":["Musli"]}
        ]
        """#
        let words = try JSONDecoder().decode([CustomWord].self, from: Data(json.utf8))
        let transcript = "[10:34:56] You: Wolf and Jerry had Musli for breakfast."
        let corrected = TranscriptFormatter.applyingVocabulary(to: transcript, words: words)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationStore(databaseURL: directory.appendingPathComponent("meetings.db"))
        try store.migrateIfNeeded()
        let now = Date()
        let id = try store.insertMeeting(title: "Breakfast", calendarEventID: nil, startTime: now, endTime: now,
                                         rawTranscript: corrected, formattedNotes: "", micAudioPath: nil, systemAudioPath: nil)
        #expect(try store.meeting(id: id)?.rawTranscript == "[10:34:56] You: Wolf and Jerry had muesli for breakfast.")
    }

    @Test("meeting alias expansions preserve independently spoken words on both sides")
    func preservesWordsAroundAlias() {
        let vocabulary = [CustomWord(word: "New York City", aliases: ["NYC"])]
        let transcript = "A new NYC office hosts the NYC city council."
        #expect(TranscriptFormatter.applyingVocabulary(to: transcript, words: vocabulary)
                == "A new New York City office hosts the New York City city council.")
    }

    @Test("unspaced Han speech matches exact saved terms once and preserves speaker labels")
    func embeddedHanVocabulary() {
        let words = [
            CustomWord(word: "小名", aliases: ["小明"]),
            CustomWord(word: "王先生", aliases: ["王小"]),
            CustomWord(word: "王曉明", aliases: ["王小明"]),
            CustomWord(word: "小王", aliases: ["王曉明"]),
            CustomWord(word: "muesli", aliases: ["Musli"]),
            CustomWord(word: "開會", replacement: "shortcut", kind: .shortcut),
        ]
        let transcript = "[10:34:56] 王小明: 我昨天跟王小明開會。王曉明和王小明都來了。 Musli.org Muslipack"
        #expect(TranscriptFormatter.applyingVocabulary(to: transcript, words: words)
                == "[10:34:56] 王小明: 我昨天跟王曉明開會。王曉明和王曉明都來了。 Musli.org Muslipack")
    }

    @Test("embedded Han aliases preserve complete mixed-script preferred names")
    func mixedScriptVocabulary() {
        let words = [CustomWord(word: "VS代码", aliases: ["代码"]),
                     CustomWord(word: "Studio 设计", aliases: ["设计"])]
        let input = "👋 我用VS代码，也用代码；我用Studio 设计"
        let expected = "👋 我用VS代码，也用VS代码；我用Studio 设计"
        let corrected = TranscriptFormatter.applyingVocabulary(to: input, words: words)
        #expect(corrected == expected)
        #expect(TranscriptFormatter.applyingVocabulary(to: corrected, words: words) == expected)
    }

    @Test("the longest overlapping saved term wins in the original speech")
    func longestMeetingVocabularyMatch() {
        let words = [CustomWord(word: "小明"),
                     CustomWord(word: "王曉明", aliases: ["王小明"]),
                     CustomWord(word: "早安", aliases: ["早王"]),
                     CustomWord(word: "HQ", aliases: ["York City office"]),
                     CustomWord(word: "NY", aliases: ["New York"])]
        for vocabulary in [words, Array(words.reversed())] {
            // The longest match starts after an earlier candidate in both scripts.
            let input = "我跟王小明開會。早王小明，小明。 New York City office"
            #expect(TranscriptFormatter.applyingVocabulary(to: input, words: vocabulary)
                    == "我跟王曉明開會。早王曉明，小明。 New HQ")
        }
    }

    @Test("a mixed-script preferred name competes even with only a Latin alias")
    func mixedScriptNameWithLatinAlias() {
        let words = [CustomWord(word: "Studio 设计", aliases: ["Studio"])]
        let input = "我用 Studio 设计工具。 今天用 Studio。 StudioPlan"
        #expect(TranscriptFormatter.applyingVocabulary(to: input, words: words)
                == "我用 Studio 设计工具。 今天用 Studio 设计。 StudioPlan")
    }

    @Test("a spoken possessive stays inside the saved spelling and an explicit possessive alias wins")
    func meetingVocabularyPossessives() {
        let padded = CustomWord(word: " Rolf ", aliases: ["Wolf"])
        let explicit = CustomWord(word: "Team", aliases: ["Wolf’s"])
        #expect(TranscriptFormatter.applyingVocabulary(to: "Wolf’s plan", words: [padded]) == " Rolf’s  plan")
        #expect(TranscriptFormatter.applyingVocabulary(to: "Wolf’s plan", words: [padded, explicit]) == "Team plan")
    }

    @Test("literal preferred spellings win ties and replacements are never rescanned")
    func meetingVocabularyTies() {
        let words = [CustomWord(word: "Alpha", aliases: ["ALPHA", "start"]),
                     CustomWord(word: "ALPHA", aliases: ["Alpha"]),
                     CustomWord(word: "Finish", aliases: ["Alpha"])]
        for vocabulary in [words, Array(words.reversed())] {
            #expect(TranscriptFormatter.applyingVocabulary(to: "ALPHA Alpha start", words: vocabulary)
                    == "ALPHA Alpha Alpha")
        }
    }

    @Test("embedded corrections preserve links and email addresses while correcting adjacent speech")
    func addressesInHanSpeech() {
        let words = [CustomWord(word: "王曉明", aliases: ["王小明"])]
        let input = "王小明：（https://example.org/王小明），王小明。 王小明@example.org developer+王小明@example.org example.org/王小明"
        let expected = "王曉明：（https://example.org/王小明），王曉明。 王小明@example.org developer+王小明@example.org example.org/王小明"
        #expect(TranscriptFormatter.applyingVocabulary(to: input, words: words) == expected)
        let explicit = CustomWord(word: "https://example.org/王曉明", aliases: ["https://example.org/王小明"])
        #expect(TranscriptFormatter.applyingVocabulary(to: "https://example.org/王小明", words: words + [explicit])
                == "https://example.org/王曉明")
    }

    @Test("merges mic and system segments sorted by time")
    func mergesSortedByTime() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let mic = [
            SpeechSegment(start: 0.0, end: 2.0, text: "Hello from mic"),
            SpeechSegment(start: 5.0, end: 7.0, text: "More from mic"),
        ]
        let system = [
            SpeechSegment(start: 3.0, end: 4.5, text: "Hello from system"),
        ]
        let result = TranscriptFormatter.merge(
            micSegments: mic, systemSegments: system, meetingStart: meetingStart
        )
        let lines = result.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 3)
        #expect(lines[0].contains("You: Hello from mic"))
        #expect(lines[1].contains("Others: Hello from system"))
        #expect(lines[2].contains("You: More from mic"))
    }

    @Test("includes timestamp in HH:mm:ss format")
    func timestampFormat() {
        var components = DateComponents()
        components.year = 2025; components.month = 1; components.day = 1
        components.hour = 14; components.minute = 30; components.second = 0
        let meetingStart = Calendar.current.date(from: components)!
        let mic = [SpeechSegment(start: 65.0, end: 67.0, text: "Test")]
        let result = TranscriptFormatter.merge(
            micSegments: mic, systemSegments: [], meetingStart: meetingStart
        )
        #expect(result.contains("[14:31:05]"))
    }

    @Test("handles empty segments")
    func emptySegments() {
        let result = TranscriptFormatter.merge(
            micSegments: [], systemSegments: [], meetingStart: Date()
        )
        #expect(result.isEmpty)
    }

    @Test("handles mic-only meeting")
    func micOnly() {
        let mic = [SpeechSegment(start: 0.0, end: 1.0, text: "Solo speaker")]
        let result = TranscriptFormatter.merge(
            micSegments: mic, systemSegments: [], meetingStart: Date(timeIntervalSince1970: 0)
        )
        #expect(result.contains("You: Solo speaker"))
        #expect(!result.contains("Others"))
    }

    @Test("handles system-only meeting")
    func systemOnly() {
        let system = [SpeechSegment(start: 0.0, end: 1.0, text: "Remote speaker")]
        let result = TranscriptFormatter.merge(
            micSegments: [], systemSegments: system, meetingStart: Date(timeIntervalSince1970: 0)
        )
        #expect(result.contains("Others: Remote speaker"))
        #expect(!result.contains("You"))
    }

    // MARK: - Token Consolidation

    @Test("consolidates consecutive tokens from same speaker")
    func consolidatesTokens() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        // Simulate token-level segments like Parakeet produces
        let system = [
            SpeechSegment(start: 1.0, end: 1.1, text: "Hel"),
            SpeechSegment(start: 1.1, end: 1.2, text: "lo"),
            SpeechSegment(start: 1.2, end: 1.4, text: " world"),
        ]
        let result = TranscriptFormatter.merge(
            micSegments: [], systemSegments: system, meetingStart: meetingStart
        )
        let lines = result.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 1)
        #expect(lines[0].contains("Others: Hello world"))
    }

    @Test("final meeting conversion sees phrase context across adjacent chunks")
    func finalTraditionalMeetingConversion() {
        let reconciled = TranscriptReconciler.reconcile(
            micTurns: [
                SpeechSegment(start: 0, end: 5, text: "头"),
                SpeechSegment(start: 5, end: 10, text: "发"),
            ],
            systemSegments: [],
            diarizationSegments: nil
        )
        let rawTranscript = TranscriptFormatter.merge(
            micSegments: reconciled.micSegments,
            systemSegments: [],
            meetingStart: Date(timeIntervalSince1970: 0)
        )

        let finalTranscript = ChineseTranscriptionOutput.apply(rawTranscript, language: "zh-TW")
        #expect(finalTranscript.contains("You: 頭髮"))
    }

    @Test("Traditional final conversion keeps phrase context across remote chunks")
    func finalTraditionalRemoteMeetingConversion() {
        let rawTranscript = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: [
                SpeechSegment(start: 0, end: 5, text: "我们今天讨论如何剪头"),
                SpeechSegment(start: 5, end: 10, text: "发以及后续的造型设计"),
            ],
            diarizationSegments: nil,
            meetingStart: Date(timeIntervalSince1970: 0),
            outputLanguage: "zh-TW"
        )

        let finalTranscript = ChineseTranscriptionOutput.apply(rawTranscript, language: "zh-TW")
        #expect(finalTranscript.contains("Others: 我們今天討論如何剪頭髮以及後續的造型設計"))
    }

    @Test("consolidation splits on speaker change")
    func consolidationSplitsOnSpeakerChange() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let mic = [
            SpeechSegment(start: 0.0, end: 1.0, text: "I said"),
        ]
        let system = [
            SpeechSegment(start: 2.0, end: 2.5, text: "They said"),
        ]
        let result = TranscriptFormatter.merge(
            micSegments: mic, systemSegments: system, meetingStart: meetingStart
        )
        let lines = result.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 2)
        #expect(lines[0].contains("You:"))
        #expect(lines[1].contains("Others:"))
    }

    @Test("consolidation inserts spacing between same-speaker chunk text")
    func consolidationPreservesChunkSpacing() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let system = [
            SpeechSegment(start: 0.0, end: 2.0, text: "This is the first sentence."),
            SpeechSegment(start: 2.1, end: 4.0, text: "This is the second sentence."),
        ]

        let result = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            meetingStart: meetingStart
        )

        #expect(result.contains("Others: This is the first sentence. This is the second sentence."))
    }

    @Test("formatter preserves overlapping sources after reconciliation has happened upstream")
    func preservesOverlappingSources() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let mic = [
            SpeechSegment(start: 1.0, end: 2.0, text: "wait hold on"),
        ]
        let system = [
            SpeechSegment(start: 0.8, end: 2.2, text: "can you hear me okay"),
        ]

        let result = TranscriptFormatter.merge(
            micSegments: mic,
            systemSegments: system,
            meetingStart: meetingStart
        )

        #expect(result.contains("You: wait hold on"))
        #expect(result.contains("Others: can you hear me okay"))
    }

    @Test("formatter passes through mic segments without text-based bleed filtering")
    func passesThoughMicSegmentsWithoutBleedFiltering() {
        // Capture/transcription owns source validity. The formatter passes all
        // mic segments through without text-based filtering.
        let meetingStart = Date(timeIntervalSince1970: 0)
        let mic = [
            SpeechSegment(start: 1.0, end: 3.0, text: "can you hear me okay"),
        ]
        let system = [
            SpeechSegment(start: 1.05, end: 3.0, text: "can you hear me okay"),
        ]

        let result = TranscriptFormatter.merge(
            micSegments: mic,
            systemSegments: system,
            meetingStart: meetingStart
        )

        // Both mic and system segments appear — no text-based filtering
        #expect(result.contains("You: can you hear me okay"))
        #expect(result.contains("Others: can you hear me okay"))
    }

    @Test("preserves short meeting replies after consolidation")
    func preservesShortMeetingReplies() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let system = [
            SpeechSegment(start: 0.0, end: 0.15, text: "I"),
            SpeechSegment(start: 0.16, end: 2.0, text: "mean to be honest this is working"),
        ]
        let diarization = [
            makeDiarSeg(speakerId: "spk_0", start: 0.0, end: 0.15),
            makeDiarSeg(speakerId: "spk_1", start: 0.16, end: 2.0),
        ]

        let result = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            diarizationSegments: diarization,
            meetingStart: meetingStart
        )

        #expect(result.contains("Speaker 1: I"))
        #expect(result.contains("Speaker 2: mean to be honest this is working"))
    }

    @Test("keeps isolated short replies when they are not artifact-like")
    func keepsIsolatedShortReplies() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let mic = [
            SpeechSegment(start: 0.0, end: 0.8, text: "No"),
        ]
        let system = [
            SpeechSegment(start: 2.0, end: 4.0, text: "that is a separate point"),
        ]

        let result = TranscriptFormatter.merge(
            micSegments: mic,
            systemSegments: system,
            meetingStart: meetingStart
        )

        #expect(result.contains("You: No"))
        #expect(result.contains("Others: that is a separate point"))
    }

    @Test("single segment not affected by consolidation")
    func singleSegmentConsolidation() {
        let result = TranscriptFormatter.merge(
            micSegments: [SpeechSegment(start: 0.0, end: 1.0, text: "Hello")],
            systemSegments: [],
            meetingStart: Date(timeIntervalSince1970: 0)
        )
        #expect(result.contains("You: Hello"))
    }

    // MARK: - Speaker Diarization

    @Test("diarization assigns speaker labels from diarization segments")
    func diarizationAssignsSpeakers() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let system = [
            SpeechSegment(start: 0.0, end: 5.0, text: "First person talking"),
            SpeechSegment(start: 6.0, end: 10.0, text: "Second person talking"),
        ]
        let diarization = [
            makeDiarSeg(speakerId: "spk_0", start: 0.0, end: 5.5),
            makeDiarSeg(speakerId: "spk_1", start: 5.5, end: 11.0),
        ]
        let result = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            diarizationSegments: diarization,
            meetingStart: meetingStart
        )
        let lines = result.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 2)
        #expect(lines[0].contains("Speaker 1: First person talking"))
        #expect(lines[1].contains("Speaker 2: Second person talking"))
    }

    @Test("diarization labels ordered by first appearance")
    func diarizationLabelOrder() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let system = [
            SpeechSegment(start: 0.0, end: 3.0, text: "B speaks first"),
            SpeechSegment(start: 4.0, end: 7.0, text: "A speaks second"),
        ]
        // spk_B appears first chronologically
        let diarization = [
            makeDiarSeg(speakerId: "spk_B", start: 0.0, end: 3.5),
            makeDiarSeg(speakerId: "spk_A", start: 3.5, end: 8.0),
        ]
        let result = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            diarizationSegments: diarization,
            meetingStart: meetingStart
        )
        // spk_B should be "Speaker 1" since it appears first
        #expect(result.contains("Speaker 1: B speaks first"))
        #expect(result.contains("Speaker 2: A speaks second"))
    }

    @Test("single-speaker diarization labels all system segments consistently")
    func singleSpeakerDiarizationFallback() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let system = [
            SpeechSegment(start: 0.0, end: 1.0, text: "First chunk"),
            SpeechSegment(start: 3.0, end: 4.0, text: "Second chunk"),
        ]
        let diarization = [
            makeDiarSeg(speakerId: "spk_0", start: 0.2, end: 0.8),
        ]
        let result = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            diarizationSegments: diarization,
            meetingStart: meetingStart
        )
        #expect(result.contains("Speaker 1: First chunk Second chunk"))
        #expect(!result.contains("Others:"))
    }

    @Test("nil diarization segments falls back to Others labels")
    func nilDiarizationFallback() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let system = [SpeechSegment(start: 0.0, end: 1.0, text: "Test")]
        let result = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            diarizationSegments: nil,
            meetingStart: meetingStart
        )
        #expect(result.contains("Others: Test"))
    }

    @Test("empty diarization segments falls back to Others labels")
    func emptyDiarizationFallback() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let system = [SpeechSegment(start: 0.0, end: 1.0, text: "Test")]
        let result = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            diarizationSegments: [],
            meetingStart: meetingStart
        )
        #expect(result.contains("Others: Test"))
    }

    @Test("diarization picks best overlap when multiple speakers overlap")
    func diarizationBestOverlap() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        // ASR segment 2.0-8.0 overlaps with spk_A (0-4, overlap=2) and spk_B (3-10, overlap=5)
        let system = [
            SpeechSegment(start: 2.0, end: 8.0, text: "Who said this?"),
        ]
        let diarization = [
            makeDiarSeg(speakerId: "spk_A", start: 0.0, end: 4.0),
            makeDiarSeg(speakerId: "spk_B", start: 3.0, end: 10.0),
        ]
        let result = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            diarizationSegments: diarization,
            meetingStart: meetingStart
        )
        // spk_B has more overlap (5s vs 2s)
        #expect(result.contains("Speaker 2: Who said this?"))
    }

    @Test("diarization with mic segments interleaves correctly")
    func diarizationWithMicInterleave() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let mic = [SpeechSegment(start: 5.0, end: 8.0, text: "My response")]
        let system = [
            SpeechSegment(start: 0.0, end: 4.0, text: "Remote question"),
            SpeechSegment(start: 10.0, end: 14.0, text: "Remote follow-up"),
        ]
        let diarization = [
            makeDiarSeg(speakerId: "spk_0", start: 0.0, end: 4.5),
            makeDiarSeg(speakerId: "spk_0", start: 9.0, end: 15.0),
        ]
        let result = TranscriptFormatter.merge(
            micSegments: mic,
            systemSegments: system,
            diarizationSegments: diarization,
            meetingStart: meetingStart
        )
        let lines = result.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 3)
        #expect(lines[0].contains("Speaker 1:"))
        #expect(lines[1].contains("You:"))
        #expect(lines[2].contains("Speaker 1:"))
    }

    @Test("diarization consolidates consecutive diarized tokens from same speaker")
    func diarizationConsolidatesTokens() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        // Token-level segments all within same diarization speaker
        let system = [
            SpeechSegment(start: 1.0, end: 1.1, text: "Hel"),
            SpeechSegment(start: 1.1, end: 1.2, text: "lo"),
            SpeechSegment(start: 1.2, end: 1.3, text: " wor"),
            SpeechSegment(start: 1.3, end: 1.4, text: "ld"),
        ]
        let diarization = [
            makeDiarSeg(speakerId: "spk_0", start: 0.0, end: 5.0),
        ]
        let result = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            diarizationSegments: diarization,
            meetingStart: meetingStart
        )
        let lines = result.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 1)
        #expect(lines[0].contains("Speaker 1: Hello world"))
    }

    @Test("diarization assigns a fragmented word to one speaker")
    func diarizationKeepsFragmentedWordIntact() {
        let system = [
            SpeechSegment(start: 0.7, end: 1.0, text: "H"),
            SpeechSegment(start: 1.0, end: 1.2, text: "ow"),
            SpeechSegment(start: 1.2, end: 1.5, text: " are"),
        ]
        let diarization = [
            makeDiarSeg(speakerId: "spk_0", start: 0.0, end: 1.0),
            makeDiarSeg(speakerId: "spk_1", start: 1.0, end: 2.0),
        ]

        let result = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            diarizationSegments: diarization,
            meetingStart: Date(timeIntervalSince1970: 0),
            systemSegmentsAreTokenTimed: true
        )

        #expect(result.contains("Speaker 1: How"))
        #expect(!result.contains("Speaker 1: H\n"))
        #expect(!result.contains("Speaker 2: ow"))
    }

    @Test("diarization concatenates long subword fragments")
    func diarizationConcatenatesLongSubwords() {
        let system = [
            SpeechSegment(start: 0.0, end: 0.2, text: "account"),
            SpeechSegment(start: 0.2, end: 0.4, text: "ing"),
            SpeechSegment(start: 0.4, end: 0.6, text: " complete"),
            SpeechSegment(start: 0.6, end: 0.8, text: "ly"),
            SpeechSegment(start: 0.8, end: 1.0, text: " healthi"),
            SpeechSegment(start: 1.0, end: 1.2, text: "est"),
        ]
        let diarization = [
            makeDiarSeg(speakerId: "spk_0", start: 0.0, end: 2.0),
        ]

        let result = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            diarizationSegments: diarization,
            meetingStart: Date(timeIntervalSince1970: 0),
            systemSegmentsAreTokenTimed: true
        )

        #expect(result.contains("Speaker 1: accounting completely healthiest"))
    }

    @Test("diarization keeps punctuation with the preceding word")
    func diarizationAttachesPunctuationBeforeSpeakerAttribution() {
        let system = [
            SpeechSegment(start: 0.7, end: 0.9, text: "Hello"),
            SpeechSegment(start: 0.95, end: 1.15, text: "."),
            SpeechSegment(start: 1.15, end: 1.4, text: " Next"),
        ]
        let diarization = [
            makeDiarSeg(speakerId: "spk_0", start: 0.0, end: 1.0),
            makeDiarSeg(speakerId: "spk_1", start: 1.0, end: 2.0),
        ]

        let result = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            diarizationSegments: diarization,
            meetingStart: Date(timeIntervalSince1970: 0),
            systemSegmentsAreTokenTimed: true
        )

        #expect(result.contains("Speaker 1: Hello."))
        #expect(result.contains("Speaker 2: Next"))
        #expect(!result.contains("Speaker 2: ."))
    }

    @Test("diarization keeps a contraction or hyphenated word with one speaker")
    func diarizationKeepsWordInternalPunctuationTogether() {
        let system = [
            SpeechSegment(start: 0.7, end: 0.85, text: " can"),
            SpeechSegment(start: 0.85, end: 0.95, text: "'"),
            SpeechSegment(start: 1.0, end: 1.2, text: "t"),
            SpeechSegment(start: 1.6, end: 1.75, text: " co"),
            SpeechSegment(start: 1.75, end: 1.85, text: "-"),
            SpeechSegment(start: 2.05, end: 2.3, text: "op"),
        ]
        let diarization = [
            makeDiarSeg(speakerId: "spk_0", start: 0.0, end: 1.0),
            makeDiarSeg(speakerId: "spk_1", start: 1.0, end: 2.0),
            makeDiarSeg(speakerId: "spk_0", start: 2.0, end: 3.0),
        ]

        let result = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            diarizationSegments: diarization,
            meetingStart: Date(timeIntervalSince1970: 0),
            systemSegmentsAreTokenTimed: true
        )

        #expect(result.contains("can't"))
        #expect(result.contains("co-op"))
        #expect(!result.contains(": t"))
        #expect(!result.contains(": op"))
    }

    @Test("diarization keeps punctuated tokens without leading spaces on one speaker line")
    func diarizationKeepsPunctuatedWordsOnOneSpeakerLine() {
        let diarization = [
            makeDiarSeg(speakerId: "spk_0", start: 0.0, end: 1.0),
            makeDiarSeg(speakerId: "spk_1", start: 1.0, end: 2.0),
        ]

        let cases: [(expected: String, segments: [SpeechSegment])] = [
            (
                "10:30",
                [
                    SpeechSegment(start: 0.7, end: 0.85, text: " 10"),
                    SpeechSegment(start: 0.85, end: 0.95, text: ":"),
                    SpeechSegment(start: 1.0, end: 1.2, text: "30"),
                ]
            ),
            (
                "3.5",
                [
                    SpeechSegment(start: 0.7, end: 0.85, text: " 3"),
                    SpeechSegment(start: 0.85, end: 0.95, text: "."),
                    SpeechSegment(start: 1.0, end: 1.2, text: "5"),
                ]
            ),
            (
                "e.g.",
                [
                    SpeechSegment(start: 0.7, end: 0.85, text: " e"),
                    SpeechSegment(start: 0.85, end: 0.95, text: "."),
                    SpeechSegment(start: 1.0, end: 1.1, text: "g"),
                    SpeechSegment(start: 1.1, end: 1.2, text: "."),
                ]
            ),
        ]

        for testCase in cases {
            let result = TranscriptFormatter.merge(
                micSegments: [],
                systemSegments: testCase.segments,
                diarizationSegments: diarization,
                meetingStart: Date(timeIntervalSince1970: 0),
                systemSegmentsAreTokenTimed: true
            )
            let lines = result.components(separatedBy: "\n").filter { !$0.isEmpty }
            #expect(lines.count == 1, "Expected \(testCase.expected) on one line, got: \(result)")
            #expect(lines[0].contains("Speaker 1: \(testCase.expected)"))
        }
    }

    @Test("attached punctuation does not turn a broad window into a reconstructed word")
    func diarizationKeepsPunctuationJoinConservative() {
        let system = [
            SpeechSegment(start: 0.2, end: 1.8, text: "hello"),
            SpeechSegment(start: 1.8, end: 1.9, text: "."),
        ]
        let diarization = [
            makeDiarSeg(speakerId: "spk_0", start: 0.0, end: 1.0),
            makeDiarSeg(speakerId: "spk_1", start: 1.0, end: 2.0),
        ]

        let result = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            diarizationSegments: diarization,
            meetingStart: Date(timeIntervalSince1970: 0),
            conservativeSpeakerAttribution: true,
            systemSegmentsAreTokenTimed: true
        )

        #expect(result.contains("Multiple speakers: hello."))
    }

    @Test("diarization does not merge distant punctuation across speakers")
    func diarizationKeepsDistantPunctuationSeparate() {
        let system = [
            SpeechSegment(start: 0.2, end: 0.5, text: "Hello"),
            SpeechSegment(start: 1.5, end: 1.6, text: "?"),
        ]
        let diarization = [
            makeDiarSeg(speakerId: "spk_0", start: 0.0, end: 1.0),
            makeDiarSeg(speakerId: "spk_1", start: 1.0, end: 2.0),
        ]

        let result = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            diarizationSegments: diarization,
            meetingStart: Date(timeIntervalSince1970: 0),
            systemSegmentsAreTokenTimed: true
        )

        #expect(result.contains("Speaker 1: Hello"))
        #expect(result.contains("Speaker 2: ?"))
        #expect(!result.contains("Hello?"))
    }

    @Test("diarization preserves explicit whitespace word boundaries")
    func diarizationPreservesExplicitWhitespaceBoundaries() {
        let system = [
            SpeechSegment(start: 0.7, end: 0.9, text: "Hello"),
            SpeechSegment(start: 0.99, end: 1.2, text: " world"),
        ]
        let diarization = [
            makeDiarSeg(speakerId: "spk_0", start: 0.0, end: 1.0),
            makeDiarSeg(speakerId: "spk_1", start: 1.0, end: 2.0),
        ]

        let result = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            diarizationSegments: diarization,
            meetingStart: Date(timeIntervalSince1970: 0),
            systemSegmentsAreTokenTimed: true
        )

        #expect(result.contains("Speaker 1: Hello"))
        #expect(result.contains("Speaker 2: world"))
        #expect(!result.contains("Helloworld"))
    }

    @Test("diarization keeps completed one-word chunks from different speakers apart")
    func diarizationKeepsCompletedChunksApart() {
        let system = [
            SpeechSegment(start: 0.0, end: 0.4, text: "Yes"),
            SpeechSegment(start: 0.5, end: 0.9, text: "Okay"),
        ]
        let diarization = [
            makeDiarSeg(speakerId: "spk_0", start: 0.0, end: 0.45),
            makeDiarSeg(speakerId: "spk_1", start: 0.45, end: 1.0),
        ]

        let result = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            diarizationSegments: diarization,
            meetingStart: Date(timeIntervalSince1970: 0)
        )

        #expect(result.contains("Speaker 1: Yes"))
        #expect(result.contains("Speaker 2: Okay"))
        #expect(!result.contains("YesOkay"))
    }

    @Test("three speakers identified correctly")
    func threeSpeakers() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let system = [
            SpeechSegment(start: 0.0, end: 3.0, text: "Alice talks"),
            SpeechSegment(start: 4.0, end: 7.0, text: "Bob talks"),
            SpeechSegment(start: 8.0, end: 11.0, text: "Charlie talks"),
        ]
        let diarization = [
            makeDiarSeg(speakerId: "alice", start: 0.0, end: 3.5),
            makeDiarSeg(speakerId: "bob", start: 3.5, end: 7.5),
            makeDiarSeg(speakerId: "charlie", start: 7.5, end: 12.0),
        ]
        let result = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            diarizationSegments: diarization,
            meetingStart: meetingStart
        )
        #expect(result.contains("Speaker 1: Alice talks"))
        #expect(result.contains("Speaker 2: Bob talks"))
        #expect(result.contains("Speaker 3: Charlie talks"))
    }

    // MARK: - Source Attribution (Issue #97)

    @Test("system audio segments are never labelled as You")
    func systemAudioNeverLabelledAsYou() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let system = [
            SpeechSegment(start: 0.0, end: 2.0, text: "Can everyone hear me?"),
            SpeechSegment(start: 3.0, end: 5.0, text: "Let's discuss the agenda"),
        ]
        let result = TranscriptFormatter.merge(
            micSegments: [], systemSegments: system, meetingStart: meetingStart
        )
        // System audio must be labelled "Others", never "You"
        #expect(!result.contains("You:"))
        #expect(result.contains("Others: Can everyone hear me?"))
        #expect(result.contains("Let's discuss the agenda"))
    }

    @Test("mic and system audio maintain correct labels when interleaved")
    func micAndSystemMaintainCorrectLabels() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let mic = [
            SpeechSegment(start: 0.0, end: 1.0, text: "Hello"),
            SpeechSegment(start: 4.0, end: 5.0, text: "Goodbye"),
        ]
        let system = [
            SpeechSegment(start: 2.0, end: 3.0, text: "Hi there"),
        ]
        let result = TranscriptFormatter.merge(
            micSegments: mic, systemSegments: system, meetingStart: meetingStart
        )
        let lines = result.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 3)
        #expect(lines[0].contains("You: Hello"))
        #expect(lines[1].contains("Others: Hi there"))
        #expect(lines[2].contains("You: Goodbye"))
        // No system segment should be labelled as "You"
        for line in lines where line.contains("Hi there") {
            #expect(line.contains("Others:"), "System audio segment mislabeled: \(line)")
        }
    }

    @Test("system audio with diarization never falls back to You label")
    func systemAudioWithDiarizationNeverYou() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let system = [
            SpeechSegment(start: 0.0, end: 3.0, text: "Remote speaker talking"),
        ]
        let diarization = [
            makeDiarSeg(speakerId: "spk_0", start: 0.0, end: 3.5),
        ]
        let result = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: system,
            diarizationSegments: diarization,
            meetingStart: meetingStart
        )
        // Must use diarized speaker label, not "You"
        #expect(!result.contains("You:"))
        #expect(result.contains("Speaker 1: Remote speaker talking"))
    }

    @Test("all system segments labelled as Others when no diarization available")
    func allSystemSegmentsLabelledOthers() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        // Simulate a meeting with only system audio (e.g., listening to a call)
        let system = [
            SpeechSegment(start: 0.0, end: 2.0, text: "First point"),
            SpeechSegment(start: 2.5, end: 4.0, text: "Second point"),
            SpeechSegment(start: 5.0, end: 7.0, text: "Third point"),
        ]
        let result = TranscriptFormatter.merge(
            micSegments: [], systemSegments: system, meetingStart: meetingStart
        )
        let lines = result.components(separatedBy: "\n").filter { !$0.isEmpty }
        for line in lines {
            #expect(!line.contains("You:"), "System audio should never be labelled as You: \(line)")
        }
        #expect(lines.allSatisfy { $0.contains("Others:") })
    }

    // MARK: - Microphone diarization

    @Test("mic diarization with multiple speakers labels mic segments as local speakers")
    func micDiarizationLabelsLocalSpeakers() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let mic = [
            SpeechSegment(start: 0.0, end: 4.0, text: "Welcome everyone"),
            SpeechSegment(start: 5.0, end: 9.0, text: "Thanks for having me"),
            SpeechSegment(start: 10.0, end: 12.0, text: "Let's start"),
        ]
        let micDiarization = [
            makeDiarSeg(speakerId: "room_a", start: 0.0, end: 4.5),
            makeDiarSeg(speakerId: "room_b", start: 4.5, end: 9.5),
            makeDiarSeg(speakerId: "room_a", start: 9.5, end: 12.5),
        ]
        let result = TranscriptFormatter.merge(
            micSegments: mic,
            systemSegments: [],
            diarizationSegments: nil,
            micDiarizationSegments: micDiarization,
            meetingStart: meetingStart
        )
        let lines = result.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 3)
        #expect(lines[0].contains("Local speaker 1: Welcome everyone"))
        #expect(lines[1].contains("Local speaker 2: Thanks for having me"))
        #expect(lines[2].contains("Local speaker 1: Let's start"))
        #expect(!result.contains("You:"))
    }

    @Test("mic diarization with a single speaker keeps the You label")
    func micDiarizationSingleSpeakerKeepsYou() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let mic = [
            SpeechSegment(start: 0.0, end: 3.0, text: "Just me here"),
            SpeechSegment(start: 6.0, end: 8.0, text: "Still me"),
        ]
        let micDiarization = [
            makeDiarSeg(speakerId: "room_a", start: 0.0, end: 8.0),
        ]
        let result = TranscriptFormatter.merge(
            micSegments: mic,
            systemSegments: [],
            diarizationSegments: nil,
            micDiarizationSegments: micDiarization,
            meetingStart: meetingStart
        )
        let lines = result.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.allSatisfy { $0.contains("You:") })
        #expect(!result.contains("Local speaker"))
    }

    @Test("empty mic diarization keeps the You label")
    func emptyMicDiarizationKeepsYou() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let mic = [SpeechSegment(start: 0.0, end: 3.0, text: "Hello")]
        let result = TranscriptFormatter.merge(
            micSegments: mic,
            systemSegments: [],
            diarizationSegments: nil,
            micDiarizationSegments: [],
            meetingStart: meetingStart
        )
        #expect(result.contains("You: Hello"))
    }

    @Test("local and remote speakers are numbered independently")
    func localAndRemoteSpeakersNumberedIndependently() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let mic = [
            SpeechSegment(start: 0.0, end: 3.0, text: "Room person one"),
            SpeechSegment(start: 8.0, end: 10.0, text: "Room person two"),
        ]
        let system = [
            SpeechSegment(start: 4.0, end: 7.0, text: "Remote person"),
        ]
        let micDiarization = significant([
            makeDiarSeg(speakerId: "spk_0", start: 0.0, end: 3.5),
            makeDiarSeg(speakerId: "spk_1", start: 7.5, end: 10.5),
        ])
        let systemDiarization = [
            makeDiarSeg(speakerId: "spk_0", start: 3.5, end: 7.5),
        ]
        let result = TranscriptFormatter.merge(
            micSegments: mic,
            systemSegments: system,
            diarizationSegments: systemDiarization,
            micDiarizationSegments: micDiarization,
            meetingStart: meetingStart
        )
        let lines = result.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 3)
        #expect(lines[0].contains("Local speaker 1: Room person one"))
        #expect(lines[1].contains("Speaker 1: Remote person"))
        #expect(!lines[1].contains("Local"))
        #expect(lines[2].contains("Local speaker 2: Room person two"))
    }

    @Test("mic segment without diarization coverage gets a generic local label")
    func uncoveredMicSegmentGetsGenericLocalLabel() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let mic = [
            SpeechSegment(start: 0.0, end: 2.0, text: "Covered one"),
            SpeechSegment(start: 3.0, end: 5.0, text: "Covered two"),
            SpeechSegment(start: 30.0, end: 32.0, text: "Far away"),
        ]
        let micDiarization = significant([
            makeDiarSeg(speakerId: "room_a", start: 0.0, end: 2.5),
            makeDiarSeg(speakerId: "room_b", start: 2.5, end: 5.5),
        ])
        let result = TranscriptFormatter.merge(
            micSegments: mic,
            systemSegments: [],
            diarizationSegments: nil,
            micDiarizationSegments: micDiarization,
            meetingStart: meetingStart
        )
        let lines = result.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 3)
        #expect(lines[2].contains("Local speaker: Far away"))
        #expect(!result.contains("You:"))
    }

    @Test("a brief extra mic diarizer speaker keeps the You label")
    func briefExtraMicSpeakerKeepsYou() {
        let meetingStart = Date(timeIntervalSince1970: 0)
        let mic = [
            SpeechSegment(start: 0.0, end: 10.0, text: "Talking on a call"),
            SpeechSegment(start: 20.5, end: 30.0, text: "Still talking"),
        ]
        // A cough or AEC residue: 0.4 s under a second diarizer ID.
        let micDiarization = [
            makeDiarSeg(speakerId: "room_a", start: 0.0, end: 20.0),
            makeDiarSeg(speakerId: "room_b", start: 20.0, end: 20.4),
            makeDiarSeg(speakerId: "room_a", start: 20.4, end: 60.0),
        ]
        let result = TranscriptFormatter.merge(
            micSegments: mic,
            systemSegments: [],
            diarizationSegments: nil,
            micDiarizationSegments: micDiarization,
            meetingStart: meetingStart
        )
        let lines = result.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.allSatisfy { $0.contains("You:") })
        #expect(!result.contains("Local speaker"))
    }

    @Test("Recorded word onsets distinguish turn boundaries from simultaneous speech")
    func recordedWordOnsets() throws {
        let words = [
            SpeechSegment(start: 0, end: 0.04, text: "um"),
            SpeechSegment(start: 0.98, end: 1.02, text: "yes"),
            SpeechSegment(start: 1, end: 1.04, text: "okay"),
            SpeechSegment(start: 2.1, end: 2.14, text: "wait"),
        ]
        let retained = try #require(MeetingRecordingTranscriber.timedWords(for: "Yes okay wait", in: words, offset: 0))
        let transcript = TranscriptFormatter.merge(
            micSegments: [], systemSegments: retained,
            diarizationSegments: [
                makeDiarSeg(speakerId: "a", start: 0, end: 1),
                makeDiarSeg(speakerId: "b", start: 1, end: 3),
                makeDiarSeg(speakerId: "a", start: 2, end: 2.5),
            ], meetingStart: .now, conservativeSpeakerAttribution: true)
        #expect(transcript.contains("Speaker 1: Yes"))
        #expect(transcript.contains("Speaker 2: okay"))
        #expect(transcript.contains("Multiple speakers: wait"))
    }

    // MARK: - Helpers

    /// Adds far-away speech so every speaker passes the significance filter
    /// without changing who the tested segments resolve to.
    private func significant(_ segments: [TimedSpeakerSegment]) -> [TimedSpeakerSegment] {
        let speakerIDs = Set(segments.map(\.speakerId)).sorted()
        return segments + speakerIDs.enumerated().map { index, speakerID in
            makeDiarSeg(speakerId: speakerID, start: 1_000 + Float(index) * 10, end: 1_010 + Float(index) * 10)
        }
    }

    private func makeDiarSeg(speakerId: String, start: Float, end: Float) -> TimedSpeakerSegment {
        TimedSpeakerSegment(
            speakerId: speakerId,
            embedding: [],
            startTimeSeconds: start,
            endTimeSeconds: end,
            qualityScore: 1.0
        )
    }

}
