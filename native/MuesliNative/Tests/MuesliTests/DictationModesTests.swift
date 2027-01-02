import AppKit
import Foundation
import MuesliCore
import TelemetryDeck
import Testing
@testable import MuesliNativeApp

@Suite("Dictation modes (per-app and per-website customization)")
struct DictationModesTests {
    // MARK: - Website normalization & matching

    @Test("Normalizes website patterns and rejects unsafe or invalid inputs")
    func websitePatternNormalization() {
        #expect(DictationModeWebsiteMatcher.normalizePattern("mail.google.com") == "mail.google.com")
        #expect(DictationModeWebsiteMatcher.normalizePattern("https://WWW.Mail.Google.com/mail/u/0?foo=bar#baz") == "mail.google.com/mail/u/0")
        #expect(DictationModeWebsiteMatcher.normalizePattern("icloud.com/mail/") == "icloud.com/mail")
        #expect(DictationModeWebsiteMatcher.normalizePattern("http://localhost:8080/chat/") == "localhost:8080/chat")
        #expect(DictationModeWebsiteMatcher.normalizePattern("example.com.") == "example.com")

        for invalid in ["", "   ", "*.google.com", "mail google.com", "https://user:pass@example.com", "ftp://example.com", "foo\\bar", "-bad.com", "bad-.com", "http://example.com:99999"] {
            #expect(DictationModeWebsiteMatcher.normalizePattern(invalid) == nil, "Expected '\(invalid)' to be rejected")
        }
    }

    @Test("Matches subdomains, ports, and path-segment boundaries with specificity ordering")
    func websiteMatchingAndSpecificity() {
        let domainSpec = DictationModeWebsiteMatcher.matchSpecificity(pattern: "google.com", against: "https://mail.google.com/mail/u/0")
        let subSpec = DictationModeWebsiteMatcher.matchSpecificity(pattern: "mail.google.com", against: "https://mail.google.com/mail/u/0")
        let pathSpec = DictationModeWebsiteMatcher.matchSpecificity(pattern: "google.com/mail", against: "https://mail.google.com/mail/u/0")
        let exactPathSpec = DictationModeWebsiteMatcher.matchSpecificity(pattern: "mail.google.com/mail/u/0", against: "https://mail.google.com/mail/u/0")

        #expect(domainSpec != nil)
        #expect(subSpec! > domainSpec!)
        #expect(pathSpec! > subSpec!)
        #expect(exactPathSpec! > pathSpec!)

        // Sibling domain and non-segment path prefix must not match.
        #expect(DictationModeWebsiteMatcher.matchSpecificity(pattern: "mail.google.com", against: "https://docs.google.com") == nil)
        #expect(DictationModeWebsiteMatcher.matchSpecificity(pattern: "evilgoogle.com", against: "https://google.com") == nil)
        #expect(DictationModeWebsiteMatcher.matchSpecificity(pattern: "icloud.com/mail", against: "https://icloud.com/mailbox") == nil)
        #expect(DictationModeWebsiteMatcher.matchSpecificity(pattern: "localhost:3000", against: "http://localhost:8080") == nil)
        #expect(DictationModeWebsiteMatcher.matchSpecificity(pattern: "localhost:3000", against: "http://localhost:3000/app") != nil)
    }

    @Test("Website matcher handles percent-encoded paths, captured URL wildcards, and port specificity")
    func websiteMatcherRegressions() throws {
        // %20 in a pasted URL stays percent-encoded (no literal space) and matches encoded child paths.
        let normalizedEncoded = DictationModeWebsiteMatcher.normalizePattern("https://example.com/my%20docs")
        #expect(normalizedEncoded == "example.com/my%20docs")
        #expect(normalizedEncoded?.contains(" ") == false)
        #expect(DictationModeWebsiteMatcher.matchSpecificity(
            pattern: "https://example.com/my%20docs",
            against: "https://example.com/my%20docs/page"
        ) != nil)

        // Captured browser URLs containing '*' in query/fragment still parse and match host patterns.
        let captured = "https://mail.google.com/mail/u/0/?q=foo*#inbox*"
        let parsedCaptured = try #require(DictationModeWebsiteMatcher.parseCapturedURL(captured))
        #expect(parsedCaptured.host == "mail.google.com")
        #expect(parsedCaptured.path == "/mail/u/0")
        #expect(DictationModeWebsiteMatcher.matchSpecificity(pattern: "mail.google.com", against: captured) != nil)

        // Port-specific pattern beats an earlier host-only pattern on the same host.
        let portSpec = try #require(DictationModeWebsiteMatcher.matchSpecificity(
            pattern: "localhost:3000",
            against: "http://localhost:3000/app"
        ))
        let hostOnlySpec = try #require(DictationModeWebsiteMatcher.matchSpecificity(
            pattern: "localhost",
            against: "http://localhost:3000/app"
        ))
        #expect(portSpec.hasPort)
        #expect(!hostOnlySpec.hasPort)
        #expect(portSpec > hostOnlySpec)

        let genericLocalhost = DictationMode(
            id: "localhost-generic",
            name: "Localhost",
            websites: [.init(pattern: "localhost")],
            cleanup: .disabled
        )
        let portLocalhost = DictationMode(
            id: "localhost-3000",
            name: "Localhost 3000",
            websites: [.init(pattern: "localhost:3000")],
            cleanup: .enabled
        )
        let onPort3000 = DictationModeResolver.resolve(
            bundleID: "com.google.Chrome",
            url: "http://localhost:3000/app",
            modes: [genericLocalhost, portLocalhost],
            legacyRules: []
        )
        #expect(onPort3000.modeID == "localhost-3000")
    }

    // MARK: - Resolution precedence & helpers

    @Test("Resolution prefers most-specific website, then app, then legacy rule, skipping disabled modes")
    func resolutionPrecedence() {
        let browserMode = DictationMode(
            id: "browser",
            name: "Browser",
            apps: [.init(bundleID: "com.google.Chrome", appName: "Chrome")],
            cleanup: .enabled,
            formatting: .unchanged
        )
        let gmailMode = DictationMode(
            id: "gmail",
            name: "Gmail",
            websites: [.init(pattern: "mail.google.com")],
            cleanup: .enabled,
            cleanupPromptPresetID: "email_preset",
            formatting: .unchanged
        )
        let generalGoogle = DictationMode(
            id: "google",
            name: "Google",
            websites: [.init(pattern: "google.com")],
            cleanup: .disabled,
            formatting: .lowercaseChat
        )
        let disabledDocs = DictationMode(
            id: "disabled",
            name: "Disabled Docs",
            isEnabled: false,
            websites: [.init(pattern: "docs.google.com")],
            cleanup: .disabled
        )
        let legacy = [
            DictationAppFormattingRule(bundleID: "net.whatsapp.WhatsApp", appName: "WhatsApp", formatting: .lowercaseChat),
        ]
        let modes = [browserMode, generalGoogle, gmailMode, disabledDocs]

        // More-specific website (mail.google.com) beats broader google.com and Chrome app rule.
        let onGmail = DictationModeResolver.resolve(
            bundleID: "com.google.Chrome",
            url: "https://mail.google.com/mail/u/0/#inbox",
            modes: modes,
            legacyRules: legacy
        )
        #expect(onGmail.modeID == "gmail")
        #expect(onGmail.matchKind == .website)
        #expect(onGmail.cleanup == .enabled)
        #expect(onGmail.cleanupPromptPresetID == "email_preset")

        // Disabled mode is skipped, falling through to google.com.
        let onDocs = DictationModeResolver.resolve(
            bundleID: "com.google.Chrome",
            url: "https://docs.google.com/document/d/123",
            modes: modes,
            legacyRules: legacy
        )
        #expect(onDocs.modeID == "google")

        // No URL falls back to app rule.
        let chromeOnly = DictationModeResolver.resolve(
            bundleID: "com.google.Chrome",
            url: nil,
            modes: modes,
            legacyRules: legacy
        )
        #expect(chromeOnly.modeID == "browser")
        #expect(chromeOnly.matchKind == .app)

        // Legacy rule still applies when no mode matches.
        let onWhatsApp = DictationModeResolver.resolve(
            bundleID: "net.whatsapp.WhatsApp",
            url: nil,
            modes: modes,
            legacyRules: legacy
        )
        #expect(onWhatsApp.matchKind == .legacyApp)
        #expect(onWhatsApp.formatting == .lowercaseChat)

        // Equal website specificity keeps earlier mode (first-match-wins).
        let tieA = DictationMode(id: "tieA", name: "Tie A", websites: [.init(pattern: "slack.com")], cleanup: .disabled)
        let tieB = DictationMode(id: "tieB", name: "Tie B", websites: [.init(pattern: "slack.com")], cleanup: .enabled)
        let tie = DictationModeResolver.resolve(bundleID: "com.google.Chrome", url: "https://slack.com", modes: [tieA, tieB], legacyRules: [])
        #expect(tie.modeID == "tieA")

        // Cleanup override helpers.
        #expect(onGmail.effectiveCleanupEnabled(globalEnabled: false))
        #expect(!onDocs.effectiveCleanupEnabled(globalEnabled: true))
        #expect(onDocs.effectiveMuesliProCleanupEnabled == false)
        #expect(onWhatsApp.effectiveCleanupEnabled(globalEnabled: true))
        #expect(!onWhatsApp.effectiveCleanupEnabled(globalEnabled: false))
    }

    @Test("shouldBufferStreaming buffers formatted apps and browsers when website formatting exists")
    func streamingBuffering() {
        let siteChat = DictationMode(
            id: "site-chat",
            name: "Web Chat",
            websites: [.init(pattern: "app.slack.com")],
            formatting: .lowercaseChat
        )
        let rawEditor = DictationMode(
            id: "editor",
            name: "Editor",
            apps: [.init(bundleID: "com.todesktop.230313mzl4w4u92", appName: "Cursor")],
            cleanup: .disabled,
            formatting: .unchanged
        )
        let modes = [siteChat, rawEditor]

        #expect(!DictationModeResolver.shouldBufferStreaming(bundleID: "com.todesktop.230313mzl4w4u92", isBrowser: false, modes: modes, legacyRules: []))
        #expect(!DictationModeResolver.shouldBufferStreaming(bundleID: "com.apple.TextEdit", isBrowser: false, modes: modes, legacyRules: []))
        #expect(DictationModeResolver.shouldBufferStreaming(bundleID: "com.google.Chrome", isBrowser: true, modes: modes, legacyRules: []))
    }

    @Test("shouldBufferStreaming buffers cleanup-only profiles and inherited prompt overrides when global cleanup is enabled")
    func streamingBufferingCleanupOnlyAndCustomPrompt() {
        let cleanupOnlyApp = DictationMode(
            id: "cleanup-app",
            name: "Mail",
            apps: [.init(bundleID: "com.apple.Mail", appName: "Mail")],
            cleanup: .enabled,
            formatting: .unchanged
        )
        let cleanupOnlySite = DictationMode(
            id: "cleanup-site",
            name: "Gmail",
            websites: [.init(pattern: "mail.google.com")],
            cleanup: .enabled,
            formatting: .unchanged
        )
        let inheritPromptApp = DictationMode(
            id: "prompt-app",
            name: "Notes",
            apps: [.init(bundleID: "com.apple.Notes", appName: "Notes")],
            cleanup: .inherit,
            cleanupPromptPresetID: "custom_email",
            formatting: .unchanged
        )
        let inheritPromptSite = DictationMode(
            id: "prompt-site",
            name: "Linear",
            websites: [.init(pattern: "linear.app")],
            cleanup: .inherit,
            cleanupPromptPresetID: "custom_linear",
            formatting: .unchanged
        )

        // Cleanup-only profiles buffer streaming even when global cleanup is off.
        #expect(DictationModeResolver.shouldBufferStreaming(bundleID: "com.apple.Mail", isBrowser: false, modes: [cleanupOnlyApp], legacyRules: []))
        #expect(DictationModeResolver.shouldBufferStreaming(bundleID: "com.google.Chrome", isBrowser: true, modes: [cleanupOnlySite], legacyRules: []))
        #expect(!DictationModeResolver.shouldBufferStreaming(bundleID: "com.apple.TextEdit", isBrowser: false, modes: [cleanupOnlySite], legacyRules: []))

        // Inherited cleanup with a custom prompt preset buffers only when global cleanup is enabled.
        #expect(!DictationModeResolver.shouldBufferStreaming(bundleID: "com.apple.Notes", isBrowser: false, modes: [inheritPromptApp], legacyRules: [], globalCleanupEnabled: false))
        #expect(DictationModeResolver.shouldBufferStreaming(bundleID: "com.apple.Notes", isBrowser: false, modes: [inheritPromptApp], legacyRules: [], globalCleanupEnabled: true))
        #expect(!DictationModeResolver.shouldBufferStreaming(bundleID: "com.google.Chrome", isBrowser: true, modes: [inheritPromptSite], legacyRules: [], globalCleanupEnabled: false))
        #expect(DictationModeResolver.shouldBufferStreaming(bundleID: "com.google.Chrome", isBrowser: true, modes: [inheritPromptSite], legacyRules: [], globalCleanupEnabled: true))
    }

    @Test("Migrates legacy App Formatting rules 1-to-1 into per-app profiles")
    func migratesLegacyRules() {
        let saved = [DictationFormattingTemplate(id: "saved_1", name: "Slack Style", formatting: .init(finalPeriod: .remove))]
        let legacy = [
            DictationAppFormattingRule(bundleID: "net.whatsapp.WhatsApp", appName: "WhatsApp", formatting: .lowercaseChat, templateID: "lowercase_chat"),
            DictationAppFormattingRule(bundleID: "com.apple.MobileSMS", appName: "Messages", formatting: .lowercaseChat, templateID: "lowercase_chat"),
            DictationAppFormattingRule(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", formatting: .init(finalPeriod: .remove), templateID: "saved_1"),
            DictationAppFormattingRule(bundleID: "com.apple.TextEdit", appName: "TextEdit", formatting: .unchanged),
        ]
        let migrated = DictationModeResolver.migrateLegacyRules(legacy, templates: saved)
        #expect(migrated.count == 3)
        #expect(migrated.map(\.name) == ["WhatsApp", "Messages", "Slack"])
        #expect(migrated.map { $0.singleApp?.bundleID } == ["net.whatsapp.WhatsApp", "com.apple.MobileSMS", "com.tinyspeck.slackmacgap"])
        #expect(migrated.allSatisfy { $0.cleanup == .inherit })
        #expect(migrated[0].formatting == .lowercaseChat)
        #expect(migrated[2].formattingTemplateID == "saved_1")
    }

    @Test("AppConfig decodes dictation_modes backward-compatibly and drops malformed entries")
    func configLossyDecoding() throws {
        let legacyJSON = #"{}"#.data(using: .utf8)!
        #expect(try JSONDecoder().decode(AppConfig.self, from: legacyJSON).dictationModes.isEmpty)

        let mixedJSON = #"""
        {
          "dictation_modes": [
            {
              "id": "m1",
              "name": "Coding",
              "cleanup": "disabled",
              "apps": [{"bundleID": "com.microsoft.VSCode", "appName": "VS Code"}, {"bad": 1}],
              "websites": [{"pattern": "github.com"}, {"bad": true}]
            },
            {
              "missing_name": true
            }
          ]
        }
        """#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(AppConfig.self, from: mixedJSON)
        #expect(decoded.dictationModes.count == 1)
        #expect(decoded.dictationModes[0].name == "Coding")
        #expect(decoded.dictationModes[0].cleanup == .disabled)
        #expect(decoded.dictationModes[0].apps.count == 1)
        #expect(decoded.dictationModes[0].websites.count == 1)
    }

    @Test("AppConfig round-trips all dictationModes fields through JSON encoding and decoding")
    func configRoundTripDictationModes() throws {
        let mode = DictationMode(
            id: "mode-roundtrip",
            name: "Work Slack",
            isEnabled: false,
            apps: [.init(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack")],
            websites: [.init(pattern: "app.slack.com/client")],
            cleanup: .enabled,
            cleanupPromptPresetID: "preset_email",
            formatting: .lowercaseChat,
            formattingTemplateID: "saved_slack_1"
        )
        var config = AppConfig()
        config.dictationModes = [mode]

        let encoded = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: encoded)
        #expect(decoded.dictationModes.count == 1)
        let roundTripped = decoded.dictationModes[0]
        #expect(roundTripped.id == mode.id)
        #expect(roundTripped.name == mode.name)
        #expect(roundTripped.isEnabled == mode.isEnabled)
        #expect(roundTripped.apps == mode.apps)
        #expect(roundTripped.websites == mode.websites)
        #expect(roundTripped.cleanup == mode.cleanup)
        #expect(roundTripped.cleanupPromptPresetID == mode.cleanupPromptPresetID)
        #expect(roundTripped.formatting == mode.formatting)
        #expect(roundTripped.formattingTemplateID == mode.formattingTemplateID)
    }

    @Test("AppConfig defaults malformed optional dictation mode IDs to nil without dropping the profile")
    func configLossyDecodingMalformedOptionalIDs() throws {
        let json = #"""
        {
          "dictation_modes": [
            {
              "id": "m-bad-ids",
              "name": "Email",
              "cleanup": "enabled",
              "cleanupPromptPresetID": true,
              "formattingTemplateID": 42,
              "websites": [{"pattern": "mail.google.com"}]
            }
          ]
        }
        """#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(AppConfig.self, from: json)
        #expect(decoded.dictationModes.count == 1)
        let mode = decoded.dictationModes[0]
        #expect(mode.id == "m-bad-ids")
        #expect(mode.name == "Email")
        #expect(mode.cleanup == .enabled)
        #expect(mode.cleanupPromptPresetID == nil)
        #expect(mode.formattingTemplateID == nil)
        #expect(mode.websites == [.init(pattern: "mail.google.com")])
    }

    // MARK: - Coordinator & async browser URL capture

    @Test("Coordinator resolves app immediately, upgrades asynchronously for browser URL, and preserves immutable paste context")
    @MainActor
    func coordinatorLifecycle() async {
        let browserRule = DictationMode(
            id: "browser",
            name: "Browser",
            apps: [.init(bundleID: "com.google.Chrome", appName: "Chrome")],
            cleanup: .enabled,
            formatting: .unchanged
        )
        let webChatRule = DictationMode(
            id: "web-chat",
            name: "Web Chat",
            websites: [.init(pattern: "app.slack.com")],
            cleanup: .disabled,
            formatting: .lowercaseChat
        )
        let coordinator = DictationModeCoordinator()
        coordinator.beginSession(
            enabled: true,
            frontmostBundleID: "com.google.Chrome",
            frontmostPID: 4242,
            frontmostBundleURL: nil,
            modes: [browserRule, webChatRule],
            legacyRules: [],
            browserCheck: { bundleID, _ in bundleID == "com.google.Chrome" },
            urlProbe: { _ in
                Thread.sleep(forTimeInterval: 0.02)
                return "https://app.slack.com/client/T123/C456"
            }
        )
        // Immediate sync resolution uses the app rule without blocking.
        #expect(coordinator.currentResolvedMode.modeID == "browser")
        #expect(coordinator.shouldBufferStreaming)

        // After awaiting URL capture, website mode overrides the browser app rule.
        let resolved = await coordinator.resolvedModeAwaitingURLIfNeeded()
        #expect(resolved.modeID == "web-chat")
        #expect(resolved.matchKind == .website)

        // Snapshot remains usable even after coordinator resets.
        let pasteContext = coordinator.makePasteContext(resolved: resolved)
        coordinator.reset()
        #expect(coordinator.currentResolvedMode == .none)
        #expect(pasteContext.formatting(forRecipientBundleID: "com.google.Chrome") == .lowercaseChat)
        #expect(pasteContext.formatting(forRecipientBundleID: "com.apple.TextEdit") == .unchanged)
    }

    @Test("Status bar cleanup presentation reflects active app/site overrides and per-profile model picker")
    func statusBarCleanupMenuPresentation() {
        let xProfile = DictationMode(
            id: "x",
            name: "x.com",
            websites: [.init(pattern: "x.com")],
            cleanup: .enabled
        )
        let openCodeProfile = DictationMode(
            id: "opencode",
            name: "OpenCode",
            apps: [.init(bundleID: "dev.opencode", appName: "OpenCode")],
            cleanup: .disabled
        )
        let xResolved = DictationModeResolver.resolve(
            bundleID: "com.google.Chrome",
            url: "https://x.com/home",
            modes: [xProfile, openCodeProfile],
            legacyRules: []
        )
        let openCodeResolved = DictationModeResolver.resolve(
            bundleID: "dev.opencode",
            url: nil,
            modes: [xProfile, openCodeProfile],
            legacyRules: []
        )

        // Global off + no profiles using cleanup.
        #expect(DictationModeCleanupMenuPresentation.resolve(
            globalEnabled: false, isBuiltInASR: false, resolvedMode: .none, modes: []
        ) == .init(title: "Cleanup: Off", showsModelPicker: false, activeProfilesHeader: nil))

        // Global off + active website profile with cleanup on.
        #expect(DictationModeCleanupMenuPresentation.resolve(
            globalEnabled: false, isBuiltInASR: false, resolvedMode: xResolved, modes: [xProfile, openCodeProfile]
        ) == .init(title: "Cleanup: On (x.com)", showsModelPicker: true, activeProfilesHeader: "Active in x.com"))

        // Global off + elsewhere while a profile has cleanup on.
        #expect(DictationModeCleanupMenuPresentation.resolve(
            globalEnabled: false, isBuiltInASR: false, resolvedMode: .none, modes: [xProfile, openCodeProfile]
        ) == .init(title: "Cleanup: Off", showsModelPicker: true, activeProfilesHeader: "Active in x.com"))

        // Two and three profiles summary headers.
        let mailProfile = DictationMode(
            id: "mail",
            name: "mail.google.com",
            websites: [.init(pattern: "mail.google.com")],
            cleanup: .enabled
        )
        let notesProfile = DictationMode(
            id: "notes",
            name: "Notes",
            apps: [.init(bundleID: "com.apple.Notes", appName: "Notes")],
            cleanup: .enabled
        )
        #expect(DictationModeCleanupMenuPresentation.resolve(
            globalEnabled: false, isBuiltInASR: false, resolvedMode: .none, modes: [xProfile, mailProfile]
        ) == .init(title: "Cleanup: Off", showsModelPicker: true, activeProfilesHeader: "Active in x.com, mail.google.com"))
        #expect(DictationModeCleanupMenuPresentation.resolve(
            globalEnabled: false, isBuiltInASR: false, resolvedMode: .none, modes: [xProfile, mailProfile, notesProfile]
        ) == .init(title: "Cleanup: Off", showsModelPicker: true, activeProfilesHeader: "Active in 3 profiles"))

        // Global on + active app profile with cleanup off.
        #expect(DictationModeCleanupMenuPresentation.resolve(
            globalEnabled: true, isBuiltInASR: false, resolvedMode: openCodeResolved, modes: [xProfile, openCodeProfile]
        ) == .init(title: "Cleanup: Off (OpenCode)", showsModelPicker: true, activeProfilesHeader: nil))

        // Global on + no override.
        #expect(DictationModeCleanupMenuPresentation.resolve(
            globalEnabled: true, isBuiltInASR: false, resolvedMode: .none, modes: [xProfile, openCodeProfile]
        ) == .init(title: "Cleanup Model", showsModelPicker: true, activeProfilesHeader: nil))

        // Built-in Muesli Pro ASR.
        #expect(DictationModeCleanupMenuPresentation.resolve(
            globalEnabled: false, isBuiltInASR: true, resolvedMode: .none, modes: []
        ) == .init(title: "Cleanup: Built-in", showsModelPicker: false, activeProfilesHeader: nil))
        #expect(DictationModeCleanupMenuPresentation.resolve(
            globalEnabled: false, isBuiltInASR: true, resolvedMode: openCodeResolved, modes: [openCodeProfile]
        ) == .init(title: "Cleanup: Off (OpenCode)", showsModelPicker: false, activeProfilesHeader: nil))

        // Long site label truncates cleanly to 28 characters.
        let longSite = DictationMode(
            id: "long",
            name: "very-long-subdomain.example-organization.com",
            websites: [.init(pattern: "very-long-subdomain.example-organization.com")],
            cleanup: .enabled
        )
        let longResolved = DictationModeResolver.resolve(
            bundleID: "com.google.Chrome",
            url: "https://very-long-subdomain.example-organization.com/page",
            modes: [longSite],
            legacyRules: []
        )
        let longPres = DictationModeCleanupMenuPresentation.resolve(
            globalEnabled: false, isBuiltInASR: false, resolvedMode: longResolved, modes: [longSite]
        )
        #expect(longPres.title == "Cleanup: On (very-long-subdomain.example…)")
        #expect(longPres.showsModelPicker)
        #expect(longPres.activeProfilesHeader == "Active in very-long-subdomain.example…")
    }

    // MARK: - Website favicon policy & loader

    @Test("Favicon policy restricts fetches to public HTTPS origins without ports")
    func faviconPolicyFiltersPrivateHostsAndBuildsCandidates() {
        #expect(WebsiteFaviconPolicy.candidateURLs(forPattern: "x.com").map(\.absoluteString) == [
            "https://x.com/apple-touch-icon.png",
            "https://x.com/favicon.ico",
        ])
        #expect(WebsiteFaviconPolicy.candidateURLs(forPattern: "https://mail.google.com/mail/u/0").map(\.absoluteString) == [
            "https://mail.google.com/apple-touch-icon.png",
            "https://mail.google.com/favicon.ico",
        ])

        for rejected in ["localhost", "localhost:3000", "127.0.0.1", "192.168.1.5", "intranet.local", "example.com:8443", "app.internal"] {
            #expect(WebsiteFaviconPolicy.candidateURLs(forPattern: rejected).isEmpty, "Expected \(rejected) to be rejected")
        }

        #expect(WebsiteFaviconPolicy.isAllowedRedirectURL(URL(string: "https://cdn.example.com/icon.png")!))
        #expect(!WebsiteFaviconPolicy.isAllowedRedirectURL(URL(string: "http://example.com/icon.png")!))
        #expect(!WebsiteFaviconPolicy.isAllowedRedirectURL(URL(string: "https://user:pass@example.com/icon.png")!))
        #expect(!WebsiteFaviconPolicy.isAllowedRedirectURL(URL(string: "https://127.0.0.1/icon.png")!))
        #expect(!WebsiteFaviconPolicy.isAllowedRedirectURL(URL(string: "https://localhost/icon.png")!))
    }

    @Test("Favicon decoder classifies opaque, dark transparent, and light transparent icons and rejects oversized data")
    func faviconDecodeClassifiesOpaqueAndTransparentIcons() throws {
        func makePNG(background: CGColor?, foreground: CGColor?) throws -> Data {
            let side = 32
            let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let ctx = try #require(CGContext(
                data: nil,
                width: side,
                height: side,
                bitsPerComponent: 8,
                bytesPerRow: side * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            if let background {
                ctx.setFillColor(background)
                ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
            }
            if let foreground {
                ctx.setFillColor(foreground)
                ctx.fill(CGRect(x: 8, y: 8, width: 16, height: 16))
            }
            let image = try #require(ctx.makeImage())
            return try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        }

        let opaqueData = try makePNG(background: CGColor(srgbRed: 0.2, green: 0.4, blue: 0.9, alpha: 1), foreground: nil)
        #expect(WebsiteFaviconPolicy.decodeAndClassify(opaqueData)?.backing == .fullBleed)

        let darkGlyphData = try makePNG(background: nil, foreground: CGColor(srgbRed: 0.05, green: 0.05, blue: 0.05, alpha: 1))
        #expect(WebsiteFaviconPolicy.decodeAndClassify(darkGlyphData)?.backing == .lightTile)

        let lightGlyphData = try makePNG(background: nil, foreground: CGColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1))
        #expect(WebsiteFaviconPolicy.decodeAndClassify(lightGlyphData)?.backing == .darkTile)

        let oversized = Data(repeating: 0, count: WebsiteFaviconPolicy.maxBytes + 1)
        #expect(WebsiteFaviconPolicy.decodeAndClassify(oversized) == nil)
    }

    @Test("Favicon decoder rejects oversized raster dimensions even when compressed PNG fits under maxBytes")
    func faviconDecodeRejectsOversizedRasterDimensions() throws {
        let oversizedSide = 2049
        let graySpace = CGColorSpaceCreateDeviceGray()
        let oversizedCtx = try #require(CGContext(
            data: nil,
            width: oversizedSide,
            height: oversizedSide,
            bitsPerComponent: 8,
            bytesPerRow: oversizedSide,
            space: graySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        oversizedCtx.setFillColor(gray: 0.25, alpha: 1.0)
        oversizedCtx.fill(CGRect(x: 0, y: 0, width: oversizedSide, height: oversizedSide))
        let oversizedImage = try #require(oversizedCtx.makeImage())
        let encodedPNG = try #require(NSBitmapImageRep(cgImage: oversizedImage).representation(using: .png, properties: [:]))
        #expect(encodedPNG.count <= WebsiteFaviconPolicy.maxBytes)
        #expect(WebsiteFaviconPolicy.decodeAndClassify(encodedPNG) == nil)
    }

    @Test("Favicon loader expires negative cache entries after negativeCacheTTL and retries")
    @MainActor
    func faviconLoaderNegativeCacheTTLExpiresAndRetries() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("muesli-favicon-ttl-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }

        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(
            data: nil,
            width: 32,
            height: 32,
            bitsPerComponent: 8,
            bytesPerRow: 32 * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.6, blue: 0.3, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        let cgImage = try #require(ctx.makeImage())
        let png = try #require(NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]))

        final class TestClock: @unchecked Sendable {
            private let lock = NSLock()
            private var current: Date
            init(_ start: Date) { self.current = start }
            func now() -> Date {
                lock.lock()
                defer { lock.unlock() }
                return current
            }
            func advance(by seconds: TimeInterval) {
                lock.lock()
                defer { lock.unlock() }
                current = current.addingTimeInterval(seconds)
            }
        }
        actor FetchState {
            var count = 0
            var shouldSucceed = false
            func record() { count += 1 }
            func enableSuccess() { shouldSucceed = true }
            func snapshot() -> Int { count }
            func succeeds() -> Bool { shouldSucceed }
        }

        let clock = TestClock(Date(timeIntervalSince1970: 1_000))
        let state = FetchState()
        let loader = WebsiteFaviconLoader(
            fetchData: { url in
                await state.record()
                if await state.succeeds() {
                    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (png, response)
                }
                let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (Data(), response)
            },
            cacheDirectory: dir,
            negativeCacheTTL: 60,
            now: { clock.now() }
        )

        #expect(await loader.loadAsset(forPattern: "retry.example") == nil)
        let afterFirstFailure = await state.snapshot()
        #expect(afterFirstFailure == 2)

        // Still inside TTL: negative cache suppresses retry.
        clock.advance(by: 30)
        #expect(await loader.loadAsset(forPattern: "retry.example") == nil)
        #expect(await state.snapshot() == afterFirstFailure)

        // Past TTL: loader retries and succeeds.
        clock.advance(by: 31)
        await state.enableSuccess()
        let recovered = await loader.loadAsset(forPattern: "retry.example")
        #expect(recovered?.backing == .fullBleed)
        #expect(await state.snapshot() > afterFirstFailure)
    }

    @Test("Favicon loader falls back to favicon.ico and caches across memory and disk")
    @MainActor
    func faviconLoaderFallsBackAndCachesInMemoryAndDisk() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("muesli-favicon-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }

        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(
            data: nil,
            width: 32,
            height: 32,
            bitsPerComponent: 8,
            bytesPerRow: 32 * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        let cgImage = try #require(ctx.makeImage())
        let png = try #require(NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]))

        actor FetchCounter {
            var urls: [URL] = []
            func record(_ url: URL) { urls.append(url) }
            func snapshot() -> [URL] { urls }
        }
        let counter = FetchCounter()
        let loader = WebsiteFaviconLoader(
            fetchData: { url in
                await counter.record(url)
                if url.path.hasSuffix("apple-touch-icon.png") {
                    let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
                    return (Data(), response)
                }
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (png, response)
            },
            cacheDirectory: dir
        )

        let first = await loader.loadAsset(forPattern: "x.com")
        #expect(first?.backing == .fullBleed)
        #expect(await counter.snapshot().map(\.absoluteString) == [
            "https://x.com/apple-touch-icon.png",
            "https://x.com/favicon.ico",
        ])

        // In-memory hit performs zero additional fetches.
        #expect(loader.cachedAsset(forPattern: "x.com") != nil)
        let second = await loader.loadAsset(forPattern: "x.com")
        #expect(second?.backing == .fullBleed)
        #expect(await counter.snapshot().count == 2)

        // Fresh loader reads normalized PNG from disk with zero network fetches.
        let diskLoader = WebsiteFaviconLoader(
            fetchData: { url in
                await counter.record(url)
                throw URLError(.notConnectedToInternet)
            },
            cacheDirectory: dir
        )
        let fromDisk = await diskLoader.loadAsset(forPattern: "x.com")
        #expect(fromDisk?.backing == .fullBleed)
        #expect(await counter.snapshot().count == 2)
    }

    // MARK: - App picker reuse & focus

    @Test("App picker activates, reuses and refocuses an open panel without spawning duplicates")
    @MainActor
    func appPickerReusesAndRefocusesOpenPanel() {
        final class FakeWindow: DictationAppPickerWindow {
            var hasAttachedSheet = false
            var focusCount = 0
            func focusPickerWindow() { focusCount += 1 }
        }
        final class FakePanel: DictationAppPickerPanel {
            var selectedURL: URL? = URL(fileURLWithPath: "/Applications/Test.app")
            weak var parentPickerWindow: (any DictationAppPickerWindow)?
            var focusCount = 0
            var sheetPresentCount = 0
            var standalonePresentCount = 0
            var lastSheetHost: (any DictationAppPickerWindow)?
            var completion: ((NSApplication.ModalResponse) -> Void)?

            func focusPickerPanel() { focusCount += 1 }
            func presentAsSheet(
                on window: any DictationAppPickerWindow,
                completion: @escaping (NSApplication.ModalResponse) -> Void
            ) {
                parentPickerWindow = window
                lastSheetHost = window
                sheetPresentCount += 1
                self.completion = completion
            }
            func presentStandalone(completion: @escaping (NSApplication.ModalResponse) -> Void) {
                parentPickerWindow = nil
                standalonePresentCount += 1
                self.completion = completion
            }
        }

        var createdPanels: [FakePanel] = []
        var activateCount = 0
        let hostWindow = FakeWindow()
        var currentHost: (any DictationAppPickerWindow)? = hostWindow
        var chosenApps: [(String, String, String)] = []

        let presenter = DictationAppPickerPresenter(
            makePanel: {
                let panel = FakePanel()
                createdPanels.append(panel)
                return panel
            },
            activateApp: { activateCount += 1 },
            resolveHostWindow: { currentHost },
            extractApp: { _ in ("com.example.Test", "Test") }
        )

        // First click opens sheet on host window and activates the app.
        presenter.present { id, name in chosenApps.append(("first", id, name)) }
        #expect(activateCount == 1)
        #expect(createdPanels.count == 1)
        #expect(createdPanels[0].sheetPresentCount == 1)
        #expect(createdPanels[0].standalonePresentCount == 0)
        #expect(createdPanels[0].lastSheetHost === hostWindow)

        // Second click while open reuses & refocuses parent + panel without creating a duplicate.
        presenter.present { id, name in chosenApps.append(("second", id, name)) }
        #expect(activateCount == 2)
        #expect(createdPanels.count == 1)
        #expect(createdPanels[0].sheetPresentCount == 1)
        #expect(hostWindow.focusCount == 1)
        #expect(createdPanels[0].focusCount == 1)

        // Cancel clears active panel so a subsequent click creates a fresh panel.
        createdPanels[0].completion?(.cancel)
        #expect(chosenApps.isEmpty)

        // Host window with an existing sheet falls back to standalone presentation.
        hostWindow.hasAttachedSheet = true
        presenter.present { id, name in chosenApps.append(("third", id, name)) }
        #expect(createdPanels.count == 2)
        #expect(createdPanels[1].sheetPresentCount == 0)
        #expect(createdPanels[1].standalonePresentCount == 1)

        // OK delivers the selected app to the latest callback and clears state.
        createdPanels[1].completion?(.OK)
        #expect(chosenApps.count == 1)
        #expect(chosenApps[0].0 == "third")
        #expect(chosenApps[0].1 == "com.example.Test")
        #expect(chosenApps[0].2 == "Test")

        // Nil host window also uses standalone presentation.
        currentHost = nil
        presenter.present { id, name in chosenApps.append(("fourth", id, name)) }
        #expect(createdPanels.count == 3)
        #expect(createdPanels[2].standalonePresentCount == 1)
    }

    // MARK: - Controller CRUD, End-to-End Paste & Finite Settings Security

    #if DEBUG
    @MainActor
    private static let disabledTelemetry: Void = {
        let config = TelemetryDeck.Config(appID: "00000000-0000-0000-0000-000000000000")
        config.analyticsDisabled = true
        TelemetryDeck.initialize(config: config)
    }()

    @MainActor
    private func makeController() throws -> (URL, DictationStore, ConfigStore, MuesliController, NSPasteboard) {
        _ = Self.disabledTelemetry
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try database.migrateIfNeeded()
        let store = makeTestConfigStore(supportDirectory: directory)
        store.save(AppConfig())
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: database,
            configStore: store
        )
        let board = NSPasteboard(name: .init("muesli-modes-\(UUID())"))
        return (directory, database, store, controller, board)
    }

    @Test("Controller manages app/website profiles, deduplication, migration, and Finite Settings restrictions")
    @MainActor
    func controllerCRUDAndSecurity() throws {
        let (directory, _, _, controller, board) = try makeController()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }

        controller.onDeviceCleanupResolverForTesting = { _, _ in nil }
        // Legacy migration runs explicitly 1-to-1 and clears legacy rules.
        controller.updateConfig {
            $0.dictationAppFormattingRules = [
                .init(bundleID: "net.whatsapp.WhatsApp", appName: "WhatsApp", formatting: .lowercaseChat, templateID: "lowercase_chat"),
            ]
        }
        controller.migrateLegacyFormattingRulesToModesIfNeeded()
        #expect(controller.config.dictationModes.count == 1)
        #expect(controller.config.dictationModes[0].singleApp?.bundleID == "net.whatsapp.WhatsApp")
        #expect(controller.config.dictationAppFormattingRules.isEmpty)

        // Direct app profile creation & deduplication.
        let slack1 = controller.addOrRevealDictationAppProfile(
            bundleID: "com.tinyspeck.slackmacgap",
            appName: "Slack",
            suggestLowercaseChat: true
        )
        let slack2 = controller.addOrRevealDictationAppProfile(
            bundleID: "com.tinyspeck.slackmacgap",
            appName: "Slack"
        )
        #expect(slack1.id == slack2.id)
        #expect(slack1.singleApp?.bundleID == "com.tinyspeck.slackmacgap")
        #expect(slack1.formatting == .lowercaseChat)
        #expect(controller.config.dictationModes.count == 2)

        // Website profile validation, normalization & deduplication.
        let badSite = controller.addOrRevealDictationWebsiteProfile(rawPattern: "*.bad")
        #expect(badSite.mode == nil)
        #expect(badSite.error != nil)
        let linear1 = controller.addOrRevealDictationWebsiteProfile(rawPattern: "https://Linear.App/team/")
        let linear2 = controller.addOrRevealDictationWebsiteProfile(rawPattern: "linear.app/team")
        #expect(linear1.error == nil)
        #expect(linear1.mode?.singleWebsite?.pattern == "linear.app/team")
        #expect(linear1.mode?.id == linear2.mode?.id)
        #expect(controller.config.dictationModes.count == 3)

        // Finite Settings invariants: prompt preset is manual-only; no separate enabled toggle; static publicDiscovery.
        let definitions = controller.settingsDefinitions(availability: SettingsModelAvailability())
        let modeDefs = definitions.filter { $0.id.hasPrefix("dictation_mode_") }
        #expect(!modeDefs.isEmpty)
        #expect(!modeDefs.contains { $0.id.hasPrefix("dictation_mode_enabled_") })
        for def in modeDefs {
            #expect(def.publicDiscovery?.id == "dictation_modes")
            if def.id.hasPrefix("dictation_mode_prompt_") {
                #expect(def.voiceRestriction != nil)
            } else {
                #expect(def.voiceRestriction == nil)
            }
        }
    }

    @Test("Cleanup profile mutations enforce cleanup model availability")
    @MainActor
    func cleanupProfileGating() async throws {
        let (directory, _, _, controller, board) = try makeController()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }

        let gmailResult = controller.addOrRevealDictationWebsiteProfile(rawPattern: "mail.google.com")
        let gmail = try #require(gmailResult.mode)
        #expect(gmail.cleanup == .inherit)

        // Unavailable state: no local cleanup model downloaded.
        controller.onDeviceCleanupResolverForTesting = { _, _ in nil }

        let emptyAvailability = SettingsModelAvailability()
        let unavailableDefs = controller.settingsDefinitions(availability: emptyAvailability)
        let unavailableCleanupDef = try #require(unavailableDefs.first { $0.id == "dictation_mode_cleanup_" + gmail.id })
        let unavailableSnap = unavailableCleanupDef.snapshot(config: controller.config, source: .manualUI)
        #expect(unavailableSnap.unavailable["off"] == nil)
        #expect(unavailableSnap.unavailable["on"] != nil)

        await #expect(throws: MuesliSettings.Failure.self) {
            try await controller.applySetting("dictation_mode_cleanup_" + gmail.id, value: "on")
        }
        #expect(controller.config.dictationModes.first { $0.id == gmail.id }?.cleanup == .inherit)

        // Available state: compatible Gemma cleanup model is present even while global cleanup is off.
        controller.updateConfig { $0.enablePostProcessor = false }
        controller.onDeviceCleanupResolverForTesting = { _, _ in .gemma4LiteRT(.muesliCleanupV2) }
        let readyAvailability = SettingsModelAvailability(gemmaIDs: [Gemma4LiteRTModel.muesliCleanupV2.rawValue])
        let readyDefs = controller.settingsDefinitions(availability: readyAvailability)
        let readyCleanupDef = try #require(readyDefs.first { $0.id == "dictation_mode_cleanup_" + gmail.id })
        let readySnap = readyCleanupDef.snapshot(config: controller.config, source: .manualUI)
        #expect(readySnap.unavailable["on"] == nil)
        #expect(readySnap.unavailable["off"] == nil)

        try await controller.applySetting("dictation_mode_cleanup_" + gmail.id, value: "on")
        #expect(controller.config.dictationModes.first { $0.id == gmail.id }?.cleanup == .enabled)
        #expect(controller.config.postProcessorBackend == TranscriptCleanupBackendOption.gemma4LiteRT.backend)
        #expect(controller.config.postProcessorGemmaModel == Gemma4LiteRTModel.muesliCleanupV2.repoID)

        try await controller.applySetting("dictation_mode_cleanup_" + gmail.id, value: "off")
        #expect(controller.config.dictationModes.first { $0.id == gmail.id }?.cleanup == .inherit)

        // With global cleanup ON, toggling off saves .disabled and toggling back on restores .inherit.
        controller.updateConfig { $0.enablePostProcessor = true }
        try await controller.applySetting("dictation_mode_cleanup_" + gmail.id, value: "off")
        #expect(controller.config.dictationModes.first { $0.id == gmail.id }?.cleanup == .disabled)
        try await controller.applySetting("dictation_mode_cleanup_" + gmail.id, value: "on")
        #expect(controller.config.dictationModes.first { $0.id == gmail.id }?.cleanup == .inherit)
    }

    @Test("Cleanup availability reflects cached model downloads, compatibility, and hosted setup")
    func cleanupAvailabilityResolution() {
        let localASR = BackendOption.parakeetMultilingual
        let gemmaASR = BackendOption.gemma4E2BLiteRT
        let muesliProASR = BackendOption.all.first(where: \.isMuesliProASR)
        let localCleanupID = PostProcessorOption.all.first(where: { $0.isCompatible(with: localASR) })?.id ?? "qwen3-postproc"

        // Muesli Pro ASR has built-in cleanup.
        if let muesliProASR {
            let pro = DictationModeCleanupAvailability.resolve(
                dictationProvider: .local,
                transcriptionBackend: muesliProASR,
                cleanupBackend: .local,
                config: AppConfig(),
                availability: SettingsModelAvailability(),
                isChatGPTAuthenticated: false,
                isOpenRouterAuthenticated: false
            )
            #expect(pro == .builtInASR)
            #expect(pro.canRunCleanup)
        }

        // Empty local availability requires download.
        let emptyLocal = DictationModeCleanupAvailability.resolve(
            dictationProvider: .local,
            transcriptionBackend: localASR,
            cleanupBackend: .local,
            config: AppConfig(),
            availability: SettingsModelAvailability(),
            isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false
        )
        #expect(emptyLocal == .needsLocalModelDownload)
        #expect(!emptyLocal.canRunCleanup)

        // Compatible local GGUF in availability snapshot is ready.
        let withGGUF = DictationModeCleanupAvailability.resolve(
            dictationProvider: .local,
            transcriptionBackend: localASR,
            cleanupBackend: .local,
            config: AppConfig(),
            availability: SettingsModelAvailability(postProcessorIDs: [localCleanupID]),
            isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false
        )
        #expect(withGGUF == .ready)

        // Compatible Gemma model in availability snapshot is ready.
        let withGemma = DictationModeCleanupAvailability.resolve(
            dictationProvider: .local,
            transcriptionBackend: localASR,
            cleanupBackend: .local,
            config: AppConfig(),
            availability: SettingsModelAvailability(gemmaIDs: [Gemma4LiteRTModel.muesliCleanupV2.rawValue]),
            isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false
        )
        #expect(withGemma == .ready)

        // Gemma cleanup is incompatible when Gemma 4 is selected for dictation.
        let gemmaConflict = DictationModeCleanupAvailability.resolve(
            dictationProvider: .local,
            transcriptionBackend: gemmaASR,
            cleanupBackend: .gemma4LiteRT,
            config: AppConfig(),
            availability: SettingsModelAvailability(gemmaIDs: [Gemma4LiteRTModel.muesliCleanupV2.rawValue]),
            isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false
        )
        #expect(gemmaConflict == .needsLocalModelDownload)

        // Hosted ChatGPT requires sign-in.
        let chatGPTUnauth = DictationModeCleanupAvailability.resolve(
            dictationProvider: .local,
            transcriptionBackend: localASR,
            cleanupBackend: .hosted(.chatGPT),
            config: AppConfig(),
            availability: SettingsModelAvailability(),
            isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false
        )
        #expect(chatGPTUnauth == .needsHostedSetup(providerLabel: "ChatGPT"))
        let chatGPTAuth = DictationModeCleanupAvailability.resolve(
            dictationProvider: .local,
            transcriptionBackend: localASR,
            cleanupBackend: .hosted(.chatGPT),
            config: AppConfig(),
            availability: SettingsModelAvailability(),
            isChatGPTAuthenticated: true,
            isOpenRouterAuthenticated: false
        )
        #expect(chatGPTAuth == .ready)

        // Hosted OpenAI requires API key.
        var openAIConfig = AppConfig()
        openAIConfig.openAIAPIKey = ""
        let openAIEmpty = DictationModeCleanupAvailability.resolve(
            dictationProvider: .local,
            transcriptionBackend: localASR,
            cleanupBackend: .hosted(.openAI),
            config: openAIConfig,
            availability: SettingsModelAvailability(),
            isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false
        )
        if ProcessInfo.processInfo.environment["OPENAI_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            #expect(openAIEmpty == .needsHostedSetup(providerLabel: "OpenAI"))
        }
        openAIConfig.openAIAPIKey = "sk-test"
        let openAIReady = DictationModeCleanupAvailability.resolve(
            dictationProvider: .local,
            transcriptionBackend: localASR,
            cleanupBackend: .hosted(.openAI),
            config: openAIConfig,
            availability: SettingsModelAvailability(),
            isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false
        )
        #expect(openAIReady == .ready)

        // Hosted OpenRouter honors the cached auth flag without Keychain probes.
        let openRouterUnauth = DictationModeCleanupAvailability.resolve(
            dictationProvider: .local,
            transcriptionBackend: localASR,
            cleanupBackend: .hosted(.openRouter),
            config: AppConfig(),
            availability: SettingsModelAvailability(),
            isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false
        )
        #expect(openRouterUnauth == .needsHostedSetup(providerLabel: "OpenRouter"))
        let openRouterAuth = DictationModeCleanupAvailability.resolve(
            dictationProvider: .local,
            transcriptionBackend: localASR,
            cleanupBackend: .hosted(.openRouter),
            config: AppConfig(),
            availability: SettingsModelAvailability(),
            isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: true
        )
        #expect(openRouterAuth == .ready)

        // Behavior summary reflects cleanup availability.
        let enabledMode = DictationMode(name: "Email", cleanup: .enabled)
        #expect(enabledMode.behaviorSummary(savedTemplates: [], cleanupAvailable: false) == "Needs cleanup model")
        #expect(enabledMode.behaviorSummary(savedTemplates: [], cleanupAvailable: true) == "Cleanup on")
        let disabledMode = DictationMode(name: "Code", cleanup: .disabled)
        #expect(disabledMode.behaviorSummary(savedTemplates: [], cleanupAvailable: false) == "Default")
        #expect(disabledMode.behaviorSummary(savedTemplates: [], cleanupAvailable: true) == "Cleanup off")
    }

    @Test("End-to-end paste applies matching website mode over browser app rule")
    @MainActor
    func endToEndWebsiteModeOverridesBrowserAppRule() async throws {
        let (directory, database, _, controller, board) = try makeController()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        // `swift test` runs in an unbundled CLI runner where `NSRunningApplication.current.bundleIdentifier` is nil.
        let targetApp = try #require(
            NSRunningApplication.current.bundleIdentifier != nil
                ? NSRunningApplication.current
                : NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier != nil && !$0.isTerminated }
        )
        let currentBundle = try #require(targetApp.bundleIdentifier)

        controller.updateConfig {
            $0.dictationModes = [
                DictationMode(
                    id: "browser-default",
                    name: "Browser",
                    apps: [.init(bundleID: currentBundle, appName: "Current")],
                    formatting: .unchanged
                ),
                DictationMode(
                    id: "web-slack",
                    name: "Slack Web",
                    websites: [.init(pattern: "app.slack.com")],
                    formatting: .lowercaseChat
                ),
            ]
        }

        var pasted = ""
        controller.dictationOutputTestHooks = .init(
            pasteboard: board,
            targetApplication: { targetApp },
            dispatchPaste: { _ in
                pasted = board.string(forType: .string) ?? ""
                return true
            },
            pasteTarget: { .text },
            surroundingText: { CursorSurroundingText(before: "First sentence. ", after: "") },
            browserURL: { "https://app.slack.com/client/T1/C2" }
        )

        await withCheckedContinuation { continuation in
            controller.dictationOutputTestHooks?.settled = { continuation.resume() }
            controller.finishStandardFormattingForTesting("Hey Sam.")
        }

        #expect(pasted == "hey sam ")
        #expect(try database.recentDictations().first?.rawText == "hey sam")
    }

    @Test("Deleting a custom transcript cleanup prompt clears dangling references on dictation profiles")
    @MainActor
    func deletingCleanupPromptClearsProfileReferences() throws {
        let (directory, _, _, controller, board) = try makeController()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }

        let deletedID = "custom_deleted_prompt"
        let keptID = "custom_kept_prompt"
        controller.updateConfig {
            $0.customTranscriptCleanupPrompts = [
                CustomTranscriptCleanupPrompt(id: deletedID, name: "Deleted", prompt: "Delete me."),
                CustomTranscriptCleanupPrompt(id: keptID, name: "Kept", prompt: "Keep me."),
            ]
            $0.dictationModes = [
                DictationMode(id: "m1", name: "Affected", cleanup: .enabled, cleanupPromptPresetID: deletedID),
                DictationMode(id: "m2", name: "Unaffected", cleanup: .enabled, cleanupPromptPresetID: keptID),
                DictationMode(id: "m3", name: "Default", cleanup: .inherit, cleanupPromptPresetID: nil),
            ]
        }

        controller.deleteTranscriptCleanupPrompt(id: deletedID)

        #expect(controller.config.customTranscriptCleanupPrompts.map(\.id) == [keptID])
        #expect(controller.config.dictationModes.first { $0.id == "m1" }?.cleanupPromptPresetID == nil)
        #expect(controller.config.dictationModes.first { $0.id == "m2" }?.cleanupPromptPresetID == keptID)
        #expect(controller.config.dictationModes.first { $0.id == "m3" }?.cleanupPromptPresetID == nil)
    }

    @Test("CLI formatting_apps and formatting_templates --from-app bridge to migrated dictationModes")
    @MainActor
    func cliFormattingCollectionsBridgeMigratedModes() async throws {
        let (directory, _, store, controller, board) = try makeController()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }

        let appBundleID = "com.apple.TextEdit"
        controller.updateConfig {
            $0.dictationAppFormattingRules = [
                DictationAppFormattingRule(
                    bundleID: appBundleID,
                    appName: "TextEdit",
                    formatting: .lowercaseChat,
                    templateID: "lowercase_chat"
                ),
            ]
        }
        controller.migrateLegacyFormattingRulesToModesIfNeeded()
        #expect(controller.config.dictationAppFormattingRules.isEmpty)
        #expect(controller.config.dictationModes.count == 1)

        // Keep an unrelated profile to ensure remove only targets the migrated app.
        let siteResult = controller.addOrRevealDictationWebsiteProfile(rawPattern: "mail.google.com")
        let siteModeID = try #require(siteResult.mode?.id)

        // `get formatting_apps` exposes the migrated mode as a formatting rule.
        let getReply = try await controller.handleSettingsRequest(.init(.get, id: "formatting_apps"))
        let rules = try JSONDecoder().decode([DictationAppFormattingRule].self, from: getReply)
        let migratedRule = try #require(rules.first { $0.bundleID == appBundleID })
        #expect(migratedRule.appName == "TextEdit")
        #expect(migratedRule.formatting == .lowercaseChat)
        #expect(migratedRule.templateID == "lowercase_chat")

        // `add formatting_templates --from-app` saves a template from the migrated mode and links it.
        let addTemplateReply = try await controller.handleSettingsRequest(
            .init(.add, id: "formatting_templates", value: "Migrated Style", sourceApp: appBundleID)
        )
        let savedAfterAdd = try store.readSavedSettings()
        let template = try #require(savedAfterAdd.dictationFormattingTemplates.first { $0.name == "Migrated Style" })
        #expect(template.formatting == .lowercaseChat)
        #expect(try JSONDecoder().decode([DictationFormattingTemplate].self, from: addTemplateReply).contains(template))
        #expect(savedAfterAdd.dictationModes.first { $0.singleApp?.bundleID == appBundleID }?.formattingTemplateID == template.id)

        // Removing the template clears the mode's template reference.
        _ = try await controller.handleSettingsRequest(.init(.remove, id: "formatting_templates", value: template.id))
        #expect(try store.readSavedSettings().dictationModes.first { $0.singleApp?.bundleID == appBundleID }?.formattingTemplateID == nil)

        // `remove formatting_apps` removes the migrated app profile without touching other profiles.
        let removeReply = try await controller.handleSettingsRequest(.init(.remove, id: "formatting_apps", value: appBundleID))
        let remainingRules = try JSONDecoder().decode([DictationAppFormattingRule].self, from: removeReply)
        #expect(remainingRules.allSatisfy { $0.bundleID != appBundleID })
        let savedAfterRemove = try store.readSavedSettings()
        #expect(savedAfterRemove.dictationModes.allSatisfy { $0.singleApp?.bundleID != appBundleID })
        #expect(savedAfterRemove.dictationModes.contains { $0.id == siteModeID })
    }
    #endif
}
