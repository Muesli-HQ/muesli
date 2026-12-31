import FluidAudio
import Foundation
import MuesliCore

public enum HostedFileTranscriptionProvider: String, Sendable, Equatable {
    case gemini
    case openAI
    case openRouter

    public var displayName: String {
        switch self {
        case .gemini: "Gemini"
        case .openAI: "OpenAI"
        case .openRouter: "OpenRouter"
        }
    }
}

public enum HostedFileTranscriptionError: LocalizedError, Sendable, Equatable {
    case missingAPIKey(HostedFileTranscriptionProvider)
    case missingModel(HostedFileTranscriptionProvider)
    case emptyTranscript(HostedFileTranscriptionProvider)
    case timedOut(HostedFileTranscriptionProvider)
    case server(HostedFileTranscriptionProvider, statusCode: Int?)
    case network(HostedFileTranscriptionProvider)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let provider):
            return "No \(provider.displayName) API key is configured."
        case .missingModel(let provider):
            return "No \(provider.displayName) transcription model is configured."
        case .emptyTranscript(let provider):
            return "\(provider.displayName) returned an empty transcript."
        case .timedOut(let provider):
            return "\(provider.displayName) did not finish the transcript in time."
        case .server(let provider, let statusCode):
            if let statusCode {
                return "\(provider.displayName) transcription failed (HTTP \(statusCode))."
            }
            return "\(provider.displayName) transcription failed."
        case .network(let provider):
            return "Could not reach \(provider.displayName) for transcription."
        }
    }
}

/// Headless access to the app's hosted transcription clients (Gemini, OpenAI,
/// OpenRouter) so `muesli-cli transcribe` reuses the exact same wire protocols,
/// file upload paths, and model identifiers as the desktop app.
public enum HostedFileTranscriber {
    public static let geminiModels: [String] = GeminiTranscriptionClient.modelPresets
    public static let openAIModels: [String] = OpenAITranscriptionClient.modelPresets

    public static func transcribe(
        wavURL: URL,
        provider: HostedFileTranscriptionProvider,
        apiKey: String,
        model: String
    ) async throws -> String {
        try Task.checkCancellation()
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw HostedFileTranscriptionError.missingAPIKey(provider)
        }

        switch provider {
        case .gemini:
            let normalizedModel = GeminiTranscriptionClient.normalizeModel(model)
            guard !normalizedModel.isEmpty else {
                throw HostedFileTranscriptionError.missingModel(.gemini)
            }
            do {
                let result = try await GeminiTranscriptionClient().transcribe(
                    wavURL: wavURL,
                    configuration: GeminiDictationConfiguration(apiKey: trimmedKey, model: normalizedModel)
                )
                return result.text
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as GeminiTranscriptionError {
                throw mapGeminiError(error)
            } catch {
                throw HostedFileTranscriptionError.network(.gemini)
            }

        case .openAI:
            let normalizedModel = OpenAITranscriptionClient.normalizeModel(model)
            let samples: [Float]
            do {
                samples = try await Task.detached(priority: .userInitiated) {
                    try AudioConverter().resampleAudioFile(wavURL)
                }.value
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw HostedFileTranscriptionError.network(.openAI)
            }
            try Task.checkCancellation()
            do {
                return try await OpenAITranscriptionClient.transcribe(
                    samples: samples,
                    configuration: OpenAIDictationConfiguration(apiKey: trimmedKey, model: normalizedModel)
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as OpenAITranscriptionError {
                throw mapOpenAIError(error)
            } catch {
                throw HostedFileTranscriptionError.network(.openAI)
            }

        case .openRouter:
            let normalizedModel = OpenRouterTranscriptionClient.normalizedModel(model)
            guard !normalizedModel.isEmpty else {
                throw HostedFileTranscriptionError.missingModel(.openRouter)
            }
            do {
                let result = try await OpenRouterTranscriptionClient().transcribe(
                    wavURL: wavURL,
                    configuration: OpenRouterDictationConfiguration(apiKey: trimmedKey, model: normalizedModel)
                )
                return result.text
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as OpenRouterTranscriptionError {
                throw mapOpenRouterError(error)
            } catch {
                throw HostedFileTranscriptionError.network(.openRouter)
            }
        }
    }

    private static func mapGeminiError(_ error: GeminiTranscriptionError) -> HostedFileTranscriptionError {
        switch error {
        case .missingAPIKey:
            return .missingAPIKey(.gemini)
        case .missingModel:
            return .missingModel(.gemini)
        case .emptyTranscript:
            return .emptyTranscript(.gemini)
        case .server(let statusCode, _):
            return .server(.gemini, statusCode: statusCode)
        case .network:
            return .network(.gemini)
        }
    }

    private static func mapOpenAIError(_ error: OpenAITranscriptionError) -> HostedFileTranscriptionError {
        switch error {
        case .missingAPIKey:
            return .missingAPIKey(.openAI)
        case .emptyTranscript:
            return .emptyTranscript(.openAI)
        case .timedOut:
            return .timedOut(.openAI)
        case .audioBackpressure, .network:
            return .network(.openAI)
        case .server:
            return .server(.openAI, statusCode: nil)
        }
    }

    private static func mapOpenRouterError(_ error: OpenRouterTranscriptionError) -> HostedFileTranscriptionError {
        switch error {
        case .missingAPIKey:
            return .missingAPIKey(.openRouter)
        case .missingModel:
            return .missingModel(.openRouter)
        case .emptyTranscript:
            return .emptyTranscript(.openRouter)
        case .server(let statusCode, _):
            return .server(.openRouter, statusCode: statusCode)
        case .network:
            return .network(.openRouter)
        }
    }
}
