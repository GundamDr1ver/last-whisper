import XCTest
import AVFoundation
import Network
@testable import VoiceInput

final class LatencyOptimizationTests: XCTestCase {
    // MARK: - SSE Early Exit & Connection Reuse

    func testSSEExitsImmediatelyOnFinishReasonWithoutWaitingForSlowEOF() async throws {
        // Start a real loopback HTTP server that emits finish_reason="stop",
        // then intentionally delays 500ms before sending [DONE] and closing the socket.
        let listener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "test.sse.server")
        let portReady = expectation(description: "server ready")

        listener.stateUpdateHandler = { state in
            if case .ready = state { portReady.fulfill() }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, _, _ in
                let headerAndBody =
                    "HTTP/1.1 200 OK\r\n" +
                    "Content-Type: text/event-stream\r\n" +
                    "Cache-Control: no-cache\r\n" +
                    "Connection: close\r\n\r\n" +
                    "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"},\"finish_reason\":null}]}\n\n" +
                    "data: {\"choices\":[{\"delta\":{\"content\":\"世界\"},\"finish_reason\":\"stop\"}]}\n\n"
                connection.send(content: Data(headerAndBody.utf8), completion: .contentProcessed { _ in
                    // Delay [DONE] and EOF by 500ms to simulate slow gateway billing/teardown.
                    queue.asyncAfter(deadline: .now() + 0.5) {
                        let tail = "data: {\"choices\":[],\"usage\":{\"total_tokens\":10}}\n\ndata: [DONE]\n\n"
                        connection.send(content: Data(tail.utf8), completion: .contentProcessed { _ in
                            connection.cancel()
                        })
                    }
                })
            }
        }
        listener.start(queue: queue)
        defer { listener.cancel() }

        await fulfillment(of: [portReady], timeout: 2)
        let port = try XCTUnwrap(listener.port?.rawValue)

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)

        let start = ProcessInfo.processInfo.systemUptime
        let text = try await StreamingAPI.chatText(request: request, totalTimeout: .seconds(5))
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - start) * 1000

        XCTAssertEqual(text, "你好世界")
        // Must return well before the 500ms slow tail.
        XCTAssertLessThan(elapsedMs, 250, "Expected early exit on finish_reason=stop, took \(elapsedMs)ms")
    }

    func testSSEParserHandlesMultilinePlainJSONFallback() throws {
        var parser = SSEParser()
        let prettyJSON = """
        {
          "choices": [
            {
              "message": {
                "content": "完整结果"
              },
              "finish_reason": "stop"
            }
          ]
        }
        """
        XCTAssertTrue(parser.append(Data(prettyJSON.utf8)).isEmpty)
        XCTAssertTrue(parser.finish().isEmpty)
        let plain = try XCTUnwrap(parser.unconsumedJSON)

        var decoder = ChatStreamDecoder()
        _ = try decoder.consume(plain)
        try decoder.validateCompletion()
        XCTAssertEqual(decoder.text, "完整结果")
    }

    func testAnthropicSSEStreamingAndEarlyExit() throws {
        var decoder = ChatStreamDecoder()
        XCTAssertFalse(try decoder.consume(#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"润色"}}"#))
        XCTAssertFalse(try decoder.consume(#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"完成"}}"#))
        XCTAssertTrue(try decoder.consume(#"{"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#))
        XCTAssertEqual(decoder.text, "润色完成")
    }

    func testOpenAIEmptyFinishReasonDoesNotPrematurelyExitOrFail() throws {
        var decoder = ChatStreamDecoder()
        XCTAssertFalse(try decoder.consume(#"{"choices":[{"delta":{"content":"第一段"},"finish_reason":""}]}"#))
        XCTAssertTrue(try decoder.consume(#"{"choices":[{"delta":{"content":"第二段"},"finish_reason":"stop"}]}"#))
        try decoder.validateCompletion()
        XCTAssertEqual(decoder.text, "第一段第二段")
    }

    // MARK: - In-Memory Audio Capture & Fast WAV Encoding

    func testInMemoryRecordingCaptureProducesSamplesWithoutDiskFile() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false))
        let capture = try RecordingCapture(format: format)
        XCTAssertNil(capture.url)
        capture.begin()

        let frameCount: AVAudioFrameCount = 4800 // 100ms at 48 kHz
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<Int(frameCount) {
            channel[i] = sin(Float(i) * 2 * .pi * 440 / 48000) * 0.25
        }
        capture.append(buffer)

        let samples = capture.finishAndTakeSamples()
        XCTAssertGreaterThan(samples.count, 1000)
        // Second call returns empty after ownership transfer.
        XCTAssertTrue(capture.finishAndTakeSamples().isEmpty)
    }

    func testFastWAVEncoderHeaderPaddingAndLatency() {
        let count = 160_000 // 10 seconds at 16 kHz (2s quiet lead/trail + 6s speech)
        var samples = [Float](repeating: 0, count: count)
        for i in 32_000..<128_000 {
            samples[i] = sin(Float(i) * 0.05) * 0.4
        }

        let start = ProcessInfo.processInfo.systemUptime
        let decision = AudioSignalGate.decide(samples: samples)
        XCTAssertTrue(decision.hasSpeech)
        let slice = samples[decision.ranges[0]]
        let wav = PCM16.wave(slice, leadSilenceSamples: 2560, trailSilenceSamples: 5120)
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - start) * 1000

        // Validate WAV header integrity.
        XCTAssertEqual(String(data: wav[0..<4], encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wav[8..<12], encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: wav[36..<40], encoding: .ascii), "data")
        let expectedPCMBytes = (2560 + slice.count + 5120) * 2
        XCTAssertEqual(wav.count, 44 + expectedPCMBytes)
        // Verify lead silence is zeroed.
        XCTAssertTrue(wav[44..<(44 + 64)].allSatisfy { $0 == 0 })
        // VAD + WAV encode for 10s audio should be well under 50ms even in Debug mode.
        XCTAssertLessThan(elapsedMs, 50, "Expected fast VAD+WAV encoding, took \(elapsedMs)ms")
    }

    // MARK: - Prompt KV-Cache Prefix Stability & JSON Optimization

    func testCloudPolishPromptKeepsLongStaticPrefixAcrossApps() {
        let promptWeChat = SayItRules.renderCloudPrompt(
            template: .contextAwarePolish,
            level: .medium,
            text: "今天晚上去吃饭",
            appName: "微信"
        )
        let promptXcode = SayItRules.renderCloudPrompt(
            template: .contextAwarePolish,
            level: .medium,
            text: "帮我重构一下网络层",
            appName: "Xcode"
        )

        // Compute shared prefix length; static rules should be identical across different apps
        // to maximize server-side KV prompt cache hits.
        let sharedPrefixLength = zip(promptWeChat, promptXcode).prefix(while: { $0 == $1 }).count
        XCTAssertGreaterThan(sharedPrefixLength, 1000, "Static prompt prefix should exceed 1000 chars for KV-cache reuse")

        // Empty context blocks should be omitted to save input tokens.
        XCTAssertFalse(promptWeChat.contains("<hotwords>\n\n</hotwords>"))
        XCTAssertFalse(promptWeChat.contains("<global_context>\n\n</global_context>"))
        XCTAssertFalse(promptWeChat.contains("<active_app_context>\n\n</active_app_context>"))

        // Non-empty context blocks should still be included when provided.
        let withHotwords = SayItRules.renderCloudPrompt(
            template: .contextAwarePolish,
            level: .medium,
            text: "测试",
            appName: "Xcode",
            hotwords: "speakeasy"
        )
        XCTAssertTrue(withHotwords.contains("<hotwords>\nspeakeasy\n</hotwords>"))
    }

    func testASRJSONRequestDoesNotEscapeSlashesInBase64Audio() throws {
        var settings = AppSettings()
        settings.asrAPIFormat = .openaiChat
        settings.asrEndpoint = "https://api.example.com/v1/chat/completions"
        settings.asrModel = "asr-model"
        let samples: [Float] = [0.1, -0.2, 0.3, -0.4, 0.5, -0.6]
        let req = try CloudClient.makeASRRequest(samples: samples, settings: settings, key: "sk-test")
        let bodyString = try XCTUnwrap(String(data: try XCTUnwrap(req.httpBody), encoding: .utf8))
        XCTAssertTrue(bodyString.contains("data:audio/wav;base64,"))
        XCTAssertFalse(bodyString.contains("\\/"), "Base64 audio JSON should not escape slashes")
    }
}
