import Foundation
import MuesliCore

struct GeminiDictationConfiguration: Sendable {
    let apiKey: String
    let model: String
}

struct GeminiTranscriptionResult: Equatable, Sendable {
    let text: String
}

enum GeminiTranscriptionError: LocalizedError, @unchecked Sendable {
    case missingAPIKey
    case missingModel
    case emptyTranscript
    case server(statusCode: Int, message: String?)
    case network(underlying: Error)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "No Gemini API key is configured. Add one in Settings → Dictation."
        case .missingModel:
            return "Choose a Gemini transcription model in Settings → Dictation."
        case .emptyTranscript:
            return "Gemini returned an empty transcript."
        case .server(let statusCode, let message):
            if let message, !message.isEmpty {
                return "Gemini transcription failed (HTTP \(statusCode)): \(message)"
            }
            return "Gemini transcription failed (HTTP \(statusCode))."
        case .network(let underlying):
            return "Could not reach Gemini: \(underlying.localizedDescription)"
        }
    }
}

struct GeminiTranscriptionClient: Sendable {
    typealias LoadData = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let defaultModel = GeminiAPISettings.defaultTranscriptionModel
    static let modelPresets: [String] = [
        "gemini-transcribe-1",
        "gemini-3.5-transcribe",
        "gemini-helium",
        "gemini-3.5-flash-lite",
    ]
    static let requestTimeout: TimeInterval = 65
    /// Keep inline base64 payloads well below Gemini's 20 MB total request limit.
    static let inlineAudioLimitBytes = 14_000_000
    static let verbatimTranscriptionPrompt =
        "Transcribe the spoken audio verbatim. Return only the transcript text with natural punctuation and no commentary, timestamps, or speaker labels."

    private let loadData: LoadData

    init(loadData: @escaping LoadData = { try await URLSession.shared.data(for: $0) }) {
        self.loadData = loadData
    }

    static func normalizeModel(_ model: String) -> String {
        GeminiAPISettings.normalizedModel(model, default: defaultModel)
    }

    func transcribe(
        wavURL: URL,
        configuration: GeminiDictationConfiguration
    ) async throws -> GeminiTranscriptionResult {
        try Task.checkCancellation()
        let audioData: Data
        do {
            audioData = try await Task.detached(priority: .userInitiated) {
                try Data(contentsOf: wavURL)
            }.value
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw GeminiTranscriptionError.network(underlying: error)
        }

        try Task.checkCancellation()
        return try await transcribe(audioData: audioData, configuration: configuration)
    }

    func transcribe(
        audioData: Data,
        configuration: GeminiDictationConfiguration
    ) async throws -> GeminiTranscriptionResult {
        let apiKey = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else { throw GeminiTranscriptionError.missingAPIKey }
        let model = Self.normalizeModel(configuration.model)
        guard !model.isEmpty else { throw GeminiTranscriptionError.missingModel }

        var uploadedFileName: String?
        let request: URLRequest
        if audioData.count <= Self.inlineAudioLimitBytes {
            request = try Self.inlineRequest(audioData: audioData, apiKey: apiKey, model: model)
        } else {
            let uploaded = try await uploadAudioFile(audioData: audioData, apiKey: apiKey)
            uploadedFileName = uploaded.name
            request = try Self.fileDataRequest(fileURI: uploaded.uri, apiKey: apiKey, model: model)
        }

        defer {
            if let fileName = uploadedFileName {
                let load = self.loadData
                Task.detached(priority: .utility) {
                    guard let deleteRequest = Self.deleteUploadedFileRequest(fileName: fileName, apiKey: apiKey) else { return }
                    _ = try? await load(deleteRequest)
                }
            }
        }

        do {
            let (data, response) = try await loadData(request)
            try Task.checkCancellation()
            guard let httpResponse = response as? HTTPURLResponse else {
                throw GeminiTranscriptionError.network(underlying: URLError(.badServerResponse))
            }
            guard (200..<300).contains(httpResponse.statusCode) else {
                throw GeminiTranscriptionError.server(
                    statusCode: httpResponse.statusCode,
                    message: GeminiAPIRequest.errorMessage(from: data)
                )
            }
            guard let text = try GeminiAPIRequest.extractText(from: data)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !text.isEmpty else {
                throw GeminiTranscriptionError.emptyTranscript
            }
            return GeminiTranscriptionResult(text: text)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as GeminiTranscriptionError {
            throw error
        } catch let error as MeetingSummaryOutputPolicy.OutputError {
            throw GeminiTranscriptionError.server(statusCode: 200, message: error.localizedDescription)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw GeminiTranscriptionError.network(underlying: error)
        }
    }

    static func testConnection(
        configuration: GeminiDictationConfiguration,
        loadData: @escaping LoadData = { try await URLSession.shared.data(for: $0) }
    ) async throws {
        let apiKey = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else { throw GeminiTranscriptionError.missingAPIKey }

        let request = GeminiAPIRequest.makeModelsList(apiKey: apiKey, timeout: 20)
        do {
            let (data, response) = try await loadData(request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw GeminiTranscriptionError.network(underlying: URLError(.badServerResponse))
            }
            guard (200..<300).contains(httpResponse.statusCode) else {
                throw GeminiTranscriptionError.server(
                    statusCode: httpResponse.statusCode,
                    message: GeminiAPIRequest.errorMessage(from: data)
                )
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as GeminiTranscriptionError {
            throw error
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw GeminiTranscriptionError.network(underlying: error)
        }
    }

    static func inlineRequest(
        audioData: Data,
        apiKey: String,
        model: String
    ) throws -> URLRequest {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw GeminiTranscriptionError.missingAPIKey }
        let normalized = normalizeModel(model)
        guard !normalized.isEmpty else { throw GeminiTranscriptionError.missingModel }

        if GeminiAPISettings.isDedicatedTranscriptionModel(normalized) {
            return try GeminiAPIRequest.makeTranscriptionInteraction(
                model: normalized,
                apiKey: trimmedKey,
                audioInput: [
                    "type": "audio",
                    "mime_type": "audio/wav",
                    "data": audioData.base64EncodedString(),
                ],
                timeout: requestTimeout
            )
        }

        let parts: [[String: Any]] = [
            ["text": verbatimTranscriptionPrompt],
            [
                "inlineData": [
                    "mimeType": "audio/wav",
                    "data": audioData.base64EncodedString(),
                ],
            ],
        ]

        return try GeminiAPIRequest.makeGenerateContent(
            model: normalized,
            apiKey: trimmedKey,
            contents: [["role": "user", "parts": parts]],
            timeout: requestTimeout
        )
    }

    static func fileDataRequest(
        fileURI: String,
        apiKey: String,
        model: String
    ) throws -> URLRequest {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw GeminiTranscriptionError.missingAPIKey }
        let normalized = normalizeModel(model)
        guard !normalized.isEmpty else { throw GeminiTranscriptionError.missingModel }

        if GeminiAPISettings.isDedicatedTranscriptionModel(normalized) {
            return try GeminiAPIRequest.makeTranscriptionInteraction(
                model: normalized,
                apiKey: trimmedKey,
                audioInput: [
                    "type": "audio",
                    "mime_type": "audio/wav",
                    "uri": fileURI,
                ],
                timeout: requestTimeout
            )
        }

        let parts: [[String: Any]] = [
            ["text": verbatimTranscriptionPrompt],
            [
                "fileData": [
                    "mimeType": "audio/wav",
                    "fileUri": fileURI,
                ],
            ],
        ]

        return try GeminiAPIRequest.makeGenerateContent(
            model: normalized,
            apiKey: trimmedKey,
            contents: [["role": "user", "parts": parts]],
            timeout: requestTimeout
        )
    }

    private struct UploadedFile: Sendable {
        let name: String
        let uri: String
    }

    private func uploadAudioFile(audioData: Data, apiKey: String) async throws -> UploadedFile {
        var request = URLRequest(url: GeminiAPISettings.filesUploadURL)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.requestTimeout
        request.setValue(apiKey, forHTTPHeaderField: GeminiAPISettings.apiKeyHeader)
        request.setValue("raw", forHTTPHeaderField: "X-Goog-Upload-Protocol")
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        request.httpBody = audioData

        do {
            let (data, response) = try await loadData(request)
            guard let httpResponse = response as? HTTPURLResponse else {
                try Task.checkCancellation()
                throw GeminiTranscriptionError.network(underlying: URLError(.badServerResponse))
            }
            guard (200..<300).contains(httpResponse.statusCode) else {
                try Task.checkCancellation()
                throw GeminiTranscriptionError.server(
                    statusCode: httpResponse.statusCode,
                    message: GeminiAPIRequest.errorMessage(from: data)
                )
            }
            guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let file = json["file"] as? [String: Any],
                  let name = file["name"] as? String, !name.isEmpty,
                  let uri = file["uri"] as? String, !uri.isEmpty else {
                try Task.checkCancellation()
                throw GeminiTranscriptionError.server(
                    statusCode: httpResponse.statusCode,
                    message: "Gemini Files API returned an invalid upload response."
                )
            }
            if Task.isCancelled {
                let load = self.loadData
                Task.detached(priority: .utility) {
                    guard let deleteRequest = Self.deleteUploadedFileRequest(fileName: name, apiKey: apiKey) else { return }
                    _ = try? await load(deleteRequest)
                }
                throw CancellationError()
            }
            return UploadedFile(name: name, uri: uri)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as GeminiTranscriptionError {
            throw error
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw GeminiTranscriptionError.network(underlying: error)
        }
    }

    private static func deleteUploadedFileRequest(fileName: String, apiKey: String) -> URLRequest? {
        let trimmed = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let pathSuffix = trimmed.hasPrefix("files/") ? String(trimmed.dropFirst("files/".count)) : trimmed
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        guard let encoded = pathSuffix.addingPercentEncoding(withAllowedCharacters: allowed),
              !encoded.isEmpty,
              let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/files/\(encoded)") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 15
        request.setValue(apiKey, forHTTPHeaderField: GeminiAPISettings.apiKeyHeader)
        return request
    }
}
