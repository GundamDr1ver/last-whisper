import Foundation

/// Online-only polishing client. Supports OpenAI-compatible Chat Completions,
/// Anthropic Messages, and Gemini generateContent request/response formats.
enum PolishClient {
    static let timeout: TimeInterval = 45
    static let testText = "嗯，那个，明天下午三点，不对，四点，我们开个会。"

    static func makeRequest(
        text: String,
        settings: AppSettings,
        key: String,
        context: PolishPrompt.Context = .init()
    ) throws -> URLRequest {
        let url = try settings.validatedPolishURL()
        let model = settings.polishModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !key.contains("\n"), !key.contains("\r") else {
            throw Failure("请填写润色 API 密钥。")
        }
        let extra = try settings.validatedPolishExtraParams()
        let prompt = PolishPrompt.render(text: text, context: context)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        switch settings.polishAPIFormat {
        case .openaiChat:
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
            var body: [String: Any] = [
                "model": model,
                "stream": true,
                "messages": [
                    ["role": "system", "content": prompt.system],
                    ["role": "user", "content": prompt.user]
                ]
            ]
            mergeExtra(&body, extra)
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])

        case .anthropic:
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            var body: [String: Any] = [
                "model": model,
                "max_tokens": 4096,
                "system": prompt.system,
                "messages": [
                    ["role": "user", "content": prompt.user]
                ],
                "stream": false
            ]
            mergeExtra(&body, extra)
            body["stream"] = false
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])

        case .gemini:
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            var body: [String: Any] = [
                "systemInstruction": ["parts": [["text": prompt.system]]],
                "contents": [
                    ["role": "user", "parts": [["text": prompt.user]]]
                ]
            ]
            mergeExtra(&body, extra)
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])
        }
        return request
    }

    static func polish(
        _ text: String,
        settings: AppSettings,
        key: String,
        context: PolishPrompt.Context = .init(),
        session: URLSession = CloudRecognition.sharedSession
    ) async throws -> String {
        try Task.checkCancellation()
        let request = try makeRequest(text: text, settings: settings, key: key, context: context)
        let response: String
        switch settings.polishAPIFormat {
        case .openaiChat:
            response = try await StreamingAPI.chatText(
                request: request,
                session: session,
                totalTimeout: .seconds(timeout),
                allowedFinishReasons: ["stop"]
            )
        case .anthropic:
            let data = try await CloudRecognition.checked(request, session: session)
            response = try anthropicText(data)
        case .gemini:
            let data = try await CloudRecognition.checked(request, session: session)
            response = try geminiText(data)
        }
        let output = response.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.isEmpty else { throw Failure("润色 API 返回空文字。") }
        return output
    }

    static func anthropicText(_ data: Data) throws -> String {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure("Anthropic 润色 API 返回无法解析。")
        }
        if let error = object["error"] as? [String: Any] {
            throw Failure("Anthropic 润色 API 错误：" + (error["message"] as? String ?? "未知错误"))
        }
        if let reason = object["stop_reason"] as? String, !["end_turn", "stop_sequence"].contains(reason) {
            throw Failure("Anthropic 润色 API 未返回完整结果（\(reason)）。")
        }
        guard let blocks = object["content"] as? [[String: Any]] else {
            throw Failure("Anthropic 润色 API 返回缺少 content。")
        }
        let text = blocks
            .filter { ($0["type"] as? String) == "text" }
            .compactMap { $0["text"] as? String }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure("Anthropic 润色 API 返回空文字。") }
        return text
    }

    static func geminiText(_ data: Data) throws -> String {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure("Gemini 润色 API 返回无法解析。")
        }
        if let error = object["error"] as? [String: Any] {
            throw Failure("Gemini 润色 API 错误：" + (error["message"] as? String ?? "未知错误"))
        }
        if let feedback = object["promptFeedback"] as? [String: Any],
           let reason = feedback["blockReason"] as? String {
            throw Failure("Gemini 润色 API 拒绝了请求（\(reason)）。")
        }
        guard let candidates = object["candidates"] as? [[String: Any]],
              let candidate = candidates.first else {
            throw Failure("Gemini 润色 API 返回缺少 candidates。")
        }
        if let reason = candidate["finishReason"] as? String, reason != "STOP" {
            throw Failure("Gemini 润色 API 未返回完整结果（\(reason)）。")
        }
        guard let content = candidate["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            throw Failure("Gemini 润色 API 返回缺少 content。")
        }
        let text = parts
            .filter { ($0["thought"] as? Bool) != true }
            .compactMap { $0["text"] as? String }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure("Gemini 润色 API 返回空文字。") }
        return text
    }

    private static func mergeExtra(_ body: inout [String: Any], _ extra: [String: Any]) {
        for (key, value) in extra {
            body[key] = value
        }
    }
}
