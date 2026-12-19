import AppKit
import Foundation
import MuesliCore
import SQLite3
import Testing
import TelemetryDeck
@testable import MuesliNativeApp

@Suite("App-specific dictation formatting")
struct DictationAppFormattingTests {
    @Test("Formatting has exact, repeatable semantics", arguments: [
        ("Hey Sam.", "hey sam"), ("Are you coming?", "are you coming?"),
        ("Great!", "great!"), ("Wait...", "wait..."), ("Wait…", "wait…"),
        ("Hello.\n", "hello\n"), ("One. Two.", "one. two"),
        ("Hello.  ", "hello  "), ("\"Hello.\"", "\"hello.\""), ("(Hello.)", "(hello.)"),
        ("İSTANBUL.", "i\u{307}stanbul"),
        ("API URL: https://EXAMPLE.com/Path.", "api url: https://example.com/path"),
        ("ÉTÉ. Привет. 你好。", "été. привет. 你好。"), ("", ""), (".", "."),
    ])
    func formatting(pair: (String, String)) {
        let result = DictationAppFormatting.lowercaseChat.apply(to: pair.0)
        #expect(result == pair.1)
        #expect(DictationAppFormatting.lowercaseChat.apply(to: result) == result)
        #expect(DictationAppFormatting.unchanged.apply(to: pair.0) == pair.0)
    }

    @Test("Default formatting leaves live dictation unbuffered")
    func defaultFormattingDoesNotBufferStreaming() {
        let rules = DictationAppFormattingRule.activeRules(AppConfig().dictationAppFormattingRules)
        #expect(rules.isEmpty)
        for bundleID: String? in [nil, "com.openai.codex", "com.apple.TextEdit"] {
            #expect(!DictationAppFormattingRule.shouldBufferStreaming(bundleID: bundleID, rules: rules))
            #expect(DictationAppFormattingRule.apply("Cleaned words.", bundleID: bundleID, rules: rules) == "Cleaned words.")
        }
    }

    @Test("Only an exact destination bundle matches")
    func matching() {
        let rules = [DictationAppFormattingRule(bundleID: "net.whatsapp.WhatsApp", appName: "WhatsApp", formatting: .lowercaseChat)]
        #expect(DictationAppFormattingRule.apply("Hi.", bundleID: "net.whatsapp.WhatsApp", rules: rules) == "hi")
        for id in [nil, "com.apple.mail", "net.whatsapp.WhatsApp.fake"] {
            #expect(DictationAppFormattingRule.apply("Hi.", bundleID: id, rules: rules) == "Hi.")
            #expect(!DictationAppFormattingRule.shouldBufferStreaming(bundleID: id, rules: rules))
        }
        #expect(DictationAppFormattingRule.shouldBufferStreaming(bundleID: "net.whatsapp.WhatsApp", rules: rules))
        #expect(!DictationAppFormattingRule.shouldBufferStreaming(bundleID: "unchanged", rules:
            [.init(bundleID: "unchanged", appName: "Unchanged")]))
    }

    @MainActor
    private func makePasteboard() throws -> NSPasteboard {
        // AppKit can return nil for this nonoptional Objective-C initializer
        // when the runner has no pasteboard service in its login session.
        let board: NSPasteboard? = NSPasteboard(name: .init("muesli-formatting-\(UUID())"))
        return try #require(board, "These tests require a macOS login session with a working pasteboard.")
    }

    #if DEBUG
    @MainActor
    private static let disabledTelemetry: Void = {
        // Production initializes telemetry in AppDelegate. Controller failure
        // callbacks also report diagnostics, but tests must never send analytics.
        let config = TelemetryDeck.Config(appID: "00000000-0000-0000-0000-000000000000")
        config.analyticsDisabled = true
        TelemetryDeck.initialize(config: config)
    }()

    @MainActor
    private func streamingFixture() throws -> (URL, DictationStore, ConfigStore, MuesliController, NSPasteboard) {
        let board = try makePasteboard()
        _ = Self.disabledTelemetry
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try database.migrateIfNeeded()
        let store = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.enableDictionaryCorrectionPrompts = true
        config.dictationAppFormattingRules = [.init(bundleID: "start.app", appName: "Start", formatting: .lowercaseChat)]
        if let recipientID = NSRunningApplication.current.bundleIdentifier {
            config.dictationAppFormattingRules.append(.init(bundleID: recipientID, appName: "Recipient", formatting: .lowercaseChat))
        }
        store.save(config)
        let controller = MuesliController(runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: database, configStore: store)
        try #require(board.setString("original clipboard", forType: .string))
        return (directory, database, store, controller, board)
    }

    @Test("Traditional cursor insertion waits for phrase context and matches saved text")
    @MainActor
    func traditionalStreamingCursor() throws {
        let (directory, database, _, controller, board) = try streamingFixture()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        controller.updateConfig { $0.nemotron35Language = "zh-TW" }
        var typed = ""
        controller.dictationOutputTestHooks = .init(pasteboard: board, typeText: { typed += $0 })
        let id = controller.startStreamingFormattingForTesting(bundleID: nil)
        controller.receiveStreamingFormattingForTesting("头", sessionID: id)
        #expect(typed.isEmpty)
        controller.receiveStreamingFormattingForTesting("头发。", sessionID: id)
        #expect(typed == "頭髮。")
        controller.finishStreamingFormattingForTesting("头发。发展", sessionID: id)
        #expect(typed == "頭髮。發展")
        #expect(try database.recentDictations().first?.rawText == typed)
    }

    @Test("Only the starting app controls buffering, even after focus or settings change", arguments: [true, false])
    @MainActor
    func streamingRouting(buffered: Bool) async throws {
        let (directory, database, store, controller, board) = try streamingFixture()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        var typed = ""
        var pasted = ""
        var monitored: [String] = []
        controller.dictationOutputTestHooks = .init(pasteboard: board, typeText: { typed += $0 },
            dispatchPaste: { _ in pasted += board.string(forType: .string) ?? ""; return true },
            monitorCorrections: { monitored.append($0) })
        let id = controller.startStreamingFormattingForTesting(bundleID: buffered ? "start.app" : "unruled.app")
        controller.receiveStreamingFormattingForTesting("Hello", sessionID: id)
        controller.updateConfig { $0.dictationAppFormattingRules = [] }
        controller.receiveStreamingFormattingForTesting("Hello.", sessionID: id)
        #expect(typed == (buffered ? "" : "Hello."))
        let expected = buffered ? DictationAppFormattingRule.apply("Hello.",
            bundleID: NSRunningApplication.current.bundleIdentifier,
            rules: [.init(bundleID: NSRunningApplication.current.bundleIdentifier ?? "", appName: "Recipient", formatting: .lowercaseChat)]) : "Hello."
        if buffered {
            await withCheckedContinuation { continuation in
                controller.dictationOutputTestHooks?.settled = { continuation.resume() }
                controller.finishStreamingFormattingForTesting("Hello.", sessionID: id)
            }
            #expect(pasted == expected + " ")
            #expect(monitored == [expected])
        } else {
            controller.finishStreamingFormattingForTesting("Hello.", sessionID: id)
            #expect(pasted.isEmpty)
            #expect(monitored.isEmpty)
        }
        controller.receiveStreamingFormattingForTesting("Late words.", sessionID: id)
        controller.finishStreamingFormattingForTesting("Duplicate.", sessionID: id)
        let records = try database.recentDictations()
        #expect(records.count == 1)
        #expect(records.first?.rawText == expected)
        #expect(store.load().dictationAppFormattingRules.isEmpty)
        #expect(board.string(forType: .string) == "original clipboard")
    }

    @Test("Buffered failure recovers once; failed paste preserves raw history and newer clipboard", arguments: ["success", "ownership", "dispatch"])
    @MainActor
    func streamingFailure(outcome: String) async throws {
        let (directory, database, _, controller, board) = try streamingFixture()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        controller.updateConfig { $0.enableAutomaticDiagnosticIssuePrompts = true }
        var deliveries = 0
        var monitored: [String] = []
        var warnings: [String] = []
        var cards: [String] = []
        controller.dictationOutputTestHooks = .init(pasteboard: board, targetApplication: {
            if outcome == "ownership" { board.clearContents(); board.setString("new copy", forType: .string) }
            return .current
        }, typeText: { _ in Issue.record("Buffered text must not type live") },
            dispatchPaste: { _ in deliveries += 1; return outcome != "dispatch" },
            monitorCorrections: { monitored.append($0) }, warning: { warnings.append($0) },
            copiedCard: { cards.append($0) })
        let id = controller.startStreamingFormattingForTesting(bundleID: "start.app")
        controller.receiveStreamingFormattingForTesting("Partial words.", sessionID: id)
        await withCheckedContinuation { continuation in
            controller.dictationOutputTestHooks?.settled = { continuation.resume() }
            controller.finishStreamingFormattingForTesting("", sessionID: id, failure: true)
            // Stop completion, repeated failure and late partial must not recover twice.
            controller.finishStreamingFormattingForTesting("Duplicate.", sessionID: id)
            controller.finishStreamingFormattingForTesting("", sessionID: id, failure: true)
            controller.receiveStreamingFormattingForTesting("Late partial.", sessionID: id)
        }
        let records = try database.recentDictations()
        #expect(records.count == 1)
        let formatted = NSRunningApplication.current.bundleIdentifier == nil ? "Partial words." : "partial words"
        if outcome == "success" {
            #expect(records.first?.rawText == formatted)
            #expect(monitored == [formatted])
            #expect(warnings == ["Streaming stopped early. Partial dictation recovered."])
            #expect(cards.isEmpty)
        } else {
            #expect(records.first?.rawText == "Partial words.")
            #expect(records.first?.targetAppBundleID == nil)
            #expect(monitored.isEmpty)
            if outcome == "ownership" {
                // A newer copy owns the clipboard: the words are only in History.
                #expect(warnings == ["Dictation wasn't pasted. Find it in History."])
                #expect(cards.isEmpty)
            } else {
                #expect(warnings.isEmpty)
                #expect(cards == [formatted])
            }
        }
        #expect(deliveries == (outcome == "ownership" ? 0 : 1))
        #expect(controller.appState.pendingDiagnosticIncident == nil)
        let clipboard = switch outcome {
        case "ownership": "new copy"
        case "dispatch": formatted + " "
        default: "original clipboard"
        }
        #expect(board.string(forType: .string) == clipboard)
    }

    @Test("Empty streaming recovery owns the save and only alerts its originating session", arguments: [false, true])
    @MainActor
    func emptyStreamingRecordingRecovery(newerDictation: Bool) async throws {
        let (directory, database, _, controller, board) = try streamingFixture()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("stream.wav")
        let wav = WavWriter.header(dataSize: 64) + Data(repeating: 0, count: 64)
        try wav.write(to: url)
        var alerts: [String] = []
        controller.dictationOutputTestHooks = .init(pasteboard: board, presentedAlert: { alerts.append($0) })
        let id = controller.startStreamingFormattingForTesting(bundleID: "start.app")
        controller.finishStreamingFormattingForTesting("REDACTED", sessionID: id, stoppedWAV: url)
        #expect(controller.appState.activeAudioImportCount == 1)
        #expect(controller.clearDictationHistory() == nil)
        #expect(alerts == ["Dictation is in progress"])
        alerts.removeAll()
        if newerDictation {
            let newer = controller.startStreamingFormattingForTesting(bundleID: "new.app")
            controller.finishStreamingFormattingForTesting("", sessionID: newer)
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while controller.appState.activeAudioImportCount > 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let recovery = try #require(controller.appState.failedDictations.first)
        #expect(try Data(contentsOf: controller.failedDictationAudioURL(recovery)) == wav)
        #expect(alerts == (newerDictation ? [] : ["dictation recovery"]))
        let clear = try #require(controller.clearDictationHistory())
        await clear.value
        #expect(controller.appState.failedDictations.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: controller.failedDictationAudioURL(recovery).path))
        #expect(try database.recentDictations().isEmpty)
    }

    @Test("Enabling cleanup without a downloaded local model shows only the setup prompt and no stacked error alert")
    @MainActor
    func enablingCleanupWithoutLocalModelShowsSingleSetupPrompt() async throws {
        let (directory, _, _, controller, board) = try streamingFixture()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        var alerts: [String] = []
        controller.dictationOutputTestHooks = .init(pasteboard: board, presentedAlert: { alerts.append($0) })
        controller.updateConfig {
            $0.postProcessorBackend = TranscriptCleanupBackendOption.gemma4LiteRT.backend
            $0.enablePostProcessor = false
        }
        #expect(controller.selectedPostProcessorBackend == .gemma4LiteRT)
        controller.onDeviceCleanupResolverForTesting = { _, _ in nil }

        let didApply = await controller.applySettingFromUI(
            "transcript_cleanup",
            value: "on",
            errorTitle: "Cleanup could not be changed"
        )

        #expect(!didApply)
        #expect(!controller.config.enablePostProcessor)
        #expect(alerts == ["local model setup"])
    }

    @Test("Enabling cleanup switches from missing Gemma backend to a downloaded local model without prompting")
    @MainActor
    func enablingCleanupFallsBackToDownloadedLocalModelWithoutPrompt() async throws {
        let (directory, _, _, controller, board) = try streamingFixture()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        var alerts: [String] = []
        controller.dictationOutputTestHooks = .init(pasteboard: board, presentedAlert: { alerts.append($0) })
        controller.updateConfig {
            $0.postProcessorBackend = TranscriptCleanupBackendOption.gemma4LiteRT.backend
            $0.enablePostProcessor = false
        }
        #expect(controller.selectedPostProcessorBackend == .gemma4LiteRT)
        let fallbackOption = PostProcessorOption.defaultOption
        controller.onDeviceCleanupResolverForTesting = { _, _ in .local(fallbackOption) }

        let didApply = await controller.applySettingFromUI(
            "transcript_cleanup",
            value: "on",
            errorTitle: "Cleanup could not be changed"
        )

        #expect(didApply)
        #expect(controller.config.enablePostProcessor)
        #expect(controller.config.postProcessorBackend == TranscriptCleanupBackendOption.local.backend)
        #expect(controller.config.activePostProcessorId == fallbackOption.id)
        #expect(alerts.isEmpty)
    }

    @Test("Deferred alert presentation cancels stale warnings and reports missing sheet hosts")
    @MainActor
    func deferredAlertPresentationHandlesCancellationAndMissingHost() {
        var attached: [String] = []
        var failures = 0

        let cancelled = DeferredAlertPresentation.complete(
            shouldPresent: { false },
            resolveWindow: { "dashboard" },
            attach: { attached.append($0) },
            onFailure: { failures += 1 }
        )
        #expect(cancelled == .cancelled)
        #expect(attached.isEmpty)
        #expect(failures == 0)

        let failed = DeferredAlertPresentation.complete(
            shouldPresent: { true },
            resolveWindow: { () -> String? in nil },
            attach: { attached.append($0) },
            onFailure: { failures += 1 }
        )
        #expect(failed == .failed)
        #expect(attached.isEmpty)
        #expect(failures == 1)

        let shown = DeferredAlertPresentation.complete(
            shouldPresent: { true },
            resolveWindow: { "dashboard" },
            attach: { attached.append($0) },
            onFailure: { failures += 1 }
        )
        #expect(shown == .attached)
        #expect(attached == ["dashboard"])
        #expect(failures == 1)
    }

    @Test("Chinese and Japanese stream before stop including a trailing partial word", arguments: ["你好世界。", "こんにちは、"])
    @MainActor
    func streamingWithoutSpaces(sentence: String) throws {
        let (directory, _, _, controller, board) = try streamingFixture()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        var typed = ""
        controller.dictationOutputTestHooks = .init(pasteboard: board, targetApplication: { nil },
            typeText: { typed += $0 }, dispatchPaste: { _ in false }, warning: { _ in })
        let id = controller.startStreamingFormattingForTesting(bundleID: nil)
        controller.receiveStreamingFormattingForTesting(sentence + "REDAC", sessionID: id)
        #expect(typed == sentence)
    }

    @Test("Long WAV follows the finished paste to its original history row")
    @MainActor
    func retainedAudioAfterClipboardSettles() async throws {
        let (directory, database, _, controller, board) = try streamingFixture()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        try await controller.applySetting("retain_long_dictation_audio", value: "on")
        try await controller.applySetting("dictation_audio_threshold_minutes", value: "7")
        #expect(controller.appState.config.dictationAudioThresholdMinutes == 7)
        try await controller.applySetting("dictation_audio_threshold_minutes", value: "1")
        let url = directory.appendingPathComponent("long.wav")
        let samples = Data(repeating: 0, count: 61 * 16_000 * 2)
        let wav = WavWriter.header(dataSize: UInt32(samples.count)) + samples
        try wav.write(to: url)
        controller.dictationOutputTestHooks = .init(pasteboard: board, targetApplication: { nil },
            typeText: { _ in }, dispatchPaste: { _ in true }, warning: { _ in })
        await withCheckedContinuation { continuation in
            controller.dictationOutputTestHooks?.settled = { continuation.resume() }
            controller.finishStandardFormattingForTesting("Long recording.", duration: 61,
                recording: DictationRecordingFile(stoppedWAV: url))
        }
        let id = try #require(database.recentDictations().first?.id)
        let deadline = ContinuousClock.now + .seconds(5)
        while FileManager.default.fileExists(atPath: url.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(try database.dictationAudio(id: id) == wav)
        #expect(try database.dictation(id: id)?.waveformPreview == nil)
        _ = try await controller.dictationWaveform(id: id)
        #expect(try database.dictation(id: id)?.waveformPreview != nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Retranscribe a retained WAV with another installed model",
          .enabled(if: ProcessInfo.processInfo.environment["MUESLI_RETAINED_AUDIO_FIXTURE"] != nil))
    @MainActor
    func retranscribeRetainedAudioWithLocalModel() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["MUESLI_RETAINED_AUDIO_FIXTURE"])
        let (directory, database, _, controller, board) = try streamingFixture()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        let audio = try Data(contentsOf: URL(fileURLWithPath: path))
        let original = "Original synthetic transcript."
        let id = try database.insertDictation(text: original, durationSeconds: 65, startedAt: Date(), endedAt: Date())
        try database.saveDictationAudio(audio, id: id)
        let recording = try #require(try database.dictation(id: id))
        let defaultBackend = controller.selectedBackend
        let backend: BackendOption
        if ProcessInfo.processInfo.environment["MUESLI_RETAINED_AUDIO_QWEN"] == "1" {
            backend = .qwen3Asr
        } else {
            backend = try #require([BackendOption.parakeetUnified, .parakeetMultilingual].first { $0 != defaultBackend && $0.isDownloaded })
        }
        controller.updateConfig { $0.enablePostProcessor = false }
        controller.retranscribeDictation(recording, with: backend)
        #expect(controller.appState.retranscribingHistoryID == id)
        let deadline = ContinuousClock.now + .seconds(120)
        while controller.appState.retranscribingHistoryID != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(controller.appState.retranscribingHistoryID == nil)
        let updated = try #require(try database.dictation(id: id))
        #expect(!updated.rawText.isEmpty && updated.rawText != original)
        if backend == .qwen3Asr {
            #expect(updated.rawText.localizedCaseInsensitiveContains("lighthouse"))
            #expect(updated.rawText.localizedCaseInsensitiveContains("apples"))
        }
        #expect(controller.selectedBackend == defaultBackend)
        #expect(try database.dictationAudio(id: id) == audio)
        #expect(try database.recentDictations().count == 1)
    }

    @Test("Privacy keeps paste functional without saving history or monitoring corrections", arguments: [true, false])
    @MainActor
    func privatePasteCompletion(delivered: Bool) async throws {
        let (directory, database, _, controller, board) = try streamingFixture()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        var warnings: [String] = []
        var cards: [String] = []
        var pastes = 0
        controller.dictationOutputTestHooks = .init(pasteboard: board, targetApplication: { nil },
            typeText: { _ in Issue.record("Unexpected live typing") },
            dispatchPaste: { _ in pastes += 1; return delivered },
            warning: { warnings.append($0) }, copiedCard: { cards.append($0) })
        controller.dictationOutputTestHooks?.monitorCorrections = { _ in Issue.record("Private content entered correction monitoring") }
        let privacy = ContentPrivacy(enabled: true).capture()
        await ContentPrivacy.$session.withValue(privacy) {
            await withCheckedContinuation { continuation in
                controller.dictationOutputTestHooks?.settled = { continuation.resume() }
                controller.finishStandardFormattingForTesting("Synthetic private dictation.")
            }
        }
        #expect(pastes == 1)
        #expect(try database.recentDictations().isEmpty)
        // A refused private paste stays on the clipboard; the card hides history.
        #expect(warnings.isEmpty)
        #expect(cards == (delivered ? [] : ["Synthetic private dictation."]))
        #expect(board.string(forType: .string) == (delivered ? "original clipboard" : "Synthetic private dictation. "))
    }

    @Test("History recovery messages reflect actual persistence for every paste completion path",
          arguments: ["standard", "buffered", "recovered"],
          ["saved/pasted", "saved/rejected", "openFailure/pasted", "openFailure/rejected", "writeFailure/pasted", "writeFailure/rejected"])
    @MainActor
    func historyRecoveryMessage(path: String, outcome: String) async throws {
        let (directory, database, _, controller, board) = try streamingFixture()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        let didPersist = outcome.hasPrefix("saved/")
        let didPaste = outcome.hasSuffix("/pasted")
        let databaseURL = database.resolvedDatabaseURL
        if outcome.hasPrefix("openFailure/") {
            // This is a disposable synthetic database with no long-lived connection.
            // A directory at the database path forces SQLite open to fail.
            try FileManager.default.removeItem(at: databaseURL)
            try FileManager.default.createDirectory(at: databaseURL, withIntermediateDirectories: false)
        } else if outcome.hasPrefix("writeFailure/") {
            // Keep reads available while rejecting the real store API's insert.
            var db: OpaquePointer?
            try #require(sqlite3_open(databaseURL.path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            try #require(sqlite3_exec(db,
                "CREATE TRIGGER reject_dictation BEFORE INSERT ON dictations BEGIN SELECT RAISE(ABORT, 'synthetic write failure'); END",
                nil, nil, nil) == SQLITE_OK)
        }
        var warnings: [String] = []
        var cards: [String] = []
        var pasteAttempts = 0
        var settlements = 0
        controller.dictationOutputTestHooks = .init(pasteboard: board, targetApplication: { nil },
            typeText: { _ in Issue.record("Buffered text must not type live") },
            dispatchPaste: { _ in pasteAttempts += 1; return didPaste },
            warning: { warnings.append($0) }, copiedCard: { cards.append($0) })
        await withCheckedContinuation { continuation in
            controller.dictationOutputTestHooks?.settled = { settlements += 1; continuation.resume() }
            if path == "standard" {
                controller.finishStandardFormattingForTesting("History fixture.")
            } else {
                let id = controller.startStreamingFormattingForTesting(bundleID: "start.app")
                controller.receiveStreamingFormattingForTesting("History fixture.", sessionID: id)
                controller.finishStreamingFormattingForTesting("History fixture.", sessionID: id,
                    failure: path == "recovered")
            }
        }
        if !didPersist {
            // A refused paste keeps the words on the clipboard: they were copied, not lost.
            #expect(warnings == [didPaste
                ? "Dictation was pasted, but could not be saved to History."
                : "Dictation was copied, but could not be saved to History."])
        } else if !didPaste {
            // The words stayed on the clipboard: the card replaces "Find it in History".
            #expect(warnings.isEmpty)
        } else {
            #expect(warnings == (path == "recovered" ? ["Streaming stopped early. Partial dictation recovered."] : []))
        }
        #expect(cards == (didPersist && !didPaste ? ["History fixture."] : []))
        if !outcome.hasPrefix("openFailure/") {
            let records = try database.recentDictations()
            #expect(records.count == (didPersist ? 1 : 0))
            if didPersist { #expect(records.first?.rawText == "History fixture.") }
        }
        #expect(pasteAttempts == 1)
        #expect(settlements == 1)
        #expect(board.string(forType: .string) == (didPaste ? "original clipboard" : "History fixture. "))
    }

    @Test("No text box copies the words instead of pasting into nothing")
    @MainActor
    func noTextBoxCopiesInsteadOfPasting() async throws {
        let (directory, database, _, controller, board) = try streamingFixture()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        var pastes = 0
        var cards: [String] = []
        var warnings: [String] = []
        controller.dictationOutputTestHooks = .init(pasteboard: board, targetApplication: { nil },
            typeText: { _ in Issue.record("Unexpected live typing") },
            dispatchPaste: { _ in pastes += 1; return true },
            monitorCorrections: { _ in Issue.record("Copied text was never delivered to a field") },
            warning: { warnings.append($0) })
        controller.dictationOutputTestHooks?.pasteTarget = { .notText }
        controller.dictationOutputTestHooks?.copiedCard = { cards.append($0) }
        await withCheckedContinuation { continuation in
            controller.dictationOutputTestHooks?.settled = { continuation.resume() }
            controller.finishStandardFormattingForTesting("Copied without a text box.")
        }
        #expect(pastes == 0)
        #expect(board.string(forType: .string) == "Copied without a text box.")
        #expect(cards == ["Copied without a text box."])
        #expect(warnings.isEmpty)
        let record = try #require(database.recentDictations().first)
        #expect(record.rawText == "Copied without a text box.")
        #expect(record.targetAppBundleID == nil)
        // Nothing restores the old clipboard after the usual paste window.
        try await Task.sleep(for: .milliseconds(700))
        #expect(board.string(forType: .string) == "Copied without a text box.")
    }

    /// Review finding: with nowhere to paste and History failing, the words sat on
    /// the clipboard while the warning said they were not pasted.
    @Test("No text box and a failed History save says the words were copied")
    @MainActor
    func noTextBoxWithHistoryFailureSaysCopied() async throws {
        let (directory, database, _, controller, board) = try streamingFixture()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        // This is a disposable synthetic database: a directory at its path fails every open.
        try FileManager.default.removeItem(at: database.resolvedDatabaseURL)
        try FileManager.default.createDirectory(at: database.resolvedDatabaseURL, withIntermediateDirectories: false)
        var cards: [String] = []
        var warnings: [String] = []
        controller.dictationOutputTestHooks = .init(pasteboard: board, targetApplication: { nil },
            typeText: { _ in Issue.record("Unexpected live typing") },
            dispatchPaste: { _ in Issue.record("Nothing to paste into"); return true },
            warning: { warnings.append($0) })
        controller.dictationOutputTestHooks?.pasteTarget = { .notText }
        controller.dictationOutputTestHooks?.copiedCard = { cards.append($0) }
        await withCheckedContinuation { continuation in
            controller.dictationOutputTestHooks?.settled = { continuation.resume() }
            controller.finishStandardFormattingForTesting("Copied, not saved.")
        }
        #expect(board.string(forType: .string) == "Copied, not saved.")
        #expect(warnings == ["Dictation was copied, but could not be saved to History."])
        #expect(cards.isEmpty, "The card's recent list would hide the History failure")
    }

    @Test("A blocked paste keeps the words on the clipboard and shows the Copied card")
    @MainActor
    func blockedPasteKeepsTextOnClipboard() async throws {
        let (directory, database, _, controller, board) = try streamingFixture()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        var pastes = 0
        var cards: [String] = []
        var warnings: [String] = []
        controller.dictationOutputTestHooks = .init(pasteboard: board, targetApplication: { nil },
            typeText: { _ in Issue.record("Unexpected live typing") },
            dispatchPaste: { _ in pastes += 1; return false },
            warning: { warnings.append($0) })
        controller.dictationOutputTestHooks?.pasteTarget = { .text }
        controller.dictationOutputTestHooks?.copiedCard = { cards.append($0) }
        await withCheckedContinuation { continuation in
            controller.dictationOutputTestHooks?.settled = { continuation.resume() }
            controller.finishStandardFormattingForTesting("Blocked paste.")
        }
        #expect(pastes == 1)
        // The staged paste, sentence space included, stays for a manual Cmd+V.
        #expect(board.string(forType: .string) == "Blocked paste. ")
        #expect(cards == ["Blocked paste."])
        #expect(!warnings.contains("Dictation wasn't pasted. Find it in History."))
        #expect(warnings.isEmpty)
        let record = try #require(database.recentDictations().first)
        #expect(record.rawText == "Blocked paste.")
        #expect(record.targetAppBundleID == nil)
    }

    /// Review focus: terminals and canvases whose focused element is not a
    /// standard text role still receive the paste, then the clipboard returns.
    @Test("An ambiguous paste target pastes and restores the clipboard as before")
    @MainActor
    func unknownTargetPastesAsToday() async throws {
        let (directory, _, _, controller, board) = try streamingFixture()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        var delivered: [String] = []
        var cards: [String] = []
        var warnings: [String] = []
        controller.dictationOutputTestHooks = .init(pasteboard: board, targetApplication: { nil },
            typeText: { _ in Issue.record("Unexpected live typing") },
            dispatchPaste: { _ in delivered.append(board.string(forType: .string) ?? ""); return true },
            warning: { warnings.append($0) })
        controller.dictationOutputTestHooks?.pasteTarget = { .unknown }
        controller.dictationOutputTestHooks?.copiedCard = { cards.append($0) }
        await withCheckedContinuation { continuation in
            controller.dictationOutputTestHooks?.settled = { continuation.resume() }
            controller.finishStandardFormattingForTesting("Terminal words.")
        }
        #expect(delivered == ["Terminal words. "])
        #expect(cards.isEmpty)
        #expect(warnings.isEmpty)
        #expect(board.string(forType: .string) == "original clipboard")
    }

    @Test("Buffered stop retains the spoken unlock and an unruled recipient's original text")
    @MainActor
    func bufferedUnlock() async throws {
        let (directory, database, store, controller, board) = try streamingFixture()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        var pasted = ""
        controller.dictationOutputTestHooks = .init(pasteboard: board, targetApplication: { nil },
            dispatchPaste: { _ in pasted = board.string(forType: .string) ?? ""; return true })
        let phrase = "I solemnly swear that I am up to no good."
        let id = controller.startStreamingFormattingForTesting(bundleID: "start.app")
        controller.receiveStreamingFormattingForTesting(phrase, sessionID: id)
        await withCheckedContinuation { continuation in
            controller.dictationOutputTestHooks?.settled = { continuation.resume() }
            controller.finishStreamingFormattingForTesting(phrase, sessionID: id)
        }
        #expect(store.load().maraudersMapUnlocked)
        #expect(pasted == phrase + " ")
        #expect(try database.recentDictations().first?.rawText == phrase)
    }

    @Test("Voice notes use history or an ephemeral preview without inserting text", arguments: [true, false])
    @MainActor
    func streamingVoiceNote(privateMode: Bool) throws {
        let (directory, database, _, controller, board) = try streamingFixture()
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        controller.dictationOutputTestHooks = .init(pasteboard: board,
            typeText: { _ in Issue.record("Voice note typed") },
            dispatchPaste: { _ in Issue.record("Voice note pasted"); return false })
        var temporaryText: String?
        controller.dictationOutputTestHooks?.temporaryVoiceNote = { temporaryText = $0 }
        let session = privateMode ? ContentPrivacy(enabled: true).capture() : ContentPrivacy.shared.capture()
        let id = ContentPrivacy.$session.withValue(session) {
            controller.startStreamingFormattingForTesting(bundleID: "start.app", voiceNote: true)
        }
        controller.receiveStreamingFormattingForTesting("Voice note.", sessionID: id)
        controller.finishStreamingFormattingForTesting("Voice note.", sessionID: id)
        #expect(temporaryText == (privateMode ? "Voice note." : nil))
        #expect(try database.recentDictations().first?.rawText == (privateMode ? nil : "Voice note."))
        #expect(board.string(forType: .string) == "original clipboard")
    }
    #endif

    @Test("Old configs preserve output; rules and setup dismissal round trip")
    func persistence() throws {
        let old = try JSONDecoder().decode(AppConfig.self, from: Data("{}".utf8))
        #expect(old.dictationAppFormattingRules.isEmpty)
        #expect(old.dictationFormattingTemplates.isEmpty)
        #expect(!old.dictationFormattingSetupDismissed)
        var config = old
        config.dictationAppFormattingRules = [.init(bundleID: "test.app", appName: "Test", formatting: .lowercaseChat)]
        config.dictationFormattingTemplates = [.init(id: "saved_test", name: "My chat style", formatting: .lowercaseChat)]
        config.dictationAppFormattingRules[0].templateID = "saved_test"
        config.dictationFormattingSetupDismissed = true
        let restored = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
        #expect(restored.dictationAppFormattingRules == config.dictationAppFormattingRules)
        #expect(restored.dictationFormattingTemplates == config.dictationFormattingTemplates)
        #expect(restored.dictationFormattingSetupDismissed)
        #expect(DictationAppFormattingRule.activeRules([.init(bundleID: "other", appName: "Other")]).isEmpty)
    }

    @Test("Malformed and unsupported entries do not erase neighboring rules or templates")
    func partiallyInvalidConfig() throws {
        let json = #"""
        {
          "dictation_app_formatting_rules": [
            {"bundleID":"first.app","appName":"First","formatting":{"letterCase":"lowercase"}},
            {"bundleID":"unknown.app","appName":"Unknown","formatting":{"letterCase":"future_case"}},
            null, 7, {"appName":"Missing identity"},
            {"bundleID":"last.app","appName":"Last","formatting":{"finalPeriod":"remove"}}
          ],
          "dictation_formatting_templates": [
            {"id":"first","name":"First","formatting":{"letterCase":"lowercase"}},
            {"id":"unknown","name":"Unknown","formatting":{"finalPeriod":"future_period"}},
            false, [], {"id":3,"name":"Wrong identity type"},
            {"id":"last","name":"Last","formatting":{"finalPeriod":"remove"}}
          ]
        }
        """#
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(config.dictationAppFormattingRules.map(\.bundleID) == ["first.app", "last.app"])
        #expect(config.dictationFormattingTemplates.map(\.id) == ["first", "last"])
        #expect(config.dictationAppFormattingRules.map(\.formatting) == [
            .init(letterCase: .lowercase), .init(finalPeriod: .remove)
        ])
        let saved = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
        #expect(saved.dictationAppFormattingRules == config.dictationAppFormattingRules)
        #expect(saved.dictationFormattingTemplates == config.dictationFormattingTemplates)
    }

    @Test("Missing formatting objects and fields preserve text", arguments: ["", #","formatting":{}"#, #","formatting":null"#])
    func missingFormattingDefaults(fragment: String) throws {
        let rule = try JSONDecoder().decode(DictationAppFormattingRule.self,
            from: Data((#"{"bundleID":"legacy.app","appName":"Legacy""# + fragment + "}").utf8))
        let template = try JSONDecoder().decode(DictationFormattingTemplate.self,
            from: Data((#"{"id":"legacy","name":"Legacy""# + fragment + "}").utf8))
        #expect(rule.formatting.apply(to: "Keep Me.") == "Keep Me.")
        #expect(template.formatting == .unchanged)
    }

    @Test("Existing app rules resolve to built-in templates without changing their output")
    func legacyTemplates() throws {
        let rule = try JSONDecoder().decode(DictationAppFormattingRule.self, from:
            Data(#"{"bundleID":"old.app","appName":"Old","formatting":{"letterCase":"lowercase","finalPeriod":"remove"}}"#.utf8))
        #expect(rule.templateID == nil)
        #expect(DictationFormattingTemplate.selected(for: rule, saved: [])?.id == "lowercase_chat")
        let retired = DictationAppFormattingRule(bundleID: "old.app", appName: "Old",
            formatting: .init(letterCase: .lowercase), templateID: "lowercase")
        #expect(DictationFormattingTemplate.selected(for: retired, saved: []) == nil)
        #expect(retired.formatting.apply(to: "Hello.") == "hello.")
        for template in DictationFormattingTemplate.builtIns {
            let rule = DictationAppFormattingRule(bundleID: "test", appName: "Test", formatting: template.formatting)
            #expect(DictationFormattingTemplate.selected(for: rule, saved: [])?.id == template.id)
        }
    }

    @Test("Named templates can be reused without coupling app rules")
    @MainActor
    func reusableTemplates() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try database.migrateIfNeeded()
        let store = makeTestConfigStore(supportDirectory: directory)
        var initial = AppConfig()
        let source = DictationAppFormattingRule(bundleID: "one.app", appName: "One", formatting: .lowercaseChat)
        initial.dictationAppFormattingRules = [source, .init(bundleID: "two.app", appName: "Two")]
        store.save(initial)
        let controller = MuesliController(runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: database, configStore: store)

        try await controller.saveDictationFormattingTemplate(name: "  My messages  ", from: source)
        let template = try #require(store.load().dictationFormattingTemplates.first)
        #expect(template.name == "My messages")
        #expect(store.load().dictationAppFormattingRules.first?.templateID == template.id)
        let definition = try #require(controller.settingsDefinitions().first { $0.id == "dictation_format_preset_two.app" })
        #expect(definition.publicDiscovery?.id == "dictation_app_formatting")
        try await controller.applySetting(definition.id, value: template.id)
        #expect(store.load().dictationAppFormattingRules.last?.formatting == .lowercaseChat)
        #expect(store.load().dictationAppFormattingRules.last?.templateID == template.id)

        await #expect(throws: (any Error).self) { try await controller.saveDictationFormattingTemplate(name: "MY MESSAGES", from: source) }
        await #expect(throws: (any Error).self) { try await controller.saveDictationFormattingTemplate(name: "Casual", from: source) }
        await #expect(throws: (any Error).self) { try await controller.saveDictationFormattingTemplate(name: " ", from: source) }

        try await controller.applySetting("dictation_format_case_one.app", value: "unchanged")
        #expect(store.load().dictationAppFormattingRules.first?.templateID == nil)
        #expect(store.load().dictationAppFormattingRules.last?.formatting == .lowercaseChat)
        #expect(store.load().dictationFormattingTemplates.first?.formatting == .lowercaseChat)
        await #expect(throws: (any Error).self) { try await controller.saveDictationFormattingTemplate(name: "Stale snapshot", from: source) }

        controller.removeDictationFormattingTemplate(id: template.id)
        #expect(store.load().dictationFormattingTemplates.isEmpty)
        #expect(store.load().dictationAppFormattingRules.last?.templateID == nil)
        #expect(store.load().dictationAppFormattingRules.last?.formatting == .lowercaseChat)
        #expect(definition.availability(template.id) != nil)
    }

    @Test("Suggestions rank real app usage and exclude configured or unattributed rows")
    func suggestions() {
        let usage: [InsightsUsage] = [
            .init(id: "unknown", name: "Unknown", sessions: 100, words: 500),
            .init(id: "bundle:net.whatsapp.WhatsApp", name: "WhatsApp", sessions: 3, words: 50),
            .init(id: "bundle:com.apple.mail", name: "Mail", sessions: 9, words: 500),
            .init(id: "name:slack", name: "Slack", sessions: 20, words: 500),
            .init(id: "bundle:", name: "Empty", sessions: 15, words: 500),
        ]
        let ranked = DictationFormattingSuggestion.ranked(usage: usage, excluding: [])
        #expect(ranked.map(\.appName) == ["Mail", "WhatsApp"])
        #expect(!ranked[0].suggestsLowercaseChat)
        #expect(ranked[1].suggestsLowercaseChat)
        #expect(DictationFormattingSuggestion.ranked(usage: usage,
            excluding: [.init(bundleID: "com.apple.mail", appName: "Mail")]).count == 1)
        #expect(DictationFormattingSuggestion.ranked(usage: usage, excluding: [],
            dismissed: ["com.apple.mail"]).map(\.bundleID) == ["net.whatsapp.WhatsApp"])
    }

    @MainActor @Test("Dismissed app suggestions stay hidden after relaunch without changing other preferences")
    func dismissedSuggestionsPersist() throws {
        let suite = "muesli.formatting-suggestions.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("unchanged", forKey: "unrelated")
        let preferences = DictationFormattingSuggestionPreferences(defaults: defaults)
        preferences.dismiss("com.example.one")
        preferences.dismiss("com.example.one")
        let reopened = DictationFormattingSuggestionPreferences(defaults: try #require(UserDefaults(suiteName: suite)))
        #expect(reopened.dismissed == ["com.example.one"])
        #expect(defaults.string(forKey: "unrelated") == "unchanged")
        let usage: [InsightsUsage] = [
            .init(id: "bundle:com.example.one", name: "One", sessions: 10, words: 100),
            .init(id: "bundle:com.example.two", name: "Two", sessions: 2, words: 20)
        ]
        #expect(DictationFormattingSuggestion.ranked(usage: usage, excluding: [],
            dismissed: reopened.dismissed).map(\.appName) == ["Two"])
    }

    @Test("Output formatting uses the dispatch target and preserves clipboard restoration")
    @MainActor
    func pasteIntegration() async throws {
        let board = try makePasteboard()
        defer { board.releaseGlobally() }
        board.setString("previous clipboard", forType: .string)
        var delivered = ""
        var prepared = ""
        var targetRead = false
        var preparationCount = 0
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            PasteController.paste(text: "Hey Sam.", appendDictationSentenceSpace: true,
                prepareTextForTarget: { text, target in
                    #expect(targetRead)
                    #expect(target?.processIdentifier == NSRunningApplication.current.processIdentifier)
                    preparationCount += 1
                    return DictationAppFormatting.lowercaseChat.apply(to: text)
                }, onTextPrepared: { prepared = $0 }, pasteboard: board,
                targetApplicationProvider: { targetRead = true; return .current },
                simulatePasteAction: { _ in delivered = board.string(forType: .string) ?? ""; return true },
                onClipboardSettled: { continuation.resume() })
        }
        #expect(delivered == "hey sam ")
        #expect(prepared == "hey sam")
        #expect(preparationCount == 1)
        #expect(board.string(forType: .string) == "previous clipboard")
    }

    @Test("Formatting never overwrites a newer clipboard owner")
    @MainActor
    func clipboardOwnership() async throws {
        let board = try makePasteboard()
        defer { board.releaseGlobally() }
        var formatted = false
        var dispatched = false
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            PasteController.paste(text: "Hi.", prepareTextForTarget: { text, _ in formatted = true; return text.lowercased() },
                pasteboard: board,
                targetApplicationProvider: { board.clearContents(); board.setString("new owner", forType: .string); return nil },
                simulatePasteAction: { _ in dispatched = true; return true },
                onClipboardSettled: { continuation.resume() })
        }
        #expect(!formatted)
        #expect(!dispatched)
        #expect(board.string(forType: .string) == "new owner")
    }

    @Test("Canonical controls persist changes without exposing app names in discovery")
    @MainActor
    func canonicalSettings() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try database.migrateIfNeeded()
        let store = makeTestConfigStore(supportDirectory: directory)
        var initial = AppConfig()
        initial.dictationAppFormattingRules = [.init(bundleID: "private.app", appName: "Private App")]
        store.save(initial)
        let controller = MuesliController(runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: database, configStore: store)
        let definition = try #require(controller.settingsDefinitions().first { $0.id == "dictation_format_preset_private.app" })
        #expect(definition.publicDiscovery?.id == "dictation_app_formatting")
        try await controller.applySetting(definition.id, value: "lowercase_chat")
        #expect(store.load().dictationAppFormattingRules.first?.formatting == .lowercaseChat)
        #expect(!definition.choices.contains { $0.id == "lowercase" })
        try await controller.applySetting("dictation_format_period_private.app", value: "keep")
        #expect(definition.read(store.load()) == "Custom")
        #expect(store.load().dictationAppFormattingRules.first?.formatting.apply(to: "Hello.") == "hello.")
        try await controller.applySetting(definition.id, value: "unchanged")
        #expect(store.load().dictationAppFormattingRules.isEmpty)
        #expect(definition.availability("lowercase_chat") != nil)

        // The app can be customized again after resetting its rule.
        controller.addDictationFormattingApp(bundleID: "private.app", name: "Private App")
        try await controller.applySetting("dictation_format_period_private.app", value: "remove")
        #expect(store.load().dictationAppFormattingRules.first?.formatting.finalPeriod == .remove)
        try await controller.applySetting("dictation_format_period_private.app", value: "keep")
        #expect(store.load().dictationAppFormattingRules.isEmpty)
    }
}
