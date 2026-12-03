import Foundation
import Darwin

final class AppLog: @unchecked Sendable {
    static let shared = AppLog()
    private let lock = NSLock()
    private let directory: URL
    private let disabled: Bool
    private var maintenanceTask: Task<Void, Never>?
    let fileURL: URL

    private init() {
        directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".speakeasy/logs", isDirectory: true)
        fileURL = directory.appendingPathComponent("speakeasy.log")
        disabled =
            ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil ||
            Bundle.main.bundlePath.lowercased().contains(".xctest") ||
            NSClassFromString("XCTestCase") != nil
    }

    func info(_ message: String) {
        #if DEBUG
        fputs("[INFO] \(message)\n", stderr)
        #endif
    }

    func error(_ message: String) {
        write("ERROR", message)
    }

    func startMaintenance() {
        guard !disabled else { return }
        maintain()
        guard maintenanceTask == nil else { return }
        maintenanceTask = Task.detached { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(86_400)) } catch { return }
                self?.maintain()
            }
        }
    }

    static func errorOnly(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .filter { $0.contains(" [ERROR] ") }
            .map { String($0) + "\n" }
            .joined()
    }

    private func write(_ level: String, _ message: String) {
        guard !disabled else { return }
        let safeMessage = message.replacingOccurrences(of: "\n", with: " ")
        let line = "\(Self.timestamp()) [\(level)] \(String(safeMessage.prefix(2000)))\n"
        lock.lock()
        defer { lock.unlock() }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            rotateIfNeeded()
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                FileManager.default.createFile(atPath: fileURL.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: fileURL)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(line.utf8))
            try handle.close()
        } catch {
            fputs("speakeasy log failure: \(error.localizedDescription)\n", stderr)
        }
    }

    private func rotateIfNeeded() {
        let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = attributes?[.size] as? NSNumber
        guard size?.intValue ?? 0 > 1_000_000 else { return }
        let previous = directory.appendingPathComponent("speakeasy.log.1")
        try? FileManager.default.removeItem(at: previous)
        try? FileManager.default.moveItem(at: fileURL, to: previous)
    }

    private func maintain() {
        lock.lock()
        defer { lock.unlock() }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let previous = directory.appendingPathComponent("speakeasy.log.1")
            var errors = ""
            for url in [previous, fileURL] where FileManager.default.fileExists(atPath: url.path) {
                errors += Self.errorOnly(try String(contentsOf: url, encoding: .utf8))
            }
            try Data(errors.utf8).write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            try? FileManager.default.removeItem(at: previous)
        } catch {
            fputs("speakeasy log maintenance failure: \(error.localizedDescription)\n", stderr)
        }
    }

    private static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}
