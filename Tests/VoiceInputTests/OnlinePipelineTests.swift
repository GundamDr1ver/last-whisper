import XCTest
import Foundation
@testable import VoiceInput

private final class HTTPStub: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, String, String))?
    nonisolated(unsafe) static var fragmentSize: Int?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (code, kind, body) = try Self.handler!(request)
            client?.urlProtocol(
                self,
                didReceive: HTTPURLResponse(
                    url: request.url!,
                    statusCode: code,
                    httpVersion: nil,
                    headerFields: ["Content-Type": kind]
                )!,
                cacheStoragePolicy: .notAllowed
            )
            let data = Data(body.utf8)
            if let size = Self.fragmentSize {
                for start in stride(from: 0, to: data.count, by: size) {
                    client?.urlProtocol(
                        self,
                        didLoad: data.subdata(in: start..<min(start + size, data.count))
                    )
                }
            } else {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}

private final class TestKeys: @unchecked Sendable {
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

final class OnlinePipelineTests: XCTestCase {
    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HTTPStub.self]
        return URLSession(configuration: configuration)
    }

    func testDefaultIsMiMoASR() {
        let name = UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = OnlineSettings.load(defaults)
        XCTAssertEqual(settings.asrProvider, .mimo)
        XCTAssertEqual(settings.asrEndpoint, ASRProvider.mimo.endpoint)
        XCTAssertEqual(settings.asrModel, ASRProvider.mimo.model)
        XCTAssertEqual(settings.recognitionMode, .online)
        XCTAssertEqual(settings.localModel, .qwen)
        XCTAssertEqual(settings.polishModel, "mimo-v2.6-flash")
        XCTAssertEqual(settings.polishAPIFormat, .openaiChat)
    }

    func testLegacyLocalSettingsCannotSelectLocalASR() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("whisper", forKey: "localModel")
        defaults.set("local", forKey: "recognitionModeV2")
        let settings = OnlineSettings.load(defaults)
        XCTAssertEqual(settings.asrProviderID, "mimo")
        XCTAssertEqual(settings.recognitionMode, .online)
    }

    func testASRRequestUsesMiMoChatAudioAndStreaming() throws {
        let request = try CloudRecognition.request(
            samples: [0, 0.1],
            settings: OnlineSettings(),
            key: "fake-key"
        )
        XCTAssertEqual(request.url?.absoluteString, ASRProvider.mimo.endpoint)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fake-key")
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
        )
        XCTAssertEqual(body["model"] as? String, "mimo-v2.5-asr")
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual((body["asr_options"] as? [String: Any])?["language"] as? String, "auto")
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages[0]["role"] as? String, "user")
    }

    func testMultipartASRAndUnsafeURLs() throws {
        var settings = OnlineSettings()
        settings.asrEndpoint = "https://example.invalid/v1/audio/transcriptions"
        settings.asrModel = "whisper-1"
        let request = try CloudRecognition.request(samples: [0], settings: settings, key: "fake")
        XCTAssertTrue(request.value(forHTTPHeaderField: "Content-Type")!.hasPrefix("multipart/form-data;"))
        XCTAssertTrue(String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self).contains("whisper-1"))
        for url in [
            "http://example.com",
            "https://key:secret@example.com",
            "https://example.com?key=x"
        ] {
            settings.asrEndpoint = url
            XCTAssertThrowsError(try settings.validatedASRURL())
        }
        XCTAssertThrowsError(try CloudRecognition.request(samples: [0], settings: .init(), key: ""))
    }

    func testASRStreamAccumulatesSSEAndStopsOnHTTPError() async throws {
        let session = session()
        defer { session.invalidateAndCancel(); HTTPStub.handler = nil }
        HTTPStub.handler = { request in
            XCTAssertEqual(request.url?.path, "/v1/chat/completions")
            return (
                200,
                "text/event-stream",
                "data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"},\"finish_reason\":null}]}\n\n" +
                "data: {\"choices\":[{\"delta\":{\"content\":\"，你好！\"},\"finish_reason\":\"stop\"}]}\n\n" +
                "data: [DONE]\n\n"
            )
        }
        let output = try await CloudRecognition.transcribe(
            [0, 0.1],
            settings: .init(),
            key: "fake",
            session: session
        )
        XCTAssertEqual(output, "Hello，你好！")

        HTTPStub.handler = { _ in (401, "application/json", "private response") }
        do {
            _ = try await CloudRecognition.transcribe(
                [0, 0.1],
                settings: .init(),
                key: "fake-secret",
                session: session
            )
            XCTFail("401 must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("401"))
            XCTAssertFalse(error.localizedDescription.contains("fake-secret"))
            XCTAssertFalse(error.localizedDescription.contains("private response"))
        }
    }

    func testPlainJSONResponseAlsoWorks() async throws {
        let session = session()
        defer { session.invalidateAndCancel(); HTTPStub.handler = nil }
        HTTPStub.handler = { _ in
            (200, "application/json", #"{"choices":[{"message":{"content":"兼容结果"},"finish_reason":"stop"}]}"#)
        }
        let output = try await CloudRecognition.transcribe(
            [0, 0.1],
            settings: .init(),
            key: "fake",
            session: session
        )
        XCTAssertEqual(output, "兼容结果")
    }

    func testUTF8SplitAcrossNetworkChunksIsNotLost() async throws {
        let session = session()
        defer {
            session.invalidateAndCancel()
            HTTPStub.handler = nil
            HTTPStub.fragmentSize = nil
        }
        HTTPStub.fragmentSize = 1
        HTTPStub.handler = { _ in
            (
                200,
                "text/event-stream",
                "data: {\"choices\":[{\"delta\":{\"content\":\"中文字符不会丢失\"},\"finish_reason\":\"stop\"}]}\n\n"
            )
        }
        let output = try await CloudRecognition.transcribe(
            [0, 0.1],
            settings: .init(),
            key: "fake",
            session: session
        )
        XCTAssertEqual(output, "中文字符不会丢失")
    }

    func testSilenceNeverMakesNetworkRequest() async throws {
        let session = session()
        defer { session.invalidateAndCancel(); HTTPStub.handler = nil }
        var calls = 0
        HTTPStub.handler = { _ in
            calls += 1
            return (500, "application/json", "unexpected")
        }
        let output = try await RecordingRecognition.transcribe(
            Array(repeating: Float(0), count: 32000),
            settings: .init(),
            key: "fake",
            session: session
        )
        XCTAssertEqual(output, "")
        XCTAssertEqual(calls, 0)
    }

    @MainActor
    func testSettingsPersistProviderAndASRKeys() async throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let keys = TestKeys()
        let draft = SettingsDraft(writeKey: { keys.write($0, account: $1) })
        draft.load(defaults: defaults)
        XCTAssertFalse(draft.dirty)
        draft.selection.selectASR(.qwen)
        draft.editKey("qwen-key", account: ASRProvider.qwen.keyAccount)
        XCTAssertTrue(draft.dirty)
        XCTAssertEqual(keys.read(ASRProvider.qwen.keyAccount), "")
        await draft.save(defaults: defaults)
        XCTAssertFalse(draft.dirty)
        let reloaded = OnlineSettings.load(defaults)
        XCTAssertEqual(reloaded.asrProvider, .qwen)
        XCTAssertEqual(keys.read(ASRProvider.qwen.keyAccount), "qwen-key")
        XCTAssertFalse(String(decoding: defaults.data(forKey: "onlineASRProvider") ?? Data(), as: UTF8.self).contains("qwen-key"))

        await draft.clearSavedKey()
        XCTAssertEqual(keys.read(ASRProvider.qwen.keyAccount), "")
        XCTAssertFalse(draft.hasSavedKey)
        XCTAssertEqual(draft.keys[ASRProvider.qwen.keyAccount], "")
    }

    @MainActor
    func testASRKeyChangesMakeSaveButtonDirtyWithoutAutoWriting() async throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let keys = TestKeys()
        let account = ASRProvider.mimo.keyAccount
        let draft = SettingsDraft(writeKey: { keys.write($0, account: $1) })
        await draft.loadKeys(readKey: { keys.read($0) })
        draft.load(defaults: defaults)
        XCTAssertFalse(draft.dirty)
        draft.editKey("new-mimo-key", account: account)
        XCTAssertTrue(draft.dirty)
        XCTAssertEqual(keys.read(account), "")
        await draft.save(defaults: defaults)
        XCTAssertEqual(keys.read(account), "new-mimo-key")
        XCTAssertFalse(draft.dirty)
    }
}
