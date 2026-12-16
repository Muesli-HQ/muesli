import Testing
import AppKit
@testable import MuesliNativeApp

@Suite("DictionarySuggestionPromptController")
struct DictionarySuggestionPromptControllerTests {
    @Test("A fading suggestion cannot dismiss its replacement")
    @MainActor
    func replacingFadingSuggestionKeepsNextPanelOpen() async throws {
        _ = NSApplication.shared
        let controller = DictionarySuggestionPromptController()
        defer { controller.dismissWithoutNotification() }
        controller.show(suggestion: .init(observed: "musley", replacement: "muesli"),
                        anchorFrame: nil, onAdd: {}, onIgnore: {}, onDismiss: {})
        controller.dismissWithFade()
        var nextDismissed = false
        controller.show(suggestion: .init(observed: "quen", replacement: "Qwen"),
                        anchorFrame: nil, onAdd: {}, onIgnore: {}, onDismiss: { nextDismissed = true })
        try await Task.sleep(for: .milliseconds(400))
        #expect(controller.isShowing)
        #expect(!nextDismissed)
    }

    @Test("Auto-dismiss decision is made when timer fires")
    @MainActor
    func autoDismissDecisionIsMadeWhenTimerFires() {
        #expect(DictionarySuggestionPromptController.shouldAutoDismissFromTimer(isPausedWhenTimerFires: false))
        #expect(!DictionarySuggestionPromptController.shouldAutoDismissFromTimer(isPausedWhenTimerFires: true))
    }

    @Test("Auto-dismiss completion re-checks pause state after fade")
    @MainActor
    func autoDismissCompletionRechecksPauseStateAfterFade() {
        #expect(DictionarySuggestionPromptController.shouldCompleteAutoDismissAfterFade(isPausedAtCompletion: false))
        #expect(!DictionarySuggestionPromptController.shouldCompleteAutoDismissAfterFade(isPausedAtCompletion: true))
    }
}
