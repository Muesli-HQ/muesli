import Foundation

/// Commands whose whole meaning is one safe tool call skip the model round trips.
/// Anything that is not an exact match returns nil and goes to the planner.
@MainActor
enum ComputerUseQuickCommand {
    private static let browsers: [String: (name: String, bundleID: String)] = [
        "safari": ("Safari", "com.apple.Safari"),
        "chrome": ("Google Chrome", "com.google.Chrome"),
        "google chrome": ("Google Chrome", "com.google.Chrome"),
        "arc": ("Arc", "company.thebrowser.Browser"),
        "firefox": ("Firefox", "org.mozilla.firefox"),
    ]

    private static let browserPattern = "(safari|google chrome|chrome|arc|firefox)"
    private static let sitePattern = #"((?:https?://)?(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}(?:/[^\s;|]*)?)"#
    private static let verbPattern = "(?:go to|open|navigate to|visit)"

    static func parse(_ transcript: String) -> ComputerUseToolCall? {
        let command = transcript
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?,"))
            .replacingOccurrences(of: #"^(?:please|can you|could you)\s+"#, with: "", options: [.regularExpression, .caseInsensitive])

        if let groups = match("^(?:in|using) \(browserPattern),? \(verbPattern) \(sitePattern)$", command) {
            return navigation(browser: groups[0], site: groups[1])
        }
        if let groups = match("^\(verbPattern) \(sitePattern) (?:in|using|on) \(browserPattern)$", command) {
            return navigation(browser: groups[1], site: groups[0])
        }
        if let groups = match("^(?:open|launch|switch to) (?:the )?([a-z0-9][a-z0-9 ]*?)(?: app)?$", command),
           // "Settings" may mean Muesli's own settings, which the settings router decides.
           !groups[0].lowercased().contains("settings"),
           let bundleID = ComputerUseToolExecutor.bundleIdentifierAlias(for: groups[0]) {
            return ComputerUseToolCall(tool: .launchApp, appName: groups[0], appBundleID: bundleID)
        }
        return nil
    }

    private static func navigation(browser: String, site: String) -> ComputerUseToolCall? {
        guard let browser = browsers[browser.lowercased()] else { return nil }
        let url = site.lowercased().hasPrefix("http") ? site : "https://\(site)"
        guard ComputerUseToolInvocation.safeHTTPURL(url) != nil else { return nil }
        return ComputerUseToolCall(tool: .navigateURL, appName: browser.name, appBundleID: browser.bundleID, url: url)
    }

    private static func match(_ pattern: String, _ value: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let result = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value))
        else { return nil }
        return (1..<result.numberOfRanges).compactMap { Range(result.range(at: $0), in: value).map { String(value[$0]) } }
    }
}
