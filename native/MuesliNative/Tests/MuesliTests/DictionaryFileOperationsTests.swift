import Foundation
import SwiftUI
import os
import Testing
@testable import MuesliCore
@testable import MuesliNativeApp

@MainActor
@Suite("Dictionary file operation ownership")
struct DictionaryFileOperationsTests {
    private func fixture(legacyJSON: String? = nil) throws -> (MuesliController, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = DictationStore(databaseURL: root.appendingPathComponent("test.db"))
        try database.migrateIfNeeded()
        let config = makeTestConfigStore(supportDirectory: root)
        if let legacyJSON {
            try Data(legacyJSON.utf8).write(to: config.configPath())
        } else {
            config.save(AppConfig())
        }
        return (MuesliController(runtime: .init(repoRoot: root, menuIcon: nil, appIcon: nil, bundlePath: nil),
                                dictationStore: database, configStore: config), root)
    }

    @Test(arguments: [true, false])
    func resolvingLastSuggestionInVocabularyClosesItsPanel(accept: Bool) throws {
        let (controller, root) = try fixture(legacyJSON: #"{"custom_words":[],"enable_dictionary_correction_prompts":true}"#)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = NSApplication.shared
        let previousWindows = Set(app.windows.map(ObjectIdentifier.init))
        controller.addDictionarySuggestion(DictionarySuggestion(observed: "musley", replacement: "Muesli"))
        let suggestion = try #require(controller.config.dictionarySuggestions.first)
        let panel = try #require(app.windows.first {
            $0.identifier?.rawValue == "dictionarySuggestionPrompt" && !previousWindows.contains(ObjectIdentifier($0))
        })
        #expect(panel.isVisible)
        if accept {
            controller.acceptDictionarySuggestion(id: suggestion.id)
        } else {
            controller.dismissDictionarySuggestion(id: suggestion.id)
        }
        #expect(controller.config.dictionarySuggestions.isEmpty)
        #expect(!panel.isVisible)
    }

    @Test func acceptingASuggestionForAnExistingShortcutLeavesTheWordAlone() {
        var config = AppConfig()
        let word = CustomWord(word: "person@example.org", aliases: ["my email"])
        config.customWords = [word, CustomWord(word: "my  email", replacement: "other@example.org", kind: .shortcut)]
        let suggestion = ShortcutUpgradeSuggestion(wordID: word.id, trigger: "my email",
                                                   expansion: "person@example.org", createdFromPair: false)
        config.shortcutUpgradeSuggestions = [suggestion]

        config.resolveShortcutUpgradeSuggestion(suggestion, addShortcut: true)

        #expect(config.shortcutUpgradeSuggestions.isEmpty)
        #expect(config.customWords.first { $0.id == word.id }?.aliases == ["my email"])
        #expect(config.customWords.filter { $0.kind == .shortcut }.map(\.targetWord) == ["other@example.org"])
    }

    @Test func addingOrRenamingIntoADuplicateIsRefused() throws {
        let (controller, root) = try fixture(legacyJSON: #"{"custom_words":[]}"#)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(controller.addCustomWord(CustomWord(word: "Muesli", aliases: ["musely"])) == nil)
        #expect(controller.addCustomWord(CustomWord(word: "my email", replacement: "person@example.org", kind: .shortcut)) == nil)
        let count = controller.config.customWords.count

        // Matched like sync matches duplicates: same kind, case and spacing ignored.
        #expect(controller.addCustomWord(CustomWord(word: " muesli ")) != nil)
        #expect(controller.addCustomWord(CustomWord(word: "My  Email", replacement: "other@example.org", kind: .shortcut)) != nil)
        #expect(controller.config.customWords.count == count)
        // A word and a shortcut may share text.
        #expect(controller.addCustomWord(CustomWord(word: "Muesli", replacement: "muesli.app", kind: .shortcut)) == nil)

        // Editing an entry is fine; renaming it onto another entry is not.
        let other = CustomWord(word: "Granola")
        #expect(controller.addCustomWord(other) == nil)
        var renamed = other
        renamed.word = "MUESLI"
        #expect(controller.updateCustomWord(renamed, replacing: other) != nil)
        var aliased = other
        aliased.aliases = ["granoler"]
        #expect(controller.updateCustomWord(aliased, replacing: other) == nil)
    }

    @Test func preferredWordBlocksNewPendingAndStaleAliasSuggestions() throws {
        let (controller, root) = try fixture(legacyJSON: #"{"custom_words":[],"enable_dictionary_correction_prompts":true}"#)
        defer { try? FileManager.default.removeItem(at: root) }
        let conflict = DictionarySuggestion(observed: "GUIDE", replacement: "example.org/API")
        let other = DictionarySuggestion(observed: "musley", replacement: "Muesli")
        let guide = CustomWord(word: "Guide", aliases: ["gaide"])
        // Both suggestions predate the word. Saving it should remove only its conflict.
        controller.updateConfig { $0.dictionarySuggestions = [conflict, other] }
        controller.addCustomWord(guide)
        #expect(controller.config.dictionarySuggestions == [other])
        controller.addDictionarySuggestion(conflict)
        #expect(controller.config.dictionarySuggestions == [other])

        // Restore an older pending list and simulate an Add callback from the old prompt.
        var stale = controller.config
        stale.dictionarySuggestions = [conflict, other]
        let restored = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(stale))
        #expect(restored.dictionarySuggestions == [other])
        stale.acceptVocabularySuggestion(conflict)
        #expect(stale.dictionarySuggestions == [other])
        #expect(stale.customWords == [guide])
        #expect(CustomWordMatcher.apply(text: "guide", customWords: stale.customWords) == "Guide")

        let shortcut = CustomWord(word: "guide", replacement: "example.org/API", kind: .shortcut)
        controller.addCustomWord(shortcut)
        let saved = makeTestConfigStore(supportDirectory: root).load()
        #expect(saved.customWords == [guide, shortcut])
        #expect(CustomWordMatcher.apply(text: "guide", customWords: saved.customWords) == "example.org/API")
    }

    @Test func importSurvivesNavigationRejectsDuplicatesAndPreservesConcurrentEdits() async throws {
        let (controller, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let baseline = Set(controller.config.customWords.map(\.word))
        let started = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let original = CustomWord(word: "original", replacement: "Original")
        controller.addCustomWord(original)
        let task = try #require(controller.importDictionary(from: root.appendingPathComponent("input.json")) { _ in
            #expect(!Thread.isMainThread)
            started.withLock { $0 = true }
            _ = release.wait(timeout: .now() + 30)
            return [CustomWord(word: "imported", replacement: "Imported")]
        })
        for _ in 0..<500 where !started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(2)) }
        #expect(started.withLock { $0 })
        controller.appState.selectedTab = .timeline
        controller.appState.selectedTab = .dictionary
        #expect(controller.appState.dictionaryFileOperation == .importing)
        #expect(controller.importDictionary(from: root.appendingPathComponent("second.json")) == nil)
        #expect(controller.exportDictionary(to: root.appendingPathComponent("output.json")) == nil)
        controller.removeCustomWord(id: original.id)
        controller.addCustomWord(CustomWord(word: "concurrent", replacement: "Concurrent"))
        release.signal()
        await task.value
        #expect(Set(controller.config.customWords.map(\.word)) == baseline.union(["imported", "concurrent"]))
        #expect(controller.appState.config.customWords == controller.config.customWords)
        #expect(controller.appState.dictionaryFileOperation == nil)
        #expect(controller.appState.dictionaryFileMessage?.contains("Imported 1 new") == true)
    }

    @Test func movingAndDeletingShortcutPersistsAcrossReloads() throws {
        let (controller, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeTestConfigStore(supportDirectory: root)
        let baseline = store.load().customWords
        let shortcut = CustomWord(word: "kwill", replacement: "Quill", kind: .shortcut)
        controller.addCustomWord(shortcut)
        #expect(store.load().customWords == baseline + [shortcut])

        controller.moveShortcutToWords(id: shortcut.id)
        let word = CustomWord(id: shortcut.id, word: "Quill", aliases: ["kwill"])
        #expect(store.load().customWords == baseline + [word])

        controller.removeCustomWord(id: word.id)
        #expect(store.load().customWords == baseline)
    }

    @Test func editedAliasesPersistAndStaleEditsAreRejected() throws {
        let (controller, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeTestConfigStore(supportDirectory: root)
        let original = CustomWord(word: "Quill", aliases: ["quell", "kwell"])
        controller.addCustomWord(original)
        var edited = original
        edited.aliases = ["quell", "kwill"]
        #expect(controller.updateCustomWord(edited, replacing: original) == nil)
        #expect(controller.updateCustomWord(original, replacing: original) != nil)
        #expect(store.load().customWords.first { $0.id == original.id } == edited)
    }

    @Test func upgradeReviewSurvivesRestartAndResolvesOnlyTheChosenPair() throws {
        let (controller, root) = try fixture(legacyJSON: #"""
        {"custom_words":[
          {"word":"my email","replacement":"person@example.org"},
          {"word":"work email","replacement":"person@example.org"},
          {"word":"signoff","replacement":"Thanks for your time."},
          {"word":"nyc","replacement":"New York","kind":"vocabulary"},
          {"word":"musley","replacement":"muesli"},
          {"word":"my code","replacement":"Qwen3"},
          {"word":"omit","replacement":""},
          {"word":"thank you","replacement":"Thank You"},
          {"word":"meeting end","replacement":"Thanks for coming.","kind":"shortcut"}
        ]}
        """#)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeTestConfigStore(supportDirectory: root)
        let pending = controller.config.shortcutUpgradeSuggestions
        #expect(pending.map(\.trigger) == ["my email", "work email", "signoff"])
        #expect(!controller.config.enableDictionaryCorrectionPrompts)
        controller.addCustomWord(CustomWord(word: "another preferred phrase", aliases: ["another trigger"]))
        #expect(store.load().shortcutUpgradeSuggestions == pending)
        controller.resolveShortcutUpgradeSuggestion(pending[0], addShortcut: true)
        let first = store.load()
        #expect(first.customWords.first { $0.kind == .vocabulary && $0.word == "person@example.org" }?.aliases == ["work email"])
        #expect(first.customWords.first { $0.kind == .shortcut && $0.word == "my email" }?.targetWord == "person@example.org")
        controller.resolveShortcutUpgradeSuggestion(pending[1], addShortcut: false)
        controller.resolveShortcutUpgradeSuggestion(pending[2], addShortcut: true)
        controller.resolveShortcutUpgradeSuggestion(pending[2], addShortcut: true)
        let final = store.load()
        #expect(final.shortcutUpgradeSuggestions.isEmpty)
        #expect(final.customWords.filter { $0.word == "signoff" && $0.kind == .shortcut }.count == 1)
        #expect(!final.customWords.contains { $0.kind == .vocabulary && $0.word == "Thanks for your time." })
        #expect(final.customWords.first { $0.word == "person@example.org" }?.aliases == ["work email"])
        let text = CustomWordMatcher.apply(text: "my email work email signoff", customWords: final.customWords)
        #expect(text == "person@example.org person@example.org Thanks for your time.")
    }

    @Test func distinctExpansionsSurviveGroupingReloadAndReview() throws {
        let (controller, root) = try fixture(legacyJSON: #"""
        {"custom_words":[
          {"word":"public guide","replacement":"example.org/api"},
          {"word":"internal guide","replacement":"example.org/API"},
          {"word":"signature","replacement":"  Best regards\n"},
          {"word":"closing","replacement":"Best  regards"}]}
        """#)
        defer { try? FileManager.default.removeItem(at: root) }
        controller.addCustomWord(CustomWord(word: "unrelated"))
        let store = makeTestConfigStore(supportDirectory: root)
        var restored = store.load()
        let urls = "example.org/API and example.org/api"
        #expect(CustomWordMatcher.apply(text: urls, customWords: restored.customWords) == urls)
        let pending = restored.shortcutUpgradeSuggestions
        #expect(pending.map(\.expansion) == ["example.org/api", "example.org/API", "  Best regards\n", "Best  regards"])
        for suggestion in pending {
            restored.resolveShortcutUpgradeSuggestion(suggestion, addShortcut: suggestion.trigger != "public guide")
        }
        #expect(store.save(restored))
        let final = store.load()
        #expect(final.shortcutUpgradeSuggestions.isEmpty)
        #expect(CustomWordMatcher.apply(text: "public guide internal guide signature closing", customWords: final.customWords)
                == "example.org/api example.org/API   Best regards\n Best  regards")
    }

    @Test func corruptReviewItemsDoNotDiscardValidSiblings() throws {
        let (controller, root) = try fixture(legacyJSON: #"{"custom_words":[{"word":"site","replacement":"example.org"}]}"#)
        defer { try? FileManager.default.removeItem(at: root) }
        let valid = try #require(controller.config.shortcutUpgradeSuggestions.first)
        let data = try JSONEncoder().encode(controller.config)
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let row = try #require((json["shortcut_upgrade_suggestions"] as? [[String: Any]])?.first)
        json["shortcut_upgrade_suggestions"] = [row.filter { $0.key != "createdFromPair" }, row]
        let restored = try JSONDecoder().decode(AppConfig.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(restored.shortcutUpgradeSuggestions == [valid])
    }

    @Test func webAddressReviewLetsUsersChooseExpansionOrSpelling() throws {
        let (controller, root) = try fixture(legacyJSON: #"""
        {"custom_words":[
          {"word":"my site","replacement":"example.org"},
          {"word":"musely.work","replacement":"muesli.works"},
          {"word":"guide","replacement":"https://docs.example.org:8443/guide?q=one#start"},
          {"word":"help link","replacement":"support.example.org/help"},
          {"word":"version","replacement":"1.2.3"},
          {"word":"local path","replacement":"/docs/example.org"},
          {"word":"already chosen","replacement":"example.net","kind":"shortcut"}
        ]}
        """#)
        defer { try? FileManager.default.removeItem(at: root) }
        let pending = controller.config.shortcutUpgradeSuggestions
        #expect(pending.map(\.trigger) == ["my site", "musely.work", "guide", "help link"])
        let site = try #require(pending.first { $0.trigger == "my site" })
        let spelling = try #require(pending.first { $0.trigger == "musely.work" })
        #expect(controller.config.customWords.contains { $0.kind == .vocabulary && $0.word == site.expansion && $0.aliases.contains(site.trigger) })
        controller.resolveShortcutUpgradeSuggestion(site, addShortcut: true)
        controller.resolveShortcutUpgradeSuggestion(spelling, addShortcut: false)
        let saved = makeTestConfigStore(supportDirectory: root).load()
        #expect(saved.customWords.contains { $0.kind == .shortcut && $0.word == "my site" && $0.replacement == "example.org" })
        #expect(saved.customWords.contains { $0.kind == .vocabulary && $0.word == "muesli.works" && $0.aliases == ["musely.work"] })
        #expect(saved.shortcutUpgradeSuggestions.map(\.trigger) == ["guide", "help link"])
    }

    @Test func reviewPreservesExistingWordAndRejectsStaleDecisions() throws {
        let (controller, root) = try fixture(legacyJSON: #"""
        {"custom_words":[
          {"word":"New York"},{"word":"nyc","replacement":"New York"},
          {"word":"closing","replacement":"Have a great day"},
          {"word":"address","replacement":"101 Example Street"}
        ]}
        """#)
        defer { try? FileManager.default.removeItem(at: root) }
        let pending = controller.config.shortcutUpgradeSuggestions
        #expect(pending.map(\.trigger) == ["nyc", "closing", "address"])
        controller.resolveShortcutUpgradeSuggestion(pending[0], addShortcut: true)
        #expect(controller.config.customWords.contains { $0.word == "New York" && $0.aliases.isEmpty })
        controller.removeCustomWord(id: pending[1].wordID)
        controller.addCustomWord(CustomWord(word: "postal", replacement: "different text", aliases: ["Address"], kind: .shortcut))
        controller.resolveShortcutUpgradeSuggestion(pending[1], addShortcut: true)
        controller.resolveShortcutUpgradeSuggestion(pending[2], addShortcut: true)
        let saved = makeTestConfigStore(supportDirectory: root).load()
        #expect(saved.shortcutUpgradeSuggestions.isEmpty)
        #expect(!saved.customWords.contains { $0.kind == .shortcut && ["closing", "address"].contains($0.word) })
    }

    @Test func editingAliasesKeepsFormattedPreferredSpelling() throws {
        let (controller, root) = try fixture(legacyJSON: #"{"custom_words":[{"word":"signature","replacement":"  Best regards\n"}]}"#)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try #require(controller.config.customWords.first)
        _ = NSApplication.shared
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(attribute)
        NSApp.accessibilitySetValue(true, forAttribute: attribute)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: attribute) }
        let panel = FeedbackCapturePillTests.HiddenPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 450),
                                                        styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: DictionaryEntryEditor(kind: .vocabulary, original: original, controller: controller))
        panel.contentView = host
        defer { panel.contentView = nil; panel.close() }
        let inspector = FeedbackCapturePillTests()
        for label in ["Remove signature", "Save"] {
            host.layoutSubtreeIfNeeded()
            let button = try #require(inspector.accessibilityElements(host).first { $0.accessibilityLabel() == label })
            #expect(button.accessibilityPerformPress())
        }
        let saved = try #require(makeTestConfigStore(supportDirectory: root).load().customWords.first)
        #expect(saved.aliases.isEmpty)
        #expect(saved.targetWord == "  Best regards\n")
    }

    @Test func vocabularyReviewButtonsResolveLegacyEntriesInPlace() async throws {
        let (controller, root) = try fixture(legacyJSON: #"""
        {"custom_words":[{"word":"signature","replacement":"Best regards"},{"word":"my email","replacement":"person@example.org"}]}
        """#)
        defer { try? FileManager.default.removeItem(at: root) }
        controller.publishConfig()
        _ = NSApplication.shared
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(attribute)
        NSApp.accessibilitySetValue(true, forAttribute: attribute)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: attribute) }
        let panel = FeedbackCapturePillTests.HiddenPanel(contentRect: NSRect(x: 0, y: 0, width: 540, height: 560),
                                                        styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: DictionaryView(appState: controller.appState, controller: controller))
        panel.contentView = host
        defer { panel.contentView = nil; panel.close() }
        let inspector = FeedbackCapturePillTests()
        for (trigger, expansion, action) in [("signature", "Best regards", "Add to Words"), ("my email", "person@example.org", "Add to Shortcuts")] {
            func showsTrigger() -> Bool {
                inspector.accessibilityElements(host).contains { element in
                    let text = [element.accessibilityLabel(), element.accessibilityValue() as? String].compactMap { $0 }
                    return text.contains("\(trigger) expands to \(expansion)")
                }
            }
            for _ in 0..<100 where !showsTrigger() { try await Task.sleep(for: .milliseconds(10)) }
            #expect(showsTrigger(), "Expected the upgrade prompt for \(trigger)")
            let button = try #require(inspector.accessibilityElements(host).first { $0.accessibilityLabel() == action })
            #expect(button.accessibilityPerformPress())
        }
        let saved = makeTestConfigStore(supportDirectory: root).load()
        #expect(saved.shortcutUpgradeSuggestions.isEmpty)
        #expect(saved.customWords.contains { $0.kind == .vocabulary && $0.word == "Best regards" && $0.aliases == ["signature"] })
        #expect(saved.customWords.first { $0.word == "my email" }?.kind == .shortcut)
    }

    @Test func exportUsesCurrentConfigAndFailureReleasesTheOperation() async throws {
        let (controller, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        controller.addCustomWord(CustomWord(word: "current", replacement: "Current"))
        let expected = controller.config.customWords.map(\.word)
        let output = root.appendingPathComponent("output.json")
        let export = try #require(controller.exportDictionary(to: output))
        await export.value
        #expect(try CustomWordDictionaryCodec.decode(Data(contentsOf: output)).map(\.word) == expected)
        let failed = try #require(controller.importDictionary(from: root.appendingPathComponent("missing.json")))
        await failed.value
        #expect(controller.appState.dictionaryFileOperation == nil)
        #expect(controller.appState.dictionaryFileMessage?.contains("Could not import") == true)
        #expect(controller.config.customWords.map(\.word) == expected)
    }
}
