import AppKit
import Foundation
import MuesliCore

@MainActor
extension MuesliController {
    /// Returns nil on success, or an error message on failure.
    func signInWithChatGPT(selectMeetingSummaryBackend shouldSelectMeetingSummaryBackend: Bool = true) async -> String? {
        do {
            try await chatGPTAuth.signIn()
            authCredentialError = nil
            if shouldSelectMeetingSummaryBackend {
                selectMeetingSummaryBackend(.chatGPT)
            }
            syncAppState()
            preloadExperimentalTranscriptionFeatures()
            return nil
        } catch {
            fputs("[muesli-native] ChatGPT sign-in failed: \(ContentPrivacy.shared.logDescription(error))\n", stderr)
            return error.localizedDescription
        }
    }

    func refreshChatGPTAuthenticationStatus() {
        chatGPTAuth.refreshCredentialStatus()
        appState.isChatGPTAuthenticated = chatGPTAuth.isAuthenticated
    }

    func signOutChatGPT() {
        do { try chatGPTAuth.signOut() } catch {
            authCredentialError = CredentialVaultError.unavailable.localizedDescription
            publishConfig()
            return
        }
        authCredentialError = nil
        if selectedMeetingSummaryBackend == .chatGPT {
            selectMeetingSummaryBackend(.openAI)
        }
        syncAppState()
    }

    /// Returns nil on success, or an error message on failure.
    func signInWithOpenRouter(
        selectMeetingSummaryBackend shouldSelectMeetingSummaryBackend: Bool = true
    ) async -> String? {
        do {
            try await openRouterAuth.signIn()
            if shouldSelectMeetingSummaryBackend {
                selectMeetingSummaryBackend(.openRouter)
            }
            syncAppState()
            return nil
        } catch {
            fputs("[muesli-native] OpenRouter sign-in failed: \(error.localizedDescription)\n", stderr)
            return error.localizedDescription
        }
    }

    /// Stores a legacy/manual OpenRouter key in the same protected credential
    /// file used by the browser sign-in flow.
    func storeManualOpenRouterAPIKey(
        _ apiKey: String,
        selectMeetingSummaryBackend shouldSelectMeetingSummaryBackend: Bool = true
    ) -> String? {
        do {
            try openRouterAuth.storeManualAPIKey(apiKey)
            if shouldSelectMeetingSummaryBackend {
                selectMeetingSummaryBackend(.openRouter)
            }
            syncAppState()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func signOutOpenRouter() -> String? {
        do {
            try openRouterAuth.signOut()
        } catch {
            syncAppState()
            return error.localizedDescription
        }

        guard !openRouterAuth.isAuthenticated else {
            syncAppState()
            return nil
        }

        clearOpenRouterTranscriptionCatalog()

        if selectedMeetingSummaryBackend == .openRouter {
            // Match ChatGPT sign-out: move summaries to the existing API-key fallback.
            selectMeetingSummaryBackend(.openAI)
        }
        if selectedPostProcessorBackend == .hosted(.openRouter) {
            // Reuse the cleanup selector so local-model availability and the
            // enabled state are normalized exactly as for a manual switch.
            selectPostProcessorBackend(.local)
        }
        if TranscriptCleanupBackendOption.resolved(config.quilBackend) == .hosted(.openRouter) {
            let fallback = Gemma4LiteRTModel.allCases.first {
                !$0.isCleanupOnly && Gemma4LiteRTModelStore.isAvailableLocally(model: $0)
            }
            updateConfig { QuillAssistantModelPolicy.applyDisconnectedProviderFallback(to: &$0, availableModel: fallback) }
            if fallback == nil {
                statusBarController?.setStatus("Quill disabled — download a local Quill model or choose another provider")
                indicator.showWarning("Quill disabled — choose or download a model", duration: 4, preferNotch: true)
            }
        }
        if selectedDictationProvider == .openRouter {
            // The active dictation already captured its provider, model, and
            // credential when recording began. Preserve that session just like
            // any other mid-dictation provider change; disconnect applies to
            // subsequent dictations only.
            //
            // Keep the selected OpenRouter model for a future reconnect, but
            // never leave future dictation pointed at an unauthenticated provider.
            updateConfig { $0.dictationProvider = DictationProvider.local.rawValue }
            prepareSelectedLocalDictationBackend()
        }
        syncAppState()
        return nil
    }

    func manageOpenRouterKey() {
        guard let url = openRouterAuth.manageKeyURL else { return }
        NSWorkspace.shared.open(url)
    }

    func loadOpenRouterModels(_ scope: OpenRouterModelCatalogScope, force: Bool = false) {
        switch scope {
        case .text:
            guard force || (
                appState.openRouterSummaryModels.isEmpty
                    && appState.openRouterSummaryCatalogState == .idle
            ) else { return }
            guard openRouterSummaryCatalogTask == nil else { return }
            appState.openRouterSummaryCatalogState = .loading
            openRouterSummaryCatalogTask = Task { [weak self] in
                guard let self else { return }
                defer { self.openRouterSummaryCatalogTask = nil }
                do {
                    let models = try await self.openRouterModelCatalogClient.load(.text)
                    self.appState.openRouterSummaryModels = models
                    self.appState.openRouterSummaryCatalogState = models.isEmpty
                        ? .failed("No free text models found")
                        : .loaded
                } catch is CancellationError {
                    self.appState.openRouterSummaryCatalogState = .idle
                } catch {
                    self.appState.openRouterSummaryCatalogState = .failed("Could not load")
                }
            }
        case .transcription:
            guard hostedDictationModelVisibility.shows(.openRouter) else {
                clearOpenRouterTranscriptionCatalog()
                return
            }
            guard force || (
                appState.openRouterTranscriptionModels.isEmpty
                    && appState.openRouterTranscriptionCatalogState == .idle
            ) else { return }
            guard openRouterTranscriptionCatalogTask == nil else { return }
            openRouterTranscriptionCatalogGeneration &+= 1
            let catalogGeneration = openRouterTranscriptionCatalogGeneration
            appState.openRouterTranscriptionCatalogState = .loading
            openRouterTranscriptionCatalogTask = Task { [weak self] in
                guard let self else { return }
                defer {
                    if self.openRouterTranscriptionCatalogGeneration == catalogGeneration {
                        self.openRouterTranscriptionCatalogTask = nil
                    }
                }
                do {
                    let models = try await self.openRouterModelCatalogClient.load(.transcription)
                    guard self.openRouterTranscriptionCatalogGeneration == catalogGeneration,
                          self.hostedDictationModelVisibility.shows(.openRouter) else { return }
                    self.appState.openRouterTranscriptionModels = models
                    self.appState.openRouterTranscriptionCatalogState = models.isEmpty
                        ? .failed("No transcription models found")
                        : .loaded
                } catch is CancellationError {
                    guard self.openRouterTranscriptionCatalogGeneration == catalogGeneration else { return }
                    self.appState.openRouterTranscriptionCatalogState = .idle
                } catch {
                    guard self.openRouterTranscriptionCatalogGeneration == catalogGeneration else { return }
                    self.appState.openRouterTranscriptionCatalogState = .failed("Could not load")
                }
                guard self.openRouterTranscriptionCatalogGeneration == catalogGeneration else { return }
                self.statusBarController?.refresh()
            }
        }
    }

    /// Settings requests share in-flight loads with the native pickers.
    func prepareOpenRouterSettingsChoices(for id: String?) async {
        switch id {
        case "summary_openrouter_model" where appState.openRouterSummaryModels.isEmpty:
            loadOpenRouterModels(.text, force: true)
            await openRouterSummaryCatalogTask?.value
        case "openrouter_dictation_model" where appState.openRouterTranscriptionModels.isEmpty:
            loadOpenRouterModels(.transcription, force: true)
            await openRouterTranscriptionCatalogTask?.value
        default:
            break
        }
    }

    private func clearOpenRouterTranscriptionCatalog() {
        openRouterTranscriptionCatalogGeneration &+= 1
        openRouterTranscriptionCatalogTask?.cancel()
        openRouterTranscriptionCatalogTask = nil
        appState.openRouterTranscriptionModels = []
        appState.openRouterTranscriptionCatalogState = .idle
    }
}
