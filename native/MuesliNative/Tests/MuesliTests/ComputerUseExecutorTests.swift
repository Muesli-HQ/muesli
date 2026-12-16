import AppKit
import Testing
@testable import MuesliNativeApp

@Suite("Computer Use executor", .serialized)
struct ComputerUseExecutorTests {
    @Test("failed paste dispatch returns failure and restores the clipboard")
    @MainActor
    func pasteDispatchFailure() async {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("original", forType: .string)
        var attempted = false
        let result = await ComputerUseToolExecutor.pasteText(
            "dictated", shortcut: .automatic, pasteboard: pasteboard,
            targetApplicationProvider: { nil },
            simulatePasteAction: { shortcut in
                attempted = true
                #expect(shortcut == .automatic)
                // Model the dispatch guard when both layout lookups lack a V mapping.
                return PasteKeyboardLayout.commandChord(for: "v", translate: { _, _ in nil }) != nil
            }
        )
        #expect(attempted)
        #expect(result.status == .failed)
        #expect(result.message == "Paste shortcut could not be dispatched. Check the keyboard layout or configured paste shortcut.")
        #expect(pasteboard.string(forType: .string) == "original")
    }

    @Test("clipboard ownership loss is reported separately from shortcut failure", arguments: [true, false])
    @MainActor
    func pasteLosesClipboardOwnership(hasAttribution: Bool) async {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("original", forType: .string)
        let result = await ComputerUseToolExecutor.pasteText(
            "dictated", shortcut: .automatic, pasteboard: pasteboard,
            targetApplicationProvider: {
                pasteboard.clearContents()
                pasteboard.setString("new user copy", forType: .string)
                return hasAttribution ? NSRunningApplication.current : nil
            },
            simulatePasteAction: { _ in Issue.record("Must not dispatch another owner's content"); return true }
        )
        #expect(result.status == .failed)
        #expect(result.message == "Paste was skipped because the clipboard changed. Your current clipboard contents were preserved. Try again.")
        #expect(pasteboard.string(forType: .string) == "new user copy")
    }

    @Test("successful custom paste remains executed with or without app attribution", arguments: [true, false])
    @MainActor
    func pasteDispatchSuccess(hasAttribution: Bool) async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("original", forType: .string)
        let shortcut = PasteShortcut.custom(try #require(PasteKeyChord(keyCode: 9, modifiers: .maskControl)))
        var attempted = false
        let result = await ComputerUseToolExecutor.pasteText(
            "dictated", shortcut: shortcut, pasteboard: pasteboard,
            targetApplicationProvider: { hasAttribution ? NSRunningApplication.current : nil },
            simulatePasteAction: { received in
                attempted = true
                #expect(received == shortcut)
                #expect(pasteboard.string(forType: .string) == "dictated")
                return true
            }
        )
        #expect(attempted)
        #expect(result == .executed("Pasted text"))
        #expect(pasteboard.string(forType: .string) == "original")
    }

    @Test("empty paste fails without waiting for a callback or touching the clipboard")
    @MainActor
    func emptyPaste() async {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("original", forType: .string)
        let result = await ComputerUseToolExecutor.pasteText(
            "", shortcut: .automatic, pasteboard: pasteboard,
            simulatePasteAction: { _ in Issue.record("Empty input must not dispatch"); return true }
        )
        #expect(result.status == .failed)
        #expect(pasteboard.string(forType: .string) == "original")
    }

    @Test("cancelled paste returns cancelled without dispatching")
    @MainActor
    func cancelledPaste() async {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("original", forType: .string)
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await ComputerUseToolExecutor.pasteText(
                "dictated", shortcut: .automatic, pasteboard: pasteboard,
                simulatePasteAction: { _ in Issue.record("Cancelled input must not dispatch"); return true }
            )
        }
        #expect(await task.value.status == .cancelled)
        #expect(pasteboard.string(forType: .string) == "original")
    }

    @Test("cancellation after dispatch does not report success or prevent clipboard restoration")
    @MainActor
    func cancelledAfterPasteDispatch() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("original", forType: .string)
        var cancelPaste: () -> Void = {}
        let task = Task { @MainActor in
            await ComputerUseToolExecutor.pasteText(
                "dictated", shortcut: .automatic, pasteboard: pasteboard,
                targetApplicationProvider: { nil },
                simulatePasteAction: { _ in
                    cancelPaste()
                    return true
                }
            )
        }
        cancelPaste = { task.cancel() }
        #expect(await task.value.status == .cancelled)
        // Restoration is owned by PasteController, independently of task cancellation.
        for _ in 0..<40 {
            if pasteboard.string(forType: .string) == "original" { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(pasteboard.string(forType: .string) == "original")
    }

    @Test("maps common app aliases to bundle identifiers")
    @MainActor
    func commonAppAliases() {
        #expect(ComputerUseExecutor.bundleIdentifierAlias(for: "Google Chrome") == "com.google.Chrome")
        #expect(ComputerUseExecutor.bundleIdentifierAlias(for: "chrome") == "com.google.Chrome")
        #expect(ComputerUseExecutor.bundleIdentifierAlias(for: "VS Code") == "com.microsoft.VSCode")
        #expect(ComputerUseExecutor.bundleIdentifierAlias(for: "tail scale") == "io.tailscale.ipn.macsys")
        #expect(ComputerUseExecutor.bundleIdentifierAlias(for: "Tailscale") == "io.tailscale.ipn.macsys")
    }

    @Test("maps spoken key names to virtual key codes")
    @MainActor
    func spokenKeyNames() {
        #expect(ComputerUseExecutor.keyCode(for: "l") == 37)
        #expect(ComputerUseExecutor.keyCode(for: "enter") == 36)
        #expect(ComputerUseExecutor.keyCode(for: "left arrow") == 123)
    }

    @Test("maps scroll directions to CG wheel deltas")
    @MainActor
    func scrollDirectionDeltas() {
        #expect(ComputerUseToolExecutor.scrollDeltas(direction: .up, pages: 1).vertical > 0)
        #expect(ComputerUseToolExecutor.scrollDeltas(direction: .down, pages: 1).vertical < 0)
        #expect(ComputerUseToolExecutor.scrollDeltas(direction: .left, pages: 1).horizontal < 0)
        #expect(ComputerUseToolExecutor.scrollDeltas(direction: .right, pages: 1).horizontal > 0)
    }

    @Test("element click fails stale snapshot instead of falling through")
    @MainActor
    func elementClickFailsStaleSnapshot() async {
        let registry = ComputerUseElementRegistry()
        let result = await ComputerUseToolExecutor.execute(
            ComputerUseToolCall(tool: .click, elementIndex: 9, label: "Search"),
            registry: registry
        )

        #expect(result.status == .failed)
        #expect(result.message.contains("Stale or unknown element_index 9"))
    }

    @Test("secondary action rejects stale snapshot")
    @MainActor
    func secondaryActionRejectsStaleSnapshot() async {
        let registry = ComputerUseElementRegistry()
        let result = await ComputerUseToolExecutor.execute(
            ComputerUseToolCall(tool: .performSecondaryAction, elementIndex: 9, actionName: "AXShowMenu", label: "More"),
            registry: registry
        )

        #expect(result.status == .failed)
        #expect(result.message.contains("Stale or unknown element_index 9"))
    }

    @Test("element scroll rejects stale snapshot")
    @MainActor
    func elementScrollRejectsStaleSnapshot() async {
        let registry = ComputerUseElementRegistry()
        let result = await ComputerUseToolExecutor.execute(
            ComputerUseToolCall(tool: .scroll, elementIndex: 9, direction: .down),
            registry: registry
        )

        #expect(result.status == .failed)
        #expect(result.message.contains("Stale or unknown element_index 9"))
    }

    @Test("parses browser tab Apple Events output")
    func parsesBrowserTabs() {
        let tabs = ComputerUseBrowserAutomation.parseTabs(
            output: "1\t1\ttrue\tHacker News\thttps://news.ycombinator.com/\n1\t2\tfalse\tYouTube\thttps://youtube.com/\n",
            appBundleID: "com.google.Chrome"
        )

        #expect(tabs.count == 2)
        #expect(tabs[0].windowIndex == 1)
        #expect(tabs[0].tabIndex == 1)
        #expect(tabs[0].isActive)
        #expect(tabs[1].title == "YouTube")
    }

    @Test("lists browser tabs with mocked Apple Events adapter")
    func listsBrowserTabs() async {
        ComputerUseBrowserAutomation.runAppleScriptForTests = { script in
            #expect(script.contains("application id \"com.google.Chrome\""))
            return "1\t1\ttrue\tHacker News\thttps://news.ycombinator.com/\n"
        }
        defer { ComputerUseBrowserAutomation.runAppleScriptForTests = nil }

        let result = await ComputerUseBrowserAutomation.listTabs(appBundleID: "com.google.Chrome")

        #expect(result.status == .executed)
        #expect(result.message.contains("Hacker News"))
    }

    @Test("activates browser tab with mocked Apple Events adapter")
    func activatesBrowserTab() async {
        ComputerUseBrowserAutomation.runAppleScriptForTests = { script in
            #expect(script.contains("active tab index of window 2 to 3"))
            return ""
        }
        defer { ComputerUseBrowserAutomation.runAppleScriptForTests = nil }

        let result = await ComputerUseBrowserAutomation.activateTab(appBundleID: "com.google.Chrome", windowIndex: 2, tabIndex: 3)

        #expect(result.status == .executed)
    }

    @Test("browser automation preserves cancellation")
    func browserAutomationPreservesCancellation() async {
        ComputerUseBrowserAutomation.runAppleScriptForTests = { _ in
            throw CancellationError()
        }
        defer { ComputerUseBrowserAutomation.runAppleScriptForTests = nil }

        let result = await ComputerUseBrowserAutomation.listTabs(appBundleID: "com.google.Chrome")

        #expect(result.status == .cancelled)
    }

    @Test("navigates safe URLs and rejects unsafe URLs")
    func navigatesSafeURLsAndRejectsUnsafeURLs() async {
        var capturedScript = ""
        ComputerUseBrowserAutomation.runAppleScriptForTests = { script in
            capturedScript = script
            return ""
        }
        defer { ComputerUseBrowserAutomation.runAppleScriptForTests = nil }

        let safe = await ComputerUseBrowserAutomation.navigate(
            appBundleID: "com.google.Chrome",
            windowIndex: 1,
            tabIndex: 1,
            url: "https://www.google.com/search?q=hello&hl=en"
        )
        let unsafe = await ComputerUseBrowserAutomation.navigate(
            appBundleID: "com.google.Chrome",
            windowIndex: nil,
            tabIndex: nil,
            url: "javascript:alert(1)"
        )

        #expect(safe.status == .executed)
        #expect(capturedScript.contains("https://www.google.com/search?q=hello&hl=en"))
        #expect(unsafe.status == .needsConfirmation)
    }

    @Test("opens pages without Apple Events in Safari, and in Chrome when Apple Events are refused",
          arguments: ["com.apple.Safari", "com.google.Chrome"])
    func opensPagesWithoutAppleEvents(bundleID: String) async {
        var opened: [String] = []
        ComputerUseBrowserAutomation.runAppleScriptForTests = { _ in
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Not authorized to send Apple events to Google Chrome. (-1743)"])
        }
        ComputerUseBrowserAutomation.openURLForTests = { url, app in opened.append("\(app) \(url.absoluteString)") }
        defer {
            ComputerUseBrowserAutomation.runAppleScriptForTests = nil
            ComputerUseBrowserAutomation.openURLForTests = nil
        }

        let result = await ComputerUseBrowserAutomation.navigate(
            appBundleID: bundleID, windowIndex: nil, tabIndex: nil, url: "https://example.com")

        #expect(result.status == .executed)
        #expect(opened == ["\(bundleID) https://example.com"])
    }

    @Test("parses exact one-step commands", arguments: [
        ("Open Safari", "launch_app", "com.apple.Safari", ""),
        ("Open Finder.", "launch_app", "com.apple.finder", ""),
        ("Go to example.com in Safari.", "navigate_url", "com.apple.Safari", "https://example.com"),
        ("In Safari, go to example.com", "navigate_url", "com.apple.Safari", "https://example.com"),
        ("In Google Chrome, go to example.com.", "navigate_url", "com.google.Chrome", "https://example.com"),
    ])
    @MainActor
    func parsesQuickCommands(command: String, tool: String, bundleID: String, url: String) {
        let call = ComputerUseQuickCommand.parse(command)
        #expect(call?.tool.rawValue == tool)
        #expect(call?.canonicalBundleID == bundleID)
        #expect((call?.url ?? "") == url)
    }

    @Test("leaves anything longer or ambiguous to the planner", arguments: [
        "Open Safari and search for cats", "Open settings", "Open the second email", "Go to my inbox in Chrome",
        "Delete example.com in Safari", "In Safari, go to javascript:alert(1)", "",
    ])
    @MainActor
    func leavesOtherCommandsToPlanner(command: String) {
        #expect(ComputerUseQuickCommand.parse(command) == nil)
    }

    @Test("navigate URL validates tab hints before targeting")
    func navigateURLValidatesTabHintsBeforeTargeting() {
        let script = ComputerUseBrowserAutomation.navigateScript(
            appBundleID: "com.google.Chrome",
            windowIndex: 1,
            tabIndex: 16,
            url: "https://www.youtube.com/results?search_query=Drake+latest+song"
        )

        #expect(script.contains("set targetTab to active tab of targetWindow"))
        #expect(script.contains("if 16 <= (count of tabs of targetWindow) then"))
        #expect(script.contains("set targetTab to tab 16 of targetWindow"))
        #expect(!script.contains("tab 16 of window 1"))
        #expect(script.contains("used active tab fallback"))
    }

    @Test("opens new browser tab with mocked Apple Events adapter")
    func opensNewBrowserTab() async {
        var capturedScript = ""
        ComputerUseBrowserAutomation.runAppleScriptForTests = { script in
            capturedScript = script
            return ""
        }
        defer { ComputerUseBrowserAutomation.runAppleScriptForTests = nil }

        let result = await ComputerUseBrowserAutomation.openNewTab(appBundleID: "com.google.Chrome")

        #expect(result.status == .executed)
        #expect(capturedScript.contains("make new tab"))
        #expect(capturedScript.contains("active tab index of front window"))
    }

    @Test("page text and DOM query use read-only JavaScript")
    func pageTextAndDOMQueryUseReadOnlyJavaScript() async {
        var scripts: [String] = []
        ComputerUseBrowserAutomation.runAppleScriptForTests = { script in
            scripts.append(script)
            return "result"
        }
        defer { ComputerUseBrowserAutomation.runAppleScriptForTests = nil }

        let text = await ComputerUseBrowserAutomation.pageText(appBundleID: "com.google.Chrome", windowIndex: 1, tabIndex: 1)
        let dom = await ComputerUseBrowserAutomation.queryDOM(
            appBundleID: "com.google.Chrome",
            windowIndex: 1,
            tabIndex: 1,
            selector: "a.storylink",
            attributes: ["href"]
        )

        #expect(text.status == .executed)
        #expect(dom.status == .executed)
        #expect(scripts.allSatisfy { $0.contains("execute javascript") })
        #expect(scripts[1].contains("querySelectorAll"))
    }
}
