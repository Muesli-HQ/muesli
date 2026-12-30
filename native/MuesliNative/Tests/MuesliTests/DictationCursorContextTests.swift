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
    func readsOwnNSTextView() {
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
