import ApplicationServices
import AppKit
import Foundation

/// One allowance for AX work across every app, display and revalidation in a sampling cycle.
/// OCR and screenshot acquisition do not spend the allowance.
struct TimeTurnerAXBudget {
    private(set) var remaining: TimeInterval
    let revalidationReserve: TimeInterval
    private let uptime: () -> TimeInterval

    init(interval: TimeInterval, uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        remaining = min(2, max(0, interval / 2))
        revalidationReserve = remaining / 2
        self.uptime = uptime
    }

    @MainActor
    mutating func permits(reserving reserve: TimeInterval = 0, _ inspect: (TimeInterval) async -> Bool) async -> Bool {
        let available = remaining - reserve
        guard available > 0, !Task.isCancelled else { return false }
        let start = uptime()
        let deadline = start + min(available, 1)
        let permitted = await inspect(deadline)
        let end = uptime()
        remaining = max(0, remaining - (end - start))
        return permitted && end < deadline && !Task.isCancelled
    }
}

/// ScreenCaptureKit and AX both expose window bounds in global screen coordinates.
/// Only allow pixels from windows whose accessibility trees could be inspected.
enum TimeTurnerWindowPrivacy {
    static func inspectedIndices(processID: pid_t, frames: [CGRect], deadline: TimeInterval, omitUnmatched: Bool,
                                 excludedDomains: [String] = []) -> IndexSet? {
        guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
        let app = AXUIElementCreateApplication(processID)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var windowValues: CFArray?
        guard AXUIElementCopyAttributeValues(app, kAXWindowsAttribute as CFString, 0, 65, &windowValues) == .success,
              let windowValues, CFArrayGetCount(windowValues) <= 64,
              let windows = windowValues as? [AXUIElement] else { return nil }
        let policy = TimeTurnerWebsitePrivacy(exclusions: excludedDomains)
        // Resolve browser registration off the main actor, alongside the existing AX inspection.
        // If identity cannot be read, require a verified web document rather than assuming a native app.
        let info = policy.isEnabled
            ? NSRunningApplication(processIdentifier: processID)?.bundleURL.flatMap { Bundle(url: $0)?.infoDictionary } : nil
        let requiresWebDocument = policy.isEnabled && (info.map(TimeTurnerWebsitePrivacy.isBrowser) ?? true)
        var evidence: [AXUIElement: TimeTurnerWebsitePrivacy.WindowEvidence] = [:]
        var websiteAttributes: (role: String, document: String?, url: String?, documentReadable: Bool)?
        let attributes = ([kAXSubroleAttribute, kAXChildrenAttribute, kAXRoleAttribute]
            + (policy.isEnabled ? [kAXDocumentAttribute, "AXURL"] : [])) as CFArray
        return inspectedIndices(frames: frames, windows: windows, omitUnmatched: omitUnmatched, frame: { window in
            AXUIElementSetMessagingTimeout(window, 0.15)
            return DictationContextCapture.windowFrame(window)
        }, inspect: { node in
            AXUIElementSetMessagingTimeout(node, 0.15)
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(node, attributes, [], &values) == .success,
                  let values else { return nil }
            let array = values as NSArray
            if policy.isEnabled {
                guard array.count == 5, let role = array[2] as? String else { return nil }
                // Only document roots and web areas are URL evidence; ordinary hyperlinks are not.
                websiteAttributes = (role, websiteString(array[3]), websiteString(array[4]), optionalWebsiteAttributeReadable(array[3]))
            }
            return decodeNode(NSArray(array: Array(array.prefix(3))), withinBudget: { ProcessInfo.processInfo.systemUptime < deadline })
        }, withinBudget: { ProcessInfo.processInfo.systemUptime < deadline }, visit: { node, root in
            guard policy.isEnabled else { return true }
            guard let attributes = websiteAttributes else { return false }
            guard node != root || !requiresWebDocument || attributes.documentReadable else { return false }
            return evidence[root, default: .init()].inspect(policy: policy, isRoot: node == root,
                role: attributes.role, document: attributes.document, webURL: attributes.url,
                requiresWebDocument: requiresWebDocument)
        }, permitsRoot: { root in
            evidence[root, default: .init()].permitsWindow(requiresWebDocument: requiresWebDocument)
        })
    }

    static func websiteString(_ value: Any) -> String? {
        if let url = value as? URL { return url.absoluteString }
        return value as? String
    }

    static func optionalWebsiteAttributeReadable(_ value: Any) -> Bool {
        if websiteString(value) != nil { return true }
        let error = attributeError(value as AnyObject)
        return error == .attributeUnsupported || error == .noValue
    }

    // A batched AX read can succeed even when an individual attribute failed.
    static func decodeNode(_ values: NSArray, withinBudget: () -> Bool) -> (subrole: String?, children: [AXUIElement])? {
        guard values.count == 3 else { return nil }
        let subrole = values[0] as? String
        if subrole == nil {
            let error = attributeError(values[0] as AnyObject)
            guard error == .attributeUnsupported || error == .noValue else { return nil }
        }
        if let elements = values[1] as? NSArray {
            var children: [AXUIElement] = []
            for element in elements {
                guard withinBudget(), CFGetTypeID(element as AnyObject) == AXUIElementGetTypeID() else { return nil }
                children.append(element as! AXUIElement)
            }
            return (subrole, children)
        }
        guard let error = attributeError(values[1] as AnyObject),
              allowsMissingChildren(after: error, attribute: kAXChildrenAttribute, role: values[2] as? String ?? "") else { return nil }
        return (subrole, [])
    }

    private static func attributeError(_ value: AnyObject) -> AXError? {
        if CFGetTypeID(value) == CFNullGetTypeID() { return .noValue }
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = value as! AXValue
        var error = AXError.failure
        guard AXValueGetType(axValue) == .axError, AXValueGetValue(axValue, .axError, &error) else { return nil }
        return error
    }

    // Only non-editable leaf controls can safely omit AXChildren. An opaque
    // window, group, text input or unknown role could conceal a secure field.
    static func allowsMissingChildren(after error: AXError, attribute: String, role: @autoclosure () -> String) -> Bool {
        guard attribute == kAXChildrenAttribute, error == .attributeUnsupported || error == .noValue else { return false }
        switch role() {
        case kAXStaticTextRole, kAXImageRole, kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXSliderRole:
            return true
        default:
            return false
        }
    }

    static func inspectedIndices<Node: Hashable>(frames: [CGRect], windows: [Node], omitUnmatched: Bool,
                                                 frame: (Node) -> CGRect?, inspect: (Node) -> (subrole: String?, children: [Node])?,
                                                 withinBudget: () -> Bool,
                                                 visit: (Node, Node) -> Bool = { _, _ in true },
                                                 permitsRoot: (Node) -> Bool = { _ in true }) -> IndexSet? {
        guard !frames.isEmpty else { return nil }
        var bounds: [CGRect] = []
        for window in windows {
            guard withinBudget(), let rect = frame(window) else { return nil }
            bounds.append(rect)
        }
        var pending: [Node] = []
        var indices = IndexSet()
        for (offset, rect) in frames.enumerated() {
            guard withinBudget() else { return nil }
            let matches = bounds.indices.filter { bounds[$0].equalTo(rect) }
            if matches.isEmpty && omitUnmatched { continue }
            guard matches.count == 1, let index = matches.first else { return nil }
            indices.insert(offset)
            pending.append(windows[index])
        }
        guard !indices.isEmpty, Set(pending).count == indices.count else { return nil }
        // Compositor surfaces can move independently of their AX window. Exclude every
        // unmatched surface by ID. Check all AX roots when the mapping is incomplete so
        // a second private window with differing geometry still blocks this app.
        if indices.count != frames.count { pending = windows }
        let roots = pending
        var queue = pending.map { (node: $0, root: $0) }
        var seen = Set(pending)
        while let (node, root) = queue.popLast() {
            guard withinBudget(), let info = inspect(node),
                  info.subrole != kAXSecureTextFieldSubrole,
                  visit(node, root) else { return nil }
            for child in info.children {
                guard withinBudget() else { return nil }
                if seen.insert(child).inserted { queue.append((child, root)) }
            }
        }
        return withinBudget() && roots.allSatisfy(permitsRoot) ? indices : nil
    }
}
