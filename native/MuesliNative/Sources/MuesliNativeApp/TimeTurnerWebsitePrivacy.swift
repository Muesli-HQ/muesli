import Foundation

/// A local capture policy, never a visited-URL history. Invalid saved rules fail closed.
struct TimeTurnerWebsitePrivacy {
    let domains: [String]
    let hasInvalidRule: Bool
    var isEnabled: Bool { hasInvalidRule || !domains.isEmpty }

    init(exclusions: [String]) {
        domains = exclusions.compactMap(Self.domain)
        hasInvalidRule = domains.count != exclusions.count
    }

    /// Accept a hostname or pasted HTTP(S) URL; store only its canonical hostname.
    static func domain(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: { $0.isWhitespace }),
              !text.contains("\\"), !text.contains("*"),
              let url = URL(string: text.contains("://") ? text : "https://" + text),
              ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.user == nil, url.password == nil,
              var host = url.host?.lowercased() else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, host.utf8.count <= 253,
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                  !label.isEmpty && label.utf8.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                      && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { return nil }
        return host
    }

    func permits(url: String?) -> Bool {
        guard isEnabled else { return true }
        guard !hasInvalidRule, let url, let parsed = URL(string: url),
              ["http", "https"].contains(parsed.scheme?.lowercased() ?? ""),
              let host = Self.domain(url) else { return false }
        return !domains.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// HTTP(S) registration alone also matches native deep-link handlers, including Codex.
    /// Require HTML document handling as well, without relying on a browser-name allowlist.
    static func isBrowser(info: [String: Any]) -> Bool {
        let types = info["CFBundleURLTypes"] as? [[String: Any]] ?? []
        let handlesWebLinks = types.contains { entry in
            (entry["CFBundleURLSchemes"] as? [String] ?? []).contains {
                ["http", "https"].contains($0.lowercased())
            }
        }
        let documents = info["CFBundleDocumentTypes"] as? [[String: Any]] ?? []
        let handlesHTML = documents.contains { entry in
            guard (entry["CFBundleTypeRole"] as? String)?.lowercased() != "none" else { return false }
            let identifiers = ["CFBundleTypeExtensions", "CFBundleTypeMIMETypes", "LSItemContentTypes"]
                .flatMap { entry[$0] as? [String] ?? [] }.map { $0.lowercased() }
            return identifiers.contains { ["html", "htm", "text/html", "application/xhtml+xml", "public.html", "public.xhtml"].contains($0) }
        }
        return handlesWebLinks && handlesHTML
    }

    struct WindowEvidence {
        var hasVerifiedWebDocument = false

        mutating func inspect(policy: TimeTurnerWebsitePrivacy, isRoot: Bool, role: String,
                              document: String?, webURL: String?, requiresWebDocument: Bool) -> Bool {
            guard policy.isEnabled else { return true }
            if isRoot, let document, !document.isEmpty {
                // Non-browser editors may expose file:// documents; those are not websites.
                let scheme = URL(string: document)?.scheme?.lowercased()
                if requiresWebDocument || scheme == "http" || scheme == "https" {
                    guard policy.permits(url: document) else { return false }
                    hasVerifiedWebDocument = true
                }
            }
            if role == "AXWebArea" {
                // Native apps can render their own UI in a web view without a website URL.
                // Still enforce exclusions whenever that view exposes an HTTP(S) document.
                let scheme = webURL.flatMap { URL(string: $0)?.scheme?.lowercased() }
                if requiresWebDocument || scheme == "http" || scheme == "https" {
                    guard policy.permits(url: webURL) else { return false }
                    hasVerifiedWebDocument = true
                }
            }
            return true
        }

        func permitsWindow(requiresWebDocument: Bool) -> Bool {
            !requiresWebDocument || hasVerifiedWebDocument
        }
    }
}
