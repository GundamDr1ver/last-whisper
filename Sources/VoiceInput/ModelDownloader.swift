import Foundation
import CryptoKit

enum ModelDownloadState: Equatable, Sendable {
    case notInstalled
    case downloading(progress: Double, downloadedBytes: Int64, totalBytes: Int64)
    case verifying(file: String)
    case installed
    case paused(progress: Double, downloadedBytes: Int64, totalBytes: Int64)
    case failed(message: String)
}

/// Manages selective downloading, resumable `.part` files, SHA256 verification,
/// and deletion for say-it official model packs.
/// Matches say-it's `model_download.rs`: sends `User-Agent: SayIt` for ModelScope,
/// supports HTTP Range resume, single-flight per pack ID, and atomic install.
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
            totalBytes: total
        )
        let task = Task { [weak self] in
            do {
                try await Self.downloadPack(pack) { [weak self] newState in
                    Task { @MainActor [weak self] in
                        self?.states[pack.id] = newState
                    }
                }
                guard let self, !Task.isCancelled else { return }
                self.states[pack.id] = .installed
                self.activeTasks[pack.id] = nil
                AppLog.shared.info("Model pack installed: \(pack.id)")
            } catch is CancellationError {
                guard let self else { return }
                let partial = Self.partialBytes(for: pack)
                self.states[pack.id] = partial > 0
                    ? .paused(progress: total > 0 ? Double(partial) / Double(total) : 0, downloadedBytes: partial, totalBytes: total)
                    : .notInstalled
                self.activeTasks[pack.id] = nil
            } catch {
                guard let self else { return }
                self.states[pack.id] = .failed(message: error.localizedDescription)
                self.activeTasks[pack.id] = nil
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

    private static func downloadPack(
        _ pack: ModelPackSpec,
        onState: @escaping @Sendable (ModelDownloadState) -> Void
    ) async throws {
        let dir = packDirectory(for: pack)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fm = FileManager.default
        let totalPackBytes = pack.totalBytes
        var completedBytes: Int64 = 0

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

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
            var offset: Int64 = 0
            if let existing = (try? fm.attributesOfItem(atPath: part.path))?[.size] as? NSNumber {
                offset = existing.int64Value
                if offset >= file.sizeBytes {
                    try? fm.removeItem(at: part)
                    offset = 0
                }
            }

            var request = URLRequest(url: url)
            request.setValue("SayIt", forHTTPHeaderField: "User-Agent")
            if offset > 0 {
                request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
            }

            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw Failure("模型下载无响应：\(file.path)")
            }
            if http.statusCode == 416 {
                try? fm.removeItem(at: part)
                throw Failure("断点续传位置无效，请重试下载。")
            }
            guard (200..<300).contains(http.statusCode) else {
                throw Failure("模型下载失败（HTTP \(http.statusCode)）：\(file.path)")
            }
            if http.statusCode == 200 && offset > 0 {
                try? fm.removeItem(at: part)
                offset = 0
            }
            if !fm.fileExists(atPath: part.path) {
                fm.createFile(atPath: part.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: part)
            defer { try? handle.close() }
            if offset > 0 { try handle.seekToEnd() } else { try handle.truncate(atOffset: 0) }

            var buffer = Data()
            buffer.reserveCapacity(64 * 1024)
            var currentBytes = offset
            var lastReport = Date.distantPast

            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count >= 64 * 1024 {
                    try Task.checkCancellation()
                    try handle.write(contentsOf: buffer)
                    currentBytes += Int64(buffer.count)
                    buffer.removeAll(keepingCapacity: true)
                    let now = Date()
                    if now.timeIntervalSince(lastReport) >= 0.1 {
                        lastReport = now
                        let totalSoFar = completedBytes + currentBytes
                        let progress = totalPackBytes > 0 ? min(1.0, Double(totalSoFar) / Double(totalPackBytes)) : 0
                        onState(.downloading(progress: progress, downloadedBytes: totalSoFar, totalBytes: totalPackBytes))
                    }
                }
            }
            if !buffer.isEmpty {
                try handle.write(contentsOf: buffer)
                currentBytes += Int64(buffer.count)
            }
            try handle.close()

            onState(.verifying(file: file.path))
            let digest = try sha256(of: part)
            guard digest == file.sha256.lowercased() else {
                try? fm.removeItem(at: part)
                throw Failure("文件校验失败（SHA256 不匹配）：\(file.path)")
            }
            try? fm.removeItem(at: target)
            try fm.moveItem(at: part, to: target)
            completedBytes += file.sizeBytes
        }
    }

    private static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
