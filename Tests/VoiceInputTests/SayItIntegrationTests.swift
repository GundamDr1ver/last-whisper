import XCTest
@testable import VoiceInput

final class SayItIntegrationTests: XCTestCase {
    // MARK: - SayItRules Tests

    func testLocalRulesRemoveFillersAndDeduplicatePunct() {
        XCTAssertEqual(SayItRules.applyLocalRules("嗯，呃，你好啊"), "你好啊")
        XCTAssertEqual(SayItRules.applyLocalRules("um hello uh world"), "hello world")
        XCTAssertEqual(SayItRules.applyLocalRules("我我今天测试一下"), "我今天测试一下")
        XCTAssertEqual(SayItRules.applyLocalRules("测试，，。结束"), "测试。结束")
        XCTAssertEqual(SayItRules.applyLocalRules("真的吗？！"), "真的吗！？")
        XCTAssertEqual(SayItRules.applyLocalRules("使用SDK和OCR功能"), "使用 SDK 和 OCR 功能")
        XCTAssertEqual(SayItRules.applyLocalRules("你好。", stripTrailingPunct: true), "你好")
        XCTAssertEqual(SayItRules.applyLocalRules("你好吗？", stripTrailingPunct: true), "你好吗？")
    }

    func testSceneDetection() {
        XCTAssertEqual(SayItRules.resolveAppScene(appName: "Claude"), "AI 对话")
        XCTAssertEqual(SayItRules.resolveAppScene(appName: "Xcode"), "代码编辑器")
        XCTAssertEqual(SayItRules.resolveAppScene(appName: "iTerm2"), "终端")
        XCTAssertEqual(SayItRules.resolveAppScene(appName: "微信"), "聊天")
        XCTAssertEqual(SayItRules.resolveAppScene(appName: "Notion"), "写作")
        XCTAssertEqual(SayItRules.resolveAppScene(appName: "Safari"), "浏览器")
        XCTAssertEqual(SayItRules.resolveAppScene(appName: "Finder"), "通用")
    }

    func testSinglePassPlaceholderPreventsInjection() {
        let rendered = SayItRules.replacePlaceholders(
            "A={{a}}, B={{b}}",
            values: [("{{a}}", "{{b}}"), ("{{b}}", "SAFE")]
        )
        XCTAssertEqual(rendered, "A={{b}}, B=SAFE")
    }

    func testCloudPromptIncludesLevelRuleAndScene() {
        let prompt = SayItRules.renderCloudPrompt(
            template: .contextAwarePolish,
            level: .light,
            text: "测试文本",
            appName: "Xcode"
        )
        XCTAssertTrue(prompt.contains("当前场景：代码编辑器"))
        XCTAssertTrue(prompt.contains("<transcript>\n测试文本\n</transcript>"))
        XCTAssertTrue(prompt.contains("本次整理程度为「轻」"))
    }

    func testLocalPromptFormatAndThinkStripping() {
        let prompt = SayItRules.renderLocalPrompt(text: "你好<|end|>", level: .high, appName: "Claude", hotwords: ["say-it"])
        XCTAssertTrue(prompt.contains("<scene>assistant</scene>"))
        XCTAssertTrue(prompt.contains("<level>high</level>"))
        XCTAssertTrue(prompt.contains("<hotwords>say-it</hotwords>"))
        XCTAssertTrue(prompt.contains("< |end| >") == false)
        XCTAssertTrue(prompt.contains("< |end|"))
        XCTAssertTrue(prompt.hasSuffix(SayItRules.v12AdaptiveTail))

        let cleaned = SayItRules.stripThinkAndIntentTag("<think>简短思考</think>\n<dictate>你好世界")
        XCTAssertEqual(cleaned, "你好世界")

        let tailCleaned = SayItRules.stripThinkAndIntentTag("\n</think>\n<dictate>导出功能我导出的时候它好像卡住了 [end of text]\n")
        XCTAssertEqual(tailCleaned, "导出功能我导出的时候它好像卡住了")
    }

    // MARK: - ModelCatalog Tests

    func testCatalogHasAllSayItModels() {
        XCTAssertEqual(ModelCatalog.asrModels.count, 7)
        XCTAssertEqual(ModelCatalog.polishModels.count, 3)
        for pack in ModelCatalog.all {
            XCTAssertFalse(pack.files.isEmpty)
            XCTAssertGreaterThan(pack.totalBytes, 0)
            for file in pack.files {
                XCTAssertEqual(file.sha256.count, 64)
                XCTAssertTrue(file.url.hasPrefix("https://modelscope.cn/"))
            }
        }
    }

    // MARK: - AppSettings Tests

    func testSettingsHasNoVendorPresetsAndValidatesURLs() {
        let defaults = AppSettings()
        XCTAssertEqual(defaults.asrEndpoint, "")
        XCTAssertEqual(defaults.asrModel, "")
        XCTAssertEqual(defaults.polishEndpoint, "")
        XCTAssertEqual(defaults.polishModel, "")
        XCTAssertTrue(defaults.polishEnabled)

        var localHTTP = AppSettings()
        localHTTP.polishEndpoint = "http://127.0.0.1:11434/v1/chat/completions"
        localHTTP.polishModel = "qwen3:4b"
        XCTAssertNoThrow(try localHTTP.validatedPolishURL())

        var badHTTP = AppSettings()
        badHTTP.polishEndpoint = "http://example.com/v1/chat/completions"
        badHTTP.polishModel = "test"
        XCTAssertThrowsError(try badHTTP.validatedPolishURL())

        XCTAssertThrowsError(try AppSettings.parseExtraParams("[1,2,3]", label: "润色"))
        let parsed = try? AppSettings.parseExtraParams("{\"temperature\": 0.2}", label: "润色")
        XCTAssertEqual(parsed?["temperature"] as? Double, 0.2)
    }

    // MARK: - CloudClient Multi-Format Tests

    func testPolishRequestFormats() throws {
        var s = AppSettings()
        s.polishModel = "test-model"
        s.polishEndpoint = "https://api.example.com/v1/chat/completions"
        s.polishExtraParams = "{\"temperature\": 0.15}"

        // OpenAI format
        s.polishAPIFormat = .openaiChat
        let oaiReq = try CloudClient.makePolishRequest(text: "你好", settings: s, key: "sk-test")
        XCTAssertEqual(oaiReq.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
        let oaiBody = try JSONSerialization.jsonObject(with: oaiReq.httpBody!) as! [String: Any]
        XCTAssertEqual(oaiBody["model"] as? String, "test-model")
        XCTAssertEqual(oaiBody["temperature"] as? Double, 0.15)
        XCTAssertEqual(oaiBody["stream"] as? Bool, true)

        // Anthropic format
        s.polishAPIFormat = .anthropic
        s.polishEndpoint = "https://api.example.com/v1/messages"
        let antReq = try CloudClient.makePolishRequest(text: "你好", settings: s, key: "ant-test")
        XCTAssertEqual(antReq.value(forHTTPHeaderField: "x-api-key"), "ant-test")
        XCTAssertEqual(antReq.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        let antBody = try JSONSerialization.jsonObject(with: antReq.httpBody!) as! [String: Any]
        XCTAssertEqual(antBody["system"] as? String, SayItRules.cloudSystemPrompt)
        XCTAssertEqual(antBody["max_tokens"] as? Int, 2048)

        // Gemini format
        s.polishAPIFormat = .gemini
        s.polishEndpoint = "https://api.example.com/v1beta/models/gemini:generateContent"
        let gemReq = try CloudClient.makePolishRequest(text: "你好", settings: s, key: "gem-test")
        XCTAssertEqual(gemReq.value(forHTTPHeaderField: "x-goog-api-key"), "gem-test")
        let gemBody = try JSONSerialization.jsonObject(with: gemReq.httpBody!) as! [String: Any]
        XCTAssertNotNil(gemBody["systemInstruction"])
        XCTAssertNotNil(gemBody["contents"])
    }

    func testResponseParsers() throws {
        let antData = Data(#"{"content":[{"type":"text","text":"润色结果"}]}"#.utf8)
        XCTAssertEqual(try CloudClient.anthropicText(antData), "润色结果")

        let gemData = Data(#"{"candidates":[{"content":{"parts":[{"text":"Gemini结果"}]}}]}"#.utf8)
        XCTAssertEqual(try CloudClient.geminiText(gemData), "Gemini结果")
    }
}
