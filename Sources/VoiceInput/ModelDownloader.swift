import Foundation
import CryptoKit

enum ModelDownloadState: Equatable, Sendable {
    case notInstalled
    case downloading(progress: Double, downloadedBytes: Int64, totalBytes: Int64, bytesPerSecond: Double)
    case verifying(file: String)
    case installed
    case paused(progress: Double, downloadedBytes: Int64, totalBytes: Int64)
    case failed(message: String)
}

/// High-speed downloader for say-it official ModelScope model packs.
///
/// Key optimizations vs. naive `AsyncBytes` loop:
/// 1. Uses `URLSessionDataDelegate` / `URLSessionDownloadTask` with raw `Data` buffers
///    (zero per-byte async iterator overhead).
/// 2. Connects directly to `modelscope.cn` (`connectionProxyDictionary = [:]`) to avoid
///    routing domestic traffic through a slow overseas system proxy, falling back to the
///    system proxy if direct connection fails.
/// 3. Splits files >= 8 MB into up to 6 concurrent HTTP `Range` connections for maximum
///    domestic CDN throughput, with automatic single-stream fallback.
/// 4. Sends `User-Agent: SayIt` (required by ModelScope to avoid HTTP 403 on large files).
@MainActor
final class ModelDownloadManager: ObservableObject {
    static let shared = ModelDownloadManager()

    @Published private(set) var states: [String: ModelDownloadState] = [:]
    private var activeTasks: [String: Task<Void, Never>] = [:]

    nonisolated static var modelsRoot: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("speakeasy/models", isDirectory: true)
    }

    nonisolated static func packDirectory(for pack: ModelPackSpec) -> URL {
        modelsRoot.appendingPathComponent(pack.id, isDirectory: true)
    }

    nonisolated static func primaryModelURL(for pack: ModelPackSpec) -> URL {
        packDirectory(for: pack).appendingPathComponent(pack.primaryModelFile)
    }

    nonisolated static func isInstalled(_ pack: ModelPackSpec) -> Bool {
        let dir = packDirectory(for: pack)
        let fm = FileManager.default
        return pack.files.allSatisfy { file in
            let url = dir.appendingPathComponent(file.path)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? NSNumber else {
                return false
            }
            return size.int64Value == file.sizeBytes
        }
    }

    private static func partialBytes(for pack: ModelPackSpec) -> Int64 {
        let dir = packDirectory(for: pack)
        let fm = FileManager.default
        return pack.files.reduce(0) { total, file in
            let target = dir.appendingPathComponent(file.path)
            let part = dir.appendingPathComponent(file.path + ".part")
            if let size = (try? fm.attributesOfItem(atPath: target.path))?[.size] as? NSNumber,
               size.int64Value == file.sizeBytes {
                return total + file.sizeBytes
            }
            if let size = (try? fm.attributesOfItem(atPath: part.path))?[.size] as? NSNumber {
                return total + min(size.int64Value, file.sizeBytes)
            }
            return total
        }
    }

    init() {
        refreshAllStates()
    }

    func refreshAllStates() {
        for pack in ModelCatalog.all {
            if activeTasks[pack.id] != nil { continue }
            if Self.isInstalled(pack) {
                states[pack.id] = .installed
            } else {
                let partial = Self.partialBytes(for: pack)
                if partial > 0 {
                    let fraction = pack.totalBytes > 0 ? Double(partial) / Double(pack.totalBytes) : 0
                    states[pack.id] = .paused(progress: fraction, downloadedBytes: partial, totalBytes: pack.totalBytes)
                } else {
                    states[pack.id] = .notInstalled
                }
            }
        }
    }

    func state(for pack: ModelPackSpec) -> ModelDownloadState {
        states[pack.id] ?? (Self.isInstalled(pack) ? .installed : .notInstalled)
    }

    func startDownload(_ pack: ModelPackSpec) {
        guard activeTasks[pack.id] == nil else { return }
        if Self.isInstalled(pack) {
            states[pack.id] = .installed
            return
        }
        let total = pack.totalBytes
        let initial = Self.partialBytes(for: pack)
        states[pack.id] = .downloading(
            progress: total > 0 ? Double(initial) / Double(total) : 0,
            downloadedBytes: initial,
            totalBytes: total,
            bytesPerSecond: 0
        )
        let task = Task { [weak self] in
            do {
                try await Self.downloadPack(pack) { [weak self] newState in
                    Task { @MainActor [weak self] in
                        // Guard against stale async callbacks overwriting terminal states (.installed / .failed / .paused).
                        guard let self, self.activeTasks[pack.id] != nil else { return }
                        self.states[pack.id] = newState
                    }
                }
                guard let self, !Task.isCancelled else { return }
                self.activeTasks[pack.id] = nil
                self.states[pack.id] = .installed
                AppLog.shared.info("Model pack installed: \(pack.id)")
            } catch is CancellationError {
                guard let self else { return }
                self.activeTasks[pack.id] = nil
                let partial = Self.partialBytes(for: pack)
                self.states[pack.id] = partial > 0
                    ? .paused(progress: total > 0 ? Double(partial) / Double(total) : 0, downloadedBytes: partial, totalBytes: total)
                    : .notInstalled
            } catch {
                guard let self else { return }
                self.activeTasks[pack.id] = nil
                self.states[pack.id] = .failed(message: error.localizedDescription)
                AppLog.shared.error("Model pack download failed id=\(pack.id): \(error.localizedDescription)")
            }
        }
        activeTasks[pack.id] = task
    }

    func pauseDownload(_ pack: ModelPackSpec) {
        activeTasks[pack.id]?.cancel()
    }

    func cancelAndDelete(_ pack: ModelPackSpec) {
        activeTasks[pack.id]?.cancel()
        activeTasks[pack.id] = nil
        let dir = Self.packDirectory(for: pack)
        try? FileManager.default.removeItem(at: dir)
        states[pack.id] = .notInstalled
    }

    // MARK: - Fast Download Implementation

    private static let parallelThreshold: Int64 = 8 * 1024 * 1024 // 8 MB
    private static let segmentCount = 6

    private static func makeSession(direct: Bool) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 3600
        config.httpMaximumConnectionsPerHost = 8
        config.waitsForConnectivity = false
        config.httpAdditionalHeaders = ["User-Agent": "SayIt"]
        if direct {
            // Bypass system proxy so domestic ModelScope CDN connects directly at full speed.
            config.connectionProxyDictionary = [:]
        }
        return URLSession(configuration: config)
    }

    private static func downloadPack(
        _ pack: ModelPackSpec,
        onState: @escaping @Sendable (ModelDownloadState) -> Void
    ) async throws {
        let dir = packDirectory(for: pack)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fm = FileManager.default
        let totalPackBytes = pack.totalBytes
        var completedBytes: Int64 = 0

        for file in pack.files {
            try Task.checkCancellation()
            let target = dir.appendingPathComponent(file.path)
            if let size = (try? fm.attributesOfItem(atPath: target.path))?[.size] as? NSNumber,
               size.int64Value == file.sizeBytes {
                completedBytes += file.sizeBytes
                continue
            }
            guard let url = URL(string: file.url), url.scheme == "https" else {
                throw Failure("无效的模型下载地址：\(file.path)")
            }
            let part = dir.appendingPathComponent(file.path + ".part")
            let tracker = SpeedTracker(baseBytes: completedBytes, totalBytes: totalPackBytes, onState: onState)

            // Prefer direct connection for modelscope.cn; fall back to system proxy on failure.
            let modes = url.host?.lowercased().contains("modelscope") == true ? [true, false] : [false, true]
            var lastError: Error?
            var succeeded = false
            for direct in modes {
                try Task.checkCancellation()
                do {
                    if file.sizeBytes >= parallelThreshold {
                        try await downloadParallel(url: url, part: part, totalSize: file.sizeBytes, direct: direct, tracker: tracker)
                    } else {
                        try await downloadSingle(url: url, part: part, totalSize: file.sizeBytes, direct: direct, tracker: tracker)
                    }
                    succeeded = true
                    break
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastError = error
                }
            }
            guard succeeded else {
                throw lastError ?? Failure("模型下载失败：\(file.path)")
            }

            onState(.verifying(file: file.path))
            let digest = try await Task.detached(priority: .utility) {
                try sha256(of: part)
            }.value
            guard digest == file.sha256.lowercased() else {
                try? fm.removeItem(at: part)
                throw Failure("文件校验失败（SHA256 不匹配）：\(file.path)")
            }
            try? fm.removeItem(at: target)
            try fm.moveItem(at: part, to: target)
            completedBytes += file.sizeBytes
        }
    }

    private static func downloadSingle(
        url: URL,
        part: URL,
        totalSize: Int64,
        direct: Bool,
        tracker: SpeedTracker
    ) async throws {
        let session = makeSession(direct: direct)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: url)
        req.setValue("SayIt", forHTTPHeaderField: "User-Agent")
        let delegate = SingleFileDelegate(partURL: part, totalSize: totalSize, tracker: tracker)
        try await delegate.run(request: req, session: session)
    }

    private static func downloadParallel(
        url: URL,
        part: URL,
        totalSize: Int64,
        direct: Bool,
        tracker: SpeedTracker
    ) async throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: part.path) {
            fm.createFile(atPath: part.path, contents: nil)
        }
        let prealloc = try FileHandle(forWritingTo: part)
        try prealloc.truncate(atOffset: UInt64(totalSize))
        try prealloc.close()

        let chunkSize = (totalSize + Int64(segmentCount) - 1) / Int64(segmentCount)
        let ranges: [(Int64, Int64)] = (0..<segmentCount).compactMap { index in
            let start = Int64(index) * chunkSize
            guard start < totalSize else { return nil }
            let end = min(totalSize - 1, start + chunkSize - 1)
            return (start, end)
        }

        let session = makeSession(direct: direct)
        defer { session.finishTasksAndInvalidate() }

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for (start, end) in ranges {
                    group.addTask {
                        try Task.checkCancellation()
                        var req = URLRequest(url: url)
                        req.setValue("SayIt", forHTTPHeaderField: "User-Agent")
                        req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                        let delegate = RangeSegmentDelegate(
                            partURL: part,
                            startOffset: start,
                            expectedLength: end - start + 1,
                            tracker: tracker
                        )
                        try await delegate.run(request: req, session: session)
                    }
                }
                try await group.waitForAll()
            }
        } catch is RangeNotSupportedError {
            tracker.resetFileProgress()
            try await downloadSingle(url: url, part: part, totalSize: totalSize, direct: direct, tracker: tracker)
        }
    }

    nonisolated private static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: 4 * 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

private struct RangeNotSupportedError: Error {}

private final class SpeedTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let baseBytes: Int64
    private let totalBytes: Int64
    private let onState: @Sendable (ModelDownloadState) -> Void
    private var fileBytes: Int64 = 0
    private var lastReport = Date()
    private var lastBytes: Int64 = 0
    private var smoothedBPS: Double = 0

    init(baseBytes: Int64, totalBytes: Int64, onState: @escaping @Sendable (ModelDownloadState) -> Void) {
        self.baseBytes = baseBytes
        self.totalBytes = totalBytes
        self.onState = onState
    }

    func resetFileProgress() {
        lock.lock()
        fileBytes = 0
        lastBytes = 0
        lastReport = Date()
        lock.unlock()
    }

    func add(_ delta: Int64) {
        lock.lock()
        fileBytes += delta
        let now = Date()
        let elapsed = now.timeIntervalSince(lastReport)
        guard elapsed >= 0.2 else {
            lock.unlock()
            return
        }
        let deltaBytes = fileBytes - lastBytes
        let instantBPS = Double(deltaBytes) / elapsed
        smoothedBPS = smoothedBPS == 0 ? instantBPS : (smoothedBPS * 0.65 + instantBPS * 0.35)
        lastReport = now
        lastBytes = fileBytes
        let current = baseBytes + fileBytes
        let progress = totalBytes > 0 ? min(1.0, Double(current) / Double(totalBytes)) : 0
        let bps = smoothedBPS
        lock.unlock()
        onState(.downloading(progress: progress, downloadedBytes: current, totalBytes: totalBytes, bytesPerSecond: bps))
    }
}

private final class RangeSegmentDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let partURL: URL
    private let startOffset: Int64
    private let expectedLength: Int64
    private let tracker: SpeedTracker
    private let lock = NSLock()
    private var fileHandle: FileHandle?
    private var received: Int64 = 0
    private var continuation: CheckedContinuation<Void, Error>?
    private var task: URLSessionDataTask?
    private var finished = false

    init(partURL: URL, startOffset: Int64, expectedLength: Int64, tracker: SpeedTracker) {
        self.partURL = partURL
        self.startOffset = startOffset
        self.expectedLength = expectedLength
        self.tracker = tracker
    }

    func run(request: URLRequest, session: URLSession) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.lock()
                self.continuation = cont
                let delegateSession = URLSession(configuration: session.configuration, delegate: self, delegateQueue: nil)
                let task = delegateSession.dataTask(with: request)
                self.task = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.lock.lock()
            let t = self.task
            self.lock.unlock()
            t?.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            finish(.failure(Failure("模型下载无响应。")), session: session)
            completionHandler(.cancel)
            return
        }
        if http.statusCode == 200 {
            finish(.failure(RangeNotSupportedError()), session: session)
            completionHandler(.cancel)
            return
        }
        guard http.statusCode == 206 else {
            finish(.failure(Failure("模型下载失败（HTTP \(http.statusCode)）。")), session: session)
            completionHandler(.cancel)
            return
        }
        do {
            let handle = try FileHandle(forWritingTo: partURL)
            try handle.seek(toOffset: UInt64(startOffset))
            lock.lock()
            self.fileHandle = handle
            lock.unlock()
            completionHandler(.allow)
        } catch {
            finish(.failure(error), session: session)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard !finished, let handle = fileHandle else { lock.unlock(); return }
        lock.unlock()
        do {
            try handle.write(contentsOf: data)
            lock.lock()
            received += Int64(data.count)
            lock.unlock()
            tracker.add(Int64(data.count))
        } catch {
            dataTask.cancel()
            finish(.failure(error), session: session)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            let isCancel = (error as? URLError)?.code == .cancelled
            finish(.failure(isCancel ? CancellationError() : error), session: session)
            return
        }
        lock.lock()
        let got = received
        lock.unlock()
        guard got == expectedLength else {
            finish(.failure(Failure("分段下载不完整（\(got)/\(expectedLength)）。")), session: session)
            return
        }
        finish(.success(()), session: session)
    }

    private func finish(_ result: Result<Void, Error>, session: URLSession) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let handle = fileHandle
        fileHandle = nil
        let cont = continuation
        continuation = nil
        lock.unlock()
        try? handle?.close()
        session.finishTasksAndInvalidate()
        switch result {
        case .success: cont?.resume()
        case .failure(let err): cont?.resume(throwing: err)
        }
    }
}

private final class SingleFileDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let partURL: URL
    private let totalSize: Int64
    private let tracker: SpeedTracker
    private let lock = NSLock()
    private var fileHandle: FileHandle?
    private var received: Int64 = 0
    private var continuation: CheckedContinuation<Void, Error>?
    private var task: URLSessionDataTask?
    private var finished = false

    init(partURL: URL, totalSize: Int64, tracker: SpeedTracker) {
        self.partURL = partURL
        self.totalSize = totalSize
        self.tracker = tracker
    }

    func run(request: URLRequest, session: URLSession) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.lock()
                self.continuation = cont
                let delegateSession = URLSession(configuration: session.configuration, delegate: self, delegateQueue: nil)
                let task = delegateSession.dataTask(with: request)
                self.task = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.lock.lock()
            let t = self.task
            self.lock.unlock()
            t?.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            finish(.failure(Failure("模型下载失败（HTTP \(code)）。")), session: session)
            completionHandler(.cancel)
            return
        }
        do {
            let fm = FileManager.default
            if !fm.fileExists(atPath: partURL.path) { fm.createFile(atPath: partURL.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: partURL)
            try handle.truncate(atOffset: 0)
            lock.lock()
            self.fileHandle = handle
            lock.unlock()
            completionHandler(.allow)
        } catch {
            finish(.failure(error), session: session)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard !finished, let handle = fileHandle else { lock.unlock(); return }
        lock.unlock()
        do {
            try handle.write(contentsOf: data)
            lock.lock()
            received += Int64(data.count)
            lock.unlock()
            tracker.add(Int64(data.count))
        } catch {
            dataTask.cancel()
            finish(.failure(error), session: session)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            let isCancel = (error as? URLError)?.code == .cancelled
            finish(.failure(isCancel ? CancellationError() : error), session: session)
            return
        }
        lock.lock()
        let got = received
        lock.unlock()
        guard got == totalSize else {
            finish(.failure(Failure("文件下载不完整（\(got)/\(totalSize)）。")), session: session)
            return
        }
        finish(.success(()), session: session)
    }

    private func finish(_ result: Result<Void, Error>, session: URLSession) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let handle = fileHandle
        fileHandle = nil
        let cont = continuation
        continuation = nil
        lock.unlock()
        try? handle?.close()
        session.finishTasksAndInvalidate()
        switch result {
        case .success: cont?.resume()
        case .failure(let err): cont?.resume(throwing: err)
        }
    }
}
