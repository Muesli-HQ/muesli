import ApplicationServices
import Foundation
import os

/// Accessibility-first browser URL detection. Runs off the main actor with a single
/// bounded deadline, requires no AppleScript/Automation permission prompts, and
/// never reads text-field values or logs visited URLs.
enum BrowserURLDetector {
    private static let browserCache = OSAllocatedUnfairLock<[String: Bool]>(initialState: [:])
    private static let knownBrowserBundleIDs: Set<String> = [
        "com.apple.Safari",
        "com.apple.SafariTechnologyPreview",
        "com.google.Chrome",
        "com.google.Chrome.beta",
        "com.google.Chrome.canary",
        "org.chromium.Chromium",
        "company.thebrowser.Browser",
        "company.thebrowser.dia",
        "com.brave.Browser",
        "com.microsoft.edgemac",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera",
        "com.kagi.kagimacOS",
        "org.mozilla.firefox",
        "app.zen-browser.zen",
        "net.imput.helium",
        "ai.perplexity.comet",
    ]

    nonisolated static func cachedIsBrowser(bundleID: String?) -> Bool? {
        guard let bundleID, !bundleID.isEmpty else { return false }
        if knownBrowserBundleIDs.contains(bundleID) { return true }
        return browserCache.withLock { $0[bundleID] }
    }

    nonisolated static func isBrowser(bundleID: String?, bundleURL: URL?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        if knownBrowserBundleIDs.contains(bundleID) { return true }
        if let cached = browserCache.withLock({ $0[bundleID] }) { return cached }
        guard let info = bundleURL.flatMap({ Bundle(url: $0)?.infoDictionary }) else {
            return false
        }
        let detected = TimeTurnerWebsitePrivacy.isBrowser(info: info)
        browserCache.withLock { $0[bundleID] = detected }
        return detected
    }

    nonisolated static func activeURL(forProcessID pid: pid_t, budget: TimeInterval = 0.08) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + budget
        let appElement = AXUIElementCreateApplication(pid)

        // 1. Walk up from the focused element to find the enclosing AXWebArea's AXURL
        //    (skipping hidden about:blank iframes such as Google Docs/Slides).
        if let focused = focusedElement(in: appElement, expectedPID: pid, deadline: deadline),
           let url = enclosingWebAreaURL(startingAt: focused, deadline: deadline, maxDepth: 24) {
            return url
        }

        // 2. Focused window's kAXDocumentAttribute (works in Safari, Arc, Chrome windows).
        guard let window = focusedWindow(in: appElement, deadline: deadline) else { return nil }
        if let documentURL = httpURLString(window, attribute: kAXDocumentAttribute as String, deadline: deadline) {
            return documentURL
        }

        // 3. Bounded shallow BFS over focused window children for AXWebArea AXURL
        //    (handles browsers like Firefox/Zen where focus sits outside the web area).
        return shallowWebAreaURL(in: window, deadline: deadline, maxNodes: 24, maxDepth: 4)
    }

    private nonisolated static func setTimeout(_ element: AXUIElement, deadline: TimeInterval) -> Bool {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { return false }
        return AXUIElementSetMessagingTimeout(element, Float(remaining)) == .success
    }

    private nonisolated static func focusedElement(
        in appElement: AXUIElement,
        expectedPID: pid_t,
        deadline: TimeInterval
    ) -> AXUIElement? {
        if setTimeout(appElement, deadline: deadline) {
            var focusedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
               let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() {
                return unsafeBitCast(focusedRef, to: AXUIElement.self)
            }
        }
        let systemWide = AXUIElementCreateSystemWide()
        guard setTimeout(systemWide, deadline: deadline) else { return nil }
        defer { _ = AXUIElementSetMessagingTimeout(systemWide, 0) }
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else { return nil }
        let element = unsafeBitCast(focusedRef, to: AXUIElement.self)
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid == expectedPID else { return nil }
        return element
    }

    private nonisolated static func focusedWindow(in appElement: AXUIElement, deadline: TimeInterval) -> AXUIElement? {
        guard setTimeout(appElement, deadline: deadline) else { return nil }
        var windowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowRef) == .success,
              let windowRef, CFGetTypeID(windowRef) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(windowRef, to: AXUIElement.self)
    }

    private nonisolated static func enclosingWebAreaURL(
        startingAt element: AXUIElement,
        deadline: TimeInterval,
        maxDepth: Int
    ) -> String? {
        var current = element
        for depth in 0...maxDepth {
            if depth > 0 {
                guard setTimeout(current, deadline: deadline) else { return nil }
                var parentRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentRef) == .success,
                      let parentRef, CFGetTypeID(parentRef) == AXUIElementGetTypeID() else {
                    return nil
                }
                current = unsafeBitCast(parentRef, to: AXUIElement.self)
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            if axString(current, attribute: kAXRoleAttribute as String, deadline: deadline) == "AXWebArea",
               let url = httpURLString(current, attribute: "AXURL", deadline: deadline) {
                return url
            }
        }
        return nil
    }

    private nonisolated static func shallowWebAreaURL(
        in root: AXUIElement,
        deadline: TimeInterval,
        maxNodes: Int,
        maxDepth: Int
    ) -> String? {
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0
        while !queue.isEmpty && visited < maxNodes {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            let (node, depth) = queue.removeFirst()
            visited += 1
            if axString(node, attribute: kAXRoleAttribute as String, deadline: deadline) == "AXWebArea",
               let url = httpURLString(node, attribute: "AXURL", deadline: deadline) {
                return url
            }
            guard depth < maxDepth, setTimeout(node, deadline: deadline) else { continue }
            var childrenRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                  let children = childrenRef as? [AXUIElement] else { continue }
            for child in children.prefix(maxNodes - visited) {
                queue.append((child, depth + 1))
            }
        }
        return nil
    }

    private nonisolated static func axString(
        _ element: AXUIElement,
        attribute: String,
        deadline: TimeInterval
    ) -> String? {
        guard setTimeout(element, deadline: deadline) else { return nil }
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private nonisolated static func httpURLString(
        _ element: AXUIElement,
        attribute: String,
        deadline: TimeInterval
    ) -> String? {
        guard setTimeout(element, deadline: deadline) else { return nil }
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success,
              let raw,
              let value = TimeTurnerWindowPrivacy.websiteString(raw) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return trimmed
    }
}
