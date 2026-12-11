import AppKit
import ApplicationServices
import Carbon
import Foundation
import MuesliCore
import Security

/// AutoType (experimental): local typeahead delivered through an input method.
///
/// The embedded input-method helper (`Contents/Library/Input Methods/MuesliCotypist.app`) owns
/// keys, the inline ghost (marked text) and insertion, and needs no permissions. It asks this
/// service — inside Muesli, which already holds Accessibility and Screen Recording — for each
/// suggestion over a Unix socket in the app's support directory. Muesli gathers context, runs
/// the base model and gates the result, and records what happened to every suggestion shown in
/// the local database (accepted ones also appear in the timeline).
@MainActor
final class AutoTypeService {
    static let shared = AutoTypeService()

    /// Set by MuesliController: screenshots conflict with meeting system-audio capture (SCStream).
    /// Closed until the controller says otherwise.
    var isScreenCaptureAllowed: () -> Bool = { false }
    /// Set by MuesliController: the user's AutoType settings, read on every request.
    var config: () -> AppConfig = { AppConfig() }
    /// Set by MuesliController: where suggestion outcomes are recorded.
    var store: DictationStore?
    /// Called after an accepted suggestion is recorded, to refresh the timeline.
    var onAccepted: () -> Void = {}

    private let analytics = AutoTypeAnalytics()
    private var server: AutoTypeSocketServer?
    private var engineTask: Task<AutoTypeEngine, Error>?
    /// The model `engineTask` loads; another selection replaces the engine and frees the old one.
    private var engineModel: AutoTypeModel?
    /// Screen OCR per app — its lines, placed on screen, and the focused field's frame — with the
    /// document it was read from, refreshed in the background through the dictation context
    /// plumbing. Used only while that document is still the focused one.
    private var screenText: [String: (lines: [OCRLine], field: CGRect?, caret: CGRect?, at: Date, document: String?, header: String)] = [:]
    private var screenInFlight: Set<String> = []
    /// The text before the caret for recent suggestions, keyed by the suggestion's ID (sent with the
    /// reply and returned with its outcome), so an outcome is recorded with the sentence it completed.
    private var recentContexts: [(id: String, before: String, model: AutoTypeModel)] = []
    private let requests = AutoTypeRequestLedger()
    private var privacyEpoch = UUID()
    func privacyChanged() {
        privacyEpoch = UUID()
        screenText.removeAll(); screenInFlight.removeAll(); recentContexts.removeAll()
        engineTask?.cancel(); engineTask = nil
    }

    static var socketURL: URL { AppIdentity.supportDirectoryURL.appendingPathComponent("cotypist.sock") }

    private var retentionTimer: Timer?

    func start() {
        guard server == nil else { return }
        guard let helper = Self.helperRequirement(AutoTypeSetup.embeddedInputMethodURL) else {
            log("socket server not started: no signed input method in this build")
            return
        }
        Task.detached(priority: .utility) { Self.installInputSource() }
        retentionTimer?.invalidate()  // `start()` runs again if the socket failed last time
        retentionTimer = Timer.scheduledTimer(withTimeInterval: 24 * 60 * 60, repeats: true) { _ in
            Task { @MainActor in
                guard let store = AutoTypeService.shared.store else { return }
                Task.detached(priority: .background) { try? store.pruneAutoTypeHistory() }
            }
        }
        do {
            server = try AutoTypeSocketServer(path: Self.socketURL.path, peerRequirement: helper) { [weak self] request in
                await self?.handle(request) ?? [:]
            }
            log("listening on \(Self.socketURL.path)")
        } catch {
            log("socket server failed: \(error)")
        }
    }

    // MARK: - Input source

    /// Installs the embedded input method into ~/Library/Input Methods and registers it. Text Input
    /// Sources only discovers input methods there, and System Settings doesn't list one reached
    /// through a symlink, so it's a copy (about 100 KB), refreshed when the app's build or signature
    /// changes. The copy is registered only if its code signature is valid and matches the
    /// embedded helper's designated requirement (same signer as this build).
    /// Enabling and selecting stay with the user: macOS doesn't persist an input source enabled
    /// from code, and refuses programmatic selection of a third-party one.
    /// Runs off the main actor: it copies a bundle and validates a code signature. Registering hops
    /// back to the main thread.
    nonisolated static func installInputSource() {
        func log(_ message: String) { fputs("[autotype] \(message)\n", stderr) }
        let fileManager = FileManager.default
        let embedded = AutoTypeSetup.embeddedInputMethodURL
        guard fileManager.fileExists(atPath: embedded.path) else { log("input method not bundled"); return }
        let folder = fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Input Methods")
        let installed = folder.appendingPathComponent("\(AppIdentity.displayName) AutoType.app")
        let executable = "Contents/MacOS/MuesliCotypist"
        let isSymlink = (try? fileManager.destinationOfSymbolicLink(atPath: installed.path)) != nil
        let upToDate = !isSymlink && [executable, "Contents/Info.plist", "Contents/_CodeSignature/CodeResources"].allSatisfy {
            fileManager.contentsEqual(atPath: embedded.appendingPathComponent($0).path,
                                      andPath: installed.appendingPathComponent($0).path)
        }
        if !upToDate {
            do {
                try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
                try? fileManager.removeItem(at: installed)
                try fileManager.copyItem(at: embedded, to: installed)
            } catch {
                log("input method install failed: \(error)")
                return
            }
            // A running helper keeps the old code; macOS relaunches it on the next keystroke.
            let helperID = (Bundle.main.bundleIdentifier ?? "com.muesli.app") + ".inputmethod.Cotypist"
            NSRunningApplication.runningApplications(withBundleIdentifier: helperID).forEach { $0.forceTerminate() }
        }
        guard hasValidSignature(installed, likeEmbedded: embedded) else {
            log("input method copy failed signature validation; not registered")
            return
        }
        // Builds before the rename installed the same input method as "<App> Cotypist.app". Two
        // copies with one bundle ID leave the input menu showing the old name, so drop that copy,
        // but only once the new copy has passed validation: a rejected copy keeps the old one working.
        if let legacy = legacyInputMethodCopy(in: folder, embedded: embedded) {
            do {
                let helperID = (Bundle.main.bundleIdentifier ?? "com.muesli.app") + ".inputmethod.Cotypist"
                NSRunningApplication.runningApplications(withBundleIdentifier: helperID)
                    .filter { $0.bundleURL?.standardizedFileURL == legacy.standardizedFileURL }
                    .forEach { $0.forceTerminate() }
                try fileManager.removeItem(at: legacy)
                log("removed the input method copy from before the rename")
            } catch {
                log("could not remove the input method copy from before the rename: \(error)")
            }
        }
        // Text Input Sources is main-thread API; the copy, the signature check and the clean-up run here.
        DispatchQueue.main.async {
            let status = TISRegisterInputSource(installed as CFURL)
            log("registered input method (status \(status), \(upToDate ? "up to date" : "installed"))")
        }
    }

    /// The copy of this app's input method installed under its name from before the rename
    /// ("<App> Cotypist.app"), if one is there. Only a bundle with the embedded helper's bundle ID
    /// counts, so another lane's or another app's input method is never touched.
    nonisolated static func legacyInputMethodCopy(in folder: URL, embedded: URL,
                                                  appName: String = AppIdentity.displayName) -> URL? {
        let legacy = folder.appendingPathComponent("\(appName) Cotypist.app")
        guard let id = Bundle(url: embedded)?.bundleIdentifier,
              FileManager.default.fileExists(atPath: legacy.appendingPathComponent("Contents/Info.plist").path),
              Bundle(url: legacy)?.bundleIdentifier == id
        else { return nil }
        return legacy
    }

    /// The installed copy's signature is intact and satisfies the embedded helper's designated
    /// requirement, so a modified or foreign bundle at that path is never registered.
    nonisolated private static func hasValidSignature(_ installed: URL, likeEmbedded embedded: URL) -> Bool {
        var installedCode: SecStaticCode?
        guard let requirement = helperRequirement(embedded),
              SecStaticCodeCreateWithPath(installed as CFURL, [], &installedCode) == errSecSuccess, let installedCode
        else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        return SecStaticCodeCheckValidity(installedCode, flags, requirement) == errSecSuccess
    }

    /// The embedded helper's designated requirement: what the installed copy, and any process
    /// talking to the socket, must satisfy.
    nonisolated static func helperRequirement(_ embedded: URL) -> SecRequirement? {
        var embeddedCode: SecStaticCode?, requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(embedded as CFURL, [], &embeddedCode) == errSecSuccess, let embeddedCode,
              SecCodeCopyDesignatedRequirement(embeddedCode, [], &requirement) == errSecSuccess
        else { return nil }
        return requirement
    }

    // MARK: - Requests

    private func handle(_ request: [String: Any]) async -> [String: Any] {
        guard !ContentPrivacy.shared.isEnabled else { return ["rejection": "Privacy mode"] }
        switch request["type"] as? String {
        case "suggest": return await suggest(request)
        case "outcome":
            record(request)
            return [:]
        default: return ["rejection": "unknown request"]
        }
    }

    /// Every reply carries the settings the helper applies itself, so changes reach it with the
    /// next suggestion: the pause before completing a word (0 when that's off).
    private func suggest(_ request: [String: Any]) async -> [String: Any] {
        let config = config()
        let helperSettings: [String: Any] = ["midWordDelay": config.autoTypeCompleteWords ? config.autoTypeWordPause.seconds : 0]
        let epoch = privacyEpoch
        let privacy = ContentPrivacy.shared.capture()
        let result = await ContentPrivacy.$session.withValue(privacy) { await suggestion(request, config: config) }
        guard epoch == privacyEpoch, !ContentPrivacy.shared.isEnabled else { return ["rejection": "Privacy mode"] }
        return helperSettings.merging(result) { $1 }
    }

    private func suggestion(_ request: [String: Any], config: AppConfig) async -> [String: Any] {
        let bundleID = request["app"] as? String ?? ""
        let midWord = request["midWord"] as? Bool ?? false
        let afterSpace = request["afterSpace"] as? Bool ?? false
        let firstWordOnly = request["firstWordOnly"] as? Bool ?? false
        let isCurrent = requests.note(client: request["client"] as? String, generation: (request["generation"] as? NSNumber)?.intValue)
        if config.autoTypeDisabledApps.contains(bundleID) { return ["rejection": "off in this app"] }
        // The app reported the caret at the very start: nothing comes before it to continue.
        if request["caretAtStart"] as? Bool == true { return ["rejection": "caret at start"] }
        let model = config.autoTypeModel
        guard model.isDownloaded else { return ["rejection": "model not downloaded"] }
        if midWord && !config.autoTypeCompleteWords { return ["rejection": "completing words is off"] }
        let thresholds = AutoTypeShaper.Thresholds(firstWord: model.firstWordGate(config.autoTypeFrequency, midWord: midWord),
                                                   maxWords: config.autoTypeSuggestionLength.maxWords)

        var (fieldText, source, document) = await context(bundleID: bundleID, field: request["field"] as? String,
                                                          typed: request["typed"] as? String ?? "")
        guard !fieldText.isEmpty else { return ["rejection": "no context", "source": source] }
        let textBeforeCaret = fieldText

        // Mid-word: split off the half-typed word for token healing.
        var heal: String?
        if midWord {
            guard let split = Self.splitPartialWord(fieldText) else { return ["rejection": "mid-word: no partial word"] }
            (fieldText, heal) = (split.before, split.heal)
        }

        // What's visible on screen around the field, ahead of the typed text, under the app and
        // window name: a base model reads it as the page the text is written on. At any length of
        // draft (names and figures being replied to stay on screen however long the reply gets),
        // and never where the context already carries the conversation (an agent prompt in a terminal).
        var prompt = fieldText.trimmingCharacters(in: .whitespaces)
        if config.autoTypeUseScreenContext, source != "agent-prompt" {
            if document == nil { document = await Self.focused().documentIdentifier }
            // Only with a known document: without one, OCR from another tab or chat could slip in.
            if let document {
                refreshScreenIfNeeded(bundleID: bundleID, document: document)
                if let screen = screenText[bundleID], screen.document == document {
                    let text = Self.promptReadyScreenText(screen.lines, field: screen.field, caret: screen.caret,
                                                         typed: textBeforeCaret)
                    if !text.isEmpty {
                        prompt = (screen.header.isEmpty ? "" : screen.header + "\n\n") + text + "\n\n" + prompt
                        source += "+ocr"
                    }
                }
            }
        }
        guard prompt.count >= 3 else { return ["rejection": "too little context", "source": source] }

        do {
            let engine = try await loadEngine(model)
            let maxTokens = firstWordOnly ? 4 : 10
            let completion = try await engine.complete(prompt: prompt, maxTokens: maxTokens, heal: heal, isCurrent: isCurrent)
            let timing: [String: Any] = ["source": source, "modelMs": Int(completion.promptMs + completion.decodeMs)]
            switch AutoTypeShaper.shape(completion, afterSpace: afterSpace, heal: heal, maxTokens: maxTokens,
                                        firstWordOnly: firstWordOnly, thresholds: thresholds) {
            case .success(let shaped):
                let id = UUID().uuidString
                remember(before: textBeforeCaret, id: id, model: model)
                // With one-word suggestions the first stage is the whole suggestion.
                let complete = firstWordOnly && thresholds.maxWords == 1
                return timing.merging(["text": shaped.text, "firstWordLogProb": shaped.firstWordLogProb,
                                       "complete": complete, "id": id]) { $1 }
            case .failure(let rejection):
                // `retryFull`: the first word ran past the first stage's budget; the full request may finish it.
                return timing.merging(["rejection": rejection.description, "retryFull": rejection == .firstWordIncomplete]) { $1 }
            }
        } catch is CancellationError {
            return ["rejection": "superseded", "source": source]
        } catch {
            return ["rejection": "engine: \(error.localizedDescription)", "source": source]
        }
    }

    private func loadEngine(_ model: AutoTypeModel) async throws -> AutoTypeEngine {
        if let engineTask, engineModel == model { return try await engineTask.value }
        engineTask?.cancel()
        engineModel = model
        let task = Task { () throws -> AutoTypeEngine in
            let start = Date()
            let engine = try await AutoTypeEngine(directory: model.directory)
            // Warm the kernels and the healing vocabulary so the first real suggestion isn't the slow one.
            _ = try await engine.complete(prompt: "Thanks for the", maxTokens: 2, heal: " qui")
            await MainActor.run { self.log(String(format: "engine ready (%@) in %.1fs", model.rawValue, Date().timeIntervalSince(start))) }
            return engine
        }
        engineTask = task
        do { return try await task.value } catch { if engineModel == model { engineTask = nil; engineModel = nil }; throw error }
    }

    /// After the user picks a model: load it now, while they're in Settings, not on their next keystroke.
    /// Only while AutoType is on; otherwise it loads when AutoType is turned on.
    func modelChanged() {
        let model = config().autoTypeModel
        guard AutoTypeSetup.isAvailable, AutoTypeSetup.shared.state == .on, server != nil,
              model.isDownloaded, engineModel != model else { return }
        Task { _ = try? await loadEngine(model) }
    }

    /// The model holds hundreds of megabytes to gigabytes. Turning AutoType off frees it; turning it
    /// on loads it ahead of the first suggestion (or once the input source has been added).
    func autoTypeToggled(on: Bool) {
        on ? modelChanged() : unloadEngine()
    }

    /// Releases the engine if it is loaded or loading for `model`, e.g. before deleting its files.
    func unloadEngineIfLoaded(_ model: AutoTypeModel) {
        guard engineModel == model else { return }
        unloadEngine()
    }

    private func unloadEngine() {
        guard engineTask != nil else { return }
        engineTask?.cancel()
        // The task holds the engine as its result: nothing may keep a reference to it, or the weights
        // stay alive past the cache clear below and land in MLX's buffer cache instead.
        engineTask = nil
        engineModel = nil
        log("engine released")
        Task.detached(priority: .utility) {
            // A suggestion in flight finishes and lets go of the engine; then MLX's buffer cache, which
            // now holds the freed weights, goes back to the system.
            try? await Task.sleep(for: .seconds(1))
            AutoTypeEngine.releaseCachedMemory()
        }
    }

    // MARK: - Context

    /// The text before the caret: the field's own text when the client hands it over; otherwise the
    /// dictation context capture (Accessibility, read further back) — for a terminal, Claude Code's
    /// prompt box plus the conversation above it when it's on screen; else the helper's keystrokes.
    /// Also returns the focused document's identity when it was read, for binding screen OCR to it.
    private func context(bundleID: String, field: String?, typed: String) async -> (String, String, String?) {
        if let field, !field.isEmpty { return (field, "field", nil) }
        let captured = await Self.focused()
        let text = captured.bundleID == bundleID ? captured.documentContext : ""
        if let prompt = AutoTypeAgentPrompt.context(screen: text) { return (prompt, "agent-prompt", captured.documentIdentifier) }
        if !text.isEmpty { return (text, "accessibility", captured.documentIdentifier) }
        // The source is stored with every suggestion shown, so it names no app.
        return (typed, "keystrokes", captured.documentIdentifier)
    }

    /// The focused app's text before the caret and its document identity (window title when it has
    /// no document), read through Accessibility off the main actor: a slow app can't stall Muesli.
    private static func focused() async -> DictationContext {
        await Task.detached(priority: .userInitiated) {
            DictationContextCapture.capture(allowTitleFallback: true, maxDocumentChars: 1500)
        }.value
    }

    /// Refreshes screen OCR for `bundleID` off the typing path through the same capture dictation
    /// uses: every 20 s for the same document, and sooner — but not more than every 4 s — when the
    /// focused document changes (a window title that keeps changing can't trigger OCR per
    /// keystroke). OCR only when it belongs to the focused app and document, and never while a
    /// meeting records (screenshots break its system-audio capture).
    private func refreshScreenIfNeeded(bundleID: String, document: String) {
        guard !ContentPrivacy.shared.isEnabled else { return }
        let epoch = privacyEpoch
        let cached = screenText[bundleID]
        let age = Date().timeIntervalSince(cached?.at ?? .distantPast)
        guard !bundleID.isEmpty, !screenInFlight.contains(bundleID),
              age > (cached?.document == document ? 20 : 4) else { return }
        screenInFlight.insert(bundleID)
        Task { @MainActor in
            let captured = await DictationContextCapture.capture(
                includeScreenOCR: true,
                shouldCaptureScreenOCR: {
                    await MainActor.run {
                        self.privacyEpoch == epoch && !ContentPrivacy.shared.isEnabled && self.isScreenCaptureAllowed()
                    }
                },
                allowTitleFallback: true
            )
            guard epoch == privacyEpoch, !ContentPrivacy.shared.isEnabled else { return }
            screenInFlight.remove(bundleID)
            let lines = captured.bundleID == bundleID ? captured.ocrLines : []
            // The title read with the screenshot: reading it now could name a window the user switched to since.
            screenText[bundleID] = (lines, captured.focusedElementFrame, captured.caretFrame, Date(), captured.documentIdentifier,
                                    Self.screenHeader(app: captured.appName, title: captured.windowTitle))
            let unsure = lines.filter { $0.confidence < Self.minimumOCRConfidence }.count
            log("OCR \(lines.count) lines, \(unsure) low confidence, caret \(captured.caretFrame == nil ? "unknown" : "known")")  // counts only, and no app: that's kept only for accepted suggestions
        }
    }

    /// Splits a half-typed word (2+ characters) off the end of `text` for token healing. After a
    /// space the space travels with the word, as the model tokenizes it; at the start of the text or
    /// a line the word stands alone.
    static func splitPartialWord(_ text: String) -> (before: String, heal: String)? {
        let start = text.lastIndex(where: \.isWhitespace).map { text.index(after: $0) } ?? text.startIndex
        let partial = String(text[start...])
        guard partial.count >= 2 else { return nil }
        if start > text.startIndex, text[text.index(before: start)] == " " {
            return (String(text[..<text.index(before: start)]), " " + partial)
        }
        return (String(text[..<start]), partial)
    }

    /// Vision's confidence below which an OCR line is too likely misread to show the model.
    static let minimumOCRConfidence: Float = 0.5

    /// The app and window the user is typing in, as a heading over the screen text ("Slack — #design").
    static func screenHeader(app: String, title: String) -> String {
        let title = String(title.prefix(120))
        return [app, title].filter { !$0.isEmpty }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            .joined(separator: " — ")
    }

    /// The text the user can see around the field, line by line as on screen: lines Vision read
    /// confidently, in the field's column and not below it (no sidebars, toolbars or status bars),
    /// minus the user's draft, which the model would only copy, and other lines that repeat the
    /// user's text. Short lines stay: names, labels and figures are often the next word. Kept from
    /// the field upwards, up to `maxCharacters` (a full window's worth). On a screen-context eval
    /// (blend-v15 OCR rows), this beat 3+-word lines joined into one line, capped at 600 characters.
    static func promptReadyScreenText(_ lines: [OCRLine], field: CGRect?, caret: CGRect? = nil, typed: String,
                                      maxCharacters: Int = 2000) -> String {
        var lines = readingOrder(lines.filter { $0.confidence >= minimumOCRConfidence })
        // A field too small to stand for a pane (a one-line box in a toolbar) doesn't crop.
        if let field, field.width >= 120 {
            lines = lines.filter { line in
                let overlap = min(line.frame.maxX, field.maxX) - max(line.frame.minX, field.minX)
                return overlap >= line.frame.width / 2 && line.frame.midY <= field.maxY
            }
        }
        if let draft = draftLines(lines, field: field, caret: caret, typed: typed) {
            lines = lines.indices.filter { !draft.contains($0) }.map { lines[$0] }
        }
        // On the main actor for every suggestion: the draft is split once (its last 300 words: the
        // input method sends at most 1,500 characters), and only lines within the budget, from the
        // field upwards, are compared with it.
        let typedWords = Array(words(typed).suffix(300))
        var kept: [String] = []
        var length = 0
        for line in lines.reversed() {
            let text = line.text.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            guard !repeatsTypedText(text, typedWords: typedWords) else { continue }
            guard length + text.count <= maxCharacters else { break }
            kept.insert(text, at: 0)
            length += text.count + 1
        }
        return kept.joined(separator: "\n")
    }

    /// The lines (in reading order) that show the user's draft, and only those: what's above and
    /// below stays, and so does text beside the caret's end of the draft. With the caret's frame,
    /// the draft ends with the pieces of the caret's row up to the caret (however misread), and runs
    /// up through its wrapped lines to where it starts; without it, it starts at the last line that
    /// lines up with the start of `typed` and runs down through lines that continue it, until the
    /// lines hold as many words as `typed`. Where the draft starts partway along a row, the pieces
    /// of it to the left go too. Text beside the field (a label left of a narrow box) is never the
    /// draft, and a draft of a word or two, too short to line up, is found inside the field.
    static func draftLines(_ lines: [OCRLine], field: CGRect? = nil, caret: CGRect?, typed: String) -> IndexSet? {
        let typedWords = words(typed)
        let typedSet = Set(typedWords)
        let inField = { (index: Int) -> Bool in
            guard let field else { return true }
            let midX = lines[index].frame.midX
            return field.minX - 4 <= midX && midX <= field.maxX + 4
        }
        // Words mostly from the draft, inside the field: a wrapped line of it, perhaps misread.
        let continues = { (index: Int) -> Bool in
            let line = words(lines[index].text)
            return inField(index) && !line.isEmpty && line.filter(typedSet.contains).count * 3 >= line.count * 2
        }
        let sameRow = { (a: Int, b: Int) -> Bool in
            abs(lines[a].frame.midY - lines[b].frame.midY) < min(lines[a].frame.height, lines[b].frame.height) / 2
        }
        // `index` and the pieces right of it on its row that continue the draft: Vision can split
        // one visual line of the draft into pieces too short to line up on their own. It stops once
        // the pieces hold as many words as `typed`, so a label further along the row stays.
        let rowTail = { (index: Int) -> ClosedRange<Int> in
            var end = index
            var count = words(lines[index].text).count
            while count < typedWords.count, end + 1 < lines.count, sameRow(index, end + 1), continues(end + 1) {
                end += 1
                count += words(lines[end].text).count
            }
            return index...end
        }
        let tailWords = { (range: ClosedRange<Int>) in range.flatMap { words(lines[$0].text) } }
        let starts = { (index: Int) in
            startsDraft(words(lines[index].text), typed: typedWords)
                || startsDraft(tailWords(rowTail(index)), typed: typedWords)
        }
        // Pieces of the draft left of `start` on its row (Vision splitting the row where it starts).
        let withRowStart = { (draft: IndexSet, start: Int) -> IndexSet in
            var draft = draft, start = start
            while start > 0, sameRow(start - 1, start), continues(start - 1) {
                start -= 1
                draft.insert(start)
            }
            return draft
        }
        if let caret {
            // The caret's row, up to the caret: a piece starting past it (a label, a figure, a
            // timestamp to the right) isn't the draft.
            let row = lines.indices.filter {
                lines[$0].frame.minY - 2 <= caret.midY && caret.midY <= lines[$0].frame.maxY + 2
                    && lines[$0].frame.minX <= caret.midX + 4 && inField($0)
            }
            if let first = row.first {
                var draft = IndexSet(row)
                var start = first
                while !row.contains(where: starts), !starts(start), start > 0, continues(start - 1) {
                    start -= 1
                    draft.insert(start)
                }
                return withRowStart(draft, start)
            }
        }
        if typedWords.count < 3 {
            // Too short to line up: the last line inside the field that reads as the draft so far.
            guard let field, !typedWords.isEmpty else { return nil }
            guard let start = lines.indices.last(where: { index in
                let line = words(lines[index].text)
                return inField(index) && lines[index].frame.intersects(field) && !line.isEmpty && typedWords.starts(with: line)
            }) else { return nil }
            // The rest of a split row, while it still reads as the draft so far.
            var end = start
            while rowTail(start).contains(end + 1), typedWords.starts(with: tailWords(start...(end + 1))) { end += 1 }
            return IndexSet(start...end)
        }
        guard let start = lines.indices.last(where: { starts($0) && inField($0) }) else { return nil }
        var end = rowTail(start).upperBound
        var covered = tailWords(start...end).count
        while covered < typedWords.count, end + 1 < lines.count, continues(end + 1) {
            end += 1
            covered += words(lines[end].text).count
        }
        return withRowStart(IndexSet(start...end), start)
    }

    /// Top to bottom, and left to right within a row. Vision often splits one visual line into
    /// pieces whose tops differ by a point or two, so pieces centred within half a line of each
    /// other count as one row.
    static func readingOrder(_ lines: [OCRLine]) -> [OCRLine] {
        var rows: [[OCRLine]] = []
        for line in lines.sorted(by: { $0.frame.midY < $1.frame.midY }) {
            if let first = rows.last?.first,
               abs(line.frame.midY - first.frame.midY) < min(line.frame.height, first.frame.height) / 2 {
                rows[rows.count - 1].append(line)
            } else {
                rows.append([line])
            }
        }
        return rows.flatMap { $0.sorted { $0.frame.minX < $1.frame.minX } }
    }

    /// Whether an OCR line is where the user's draft starts on screen: its words follow the text
    /// before the caret in order from its first word or two (allowing for misread or dropped
    /// words), with at least three of them matched. A line the user quotes partway through their
    /// text doesn't line up with its start, so it isn't taken for the draft.
    static func startsDraft(_ line: [Substring], typed: [Substring]) -> Bool {
        guard typed.count >= 3 else { return false }
        var next = 0, matched = 0
        for (index, word) in line.enumerated() where next < typed.count {
            // Look a couple of words ahead: OCR can drop a word or split one in two.
            if let hit = typed[next..<min(typed.count, next + 3)].firstIndex(of: word) {
                if matched == 0, hit > 1 || index > 1 { return false }
                matched += 1
                next = hit + 1
            } else {
                next += 1  // a misread word still stands for one typed word
            }
        }
        return matched >= 3 && matched * 3 >= min(line.count, typed.count) * 2
    }

    /// Whether an OCR line elsewhere repeats the user's text (a line they quoted, or the draft where
    /// it doesn't line up): a run of 4+ words, two of them more than filler ("let", "the"), appears
    /// word for word in `typed` and covers two-thirds of the line. Words merely shared, scattered
    /// through a long draft ("I think", "works for"), don't count.
    static func repeatsTypedText(_ line: String, typed: String) -> Bool {
        repeatsTypedText(line, typedWords: words(typed))
    }

    static func repeatsTypedText(_ line: String, typedWords typed: [Substring]) -> Bool {
        let line = words(line)
        guard line.count >= 4, typed.count >= 4 else { return false }
        // The longest run of words the line and `typed` share, in order.
        var longest = 0..<0
        var runs = [Int](repeating: 0, count: typed.count + 1)
        for i in line.indices {
            var previous = 0
            for j in typed.indices {
                let current = runs[j + 1]
                runs[j + 1] = line[i] == typed[j] ? previous + 1 : 0
                if runs[j + 1] > longest.count { longest = (i + 1 - runs[j + 1])..<(i + 1) }
                previous = current
            }
        }
        let content = line[longest].filter { !fillerWords.contains(String($0)) }.count
        return longest.count >= 4 && content >= 2 && longest.count * 3 >= line.count * 2
    }

    static func words(_ text: String) -> [Substring] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }
    }

    private static let fillerWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "if", "so", "then", "to", "of", "in", "on", "at", "for",
        "with", "by", "from", "as", "is", "are", "was", "were", "be", "been", "am", "do", "does", "did",
        "can", "will", "would", "should", "could", "just", "not", "no", "yes", "it", "its", "i", "me",
        "my", "we", "us", "our", "you", "your", "he", "she", "him", "her", "they", "them", "their",
        "this", "that", "these", "those", "there", "here", "what", "let", "have", "has", "had",
    ]

    // MARK: - History

    /// Records a suggestion's outcome: the suggestion, what was accepted of it, and the sentence it
    /// continued (the user's own text, kept to that one sentence, in the local database only).
    private func record(_ message: [String: Any]) {
        let id = message["id"] as? String
        guard !ContentPrivacy.shared.isEnabled, let suggested = recentContexts.last(where: { $0.id == id }) else { return }
        let before = suggested.before
        guard let store, let event = Self.event(from: message, contextBefore: Self.sentence(endingAt: before),
                                                model: suggested.model.rawValue) else { return }
        analytics.record(accepted: !event.acceptedText.isEmpty,
            model: .catalog(provider: "local", model: event.model))
        // A SQLite write transaction: off the main actor, which only hears back to refresh the timeline.
        let privacy = ContentPrivacy.shared.capture()
        Task.detached(priority: .utility) {
            do {
                try ContentPrivacy.$session.withValue(privacy) {
                    _ = try store.recordAutoTypeSuggestion(event)
                }
                if !event.acceptedText.isEmpty { await MainActor.run { AutoTypeService.shared.onAccepted() } }
            } catch ContentPrivacy.Failure.ephemeralContent {
                return
            } catch {
                fputs("[autotype] could not record suggestion: \(ContentPrivacy.shared.logDescription(error))\n", stderr)
            }
        }
    }

    /// The model is the one that made the suggestion, even if the user switches before the outcome.
    private func remember(before: String, id: String, model: AutoTypeModel) {
        guard ContentPrivacy.shared.permits(ContentPrivacy.session) else { return }
        recentContexts.append((id, before, model))
        if recentContexts.count > 32 { recentContexts.removeFirst(recentContexts.count - 32) }
    }

    /// The sentence being written at the caret, for showing where a suggestion was accepted: from
    /// the last sentence end (or line break), reaching back one more sentence when the current one
    /// has only just started, and at most `maxCharacters`, cut at a word.
    static func sentence(endingAt text: String, maxCharacters: Int = 120) -> String {
        var line = String(text.split(separator: "\n", omittingEmptySubsequences: false).last ?? "")
        // Sentence starts: just after ". ", "! " or "? ".
        var starts: [String.Index] = [line.startIndex]
        var index = line.startIndex
        while index < line.endIndex {
            let next = line.index(after: index)
            if ".!?".contains(line[index]), next < line.endIndex, line[next] == " " { starts.append(line.index(after: next)) }
            index = next
        }
        let current = starts.last!
        let start = line[current...].split(separator: " ").count >= 3 ? current : starts[max(starts.count - 2, 0)]
        line = String(line[start...]).trimmingCharacters(in: .newlines)
        guard line.count > maxCharacters else { return line.drop { $0 == " " }.description }
        let tail = line.suffix(maxCharacters)
        let word = tail.firstIndex(of: " ").map { tail.index(after: $0) } ?? tail.startIndex
        return "…" + tail[word...]
    }

    static func event(from message: [String: Any], contextBefore: String = "", model: String = AutoTypeModel.defaultModel.rawValue,
                      date: Date = Date()) -> AutoTypeSuggestionEvent? {
        guard let text = message["text"] as? String, !text.isEmpty,
              let outcome = AutoTypeSuggestionEvent.Outcome(rawValue: message["outcome"] as? String ?? "") else { return nil }
        let bundleID = message["app"] as? String ?? ""
        func int(_ key: String) -> Int? { (message[key] as? NSNumber)?.intValue }
        return AutoTypeSuggestionEvent(
            date: date,
            appBundleID: bundleID,
            appName: appName(bundleID: bundleID),
            trigger: message["trigger"] as? String ?? "boundary",
            suggestionText: text,
            acceptedText: message["accepted"] as? String ?? (outcome == .accepted ? text : ""),
            contextBefore: contextBefore,
            outcome: outcome,
            firstWordLogProb: (message["first_word_logprob"] as? NSNumber)?.doubleValue,
            firstMs: int("first_ms"),
            fullMs: int("full_ms"),
            contextSource: message["source"] as? String ?? "",
            model: model
        )
    }

    /// The app's name as the user knows it; empty (no name or icon shown) when it can't be found,
    /// never the bundle ID.
    private static func appName(bundleID: String) -> String {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
           let name = app.localizedName { return name }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return "" }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    private func log(_ message: String) {
        fputs("[autotype] \(message)\n", stderr)
    }
}

/// Claude Code's input box in a terminal screen (`────` / `❯ text` / `────`), plus the
/// conversation above it — the context for cmux, which gives input methods no text.
enum AutoTypeAgentPrompt {
    static func context(screen: String) -> String? {
        let lines = screen.components(separatedBy: "\n").suffix(120).map { $0 }
        for i in stride(from: lines.count - 1, through: 1, by: -1) {
            guard isPrompt(lines[i]), isRule(lines[i - 1]) else { continue }
            var typed = String(lines[i].dropFirst(2))
            var j = i + 1
            while j < lines.count, !isRule(lines[j]) {
                typed += String(lines[j].dropFirst(2))
                j += 1
            }
            guard j < lines.count else { return nil }
            // Terminals pad lines to their width; beyond a single space it's padding.
            while typed.hasSuffix("  ") { typed.removeLast() }
            let above = lines[max(0, i - 41)..<(i - 1)]
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            return above.joined(separator: "\n") + "\n\n" + typed
        }
        return nil
    }

    static func isRule(_ line: String) -> Bool {
        let body = line.trimmingCharacters(in: .whitespaces)
        return body.count >= 10 && body.allSatisfy { $0 == "─" }
    }

    static func isPrompt(_ line: String) -> Bool {
        let characters = Array(line.prefix(2))
        return characters.count == 2 && characters[0] == "❯" && (characters[1] == " " || characters[1] == "\u{00A0}")
    }
}

/// The newest keystroke generation seen from each helper client. Requests from a client carry its
/// generation; once a newer one arrives, older requests still queued or running are superseded.
final class AutoTypeRequestLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: [String: Int] = [:]
    /// When each client last sent a request, for evicting the least recently active one.
    private var lastSeen: [String: UInt64] = [:]
    private var clock: UInt64 = 0

    /// Records a request and returns whether it is still the newest from its client. Requests
    /// without a client (older helpers, tests) are always current.
    func note(client: String?, generation: Int?) -> @Sendable () -> Bool {
        guard let client, let generation else { return { true } }
        lock.lock()
        latest[client] = max(latest[client] ?? generation, generation)
        clock += 1
        lastSeen[client] = clock
        // One helper per app that has had a text field focused: forget the least recently active.
        if latest.count > 64, let oldest = lastSeen.min(by: { $0.value < $1.value })?.key {
            latest[oldest] = nil
            lastSeen[oldest] = nil
        }
        lock.unlock()
        return { [weak self] in
            guard let self else { return false }
            self.lock.lock()
            defer { self.lock.unlock() }
            return (self.latest[client] ?? generation) <= generation
        }
    }
}
