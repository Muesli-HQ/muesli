import CoreGraphics
import Foundation
import Testing
@testable import MuesliNativeApp

@Suite("AutoType suggestion shaping")
struct AutoTypeShaperTests {
    private func completion(_ tokens: [(String, Double)], stop: AutoTypeCompletion.Stop = .endOfText) -> AutoTypeCompletion {
        AutoTypeCompletion(tokens: tokens.map { AutoTypeToken(text: $0.0, logprob: $0.1) }, stop: stop,
                           promptMs: 0, decodeMs: 0, reusedTokens: 0)
    }

    @Test("after a space, drops the leading space and keeps complete words")
    func afterSpace() throws {
        let raw = completion([(" file", -1.0), (" to", -0.5), (" you", -0.4), (" in", -0.3), (" a", -0.2), (" few", -0.2), (" mi", -0.1), ("nutes", -0.1), (".", -0.1), (" Thanks", -0.5)], stop: .limit)
        let shaped = try AutoTypeShaper.shape(raw, afterSpace: true, heal: nil, maxTokens: 10, firstWordOnly: false).get()
        #expect(shaped.text == "file to you in a few")
        #expect(shaped.firstWordLogProb == -1.0)
    }

    @Test("suggestion length and frequency settings set the word limit and the gate")
    func settings() throws {
        let raw = completion([(" file", -1.5), (" to", -0.5), (" you", -0.4), (" in", -0.3), (" a", -0.2)])
        let phrase = AutoTypeShaper.Thresholds(firstWord: AutoTypeModel.gemma4E2B.firstWordGate(.more, midWord: false),
                                               maxWords: AutoTypeSuggestionLength.phrase.maxWords)
        #expect(try AutoTypeShaper.shape(raw, afterSpace: true, heal: nil, maxTokens: 10, firstWordOnly: false, thresholds: phrase).get().text == "file to you")
        let balanced = AutoTypeShaper.Thresholds(firstWord: AutoTypeModel.gemma4E2B.firstWordGate(.balanced, midWord: false))
        #expect(AutoTypeShaper.shape(raw, afterSpace: true, heal: nil, maxTokens: 10, firstWordOnly: false, thresholds: balanced) == .failure(.lowConfidence(-1.5)))
        // Completing a half-typed word allows a looser gate than starting a new one; Fewer is stricter than More.
        for model in AutoTypeModel.allCases {
            #expect(model.firstWordGate(.balanced, midWord: true) <= model.firstWordGate(.balanced, midWord: false))
            #expect(model.firstWordGate(.fewer, midWord: false) > model.firstWordGate(.more, midWord: false))
        }
    }

    @Test("every model has a pinned, hashed download with its weights first; one is recommended and the default")
    func modelCatalog() throws {
        for model in AutoTypeModel.allCases {
            let release = try #require(model.release, "\(model.label) has no download")
            #expect(release.revision == model.revision && release.revision.count == 40)
            #expect(release.modelFilename == "model.safetensors")
            #expect(release.files.allSatisfy { $0.sha256?.count == 64 && ($0.expectedByteCount ?? 0) > 0 })
            #expect(model.directory.path.hasSuffix("/" + model.revision))
        }
        #expect(AutoTypeModel.allCases.filter(\.isRecommended) == [AutoTypeModel.defaultModel])
    }

    @Test("never shows a first word the token budget cut off")
    func truncatedFirstWord() {
        // One long word filling the whole budget: stage 1 asks for stage 2, which must not show it either.
        let raw = completion((0..<10).map { ($0 == 0 ? " anti" : "dis", -0.1) }, stop: .limit)
        #expect(AutoTypeShaper.shape(raw, afterSpace: true, heal: nil, maxTokens: 10, firstWordOnly: false) == .failure(.empty))
    }

    @Test("rejects a first word below the gate")
    func gate() {
        let raw = completion([(" payment", -3.5), (" now", -0.5)])
        #expect(AutoTypeShaper.shape(raw, afterSpace: true, heal: nil, maxTokens: 10, firstWordOnly: false) == .failure(.lowConfidence(-3.5)))
    }

    @Test("after a space, refuses to continue the previous word")
    func continuesPreviousWord() {
        let raw = completion([("ing", -0.2), (" now", -0.5)])
        #expect(AutoTypeShaper.shape(raw, afterSpace: true, heal: nil, maxTokens: 10, firstWordOnly: false) == .failure(.continuesPreviousWord))
    }

    @Test("stops at a sentence end the model chose")
    func sentenceEnd() throws {
        let raw = completion([(" questions", -1.6), (".", -0.2)], stop: .endOfText)
        let shaped = try AutoTypeShaper.shape(raw, afterSpace: true, heal: nil, maxTokens: 10, firstWordOnly: false).get()
        #expect(shaped.text == "questions.")
    }

    @Test("first-word stage shows only a word known to be complete")
    func firstWordOnly() throws {
        let complete = completion([(" help", -2.0), (" me", -0.2), (" with", -0.4), (" this", -0.5)], stop: .limit)
        #expect(try AutoTypeShaper.shape(complete, afterSpace: true, heal: nil, maxTokens: 4, firstWordOnly: true).get().text == "help")
        let cut = completion([(" rec", -1.0), ("eiv", -0.1), ("ab", -0.1), ("le", -0.1)], stop: .limit)
        #expect(AutoTypeShaper.shape(cut, afterSpace: true, heal: nil, maxTokens: 4, firstWordOnly: true) == .failure(.firstWordIncomplete))
    }

    @Test("a character split across tokens doesn't make a cut-off word look complete")
    func groupedByteTokens() throws {
        // Four tokens generated, three pieces emitted ("é" took two byte tokens), budget exhausted.
        let raw = completion([(" ordered", -1.0), (" caf", -0.5), ("é", -0.2), ("t", -0.1)], stop: .limit)
        #expect(try AutoTypeShaper.shape(raw, afterSpace: true, heal: nil, maxTokens: 4, firstWordOnly: false).get().text == "ordered")
        let first = completion([(" caf", -0.5), ("é", -0.2), ("t", -0.1)], stop: .limit)
        #expect(AutoTypeShaper.shape(first, afterSpace: true, heal: nil, maxTokens: 4, firstWordOnly: true) == .failure(.firstWordIncomplete))
    }

    @Test("healing shows the rest of the typed word and ignores forced tokens in the gate")
    func healing() throws {
        // " recei" was typed; " rece" + "i" were forced, "ve" and the rest were the model's choice.
        let raw = completion([(" rece", -6.0), ("i", -4.0), ("ve", -0.3), (" the", -0.4), (" file", -0.9), (".", -0.2)], stop: .endOfText)
        let shaped = try AutoTypeShaper.shape(raw, afterSpace: false, heal: " recei", maxTokens: 10, firstWordOnly: false).get()
        #expect(shaped.text == "ve the file.")
        #expect(shaped.firstWordLogProb == -0.3)
    }

    @Test("healing a fully typed word suggests the following words")
    func healingCompleteWord() throws {
        let raw = completion([(" screen", -5.0), (" works", -1.2), ("?", -0.3)], stop: .endOfText)
        let shaped = try AutoTypeShaper.shape(raw, afterSpace: false, heal: " screen", maxTokens: 10, firstWordOnly: false).get()
        #expect(shaped.text == " works?")
    }

    @Test("finds Claude Code's prompt box and the conversation above it")
    func agentPrompt() {
        let rule = String(repeating: "─", count: 40)
        let screen = ["⏺ Built the engine.", "", rule, "❯ check the CI and updated PR    ", "  reviews for the  ", rule, "  status line"].joined(separator: "\n")
        #expect(AutoTypeAgentPrompt.context(screen: screen) == "⏺ Built the engine.\n\ncheck the CI and updated PR    reviews for the ")
        #expect(AutoTypeAgentPrompt.context(screen: "$ ls\n❯ not a box") == nil)
    }

    @Test("splits the half-typed word after a space, at a line start, or at the start of the text")
    @MainActor
    func partialWord() {
        #expect(AutoTypeService.splitPartialWord("Thanks for the quic")! == ("Thanks for the", " quic"))
        #expect(AutoTypeService.splitPartialWord("Hi team,\nWe")! == ("Hi team,\n", "We"))
        #expect(AutoTypeService.splitPartialWord("Thou")! == ("", "Thou"))
        #expect(AutoTypeService.splitPartialWord("the q") == nil)
        #expect(AutoTypeService.splitPartialWord("the ") == nil)
    }

    /// OCR lines stacked 20 pt apart from y = 100, all starting at `x`.
    private func ocrLines(_ texts: [String], x: CGFloat = 300, width: CGFloat = 400) -> [OCRLine] {
        texts.enumerated().map { OCRLine(text: $1, frame: CGRect(x: x, y: 100 + CGFloat($0) * 20, width: width, height: 16)) }
    }

    @Test("screen OCR keeps every visible line, short ones too, as on screen, from the field upwards")
    @MainActor
    func screenText() {
        let lines = ocrLines(["File", "Edit", "The quarterly numbers look right", "Send",
                              "Thanks, I will forward them to legal today", "OK"])
        #expect(AutoTypeService.promptReadyScreenText(lines, field: nil, typed: "")
            == "File\nEdit\nThe quarterly numbers look right\nSend\nThanks, I will forward them to legal today\nOK")
        #expect(AutoTypeService.promptReadyScreenText(lines.shuffled(), field: nil, typed: "", maxCharacters: 50)
            == "Send\nThanks, I will forward them to legal today\nOK")
    }

    @Test("the screen text's heading names the app and its window, once each")
    @MainActor
    func screenHeader() {
        #expect(AutoTypeService.screenHeader(app: "Slack", title: "#design (Channel) - Muesli") == "Slack — #design (Channel) - Muesli")
        #expect(AutoTypeService.screenHeader(app: "Notes", title: "") == "Notes")
        #expect(AutoTypeService.screenHeader(app: "Mail", title: "Mail") == "Mail")
        #expect(AutoTypeService.screenHeader(app: "", title: "") == "")
    }

    @Test("screen OCR pieces of one visual line read left to right, even when the right one sits higher")
    @MainActor
    func screenTextReadingOrder() {
        let lines = [OCRLine(text: "(PID 19382).", frame: CGRect(x: 520, y: 98, width: 90, height: 16)),
                     OCRLine(text: "DevA is rebuilt and running again", frame: CGRect(x: 300, y: 101, width: 210, height: 16)),
                     OCRLine(text: "The prompt log is on", frame: CGRect(x: 300, y: 120, width: 150, height: 16))]
        #expect(AutoTypeService.readingOrder(lines).map(\.text)
            == ["DevA is rebuilt and running again", "(PID 19382).", "The prompt log is on"])
    }

    @Test("screen OCR keeps only lines in the field's column and not below it")
    @MainActor
    func screenTextAroundField() {
        let field = CGRect(x: 280, y: 80, width: 460, height: 120)  // lines at y 100...180 overlap it
        let lines = ocrLines(["Can you send the quarterly numbers", "Sure, they are attached here"])
            + [OCRLine(text: "Inbox Drafts Sent Archive", frame: CGRect(x: 0, y: 100, width: 200, height: 16)),
               OCRLine(text: "Connected to the sync server", frame: CGRect(x: 300, y: 400, width: 400, height: 16))]
        #expect(AutoTypeService.promptReadyScreenText(lines, field: field, typed: "")
            == "Can you send the quarterly numbers\nSure, they are attached here")
        // A field too small to stand for a pane leaves the window's text as it is.
        let tiny = CGRect(x: 300, y: 100, width: 60, height: 20)
        #expect(AutoTypeService.promptReadyScreenText(lines, field: tiny, typed: "").contains("Inbox Drafts"))
    }

    @Test("screen OCR drops the user's draft, despite OCR misreads, and keeps what follows it")
    @MainActor
    func screenTextWithoutDraft() {
        let typed = "Thanks for the numbers. I will forward them to legal"
        let lines = ocrLines(["Can you send the quarterly numbers",
                              "Thanks for the numbers. I wi11 forward",  // the draft, misread and wrapped
                              "them to legal",
                              "and the board before Friday's call"])   // past the caret, in the same document
        #expect(AutoTypeService.promptReadyScreenText(lines, field: nil, typed: typed)
            == "Can you send the quarterly numbers\nand the board before Friday's call")
        // A dropped first word still lines up.
        let typedWords = AutoTypeService.words(typed)
        #expect(AutoTypeService.startsDraft(AutoTypeService.words("for the numbers. I will"), typed: typedWords))
        #expect(!AutoTypeService.startsDraft(AutoTypeService.words("the numbers. I will forward"), typed: typedWords))
    }

    @Test("a line the user quotes, with the draft not yet on screen, doesn't cut the conversation below it")
    @MainActor
    func screenTextQuotedLine() {
        let typed = "Thanks! On your question: can you send the quarterly numbers by Friday, yes I can"
        let lines = ocrLines(["Can you send the quarterly numbers by Friday",
                              "Also loop in the legal team please",
                              "Legal wants the final draft by noon"])
        // The quoted line goes; the messages after it stay.
        #expect(AutoTypeService.promptReadyScreenText(lines, field: nil, typed: typed)
            == "Also loop in the legal team please\nLegal wants the final draft by noon")
        // With the draft on screen below them, the cut is at the draft.
        let withDraft = lines + ocrLines(["Thanks! On your question: can you send the", "quarterly numbers by Friday, yes I can"], x: 300)
            .map { OCRLine(text: $0.text, frame: $0.frame.offsetBy(dx: 0, dy: 100)) }
        #expect(AutoTypeService.promptReadyScreenText(withDraft, field: nil, typed: typed)
            == "Also loop in the legal team please\nLegal wants the final draft by noon")
    }

    @Test("short, everyday lines aren't taken for the user's text, however long the draft")
    @MainActor
    func screenTextEverydayLines() {
        let typed = "I think that we should ship it on Monday, let me know what works for you and I will set it up"
        let lines = ocrLines(["Ship it today?", "let me know", "I think that works for me",
                              "Sounds good, merging the PR now"])
        #expect(AutoTypeService.promptReadyScreenText(lines, field: nil, typed: typed)
            == "Ship it today?\nlet me know\nI think that works for me\nSounds good, merging the PR now")
        #expect(!AutoTypeService.repeatsTypedText("I think that works for me", typed: typed))
        #expect(!AutoTypeService.repeatsTypedText("let me know if that is ok", typed: typed))  // only filler in common
        #expect(AutoTypeService.repeatsTypedText("ship it on Monday, let me know what works", typed: typed))
    }

    @Test("a line repeating the user's text is dropped without using up the screen budget")
    @MainActor
    func screenTextRepeatOutsideBudget() {
        let typed = "I think that we should ship it on Monday, let me know what works for you and I will set it up"
        let lines = ocrLines(["Agenda for Monday", "ship it on Monday, let me know what works", "OK"])
        #expect(AutoTypeService.promptReadyScreenText(lines, field: nil, typed: typed, maxCharacters: 25)
            == "Agenda for Monday\nOK")
    }

    @Test("with the caret's frame, the draft is the caret's line and its wrapped lines above, however misread")
    @MainActor
    func screenTextAtCaret() {
        let typed = "Sounds good, I will send the deck tonight"
        // Misread past what text matching can line up with the start of the draft.
        let misread = ocrLines(["Can you add the pricing slide too", "S0unds g00d, l wiII send the deck"])
        #expect(AutoTypeService.promptReadyScreenText(misread, field: nil, typed: typed)
            == "Can you add the pricing slide too\nS0unds g00d, l wiII send the deck")
        let caret = CGRect(x: 520, y: 122, width: 1, height: 14)  // on the second line (y 120...136)
        #expect(AutoTypeService.promptReadyScreenText(misread, field: nil, caret: caret, typed: typed)
            == "Can you add the pricing slide too")
        // Wrapped: the caret sits on the draft's last line; the lines above it that continue the draft go too.
        let wrapped = ocrLines(["Can you add the pricing slide too", "Sounds good, I will send the", "deck tonight after"])
        let caretOnThird = CGRect(x: 420, y: 142, width: 1, height: 14)
        #expect(AutoTypeService.promptReadyScreenText(wrapped, field: nil, caret: caretOnThird, typed: typed)
            == "Can you add the pricing slide too")
        // A caret off every OCR line (the screen changed since) falls back to text matching.
        let offScreen = CGRect(x: 420, y: 600, width: 1, height: 14)
        #expect(AutoTypeService.draftLines(wrapped, caret: offScreen, typed: typed) == IndexSet(1...2))
    }

    @Test("on the caret's row, the draft is every piece up to the caret, and only those")
    @MainActor
    func screenTextCaretRow() {
        func piece(_ text: String, x: CGFloat, y: CGFloat = 100) -> OCRLine {
            OCRLine(text: text, frame: CGRect(x: x, y: y, width: CGFloat(text.count) * 7, height: 16))
        }
        // Text to the right of the caret, on its row, stays.
        let beside = [piece("Can you send the numbers?", x: 300, y: 80), piece("Thanks", x: 300), piece("Project Atlas", x: 600)]
        let caret = CGRect(x: 351, y: 102, width: 1, height: 14)
        #expect(AutoTypeService.promptReadyScreenText(beside, field: nil, caret: caret, typed: "Thanks")
            == "Can you send the numbers?\nProject Atlas")
        // Vision splits the row and misreads the first piece: both pieces up to the caret go.
        let split = [piece("Agenda for Friday", x: 300, y: 80), piece("S0unds g00d", x: 300), piece("I will send", x: 390)]
        let caretAfter = CGRect(x: 470, y: 102, width: 1, height: 14)
        #expect(AutoTypeService.promptReadyScreenText(split, field: nil, caret: caretAfter, typed: "Sounds good I will send")
            == "Agenda for Friday")
    }

    @Test("a label beside a narrow field, a split row where the draft starts, and a one-word draft")
    @MainActor
    func screenTextDraftEdges() {
        func piece(_ text: String, x: CGFloat, y: CGFloat = 100) -> OCRLine {
            OCRLine(text: text, frame: CGRect(x: x, y: y, width: CGFloat(text.count) * 7, height: 16))
        }
        // A 60 pt field doesn't crop the pane; the label left of it on the caret's row still stays.
        let narrow = CGRect(x: 400, y: 96, width: 60, height: 24)
        let labelled = [piece("Recipient Alice", x: 280), piece("Hi", x: 405)]
        #expect(AutoTypeService.promptReadyScreenText(labelled, field: narrow, caret: CGRect(x: 420, y: 102, width: 1, height: 14),
                                                      typed: "Hi") == "Recipient Alice")
        // The draft wraps, and Vision splits the row it starts on: "Sounds" goes with the rest.
        let split = [piece("Agenda for Friday", x: 300, y: 80), piece("Sounds", x: 300), piece("good I will send", x: 350),
                     piece("the deck tonight", x: 300, y: 120)]
        #expect(AutoTypeService.promptReadyScreenText(split, field: nil, caret: CGRect(x: 415, y: 122, width: 1, height: 14),
                                                      typed: "Sounds good I will send the deck tonight") == "Agenda for Friday")
        // A one-word draft without the caret: found inside the field, while the same word elsewhere stays.
        let field = CGRect(x: 290, y: 115, width: 400, height: 30)
        let short = [piece("Thanks", x: 300, y: 60), piece("Can you review this?", x: 300, y: 80), piece("Thanks", x: 300, y: 120)]
        #expect(AutoTypeService.promptReadyScreenText(short, field: field, typed: "Thanks")
            == "Thanks\nCan you review this?")
    }

    @Test("the draft never grows past the field, and a split row still reads as the draft")
    @MainActor
    func screenTextDraftSplitAndField() {
        func piece(_ text: String, x: CGFloat, y: CGFloat = 100) -> OCRLine {
            OCRLine(text: text, frame: CGRect(x: x, y: y, width: CGFloat(text.count) * 7, height: 16))
        }
        // A misread draft in a narrow field doesn't line up; a "To" label outside the field stays.
        let narrow = CGRect(x: 400, y: 76, width: 60, height: 44)
        let label = [piece("To", x: 300, y: 80), piece("A1ice to Bob", x: 405)]
        #expect(AutoTypeService.promptReadyScreenText(label, field: narrow, caret: CGRect(x: 450, y: 102, width: 1, height: 14),
                                                      typed: "Alice to Bob") == "To")
        // Without the caret, a row Vision split into pieces too short to line up is still the draft.
        let split = [piece("Agenda for Friday", x: 300, y: 80), piece("Please send", x: 300), piece("the deck", x: 385)]
        #expect(AutoTypeService.promptReadyScreenText(split, field: nil, typed: "Please send the deck") == "Agenda for Friday")
        // A label further along that row stays once the pieces hold the typed words.
        let labelled = split + [piece("Send", x: 460)]
        #expect(AutoTypeService.promptReadyScreenText(labelled, field: nil, typed: "Please send the deck") == "Agenda for Friday\nSend")
        // The same for a draft of two words, inside the field.
        let field = CGRect(x: 290, y: 115, width: 400, height: 30)
        let short = [piece("Alice", x: 300, y: 60), piece("Hi", x: 300, y: 120), piece("Alice", x: 320, y: 120)]
        #expect(AutoTypeService.promptReadyScreenText(short, field: field, typed: "Hi Alice") == "Alice")
    }

    @Test("without the caret, the draft stops once it holds the typed words, before a line on the same topic")
    @MainActor
    func screenTextDraftStops() {
        let typed = "I will send the quarterly numbers"
        let lines = ocrLines(["Agenda", "I will send the quarterly numbers", "The quarterly numbers will change?"])
        #expect(AutoTypeService.draftLines(lines, caret: nil, typed: typed) == IndexSet(integer: 1))
        #expect(AutoTypeService.promptReadyScreenText(lines, field: nil, typed: typed)
            == "Agenda\nThe quarterly numbers will change?")
    }

    @Test("screen OCR leaves out lines Vision read with low confidence")
    @MainActor
    func screenTextConfidence() {
        var lines = ocrLines(["Can you send the quarterly numbers", "Th3 b0ard rneets on Fr1day at noon"])
        lines[1].confidence = 0.3
        #expect(AutoTypeService.promptReadyScreenText(lines, field: nil, typed: "") == "Can you send the quarterly numbers")
    }
}
