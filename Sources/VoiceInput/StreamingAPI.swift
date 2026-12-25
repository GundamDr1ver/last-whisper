import Foundation

enum StreamingAPI {
    static func chatText(
        request: URLRequest,
        session: URLSession,
        totalTimeout: Duration,
        allowedFinishReasons: Set<String> = ["stop", "length"]
    ) async throws -> String {
        let connection = try SSEConnection(request: request, session: session)
        connection.start()
        var parser = SSEParser()
        let totalTask = Task.detached {
            do { try await Task.sleep(for: totalTimeout) } catch { return }
            guard !Task.isCancelled else { return }
            connection.expire(with: Failure("API 请求超时。"))
        }
        defer {
            totalTask.cancel()
            connection.cancel()
        }

        var decoder = ChatStreamDecoder(allowedFinishReasons: allowedFinishReasons)
        for try await data in connection.stream {
            for payload in parser.append(data) {
                try decoder.consume(payload)
            }
        }
        for payload in parser.finish() {
            try decoder.consume(payload)
        }
        if let plain = parser.unconsumedJSON {
            try decoder.consume(plain)
        }
        try decoder.validateCompletion()
        guard !decoder.text.isEmpty else { throw Failure("API 返回空文字。") }
        return decoder.text
    }
}

private struct SSEParser {
    private var buffer = Data()
    private var eventLines: [String] = []
    private var sawSSE = false
    private(set) var unconsumedJSON: String?

    mutating func append(_ data: Data) -> [String] {
        buffer.append(data)
        var payloads: [String] = []
        while let newline = buffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            let lineData = buffer[..<newline]
            let separator = buffer[newline]
            buffer.removeSubrange(...newline)
            if separator == 0x0D, buffer.first == 0x0A { buffer.removeFirst() }
            guard let line = String(data: lineData, encoding: .utf8) else { continue }
            if line.isEmpty {
                if !eventLines.isEmpty {
                    payloads.append(eventLines.joined(separator: "\n"))
                    eventLines.removeAll(keepingCapacity: true)
                }
                continue
            }
            if line.hasPrefix("data:") {
                sawSSE = true
                eventLines.append(String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces))
            }
        }
        return payloads
    }

    mutating func finish() -> [String] {
        var payloads: [String] = []
        if !buffer.isEmpty {
            let tail = String(data: buffer, encoding: .utf8) ?? ""
            if tail.hasPrefix("data:") {
                sawSSE = true
                eventLines.append(String(tail.dropFirst(5)).trimmingCharacters(in: .whitespaces))
            }
        }
        if !eventLines.isEmpty {
            payloads.append(eventLines.joined(separator: "\n"))
        } else if !sawSSE {
            let raw = (String(data: buffer, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.hasPrefix("{") { unconsumedJSON = raw }
        }
        buffer.removeAll(keepingCapacity: false)
        eventLines.removeAll()
        return payloads
    }
}

private struct ChatStreamDecoder {
    let allowedFinishReasons: Set<String>
    var text = ""
    private var finishReason: String?

    init(allowedFinishReasons: Set<String> = ["stop", "length"]) {
        self.allowedFinishReasons = allowedFinishReasons
    }

    mutating func consume(_ payload: String) throws {
        if payload == "[DONE]" { return }
        guard let data = payload.data(using: .utf8) else { return }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let error = object["error"] as? [String: Any] {
            throw Failure("API 返回错误：" + (error["message"] as? String ?? "未知错误"))
        }
        if let direct = object["text"] as? String {
            text += direct
        }
        guard let choices = object["choices"] as? [[String: Any]], let choice = choices.first else { return }
        if let reason = choice["finish_reason"] as? String { finishReason = reason }
        if let delta = choice["delta"] as? [String: Any], let content = delta["content"] as? String {
            text += content
        } else if let message = choice["message"] as? [String: Any], let content = message["content"] as? String {
            text += content
        }
    }

    func validateCompletion() throws {
        if let finishReason, !allowedFinishReasons.contains(finishReason) {
            throw Failure("API 未正常完成（\(finishReason)）。")
        }
    }
}

private final class SSEConnection: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let stream: AsyncThrowingStream<Data, Error>
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private var session: URLSession!
    private var task: URLSessionDataTask!
    private let lock = NSLock()
    private var finished = false
    private var receivedData = false

    init(request: URLRequest, session: URLSession) throws {
        var captured: AsyncThrowingStream<Data, Error>.Continuation!
        stream = AsyncThrowingStream { captured = $0 }
        continuation = captured
        super.init()
        let configuration = session.configuration
        configuration.timeoutIntervalForRequest = max(request.timeoutInterval, 2)
        self.session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.task = self.session.dataTask(with: request)
        continuation.onTermination = { [weak self] _ in self?.task.cancel() }
    }

    func start() { task.resume() }

    func cancel() {
        lock.lock()
        let wasFinished = finished
        lock.unlock()
        if !wasFinished { task.cancel() }
        finish()
        session.finishTasksAndInvalidate()
    }

    func expire(with error: Error) {
        finish(error)
        task.cancel()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            finish(CloudRecognition.httpFailure(code))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        receivedData = true
        let ended = finished
        lock.unlock()
        if !ended { continuation.yield(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            lock.lock()
            let hasData = receivedData
            lock.unlock()
            let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
            if hasData && cancelled { finish() } else { finish(error) }
        } else {
            finish()
        }
    }

    private func finish(_ error: Error? = nil) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        lock.unlock()
        if let error { continuation.finish(throwing: error) }
        else { continuation.finish() }
    }
}
