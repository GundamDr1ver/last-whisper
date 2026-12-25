import XCTest
import AVFoundation
import Network
@testable import VoiceInput

final class LatencyOptimizationTests: XCTestCase {
    func testSSEExitsImmediatelyOnFinishReasonWithoutWaitingForSlowEOF() async throws {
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

    func testOpenAIEmptyFinishReasonDoesNotPrematurelyExitOrFail() throws {
        var decoder = ChatStreamDecoder(allowedFinishReasons: ["stop"])
        XCTAssertFalse(try decoder.consume(#"{"choices":[{"delta":{"content":"第一段"},"finish_reason":""}]}"#))
        XCTAssertTrue(try decoder.consume(#"{"choices":[{"delta":{"content":"第二段"},"finish_reason":"stop"}]}"#))
        try decoder.validateCompletion()
        XCTAssertEqual(decoder.text, "第一段第二段")
    }

    func testInMemoryRecordingCaptureProducesSamplesWithoutDiskFile() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false))
        let capture = try RecordingCapture(format: format)
        XCTAssertNil(capture.url)
        capture.begin()

        let frameCount: AVAudioFrameCount = 4800
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<Int(frameCount) {
            channel[i] = sin(Float(i) * 2 * .pi * 440 / 48000) * 0.25
        }
        capture.append(buffer)

        let samples = capture.finishAndTakeSamples()
        XCTAssertGreaterThan(samples.count, 1000)
        XCTAssertTrue(capture.finishAndTakeSamples().isEmpty)
    }

    func testFastWAVEncoderAndVADLatency() {
        let count = 160_000 // 10 seconds at 16 kHz (2s quiet + 6s speech + 2s quiet)
        var samples = [Float](repeating: 0, count: count)
        for i in 32_000..<128_000 {
            samples[i] = sin(Float(i) * 0.05) * 0.4
        }

        let start = ProcessInfo.processInfo.systemUptime
        let decision = AudioSignalGate.decide(samples: samples)
        XCTAssertTrue(decision.hasSpeech)
        let slice = samples[decision.ranges[0]]
        let wav = PCM16.wave(slice)
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - start) * 1000

        XCTAssertEqual(String(data: wav[0..<4], encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wav[8..<12], encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: wav[36..<40], encoding: .ascii), "data")
        XCTAssertEqual(wav.count, 44 + slice.count * 2)
        XCTAssertLessThan(elapsedMs, 50, "Expected fast VAD+WAV encoding, took \(elapsedMs)ms")
    }

    func testASRJSONRequestDoesNotEscapeSlashesInBase64Audio() throws {
        let samples: [Float] = [0.1, -0.2, 0.3, -0.4, 0.5, -0.6]
        let req = try CloudRecognition.request(samples: samples, settings: OnlineSettings(), key: "sk-test")
        let bodyString = try XCTUnwrap(String(data: try XCTUnwrap(req.httpBody), encoding: .utf8))
        XCTAssertTrue(bodyString.contains("data:audio/wav;base64,"))
        XCTAssertFalse(bodyString.contains("\\/"), "Base64 audio JSON should not escape slashes")
    }
}
