import Foundation

/// Multi-format online API client for both ASR and Polish.
/// Dispatches requests based on explicit `APIFormat` (OpenAI Chat, OpenAI Audio, Anthropic, Gemini)
/// with zero vendor presets and user-supplied JSON extra parameters merged into the payload.
enum CloudClient {
    static let asrTimeout: TimeInterval = 120
    static let polishTimeout: TimeInterval = 45
    static var sharedSession: URLSession { PersistentHTTPTransport.shared.session }

    /// Proactively warms DNS + TCP + TLS + HTTP/2 connections for configured online endpoints.
    static func prewarmEndpoints(
        for settings: AppSettings,
        includeASR: Bool = true,
        includePolish: Bool = true,
        force: Bool = false
    ) {
        if includeASR, settings.asrMode == .online, let url = try? settings.validatedASRURL() {
            PersistentHTTPTransport.shared.prewarm(url: url, force: force)
        }
        if includePolish, settings.polishEnabled, settings.polishMode == .online,
           let url = try? settings.validatedPolishURL() {
            PersistentHTTPTransport.shared.prewarm(url: url, force: force)
        }
    }

    // MARK: - ASR

    static func makeASRRequest(samples: [Float], settings: AppSettings, key: String) throws -> URLRequest {
        try makeASRRequest(wave: PCM16.wave(samples), settings: settings, key: key)
    }

    static func makeASRRequest(wave: Data, settings: AppSettings, key: String) throws -> URLRequest {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = try settings.validatedASRURL()
        let extra = try AppSettings.parseExtraParams(settings.asrExtraParams, label: "ASR")
        let model = settings.asrModel.trimmingCharacters(in: .whitespacesAndNewlines)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = asrTimeout

        switch settings.asrAPIFormat {
        case .openaiAudio:
            try applyBearerAuth(&request, key: key, url: url, label: "ASR")
            let boundary = UUID().uuidString
            request.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
            var body = Data(capacity: wave.count + 512)
            func appendField(_ name: String, _ value: String) {
                body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
            }
            appendField("model", model)
            for (k, v) in extra.sorted(by: { $0.key < $1.key }) {
                if k == "model" || k == "file" { continue }
                if let str = v as? String {
                    appendField(k, str)
                } else if let data = try? JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed, .withoutEscapingSlashes]),
                          let str = String(data: data, encoding: .utf8) {
                    appendField(k, str)
                }
            }
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"recording.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
            body.append(wave)
            body.append(Data("\r\n--\(boundary)--\r\n".utf8))
            request.httpBody = body

        case .openaiChat:
            try applyBearerAuth(&request, key: key, url: url, label: "ASR")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            var body: [String: Any] = [
                "model": model,
                "stream": true,
                "messages": [[
                    "role": "user",
                    "content": [[
                        "type": "input_audio",
                        "input_audio": ["data": "data:audio/wav;base64," + wave.base64EncodedString()]
                    ]]
                ]]
            ]
            mergeExtra(&body, extra)
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])

        case .anthropic:
            try applyAnthropicAuth(&request, key: key, label: "ASR")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            var body: [String: Any] = [
                "model": model,
                "max_tokens": 2048,
                "stream": true,
                "messages": [[
                    "role": "user",
                    "content": [
                        [
                            "type": "input_audio",
                            "source": [
                                "type": "base64",
                                "media_type": "audio/wav",
                                "data": wave.base64EncodedString()
                            ]
                        ],
                        [
                            "type": "text",
                            "text": "请将这段音频逐字转写为文本，只输出转写结果。"
                        ]
                    ]
                ]]
            ]
            mergeExtra(&body, extra)
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])

        case .gemini:
            try applyGeminiAuth(&request, key: key, label: "ASR")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            var body: [String: Any] = [
                "contents": [[
                    "parts": [
                        [
                            "inlineData": [
                                "mimeType": "audio/wav",
                                "data": wave.base64EncodedString()
                            ]
                        ],
                        [
                            "text": "请将这段音频逐字转写为文本，只输出转写结果。"
                        ]
                    ]
                ]]
            ]
            mergeExtra(&body, extra)
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])
        }
        return request
    }

    static func transcribe(
        _ samples: [Float],
        settings: AppSettings,
        key: String,
        session: URLSession = CloudClient.sharedSession
    ) async throws -> String {
        try await transcribe(wave: PCM16.wave(samples), settings: settings, key: key, session: session)
    }

    static func transcribe(
        wave: Data,
        settings: AppSettings,
        key: String,
        session: URLSession = CloudClient.sharedSession
    ) async throws -> String {
        let request = try makeASRRequest(wave: wave, settings: settings, key: key)
        switch settings.asrAPIFormat {
        case .openaiAudio:
            let data = try await checked(request, session: session)
            if let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let text = object["text"] as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { throw Failure("云端 ASR 返回空文字。") }
                return trimmed
            }
            return try openAIChatText(data)
        case .openaiChat, .anthropic:
            return try await StreamingAPI.chatText(request: request, session: session, totalTimeout: .seconds(120))
        case .gemini:
            let data = try await checked(request, session: session)
            return try geminiText(data)
        }
    }

    // MARK: - Polish

    static func makePolishRequest(
        text: String,
        settings: AppSettings,
        key: String,
        appName: String = ""
    ) throws -> URLRequest {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = try settings.validatedPolishURL()
        let extra = try AppSettings.parseExtraParams(settings.polishExtraParams, label: "润色")
        let model = settings.polishModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let systemPrompt = SayItRules.cloudSystemPrompt
        let userPrompt = SayItRules.renderCloudPrompt(
            template: settings.polishTemplate,
            level: settings.polishLevel,
            text: text,
            appName: appName
        )

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = polishTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        switch settings.polishAPIFormat {
        case .openaiChat, .openaiAudio:
            try applyBearerAuth(&request, key: key, url: url, label: "润色")
            var body: [String: Any] = [
                "model": model,
                "stream": true,
                "messages": [
                    ["role": "system", "content": systemPrompt],
                    ["role": "user", "content": userPrompt]
                ]
            ]
            mergeExtra(&body, extra)
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])

        case .anthropic:
            try applyAnthropicAuth(&request, key: key, label: "润色")
            var body: [String: Any] = [
                "model": model,
                "max_tokens": 2048,
                "stream": true,
                "system": systemPrompt,
                "messages": [
                    ["role": "user", "content": userPrompt]
                ]
            ]
            mergeExtra(&body, extra)
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])

        case .gemini:
            try applyGeminiAuth(&request, key: key, label: "润色")
            var body: [String: Any] = [
                "systemInstruction": ["parts": [["text": systemPrompt]]],
                "contents": [
                    ["role": "user", "parts": [["text": userPrompt]]]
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
        appName: String = "",
        session: URLSession = CloudClient.sharedSession
    ) async throws -> String {
        let request = try makePolishRequest(text: text, settings: settings, key: key, appName: appName)
        switch settings.polishAPIFormat {
        case .openaiChat, .openaiAudio, .anthropic:
            return try await StreamingAPI.chatText(request: request, session: session, totalTimeout: .seconds(45))
        case .gemini:
            let data = try await checked(request, session: session)
            return try geminiText(data)
        }
    }

    // MARK: - Helpers

    private static func mergeExtra(_ body: inout [String: Any], _ extra: [String: Any]) {
        for (k, v) in extra {
            body[k] = v
        }
    }

    private static func applyBearerAuth(_ request: inout URLRequest, key: String, url: URL, label: String) throws {
        let host = url.host?.lowercased() ?? ""
        let isLocal = host == "localhost" || host == "127.0.0.1" || host == "::1"
        if key.isEmpty && isLocal { return }
        guard !key.isEmpty, !key.contains("\n"), !key.contains("\r") else {
            throw Failure("请填写 \(label) API 密钥。")
        }
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
    }

    private static func applyAnthropicAuth(_ request: inout URLRequest, key: String, label: String) throws {
        guard !key.isEmpty, !key.contains("\n"), !key.contains("\r") else {
            throw Failure("请填写 \(label) API 密钥。")
        }
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
    }

    private static func applyGeminiAuth(_ request: inout URLRequest, key: String, label: String) throws {
        guard !key.isEmpty, !key.contains("\n"), !key.contains("\r") else {
            throw Failure("请填写 \(label) API 密钥。")
        }
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
    }

    static func checked(_ request: URLRequest, session: URLSession = CloudClient.sharedSession) async throws -> Data {
        let (data, response): (Data, URLResponse)
        if session === PersistentHTTPTransport.shared.session {
            (data, response) = try await PersistentHTTPTransport.shared.data(for: request)
        } else {
            (data, response) = try await session.data(for: request)
        }
        try validate(response)
        return data
    }

    static func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw httpFailure((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
    }

    static func httpFailure(_ code: Int) -> Failure {
        let reason: String
        switch code {
        case 401, 403: reason = "密钥无效或没有模型权限"
        case 404: reason = "服务地址或模型不存在"
        case 429: reason = "请求受限或账户额度不足"
        case 400, 422: reason = "模型不接受当前请求格式，请检查模型类型、参数和模型名称"
        default: reason = "服务未正常响应，请稍后重试"
        }
        return Failure("API 请求失败（HTTP \(code)）：\(reason)。")
    }

    static func openAIChatText(_ data: Data) throws -> String {
        struct Response: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable {
                    let content: String?
                    let refusal: String?
                }
                let message: Message
                let finish_reason: String?
            }
            let choices: [Choice]
        }
        let result = try JSONDecoder().decode(Response.self, from: data)
        if let reason = result.choices.first?.finish_reason, reason != "stop" {
            throw Failure("API 未返回完整结果（\(reason)）。")
        }
        guard result.choices.first?.message.refusal == nil,
              let output = result.choices.first?.message.content,
              !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure("API 返回空文字。")
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func anthropicText(_ data: Data) throws -> String {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure("Anthropic API 返回无法解析。")
        }
        if let err = object["error"] as? [String: Any], let msg = err["message"] as? String {
            throw Failure("Anthropic API 错误：\(msg)")
        }
        guard let blocks = object["content"] as? [[String: Any]] else {
            throw Failure("Anthropic API 返回缺少 content。")
        }
        let text = blocks
            .filter { ($0["type"] as? String) == "text" }
            .compactMap { $0["text"] as? String }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure("Anthropic API 返回空文字。") }
        return text
    }

    static func geminiText(_ data: Data) throws -> String {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure("Gemini API 返回无法解析。")
        }
        if let err = object["error"] as? [String: Any], let msg = err["message"] as? String {
            throw Failure("Gemini API 错误：\(msg)")
        }
        guard let candidates = object["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            throw Failure("Gemini API 返回缺少 candidates。")
        }
        let text = parts
            .compactMap { $0["text"] as? String }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure("Gemini API 返回空文字。") }
        return text
    }
}
