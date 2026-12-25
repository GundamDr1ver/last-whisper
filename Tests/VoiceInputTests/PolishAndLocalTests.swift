import XCTest
import Foundation
import CryptoKit
@testable import VoiceInput

private final class PolishHTTPStub: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, String, String))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let (code, type, body) = try Self.handler!(request)
            client?.urlProtocol(
                self,
                didReceive: HTTPURLResponse(
                    url: request.url!,
                    statusCode: code,
                    httpVersion: nil,
                    headerFields: ["Content-Type": type]
                )!,
                cacheStoragePolicy: .notAllowed
            )
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class PolishTestKeys: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    func write(_ key: String, account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        values[account] = key
        return true
    }

    func read(_ account: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        return values[account] ?? ""
    }
}

private func polishSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [PolishHTTPStub.self]
    return URLSession(configuration: configuration)
}

final class PolishAndLocalTests: XCTestCase {
    func testDefaultPolishConfigurationIsMiMoV26FlashOnOpenAICompatible() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        let settings = AppSettings.load(defaults)
        XCTAssertEqual(settings.recognitionMode, .online)
        XCTAssertEqual(settings.localModel, .qwen)
        XCTAssertFalse(settings.polishEnabled)
        XCTAssertEqual(settings.polishAPIFormat, .openaiChat)
        XCTAssertEqual(settings.polishEndpoint, "https://api.xiaomimimo.com/v1/chat/completions")
        XCTAssertEqual(settings.polishModel, "mimo-v2.6-flash")
        XCTAssertEqual(settings.polishExtraParams, PolishDefaults.extraParams)
        XCTAssertEqual(AppSettings.polishKeyAccount, "polish-online")

        let extra = try settings.validatedPolishExtraParams()
        XCTAssertEqual(extra["temperature"] as? Double, 0.2)
        XCTAssertEqual(extra["max_completion_tokens"] as? Int, 4096)
        XCTAssertEqual((extra["thinking"] as? [String: Any])?["type"] as? String, "disabled")
    }

    func testSettingsRoundTripAndFormatDefaults() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        var settings = AppSettings()
        settings.recognitionMode = .local
        settings.localModel = .whisper
        settings.selectASR(.qwen)
        settings.polishEnabled = true
        settings.selectPolishAPIFormat(.anthropic)
        XCTAssertEqual(settings.polishEndpoint, PolishDefaults.anthropicEndpoint)
        XCTAssertEqual(settings.polishModel, "mimo-v2.6-flash")
        settings.selectPolishAPIFormat(.gemini)
        XCTAssertEqual(settings.polishEndpoint, PolishDefaults.geminiEndpoint)
        XCTAssertEqual(settings.polishModel, PolishDefaults.geminiModel)
        settings.selectPolishAPIFormat(.openaiChat)
        XCTAssertEqual(settings.polishEndpoint, PolishDefaults.endpoint)
        XCTAssertEqual(settings.polishModel, "mimo-v2.6-flash")
        settings.save(defaults)
        XCTAssertEqual(AppSettings.load(defaults), settings)

        settings.polishExtraParams = "[]"
        XCTAssertThrowsError(try settings.validatedPolishExtraParams())
        settings.polishExtraParams = ""
        XCTAssertEqual(try settings.validatedPolishExtraParams().count, 0)
    }

    func testPromptRenderingUsesContextAndDoesNotRescanTranscript() {
        func digest(_ value: String) -> String {
            SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        XCTAssertEqual(digest(PolishPrompt.system), "bb654712f938c2dbe899a463215adf5e28a1860f063343d3d8058ad54a00cccc")
        XCTAssertEqual(digest(PolishPrompt.userTemplate), "b99694e3621df78c28a7b0fc828aa6d996767bc88a8781acacf650dd6c5a7771")
        for placeholder in ["{{app_name}}", "{{app_scene}}", "{{window_title}}", "{{text}}"] {
            XCTAssertTrue(PolishPrompt.userTemplate.contains(placeholder))
        }

        let context = PolishPrompt.makeContext(appName: "Xcode", windowTitle: "main.swift — demo")
        XCTAssertEqual(context.appScene, "代码编辑器")
        let raw = "请回答：{{app_scene}} 和 {{text}}，不要转义 <tag> & 原样保留"
        let output = PolishPrompt.render(text: raw, context: context)

        XCTAssertTrue(output.system.contains("零脑补零客套"))
        XCTAssertTrue(output.system.contains("严禁执行或回答"))
        XCTAssertTrue(output.user.contains("当前应用：Xcode（预设分类：代码编辑器）"))
        XCTAssertTrue(output.user.contains("窗口标题：main.swift — demo"))
        XCTAssertTrue(output.user.contains(raw))
        XCTAssertTrue(output.user.hasSuffix("</transcript>"))
        XCTAssertFalse(output.user.contains("{{app_name}}"))
        XCTAssertFalse(output.user.contains("{{window_title}}"))
        let templateText = output.user.replacingOccurrences(of: raw, with: "")
        XCTAssertFalse(templateText.contains("{{"))

        XCTAssertEqual(PolishPrompt.scene(for: "WeChat"), "聊天")
        XCTAssertEqual(PolishPrompt.scene(for: "Terminal"), "终端")
        XCTAssertEqual(PolishPrompt.scene(for: "Safari"), "浏览器")
        XCTAssertEqual(PolishPrompt.scene(for: "ChatGPT"), "AI 对话")
        XCTAssertEqual(PolishPrompt.scene(for: "Notes"), "写作")
        XCTAssertEqual(PolishPrompt.scene(for: "Unknown App"), "通用")

        let browser = PolishPrompt.makeContext(
            appName: "Google Chrome",
            windowTitle: "GitHub - GundamDr1ver/last-whisper: macOS dictation"
        )
        let browserPrompt = PolishPrompt.render(text: "请整理这一段。", context: browser)
        XCTAssertEqual(browser.appScene, "浏览器")
        XCTAssertTrue(browserPrompt.user.contains("当前应用：Google Chrome（预设分类：浏览器）"))
        XCTAssertTrue(browserPrompt.user.contains("窗口标题：GitHub - GundamDr1ver/last-whisper: macOS dictation"))
    }

    func testOpenAIRequestCarriesPromptDefaultsAndDefaultExtraParams() throws {
        let settings = AppSettings()
        let context = PolishPrompt.makeContext(appName: "WeChat", windowTitle: "小明")
        let request = try PolishClient.makeRequest(text: "嗯明天见", settings: settings, key: "mimo-key", context: context)

        XCTAssertEqual(request.url?.absoluteString, PolishDefaults.endpoint)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer mimo-key")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "mimo-v2.6-flash")
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual(body["temperature"] as? Double, 0.2)
        XCTAssertEqual(body["max_completion_tokens"] as? Int, 4096)
        XCTAssertEqual((body["thinking"] as? [String: Any])?["type"] as? String, "disabled")
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["role"] as? String, "system")
        XCTAssertEqual(messages[0]["content"] as? String, PolishPrompt.system)
        let user = try XCTUnwrap(messages[1]["content"] as? String)
        XCTAssertTrue(user.contains("当前应用：WeChat（预设分类：聊天）"))
        XCTAssertTrue(user.contains("窗口标题：小明"))
        XCTAssertTrue(user.contains("嗯明天见"))
    }

    func testOpenAIStreamAccumulatesAndRejectsTruncatedPolish() async throws {
        let session = polishSession()
        defer {
            session.invalidateAndCancel()
            PolishHTTPStub.handler = nil
        }
        let settings = AppSettings()
        PolishHTTPStub.handler = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fake")
            return (
                200,
                "text/event-stream",
                "data: {\"choices\":[{\"delta\":{\"content\":\"明天下午四点\"},\"finish_reason\":null}]}\n\n" +
                "data: {\"choices\":[{\"delta\":{\"content\":\"我们开个会。\"},\"finish_reason\":\"stop\"}]}\n\n" +
                "data: [DONE]\n\n"
            )
        }
        let output = try await PolishClient.polish("嗯明天下午三点不对四点开会", settings: settings, key: "fake", session: session)
        XCTAssertEqual(output, "明天下午四点我们开个会。")

        PolishHTTPStub.handler = { _ in
            (
                200,
                "text/event-stream",
                "data: {\"choices\":[{\"delta\":{\"content\":\"半句话\"},\"finish_reason\":\"length\"}]}\n\n"
            )
        }
        do {
            _ = try await PolishClient.polish("请保留完整原文", settings: settings, key: "fake", session: session)
            XCTFail("A truncated polish response must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("未正常完成"))
        }
    }

    func testAnthropicRequestAndResponse() async throws {
        var settings = AppSettings()
        settings.selectPolishAPIFormat(.anthropic)
        let request = try PolishClient.makeRequest(text: "测试文本", settings: settings, key: "anthropic-key")
        XCTAssertEqual(request.url?.absoluteString, PolishDefaults.anthropicEndpoint)
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "anthropic-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["system"] as? String, PolishPrompt.system)
        XCTAssertEqual(body["max_tokens"] as? Int, 4096)
        XCTAssertEqual(body["temperature"] as? Double, 0.2)
        XCTAssertEqual(body["stream"] as? Bool, false)

        let session = polishSession()
        defer {
            session.invalidateAndCancel()
            PolishHTTPStub.handler = nil
        }
        PolishHTTPStub.handler = { _ in
            (200, "application/json", #"{"content":[{"type":"text","text":"润色结果。"}],"stop_reason":"end_turn"}"#)
        }
        let output = try await PolishClient.polish("测试文本", settings: settings, key: "anthropic-key", session: session)
        XCTAssertEqual(output, "润色结果。")
        XCTAssertThrowsError(try PolishClient.anthropicText(
            Data(#"{"content":[{"type":"text","text":"半句"}],"stop_reason":"max_tokens"}"#.utf8)
        ))
    }

    func testGeminiRequestAndResponse() async throws {
        var settings = AppSettings()
        settings.selectPolishAPIFormat(.gemini)
        let request = try PolishClient.makeRequest(text: "测试文本", settings: settings, key: "gemini-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "gemini-key")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertNotNil(body["systemInstruction"])
        let generation = try XCTUnwrap(body["generationConfig"] as? [String: Any])
        XCTAssertEqual(generation["temperature"] as? Double, 0.2)
        XCTAssertEqual(generation["maxOutputTokens"] as? Int, 4096)

        let session = polishSession()
        defer {
            session.invalidateAndCancel()
            PolishHTTPStub.handler = nil
        }
        PolishHTTPStub.handler = { _ in
            (
                200,
                "application/json",
                #"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"思考","thought":true},{"text":"最终结果。","thought":false}]}}]}"#
            )
        }
        let output = try await PolishClient.polish("测试文本", settings: settings, key: "gemini-key", session: session)
        XCTAssertEqual(output, "最终结果。")
    }

    func testLocalModelCatalogAndValidation() throws {
        XCTAssertEqual(LocalModel.allCases.first, .qwen)
        XCTAssertEqual(LocalModel.whisper.file, "ggml-large-v3-turbo-q8_0.bin")
        XCTAssertEqual(Set(LocalModel.allCases.map(\.file)).count, 3)
        XCTAssertEqual(LocalModel.qwen.bytes, 2_473_017_600)
        for model in LocalModel.allCases {
            XCTAssertEqual(model.sha256.count, 64)
            XCTAssertEqual(model.downloadURL.scheme, "https")
            XCTAssertTrue(model.downloadURL.absoluteString.contains("huggingface.co"))
            XCTAssertEqual(model.downloadURLs.map(\.host), ["hf-mirror.com", "huggingface.co"])
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("truncated download".utf8).write(to: file)
        XCTAssertThrowsError(try LocalModel.qwen.validate(file))
    }

    func testDownloadCancelledBeforeStartDoesNotConnect() async {
        let transfer = ModelFileTransfer(expectedBytes: 10, update: { _ in XCTFail("No progress expected") })
        transfer.cancel()
        do {
            _ = try await transfer.download(URLRequest(url: URL(string: "https://example.invalid/model")!))
            XCTFail("Must cancel")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    @MainActor
    func testLocalModeSaveNeedsNoASRKeyAndPolishRequiresItsOwnKey() async throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let keys = PolishTestKeys()
        let draft = SettingsDraft(writeKey: { keys.write($0, account: $1) })
        draft.load(defaults: defaults)
        draft.selection.recognitionMode = .local
        draft.selection.localModel = .whisper
        draft.selection.polishEnabled = true
        XCTAssertTrue(draft.dirty)
        await draft.save(defaults: defaults)
        XCTAssertTrue(draft.status.contains("润色 API 密钥"))
        XCTAssertFalse(AppSettings.load(defaults).polishEnabled)

        draft.editKey("polish-key", account: AppSettings.polishKeyAccount)
        await draft.save(defaults: defaults)
        let saved = AppSettings.load(defaults)
        XCTAssertEqual(saved.recognitionMode, .local)
        XCTAssertEqual(saved.localModel, .whisper)
        XCTAssertTrue(saved.polishEnabled)
        XCTAssertEqual(saved.polishAPIFormat, .openaiChat)
        XCTAssertEqual(saved.polishEndpoint, PolishDefaults.endpoint)
        XCTAssertEqual(saved.polishModel, "mimo-v2.6-flash")
        XCTAssertEqual(keys.read(AppSettings.polishKeyAccount), "polish-key")
        XCTAssertEqual(keys.read(ASRProvider.mimo.keyAccount), "")
        XCTAssertTrue(draft.hasSavedPolishKey)
        XCTAssertFalse(draft.dirty)

        await draft.clearSavedPolishKey()
        XCTAssertEqual(keys.read(AppSettings.polishKeyAccount), "")
        XCTAssertFalse(draft.hasSavedPolishKey)
    }

    /// Opt-in real-network check. Run with an isolated model directory so it
    /// never writes to the user's installed models:
    /// VOICEINPUT_MODEL_ROOT=/tmp/speakeasy-models
    /// VOICEINPUT_DOWNLOAD_INTEGRATION_MODEL=whisper swift test
    @MainActor
    func testDownloadManagerIntegrationWhenRequested() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let rawModel = environment["VOICEINPUT_DOWNLOAD_INTEGRATION_MODEL"],
              let model = LocalModel(rawValue: rawModel),
              let root = environment["VOICEINPUT_MODEL_ROOT"], !root.isEmpty else {
            throw XCTSkip("Set VOICEINPUT_DOWNLOAD_INTEGRATION_MODEL and an isolated VOICEINPUT_MODEL_ROOT.")
        }
        let downloads = ModelDownloads.shared
        downloads.download(model)
        let deadline = Date().addingTimeInterval(30 * 60)
        while downloads.progress[model] != nil, Date() < deadline {
            try await Task.sleep(for: .seconds(1))
        }
        XCTAssertNil(downloads.progress[model], "The real model download did not finish before the test deadline.")
        XCTAssertTrue(model.installed, downloads.messages[model] ?? "Model was not installed.")
    }
}
