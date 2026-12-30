import AppKit
import Foundation
import MuesliCore
import TelemetryDeck
import Testing
@testable import MuesliNativeApp

@Suite("Cursor-aware dictation context and formatting")
struct DictationCursorContextTests {
    private struct StubProperNounDetector: ProperNounDetecting {
        let preserved: Set<String>
        func shouldPreserveCapitalization(firstWord: String, utterance: String, precedingText: String) -> Bool {
            preserved.contains(firstWord)
        }
    }

    // MARK: - CursorSurroundingText

    @Test("Extracts bounded text before and after caret and selection")
    func surroundingTextSlicing() {
        let text = "Hello world, how are you?"
        let start = CursorSurroundingText.from(text: text, selection: NSRange(location: 0, length: 0))
        #expect(start == CursorSurroundingText(before: "", after: text))

        let mid = CursorSurroundingText.from(text: text, selection: NSRange(location: 6, length: 0))
        #expect(mid == CursorSurroundingText(before: "Hello ", after: "world, how are you?"))

        let selection = CursorSurroundingText.from(text: text, selection: NSRange(location: 6, length: 5))
        #expect(selection == CursorSurroundingText(before: "Hello ", after: ", how are you?"))

        let end = CursorSurroundingText.from(text: text, selection: NSRange(location: (text as NSString).length, length: 0))
        #expect(end == CursorSurroundingText(before: text, after: ""))

        #expect(CursorSurroundingText.from(text: text, selection: NSRange(location: -1, length: 0)) == nil)
        #expect(CursorSurroundingText.from(text: text, selection: NSRange(location: 0, length: 999)) == nil)
    }

    @Test("Windowing preserves UTF-16 surrogate pairs and composed characters")
    func surroundingTextUTF16Boundaries() {
        let text = String(repeating: "a", count: 5) + "😀" + "b" + "😀" + String(repeating: "c", count: 5)
        let caret = 5 + 2 + 1 // right after "😀b"
        // windowLength 2 lands mid-surrogate inside the preceding emoji (index 6 -> snaps forward to 7).
        // windowLength 1 lands mid-surrogate inside the following emoji (index 9 -> snaps back to 8).
        let midSurrogateBefore = CursorSurroundingText.from(text: text, selection: NSRange(location: caret, length: 0), windowLength: 2)
        #expect(midSurrogateBefore == CursorSurroundingText(before: "b", after: "😀"))

        let midSurrogateAfter = CursorSurroundingText.from(text: text, selection: NSRange(location: caret, length: 0), windowLength: 1)
        #expect(midSurrogateAfter == CursorSurroundingText(before: "b", after: ""))

        let slice = CursorSurroundingText.from(text: text, selection: NSRange(location: caret, length: 0), windowLength: 4)
        #expect(slice == CursorSurroundingText(before: "a😀b", after: "😀cc"))

        let wideSlice = CursorSurroundingText.from(text: text, selection: NSRange(location: caret, length: 0), windowLength: 6)
        #expect(wideSlice == CursorSurroundingText(before: "aaa😀b", after: "😀cccc"))
    }

    @Test("Placeholder text at {0, 0} resolves as empty field")
    func placeholderResolution() {
        #expect(CursorSurroundingText.resolvingPlaceholder(
            value: "Write a message…",
            selection: NSRange(location: 0, length: 0),
            placeholder: "Write a message…",
            characterCount: nil
        ) == .empty)

        #expect(CursorSurroundingText.resolvingPlaceholder(
            value: "Ghost",
            selection: NSRange(location: 0, length: 0),
            placeholder: nil,
            characterCount: 0
        ) == .empty)

        #expect(CursorSurroundingText.resolvingPlaceholder(
            value: "Actual text",
            selection: NSRange(location: 0, length: 0),
            placeholder: "Write a message…",
            characterCount: 11
        ) == CursorSurroundingText(before: "", after: "Actual text"))
    }

    // MARK: - Sentence boundary & formatting

    @Test("Exact repro: mid-sentence dictation after manually typed words lowercases opening word")
    func midSentenceRepro() {
        let formatted = DictationCursorFormatter.format(
            "Unable to find the developer mode in my Apple Watch.",
            surrounding: CursorSurroundingText(before: "picophone is unlocked but ", after: "")
        )
        #expect(formatted.contentText == "unable to find the developer mode in my Apple Watch.")
        #expect(formatted.insertionText == "unable to find the developer mode in my Apple Watch. ")

        let missingSpace = DictationCursorFormatter.format(
            "Unable to find the developer mode in my Apple Watch.",
            surrounding: CursorSurroundingText(before: "picophone is unlocked but", after: "")
        )
        #expect(missingSpace.contentText == "unable to find the developer mode in my Apple Watch.")
        #expect(missingSpace.insertionText == " unable to find the developer mode in my Apple Watch. ")
    }

    @Test("Mid-sentence insertion respects text both before and after cursor")
    func midSentenceWithTextAfter() {
        let bothSpaces = DictationCursorFormatter.format(
            "Reschedule.",
            surrounding: CursorSurroundingText(before: "I want to ", after: " the meeting tomorrow.")
        )
        #expect(bothSpaces == CursorFormattedInsertion(contentText: "reschedule", insertionText: "reschedule"))

        let spaceBeforeOnly = DictationCursorFormatter.format(
            "Reschedule.",
            surrounding: CursorSurroundingText(before: "I want to ", after: "the meeting tomorrow.")
        )
        #expect(spaceBeforeOnly == CursorFormattedInsertion(contentText: "reschedule", insertionText: "reschedule "))

        let spaceAfterOnly = DictationCursorFormatter.format(
            "Reschedule.",
            surrounding: CursorSurroundingText(before: "I want to", after: " the meeting tomorrow.")
        )
        #expect(spaceAfterOnly == CursorFormattedInsertion(contentText: "reschedule", insertionText: " reschedule"))

        let noSpaces = DictationCursorFormatter.format(
            "Reschedule.",
            surrounding: CursorSurroundingText(before: "I want to", after: "the meeting tomorrow.")
        )
        #expect(noSpaces == CursorFormattedInsertion(contentText: "reschedule", insertionText: " reschedule "))

        let beforePeriod = DictationCursorFormatter.format(
            "Today.",
            surrounding: CursorSurroundingText(before: "Hello world", after: ".")
        )
        #expect(beforePeriod == CursorFormattedInsertion(contentText: "today", insertionText: " today"))

        let betweenSentences = DictationCursorFormatter.format(
            "Middle sentence.",
            surrounding: CursorSurroundingText(before: "First sentence. ", after: "Second sentence.")
        )
        #expect(betweenSentences == CursorFormattedInsertion(contentText: "Middle sentence.", insertionText: "Middle sentence. "))

        let ellipsisKept = DictationCursorFormatter.format(
            "Maybe...",
            surrounding: CursorSurroundingText(before: "I think ", after: " we should go.")
        )
        #expect(ellipsisKept == CursorFormattedInsertion(contentText: "maybe...", insertionText: "maybe..."))
    }

    @Test("Sentence start capitalizes lowercase ASR while preserving mixed-case brands and custom lowercase words")
    func sentenceStartCapitalization() {
        let customWords = [CustomWord(word: "muesli")]

        for before in ["", "Hello. ", "Hello.\n", "- ", "1. ", "Hello."] {
            let formatted = DictationCursorFormatter.format(
                "testing this out.",
                surrounding: CursorSurroundingText(before: before, after: ""),
                customWords: customWords
            )
            #expect(formatted.contentText == "Testing this out.")
            if before == "Hello." {
                #expect(formatted.insertionText == " Testing this out. ")
            } else {
                #expect(formatted.insertionText == "Testing this out. ")
            }
        }

        #expect(DictationCursorFormatter.format(
            "iPhone is unlocked.",
            surrounding: .empty
        ).contentText == "iPhone is unlocked.")

        #expect(DictationCursorFormatter.format(
            "macOS settings look clean.",
            surrounding: .empty
        ).contentText == "macOS settings look clean.")

        #expect(DictationCursorFormatter.format(
            "muesli is fast.",
            surrounding: .empty,
            customWords: customWords
        ).contentText == "muesli is fast.")
    }

    @Test("Mid-sentence preserves pronouns, acronyms, proper nouns, honorifics, and capitalized custom words")
    @MainActor
    func preservesCapitalizationMidSentence() {
        let customWords = [CustomWord(word: "Muesli"), CustomWord(word: "Bodhan")]
        let before = CursorSurroundingText(before: "I think ", after: "")

        let unchangedCases = [
            "I should go.",
            "I'm ready.",
            "I've checked.",
            "I'll ship it.",
            "I'd wait.",
            "API keys are missing.",
            "NASA launched today.",
            "ChatGPT replied.",
            "U.S. markets opened.",
            "Apple Watch needs pairing.",
            "Monday morning works.",
            "January is cold.",
            "Pranav reviewed it.",
            "Google Docs crashed.",
            "Dr. Smith called.",
            "Muesli builds fast.",
            "Bodhan works locally.",
        ]

        for utterance in unchangedCases {
            let formatted = DictationCursorFormatter.format(
                utterance,
                surrounding: before,
                customWords: customWords
            )
            #expect(formatted.contentText == utterance, "Expected '\(utterance)' to keep opening capital")
        }

        // Stub detector confirms protocol seam works off-main too.
        let stubbed = DictationCursorFormatter.format(
            "Acme is hiring.",
            surrounding: before,
            properNounDetector: StubProperNounDetector(preserved: ["Acme"])
        )
        #expect(stubbed.contentText == "Acme is hiring.")
    }

    @Test("Neutral boundaries, opening punctuation, and CJK keep native casing and spacing")
    func neutralAndOpeningBoundaries() {
        #expect(DictationCursorFormatter.format(
            "Check this.",
            surrounding: CursorSurroundingText(before: "Note:", after: "")
        ).insertionText == " Check this. ")

        #expect(DictationCursorFormatter.format(
            "item",
            surrounding: CursorSurroundingText(before: "https://example.com/", after: "")
        ).insertionText == "item")

        #expect(DictationCursorFormatter.format(
            "See details.",
            surrounding: CursorSurroundingText(before: "Open (", after: ")")
        ) == CursorFormattedInsertion(contentText: "see details", insertionText: "see details"))

        #expect(DictationCursorFormatter.format(
            "hello",
            surrounding: CursorSurroundingText(before: "First sentence. \"", after: "\"")
        ) == CursorFormattedInsertion(contentText: "Hello", insertionText: "Hello"))

        #expect(DictationCursorFormatter.format(
            "你好。",
            surrounding: CursorSurroundingText(before: "我说", after: "谢谢")
        ) == CursorFormattedInsertion(contentText: "你好。", insertionText: "你好。"))

        #expect(DictationCursorFormatter.format(
            "Wait.",
            surrounding: CursorSurroundingText(before: "e.g. ", after: "")
        ).contentText == "wait.")
    }

    @Test("Straight quotes distinguish opening and closing roles for spacing")
    func straightQuoteSpacing() {
        // Closing straight double quote receives a leading space.
        #expect(DictationCursorFormatter.format(
            "and left.",
            surrounding: CursorSurroundingText(before: "He said \"yes\"", after: "")
        ) == CursorFormattedInsertion(contentText: "and left.", insertionText: " and left. "))

        // Opening straight double quote attaches without a space.
        #expect(DictationCursorFormatter.format(
            "hello",
            surrounding: CursorSurroundingText(before: "He said \"", after: "")
        ) == CursorFormattedInsertion(contentText: "hello", insertionText: "hello"))

        // Closing straight single quote receives a leading space.
        #expect(DictationCursorFormatter.format(
            "and left.",
            surrounding: CursorSurroundingText(before: "He said 'yes'", after: "")
        ) == CursorFormattedInsertion(contentText: "and left.", insertionText: " and left. "))

        // Opening straight double quote at start of dictated text gets a leading space.
        #expect(DictationCursorFormatter.format(
            "\"yes\"",
            surrounding: CursorSurroundingText(before: "He said", after: "")
        ) == CursorFormattedInsertion(contentText: "\"yes\"", insertionText: " \"yes\""))

        // Closing straight quote at end of dictated text gets a trailing space.
        #expect(DictationCursorFormatter.format(
            "\"yes\"",
            surrounding: CursorSurroundingText(before: "", after: "and left.")
        ) == CursorFormattedInsertion(contentText: "\"yes\"", insertionText: "\"yes\" "))

        // Opening straight quote in following text gets a trailing space.
        #expect(DictationCursorFormatter.format(
            "He said",
            surrounding: CursorSurroundingText(before: "", after: "\"yes\"")
        ) == CursorFormattedInsertion(contentText: "He said", insertionText: "He said "))

        // Closing straight quote in following text attaches without a trailing space.
        #expect(DictationCursorFormatter.format(
            "yes",
            surrounding: CursorSurroundingText(before: "", after: "\" and left.")
        ) == CursorFormattedInsertion(contentText: "Yes", insertionText: "Yes"))

        // Apostrophe contraction/possessive attaches without a trailing space.
        #expect(DictationCursorFormatter.format(
            "John",
            surrounding: CursorSurroundingText(before: "", after: "'s car")
        ) == CursorFormattedInsertion(contentText: "John", insertionText: "John"))
    }

    @Test("Multi-word and hyphenated vocabulary entries preserve casing with longest-match precedence")
    func multiWordAndHyphenatedVocabulary() {
        let customWords = [
            CustomWord(word: "muesli"),
            CustomWord(word: "Muesli Pro"),
            CustomWord(word: "muesli works"),
            CustomWord(word: "my-brand"),
            CustomWord(word: "Acme Studio"),
            CustomWord(word: "Co-Op"),
        ]

        // Sentence start: multi-word lowercase phrase stays lowercase.
        #expect(DictationCursorFormatter.format(
            "muesli works great.",
            surrounding: .empty,
            customWords: customWords
        ).contentText == "muesli works great.")

        // Sentence start: hyphenated lowercase entry stays lowercase.
        #expect(DictationCursorFormatter.format(
            "my-brand is launching.",
            surrounding: .empty,
            customWords: customWords
        ).contentText == "my-brand is launching.")

        // Mid-sentence: multi-word capitalized entry beats shorter lowercase "muesli".
        #expect(DictationCursorFormatter.format(
            "Muesli Pro is ready.",
            surrounding: CursorSurroundingText(before: "I think ", after: ""),
            customWords: customWords,
            properNounDetector: StubProperNounDetector(preserved: [])
        ).contentText == "Muesli Pro is ready.")

        // Mid-sentence: multi-word capitalized phrase stays capitalized.
        #expect(DictationCursorFormatter.format(
            "Acme Studio shipped it.",
            surrounding: CursorSurroundingText(before: "I heard ", after: ""),
            customWords: customWords,
            properNounDetector: StubProperNounDetector(preserved: [])
        ).contentText == "Acme Studio shipped it.")

        // Mid-sentence: hyphenated capitalized entry stays capitalized.
        #expect(DictationCursorFormatter.format(
            "Co-Op opened today.",
            surrounding: CursorSurroundingText(before: "We saw ", after: ""),
            customWords: customWords,
            properNounDetector: StubProperNounDetector(preserved: [])
        ).contentText == "Co-Op opened today.")

        // Word-boundary check: "my-branding" must not match "my-brand".
        #expect(DictationCursorFormatter.format(
            "my-branding is ready.",
            surrounding: .empty,
            customWords: customWords
        ).contentText == "My-branding is ready.")
    }

    @Test("Bare list markers insert a leading space while mid-word hyphens attach")
    func bareListMarkersVsHyphens() {
        for marker in ["-", "  -", "First\n-", "—", "–", "1."] {
            let formatted = DictationCursorFormatter.format(
                "buy milk.",
                surrounding: CursorSurroundingText(before: marker, after: "")
            )
            #expect(formatted == CursorFormattedInsertion(contentText: "Buy milk.", insertionText: " Buy milk. "),
                    "Marker '\(marker)' should capitalize and insert a leading space")
        }

        // Mid-word hyphens and em-dashes still attach without a space.
        #expect(DictationCursorFormatter.format(
            "known",
            surrounding: CursorSurroundingText(before: "well-", after: "")
        ) == CursorFormattedInsertion(contentText: "known", insertionText: "known"))

        #expect(DictationCursorFormatter.format(
            "bar",
            surrounding: CursorSurroundingText(before: "foo—", after: "")
        ) == CursorFormattedInsertion(contentText: "bar", insertionText: "bar"))
    }

    @Test("Time and corporate abbreviations keep trailing period before continuation text")
    func preservesAbbreviationPeriods() {
        for utterance in ["meet at 5 p.m.", "starts at 8 a.m.", "joined Acme Inc.", "shipped by Widget Corp.", "built by Foo Ltd."] {
            let formatted = DictationCursorFormatter.format(
                utterance,
                surrounding: CursorSurroundingText(before: "We will ", after: " tomorrow.")
            )
            #expect(formatted.contentText == utterance, "Expected abbreviation period to stay in '\(utterance)'")
        }

        // Ordinary clause period still strips.
        #expect(DictationCursorFormatter.format(
            "Meet at five.",
            surrounding: CursorSurroundingText(before: "We will ", after: " tomorrow.")
        ).contentText == "meet at five")
    }

    @Test("Long utterance mid-sentence formatting still lowercases ordinary words cleanly")
    @MainActor
    func longUtteranceBoundedAnalysis() {
        let padding = String(repeating: "extra context words ", count: 260) // >5,000 chars
        let utterance = "Unable to reproduce the issue when " + padding + "it runs."
        let formatted = DictationCursorFormatter.format(
            utterance,
            surrounding: CursorSurroundingText(before: String(repeating: "preamble ", count: 30), after: "")
        )
        #expect(formatted.contentText.hasPrefix("unable to reproduce"))
    }

    @Test("Force-preserve case keeps app lowercase rules while applying cursor spacing")
    func forcePreserveCaseWithAppRule() {
        let formatted = DictationCursorFormatter.format(
            "unable to find it",
            surrounding: CursorSurroundingText(before: "First sentence. ", after: "more text"),
            forcePreserveCase: true
        )
        #expect(formatted == CursorFormattedInsertion(contentText: "unable to find it", insertionText: "unable to find it "))
    }

    @Test("OpeningAdjustment stays strictly monotonic across growing streaming previews")
    func monotonicOpeningAdjustment() {
        let surrounding = CursorSurroundingText(before: "picophone is unlocked but", after: "")
        let adjustment = DictationCursorFormatter.openingAdjustment(
            for: "Unable",
            surrounding: surrounding
        )
        #expect(adjustment == .init(leadingPrefix: " ", caseAction: .lowercaseFirst))

        let p1 = DictationCursorFormatter.applyOpeningAdjustment(adjustment, to: "Unable")
        let p2 = DictationCursorFormatter.applyOpeningAdjustment(adjustment, to: "Unable to find")
        let p3 = DictationCursorFormatter.applyOpeningAdjustment(adjustment, to: "Unable to find developer mode.")
        #expect(p1 == " unable")
        #expect(p2 == " unable to find")
        #expect(p3 == " unable to find developer mode.")
        #expect(p2.hasPrefix(p1))
        #expect(p3.hasPrefix(p2))
    }

    @Test("Reads surrounding text directly from Muesli's own editable NSTextView")
    @MainActor
    func readsOwnNSTextView() throws {
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        textView.string = "picophone is unlocked but the toggle is hidden"
        textView.setSelectedRange(NSRange(location: 26, length: 0))
        #expect(DictationCursorContextReader.readFromOwnTextView(textView) ==
            CursorSurroundingText(before: "picophone is unlocked but ", after: "the toggle is hidden"))

        textView.setSelectedRange(NSRange(location: 26, length: 4))
        #expect(DictationCursorContextReader.readFromOwnTextView(textView) ==
            CursorSurroundingText(before: "picophone is unlocked but ", after: "toggle is hidden"))

        textView.isEditable = false
        #expect(DictationCursorContextReader.readFromOwnTextView(textView) == nil)

        // Secure field editor delegates back to its NSSecureTextField and must never be read.
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let contentView = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        window.contentView = contentView

        let secureField = NSSecureTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 24))
        secureField.stringValue = "sk-secret-api-key"
        contentView.addSubview(secureField)
        secureField.selectText(nil)
        let secureEditor = try #require(secureField.currentEditor() as? NSTextView)
        secureEditor.setSelectedRange(NSRange(location: 3, length: 0))
        #expect(DictationCursorContextReader.readFromOwnTextView(secureEditor) == nil)

        // Regular text field editor delegates to NSTextField and remains readable.
        let plainField = NSTextField(frame: NSRect(x: 10, y: 50, width: 200, height: 24))
        plainField.stringValue = "Hello world"
        contentView.addSubview(plainField)
        plainField.selectText(nil)
        let plainEditor = try #require(plainField.currentEditor() as? NSTextView)
        plainEditor.setSelectedRange(NSRange(location: 6, length: 0))
        #expect(DictationCursorContextReader.readFromOwnTextView(plainEditor) ==
            CursorSurroundingText(before: "Hello ", after: "world"))
    }

    // MARK: - End-to-end integration

    #if DEBUG
    @MainActor
    private static let disabledTelemetry: Void = {
        let config = TelemetryDeck.Config(appID: "00000000-0000-0000-0000-000000000000")
        config.analyticsDisabled = true
        TelemetryDeck.initialize(config: config)
    }()

    @Test("Standard dictation paste applies surrounding cursor context and saves formatted content text")
    @MainActor
    func endToEndStandardPaste() async throws {
        _ = Self.disabledTelemetry
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = try #require(NSPasteboard(name: .init("muesli-cursor-paste-\(UUID())")))
        defer { board.releaseGlobally() }
        board.setString("original clipboard", forType: .string)

        let database = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try database.migrateIfNeeded()
        let store = makeTestConfigStore(supportDirectory: directory)
        store.save(AppConfig())
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: database,
            configStore: store
        )

        var pasted = ""
        controller.dictationOutputTestHooks = .init(
            pasteboard: board,
            targetApplication: { .current },
            dispatchPaste: { _ in
                pasted = board.string(forType: .string) ?? ""
                return true
            },
            pasteTarget: { .text },
            surroundingText: {
                CursorSurroundingText(before: "picophone is unlocked but", after: " right now.")
            }
        )

        await withCheckedContinuation { continuation in
            controller.dictationOutputTestHooks?.settled = { continuation.resume() }
            controller.finishStandardFormattingForTesting("Unable to find developer mode.")
        }

        #expect(pasted == " unable to find developer mode")
        #expect(try database.recentDictations().first?.rawText == "unable to find developer mode")
        #expect(board.string(forType: .string) == "original clipboard")
    }

    @Test("Standard paste reads fresh cursor context at dispatch rather than stale pre-dispatch context")
    @MainActor
    func endToEndFreshCursorContextAtDispatch() async throws {
        _ = Self.disabledTelemetry
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = try #require(NSPasteboard(name: .init("muesli-cursor-fresh-\(UUID())")))
        defer { board.releaseGlobally() }

        let database = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try database.migrateIfNeeded()
        let store = makeTestConfigStore(supportDirectory: directory)
        store.save(AppConfig())
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: database,
            configStore: store
        )

        var currentContext: CursorSurroundingText? = CursorSurroundingText(before: "First sentence. ", after: "")
        var targetLookupCount = 0
        var pasted = ""
        controller.dictationOutputTestHooks = .init(
            pasteboard: board,
            targetApplication: {
                targetLookupCount += 1
                // Focus moved to a mid-sentence field before the queued paste turn runs.
                currentContext = CursorSurroundingText(before: "I think ", after: " right now.")
                return .current
            },
            dispatchPaste: { _ in
                pasted = board.string(forType: .string) ?? ""
                return true
            },
            pasteTarget: { .text },
            surroundingText: { currentContext }
        )

        await withCheckedContinuation { continuation in
            controller.dictationOutputTestHooks?.settled = { continuation.resume() }
            controller.finishStandardFormattingForTesting("This works.")
        }

        #expect(targetLookupCount >= 1)
        #expect(pasted == "this works")
        #expect(try database.recentDictations().first?.rawText == "this works")

        // Confirmed .notText targets must never read surrounding text.
        var surroundingReadsForNotText = 0
        controller.dictationOutputTestHooks = .init(
            pasteboard: board,
            targetApplication: { .current },
            dispatchPaste: { _ in true },
            pasteTarget: { .notText },
            surroundingText: {
                surroundingReadsForNotText += 1
                return CursorSurroundingText(before: "should not read ", after: "")
            }
        )
        await withCheckedContinuation { continuation in
            controller.dictationOutputTestHooks?.settled = { continuation.resume() }
            controller.finishStandardFormattingForTesting("Skipped paste.")
        }
        #expect(surroundingReadsForNotText == 0)
    }

    @Test("Nemotron live streaming keeps History capitalization aligned without boundary spaces")
    @MainActor
    func nemotronStreamingHistoryParity() throws {
        _ = Self.disabledTelemetry
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = try #require(NSPasteboard(name: .init("muesli-cursor-stream-\(UUID())")))
        defer { board.releaseGlobally() }

        let database = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try database.migrateIfNeeded()
        let store = makeTestConfigStore(supportDirectory: directory)
        store.save(AppConfig())
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: database,
            configStore: store
        )

        func runSession(surrounding: CursorSurroundingText, text: String) throws -> (typed: String, saved: String?) {
            var typed = ""
            controller.dictationOutputTestHooks = .init(
                pasteboard: board,
                targetApplication: { .current },
                typeText: { typed += $0 },
                pasteTarget: { .text },
                surroundingText: { surrounding }
            )
            let sessionID = controller.startStreamingFormattingForTesting(bundleID: "com.example.editor")
            controller.receiveStreamingFormattingForTesting(text, sessionID: sessionID)
            controller.finishStreamingFormattingForTesting(text, sessionID: sessionID)
            return (typed, try database.recentDictations().first?.rawText)
        }

        // Mid-sentence with trailing space: lowercases both live insertion and History.
        let spacedMid = try runSession(surrounding: CursorSurroundingText(before: "I think ", after: ""), text: "This works.")
        #expect(spacedMid.typed == "this works.")
        #expect(spacedMid.saved == "this works.")

        // Mid-sentence without trailing space: inserts leading space, saves content without it.
        let unspacedMid = try runSession(surrounding: CursorSurroundingText(before: "I think", after: ""), text: "This works.")
        #expect(unspacedMid.typed == " this works.")
        #expect(unspacedMid.saved == "this works.")

        // Sentence start lowercase: capitalizes both live insertion and History.
        let sentenceStart = try runSession(surrounding: .empty, text: "hello.")
        #expect(sentenceStart.typed == "Hello.")
        #expect(sentenceStart.saved == "Hello.")

        // Leading filler stripped before pronoun "I": History preserves "I" instead of lowercasing it.
        let fillerBeforeI = try runSession(surrounding: CursorSurroundingText(before: "I think ", after: ""), text: "Um, I agree.")
        #expect(fillerBeforeI.saved == "I agree.")
    }

    @Test("Nemotron live streaming defers opening case lock while a multi-word vocabulary prefix is pending")
    @MainActor
    func nemotronStreamingDefersVocabularyPhrasePrefix() throws {
        _ = Self.disabledTelemetry
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = try #require(NSPasteboard(name: .init("muesli-cursor-vocab-stream-\(UUID())")))
        defer { board.releaseGlobally() }

        let database = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try database.migrateIfNeeded()
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.customWords = [CustomWord(word: "muesli pro")]
        store.save(config)
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: database,
            configStore: store
        )

        func run(partials: [String], final: String) throws -> (typedDuringPartials: [String], typedTotal: String, saved: String?) {
            var typedTotal = ""
            var partialSnapshots: [String] = []
            controller.dictationOutputTestHooks = .init(
                pasteboard: board,
                targetApplication: { .current },
                typeText: { typedTotal += $0 },
                pasteTarget: { .text },
                surroundingText: { .empty }
            )
            let sessionID = controller.startStreamingFormattingForTesting(bundleID: "com.example.editor")
            for partial in partials {
                controller.receiveStreamingFormattingForTesting(partial, sessionID: sessionID)
                partialSnapshots.append(typedTotal)
            }
            controller.finishStreamingFormattingForTesting(final, sessionID: sessionID)
            return (partialSnapshots, typedTotal, try database.recentDictations().first?.rawText)
        }

        // Prefix "muesli " waits; completing "muesli pro works." keeps lowercase.
        let matched = try run(partials: ["muesli "], final: "muesli pro works.")
        #expect(matched.typedDuringPartials == [""])
        #expect(matched.typedTotal == "muesli pro works.")
        #expect(matched.saved == "muesli pro works.")

        // Prefix "muesli " waits; diverging to "muesli rocks." capitalizes sentence start.
        let diverged = try run(partials: ["muesli ", "muesli rocks. "], final: "muesli rocks.")
        #expect(diverged.typedDuringPartials == ["", "Muesli rocks."])
        #expect(diverged.typedTotal == "Muesli rocks.")
        #expect(diverged.saved == "Muesli rocks.")

        // Prefix "muesli " waits; finalizing with just "muesli" capitalizes sentence start.
        let endedEarly = try run(partials: ["muesli "], final: "muesli")
        #expect(endedEarly.typedDuringPartials == [""])
        #expect(endedEarly.typedTotal == "Muesli")
        #expect(endedEarly.saved == "Muesli")
    }

    @Test("StreamingCursorContextCoordinator rejects stale nonactivating panel context after focus changes")
    @MainActor
    func coordinatorRejectsStaleFromOtherAppResult() async {
        let ownPid = ProcessInfo.processInfo.processIdentifier
        let coordinator = StreamingCursorContextCoordinator()
        let sample = CursorSurroundingText(before: "I think ", after: "")

        // Frontmost app changes while the probe is in flight -> reject even when fromOtherApp is true.
        var frontmostPid: pid_t = ownPid
        let session1 = UUID()
        coordinator.beginCapture(
            sessionID: session1,
            enabled: true,
            isStillActiveAndEmpty: { true },
            externalProbe: { _, _, _ in
                .text(sample, targetPid: 999, fromOtherApp: true)
            },
            currentFrontmostPid: {
                let value = frontmostPid
                frontmostPid = 1234
                return value
            },
            currentFrontmostBundleID: { "com.muesli.app" },
            hasOwnKeyWindow: { false }
        )
        try? await Task.sleep(for: .milliseconds(50))
        #expect(coordinator.currentCapturedContextForTesting == nil)

        // Own app gains a key window while launcher probe is in flight -> reject.
        var keyWindowVisible = false
        let session2 = UUID()
        coordinator.beginCapture(
            sessionID: session2,
            enabled: true,
            isStillActiveAndEmpty: { true },
            externalProbe: { _, _, _ in
                .text(sample, targetPid: 999, fromOtherApp: true)
            },
            currentFrontmostPid: { ownPid },
            currentFrontmostBundleID: { "com.muesli.app" },
            hasOwnKeyWindow: {
                defer { keyWindowVisible = true }
                return keyWindowVisible
            }
        )
        try? await Task.sleep(for: .milliseconds(50))
        #expect(coordinator.currentCapturedContextForTesting == nil)

        // Focus remains unchanged with no own key window -> accept.
        let session3 = UUID()
        coordinator.beginCapture(
            sessionID: session3,
            enabled: true,
            isStillActiveAndEmpty: { true },
            externalProbe: { _, _, _ in
                .text(sample, targetPid: 999, fromOtherApp: true)
            },
            currentFrontmostPid: { ownPid },
            currentFrontmostBundleID: { "com.muesli.app" },
            hasOwnKeyWindow: { false }
        )
        try? await Task.sleep(for: .milliseconds(50))
        #expect(coordinator.currentCapturedContextForTesting == sample)
    }
    #endif

    @Test("BufferedDictationFinalizer applies target initialSurroundingText on final delivery")
    @MainActor
    func bufferedFinalizerFormatsWithSurroundingText() async throws {
        var text = "I want to  tomorrow."
        var selection = NSRange(location: 10, length: 0)
        let access = LiveDictationTextTarget.Access(
            snapshot: { .init(text: text, selection: selection) },
            isFocused: { true },
            select: { range in
                selection = range
                return true
            },
            replaceSelection: { replacement in
                text = (text as NSString).replacingCharacters(in: selection, with: replacement)
                selection = NSRange(location: selection.location + (replacement as NSString).length, length: 0)
                return true
            }
        )
        let target = try #require(LiveDictationTextTarget(access: access))
        #expect(target.initialSurroundingText == CursorSurroundingText(before: "I want to ", after: " tomorrow."))

        var monitored: String?
        let delivered = try await BufferedDictationFinalizer.deliver(
            text: "Reschedule the call.",
            target: target,
            isCurrent: { true },
            correctionMonitoringEnabled: { true },
            onDelivered: { monitored = $0 }
        )
        #expect(delivered)
        #expect(text == "I want to reschedule the call tomorrow.")
        #expect(monitored == "reschedule the call")
    }
}
