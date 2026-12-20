import Foundation

public enum GeminiAPIRequest {
    public static func makeGenerateContent(
        model: String,
        apiKey: String,
        systemInstruction: String? = nil,
        contents: [[String: Any]],
        maxOutputTokens: Int? = nil,
        timeout: TimeInterval? = nil
    ) throws -> URLRequest {
        guard let url = GeminiAPISettings.generateContentURL(model: model) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        if let timeout { request.timeoutInterval = timeout }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            request.setValue(trimmedKey, forHTTPHeaderField: GeminiAPISettings.apiKeyHeader)
        }

        var body: [String: Any] = ["contents": contents]
        if let system = systemInstruction?.trimmingCharacters(in: .whitespacesAndNewlines), !system.isEmpty {
            body["systemInstruction"] = [
                "parts": [["text": system]],
            ]
        }
        if let limit = MeetingSummaryOutputPolicy.normalizedLimit(maxOutputTokens) {
            body["generationConfig"] = ["maxOutputTokens": limit]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    public static func makeTranscriptionInteraction(
        model: String,
        apiKey: String,
        audioInput: [String: Any],
        timeout: TimeInterval? = nil
    ) throws -> URLRequest {
        let normalized = GeminiAPISettings.normalizedModel(model, default: "")
        guard !normalized.isEmpty else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: GeminiAPISettings.interactionsURL)
        if let timeout { request.timeoutInterval = timeout }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(
            GeminiAPISettings.interactionsRevision,
            forHTTPHeaderField: GeminiAPISettings.interactionsRevisionHeader
        )

        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            request.setValue(trimmedKey, forHTTPHeaderField: GeminiAPISettings.apiKeyHeader)
        }

        let body: [String: Any] = [
            "model": normalized,
            "store": false,
            "stream": false,
            "generation_config": [
                "transcription_config": [
                    "mode": ["type": "verbatim"],
                ],
            ],
            "input": [audioInput],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    public static func makeModelsList(apiKey: String, timeout: TimeInterval = 20) -> URLRequest {
        var request = URLRequest(url: GeminiAPISettings.modelsListURL())
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            request.setValue(trimmedKey, forHTTPHeaderField: GeminiAPISettings.apiKeyHeader)
        }
        return request
    }

    /// Extracts visible text from a Gemini `generateContent` or Interactions API JSON response,
    /// skipping thinking/thought parts and surfacing output-limit or safety blocks.
    public static func extractText(from data: Data) throws -> String? {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return try extractText(from: json)
    }

    public static let blockedFinishReasons: Set<String> = [
        "SAFETY",
        "RECITATION",
        "PROHIBITED_CONTENT",
        "BLOCKLIST",
        "SPII",
    ]

    public static func extractText(from json: [String: Any]) throws -> String? {
        if let interactionText = try extractInteractionText(from: json) {
            return interactionText
        }

        if let candidates = json["candidates"] as? [[String: Any]], let first = candidates.first {
            let finishReason = (first["finishReason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if finishReason == "MAX_TOKENS" || finishReason == "CONTINUATION" {
                throw MeetingSummaryOutputPolicy.OutputError.outputLimitReached
            }
            if let finishReason, blockedFinishReasons.contains(finishReason) {
                throw MeetingSummaryOutputPolicy.OutputError.provider(
                    type: finishReason,
                    message: "Gemini stopped generation (\(finishReason))."
                )
            }
            if let content = first["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]] {
                let textParts = parts.compactMap { part -> String? in
                    if (part["thought"] as? Bool) == true { return nil }
                    guard let text = part["text"] as? String, !text.isEmpty else { return nil }
                    return text
                }
                let joined = textParts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !joined.isEmpty {
                    return joined
                }

                // Dedicated transcription models on generateContent return segments in
                // part.audioTranscription.text without trailing spaces.
                let audioTranscriptionParts = parts.compactMap { part -> String? in
                    guard let transcription = part["audioTranscription"] as? [String: Any],
                          let text = transcription["text"] as? String else { return nil }
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : trimmed
                }
                if !audioTranscriptionParts.isEmpty {
                    return audioTranscriptionParts.joined(separator: " ")
                }
            }
            return nil
        }

        if let feedback = json["promptFeedback"] as? [String: Any],
           let blockReason = feedback["blockReason"] as? String,
           !blockReason.isEmpty {
            throw MeetingSummaryOutputPolicy.OutputError.provider(
                type: blockReason,
                message: "Gemini blocked the request (\(blockReason))."
            )
        }
        return nil
    }

    private static func extractInteractionText(from json: [String: Any]) throws -> String? {
        if let status = (json["status"] as? String)?.lowercased() {
            if status == "incomplete" {
                let reason = ((json["incomplete_details"] as? [String: Any])?["reason"] as? String)
                    ?? (json["incomplete_reason"] as? String)
                    ?? ((json["error"] as? [String: Any])?["code"] as? String)
                    ?? ""
                let normalizedReason = reason.lowercased()
                if normalizedReason.contains("max_token") || normalizedReason.contains("length") || normalizedReason.contains("token") {
                    throw MeetingSummaryOutputPolicy.OutputError.outputLimitReached
                }
                let message = reason.isEmpty
                    ? "Gemini returned an incomplete response."
                    : "Gemini returned an incomplete response (\(reason))."
                throw MeetingSummaryOutputPolicy.OutputError.provider(type: status, message: message)
            }
            if ["failed", "cancelled"].contains(status) {
                let message: String
                if let error = json["error"] as? [String: Any],
                   let detail = (error["message"] as? String) ?? (error["code"] as? String),
                   !detail.isEmpty {
                    message = detail
                } else {
                    message = "Gemini interaction \(status)."
                }
                throw MeetingSummaryOutputPolicy.OutputError.provider(type: status, message: message)
            }
        }

        if let steps = json["steps"] as? [[String: Any]] {
            var collected: [String] = []
            for step in steps where (step["type"] as? String) == "model_output" {
                guard let content = step["content"] as? [[String: Any]] else { continue }
                for block in content where (block["type"] as? String) == "text" {
                    if let text = block["text"] as? String, !text.isEmpty {
                        collected.append(text)
                    }
                }
            }
            let joined = collected.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                return joined
            }
        }

        if let outputs = json["outputs"] as? [[String: Any]] {
            let collected = outputs.compactMap { output -> String? in
                guard (output["type"] as? String) == "text",
                      let text = output["text"] as? String, !text.isEmpty else { return nil }
                return text
            }
            let joined = collected.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                return joined
            }
        }

        return nil
    }

    public static func errorMessage(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let raw: String?
        if let error = json["error"] as? [String: Any] {
            raw = (error["message"] as? String) ?? (error["status"] as? String)
        } else {
            raw = json["message"] as? String
        }
        guard let raw else { return nil }
        let collapsed = raw
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(400))
    }
}
