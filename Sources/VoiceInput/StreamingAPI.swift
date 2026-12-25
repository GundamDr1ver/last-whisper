import Foundation

/// Shared persistent low-latency HTTP transport for all online ASR & Polish calls.
/// Keeps DNS, TCP, TLS 1.3, and HTTP/2/HTTP/3 connections warm across ASR -> Polish
/// and across consecutive dictations.
final class PersistentHTTPTransport: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = PersistentHTTPTransport()

    private var _session: URLSession!
    var session: URLSession { _session }

    struct StreamHandle: @unchecked Sendable {
        let stream: AsyncThrowingStream<Data, Error>
        private let onCompleteEarly: @Sendable () -> Void
        private let onCancel: @Sendable (Error?) -> Void

        init(
            stream: AsyncThrowingStream<Data, Error>,
            onCompleteEarly: @escaping @Sendable () -> Void,
            onCancel: @escaping @Sendable (Error?) -> Void
        ) {
            self.stream = stream
            self.onCompleteEarly = onCompleteEarly
            self.onCancel = onCancel
        }

        func completeEarly() { onCompleteEarly() }
        func cancel(error: Error? = nil) { onCancel(error) }
    }

    private final class StreamState {
        let task: URLSessionDataTask
        let continuation: AsyncThrowingStream<Data, Error>.Continuation
        var finished = false
        var receivedData = false
        var draining = false
        var drainCancelWorkItem: DispatchWorkItem?

        init(task: URLSessionDataTask, continuation: AsyncThrowingStream<Data, Error>.Continuation) {
            self.task = task
            self.continuation = continuation
        }
    }

    private let lock = NSLock()
    private var streams: [Int: StreamState] = [:]
    private var lastWarmByOrigin: [String: TimeInterval] = [:]
    private let prewarmCooldown: TimeInterval = 15
    private let drainGraceInterval: TimeInterval = 0.3

    private override init() {
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpMaximumConnectionsPerHost = 6
        config.waitsForConnectivity = false
        config.networkServiceType = .responsiveData
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 180

        let queue = OperationQueue()
        queue.name = "local.voiceinput.http-transport"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInteractive

        _session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }

    func openStream(for request: URLRequest) -> StreamHandle {
        var captured: AsyncThrowingStream<Data, Error>.Continuation!
        let stream = AsyncThrowingStream<Data, Error> { captured = $0 }
        let task = _session.dataTask(with: request)
        task.priority = URLSessionTask.highPriority
        let taskID = task.taskIdentifier
        let state = StreamState(task: task, continuation: captured)

        lock.lock()
        streams[taskID] = state
        lock.unlock()

        captured.onTermination = { [weak self] _ in
            self?.handleTermination(taskID: taskID)
        }

        task.resume()

        return StreamHandle(
            stream: stream,
            onCompleteEarly: { [weak self] in
                self?.completeEarly(taskID: taskID)
            },
            onCancel: { [weak self] error in
                self?.cancelStream(taskID: taskID, error: error)
            }
        )
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let result = try await _session.data(for: request)
        markHostActive(request.url)
        return result
    }

    /// Proactively opens DNS + TCP + TLS 1.3 + HTTP/2 connection to the API origin
    /// using a lightweight HEAD request with no auth or body.
    func prewarm(url: URL?, force: Bool = false) {
        guard let url, let (originKey, rootURL) = Self.originInfo(for: url) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if !force, let last = lastWarmByOrigin[originKey], now - last < prewarmCooldown {
            lock.unlock()
            return
        }
        lastWarmByOrigin[originKey] = now
        lock.unlock()

        var req = URLRequest(url: rootURL)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 3
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let task = _session.dataTask(with: req) { [weak self] _, response, _ in
            guard let self else { return }
            let completedAt = ProcessInfo.processInfo.systemUptime
            self.lock.lock()
            if response != nil {
                self.lastWarmByOrigin[originKey] = completedAt
            } else {
                // Allow retry sooner if network probe failed.
                self.lastWarmByOrigin[originKey] = completedAt - (self.prewarmCooldown - 5)
            }
            self.lock.unlock()
        }
        task.priority = URLSessionTask.lowPriority
        task.resume()
    }

    func markHostActive(_ url: URL?) {
        guard let url, let (originKey, _) = Self.originInfo(for: url) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        lastWarmByOrigin[originKey] = now
        lock.unlock()
    }

    private static func originInfo(for url: URL) -> (String, URL)? {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let portPart = url.port.map { ":\($0)" } ?? ""
        let key = "\(scheme)://\(host)\(portPart)"
        guard let root = URL(string: key + "/") else { return nil }
        return (key, root)
    }

    private func handleTermination(taskID: Int) {
        lock.lock()
        guard let state = streams[taskID] else { lock.unlock(); return }
        // If we exited early on [DONE]/finish_reason, let the response drain briefly
        // so the keep-alive TCP/HTTP2 socket returns cleanly to the pool.
        if state.draining { lock.unlock(); return }
        let shouldCancel = !state.finished
        state.finished = true
        lock.unlock()
        if shouldCancel { state.task.cancel() }
    }

    private func completeEarly(taskID: Int) {
        lock.lock()
        guard let state = streams[taskID] else { lock.unlock(); return }
        state.draining = true
        let shouldFinish = !state.finished
        state.finished = true
        let workItem = DispatchWorkItem { [weak self] in
            self?.cancelDrainingTask(taskID: taskID)
        }
        state.drainCancelWorkItem?.cancel()
        state.drainCancelWorkItem = workItem
        lock.unlock()

        if shouldFinish { state.continuation.finish() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + drainGraceInterval, execute: workItem)
    }

    private func cancelDrainingTask(taskID: Int) {
        lock.lock()
        guard let state = streams[taskID] else { lock.unlock(); return }
        state.drainCancelWorkItem = nil
        let task = state.task
        lock.unlock()
        task.cancel()
    }

    private func cancelStream(taskID: Int, error: Error?) {
        lock.lock()
        guard let state = streams[taskID] else { lock.unlock(); return }
        state.drainCancelWorkItem?.cancel()
        state.drainCancelWorkItem = nil
        state.draining = false
        let shouldFinish = !state.finished
        state.finished = true
        let task = state.task
        lock.unlock()

        task.cancel()
        if shouldFinish {
            if let error { state.continuation.finish(throwing: error) }
            else { state.continuation.finish() }
        }
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        let state = streams[dataTask.taskIdentifier]
        lock.unlock()
        guard let state else {
            completionHandler(.allow)
            return
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            finishState(taskID: dataTask.taskIdentifier, state: state, error: CloudClient.httpFailure(code))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard let state = streams[dataTask.taskIdentifier] else { lock.unlock(); return }
        state.receivedData = true
        let shouldYield = !state.finished && !state.draining
        lock.unlock()
        if shouldYield { state.continuation.yield(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard let state = streams.removeValue(forKey: task.taskIdentifier) else { lock.unlock(); return }
        state.drainCancelWorkItem?.cancel()
        state.drainCancelWorkItem = nil
        let alreadyFinished = state.finished
        let hasData = state.receivedData
        state.finished = true
        lock.unlock()

        if error == nil {
            markHostActive(task.originalRequest?.url)
        }
        guard !alreadyFinished else { return }
        if let error {
            let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
            if hasData && cancelled {
                state.continuation.finish()
            } else {
                state.continuation.finish(throwing: error)
            }
        } else {
            state.continuation.finish()
        }
    }

    private func finishState(taskID: Int, state: StreamState, error: Error?) {
        lock.lock()
        guard !state.finished else { lock.unlock(); return }
        state.finished = true
        lock.unlock()
        if let error { state.continuation.finish(throwing: error) }
        else { state.continuation.finish() }
    }
}

enum StreamingAPI {
    static func chatText(
        request: URLRequest,
        session: URLSession = PersistentHTTPTransport.shared.session,
        totalTimeout: Duration
    ) async throws -> String {
        let handle: PersistentHTTPTransport.StreamHandle
        var ephemeralHolder: EphemeralSSEConnection?
        if session === PersistentHTTPTransport.shared.session || session === URLSession.shared {
            handle = PersistentHTTPTransport.shared.openStream(for: request)
        } else {
            let conn = EphemeralSSEConnection(request: request, session: session)
            ephemeralHolder = conn
            handle = conn.start()
        }

        var parser = SSEParser()
        let totalTask = Task.detached {
            do { try await Task.sleep(for: totalTimeout) } catch { return }
            guard !Task.isCancelled else { return }
            handle.cancel(error: Failure("API 请求超时。"))
        }

        var completedNormally = false
        defer {
            totalTask.cancel()
            if !completedNormally {
                handle.cancel(error: nil)
            }
            ephemeralHolder?.invalidate()
        }

        var decoder = ChatStreamDecoder()
        var exitedEarly = false
        for try await data in handle.stream {
            for payload in parser.append(data) {
                if try decoder.consume(payload) {
                    exitedEarly = true
                    completedNormally = true
                    handle.completeEarly()
                    break
                }
            }
            if exitedEarly { break }
        }
        if !exitedEarly {
            for payload in parser.finish() {
                if try decoder.consume(payload) { break }
            }
            if let plain = parser.unconsumedJSON {
                _ = try decoder.consume(plain)
            }
            completedNormally = true
        }
        try decoder.validateCompletion()
        guard !decoder.text.isEmpty else { throw Failure("API 返回空文字。") }
        return decoder.text
    }
}

/// Linear-time O(N) SSE line parser using a read offset instead of shifting the buffer per line.
struct SSEParser {
    private var buffer = Data()
    private var readOffset = 0
    private var eventLines: [String] = []
    private var sawSSE = false
    private var rawAccumulator = Data()
    private(set) var unconsumedJSON: String?

    mutating func append(_ data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        if !sawSSE {
            rawAccumulator.append(data)
        }
        buffer.append(data)
        var payloads: [String] = []
        let count = buffer.count

        while readOffset < count {
            var newlineIndex: Int?
            buffer.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                for i in readOffset..<count {
                    let b = base[i]
                    if b == 0x0A || b == 0x0D {
                        newlineIndex = i
                        break
                    }
                }
            }
            guard let newline = newlineIndex else { break }

            let lineData = buffer[readOffset..<newline]
            let separator = buffer[newline]
            readOffset = newline + 1
            if separator == 0x0D, readOffset < count, buffer[readOffset] == 0x0A {
                readOffset += 1
            }

            if lineData.isEmpty {
                if !eventLines.isEmpty {
                    payloads.append(eventLines.joined(separator: "\n"))
                    eventLines.removeAll(keepingCapacity: true)
                }
                continue
            }

            guard let line = String(data: lineData, encoding: .utf8) else { continue }
            if line.hasPrefix("data:") {
                if !sawSSE {
                    sawSSE = true
                    rawAccumulator.removeAll(keepingCapacity: false)
                }
                let value = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                eventLines.append(value)
            }
        }

        if readOffset > 0 {
            if readOffset >= buffer.count {
                buffer.removeAll(keepingCapacity: true)
            } else if readOffset >= 4096 || readOffset * 2 >= buffer.count {
                buffer.removeSubrange(0..<readOffset)
            } else {
                return payloads
            }
            readOffset = 0
        }
        return payloads
    }

    mutating func finish() -> [String] {
        var payloads: [String] = []
        let tailSlice = readOffset < buffer.count ? buffer[readOffset..<buffer.count] : Data()
        if !tailSlice.isEmpty {
            let tail = String(data: tailSlice, encoding: .utf8) ?? ""
            if tail.hasPrefix("data:") {
                sawSSE = true
                rawAccumulator.removeAll(keepingCapacity: false)
                eventLines.append(tail.dropFirst(5).trimmingCharacters(in: .whitespaces))
            }
        }
        if !eventLines.isEmpty {
            payloads.append(eventLines.joined(separator: "\n"))
        } else if !sawSSE && !rawAccumulator.isEmpty {
            let raw = (String(data: rawAccumulator, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.hasPrefix("{") { unconsumedJSON = raw }
        }
        buffer.removeAll(keepingCapacity: false)
        rawAccumulator.removeAll(keepingCapacity: false)
        readOffset = 0
        eventLines.removeAll()
        return payloads
    }
}

struct ChatStreamDecoder {
    var text = ""
    private var finishReason: String?

    /// Returns `true` when the stream has reached a terminal completion marker
    /// (`[DONE]`, Anthropic `message_stop`, or OpenAI `finish_reason` with non-empty output).
    mutating func consume(_ payload: String) throws -> Bool {
        if payload == "[DONE]" { return true }
        guard let data = payload.data(using: .utf8) else { return false }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }

        if let error = object["error"] as? [String: Any] {
            throw Failure("API 返回错误：" + (error["message"] as? String ?? "未知错误"))
        }

        // Anthropic SSE & plain JSON events
        if let eventType = object["type"] as? String {
            switch eventType {
            case "content_block_delta":
                if let delta = object["delta"] as? [String: Any],
                   let deltaText = delta["text"] as? String {
                    text += deltaText
                }
                return false
            case "message_delta":
                if let delta = object["delta"] as? [String: Any],
                   let reason = delta["stop_reason"] as? String,
                   ["end_turn", "max_tokens", "stop_sequence"].contains(reason),
                   !text.isEmpty {
                    return true
                }
                return false
            case "message_stop":
                return true
            case "error":
                let msg = (object["error"] as? [String: Any])?["message"] as? String ?? "未知错误"
                throw Failure("Anthropic API 错误：\(msg)")
            default:
                break
            }
        }
        if let blocks = object["content"] as? [[String: Any]], object["choices"] == nil {
            for block in blocks where (block["type"] as? String) == "text" {
                if let blockText = block["text"] as? String {
                    text += blockText
                }
            }
            return false
        }

        // Direct text payload
        if let direct = object["text"] as? String {
            text += direct
        }

        // OpenAI-compatible Chat Completions SSE / plain JSON
        guard let choices = object["choices"] as? [[String: Any]], let choice = choices.first else {
            return false
        }
        if let delta = choice["delta"] as? [String: Any], let content = delta["content"] as? String {
            text += content
        } else if let message = choice["message"] as? [String: Any], let content = message["content"] as? String {
            text += content
        }
        if let reason = choice["finish_reason"] as? String, !reason.isEmpty {
            finishReason = reason
            if reason == "stop" || reason == "length" {
                return !text.isEmpty
            }
            try validateCompletion()
        }
        return false
    }

    func validateCompletion() throws {
        if let finishReason, !["stop", "length"].contains(finishReason) {
            throw Failure("API 未正常完成（\(finishReason)）。")
        }
    }
}

/// Fallback one-off SSE connection used only when callers/tests inject a custom URLSession (e.g. URLProtocol mocks).
private final class EphemeralSSEConnection: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let request: URLRequest
    private let baseSession: URLSession
    private var session: URLSession!
    private var task: URLSessionDataTask!
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation!
    private let lock = NSLock()
    private var finished = false
    private var receivedData = false

    init(request: URLRequest, session: URLSession) {
        self.request = request
        self.baseSession = session
        super.init()
    }

    func start() -> PersistentHTTPTransport.StreamHandle {
        var captured: AsyncThrowingStream<Data, Error>.Continuation!
        let stream = AsyncThrowingStream<Data, Error> { captured = $0 }
        continuation = captured

        let configuration = baseSession.configuration
        configuration.timeoutIntervalForRequest = max(request.timeoutInterval, 2)
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        task = session.dataTask(with: request)
        captured.onTermination = { [weak self] _ in self?.task.cancel() }
        task.resume()

        return PersistentHTTPTransport.StreamHandle(
            stream: stream,
            onCompleteEarly: { [weak self] in
                self?.finish()
                self?.task.cancel()
            },
            onCancel: { [weak self] error in
                self?.finish(error)
                self?.task.cancel()
            }
        )
    }

    func invalidate() {
        session?.finishTasksAndInvalidate()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            finish(CloudClient.httpFailure(code))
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
