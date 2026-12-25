import Foundation

/// Runs downloaded say-it local ASR & Polish models via external local binaries when available
/// (bundled in `Contents/Helpers/` or installed on `PATH`), using say-it's exact prompt format,
/// think-block stripping, and long-text chunking.
enum LocalInference {
    static func transcribe(wavURL: URL, pack: ModelPackSpec) async throws -> String {
        guard ModelDownloadManager.isInstalled(pack) else {
            throw Failure("本地语音模型「\(pack.name)」尚未下载，请在设置中点击下载。")
        }
        let dir = ModelDownloadManager.packDirectory(for: pack)
        switch pack.engine {
        case .sherpaOnnxOffline:
            guard let binary = findExecutable(named: ["sherpa-onnx-offline"]) else {
                throw Failure("未检测到本地推理引擎 sherpa-onnx-offline。请将其放入 PATH 或应用 Helpers 目录，或切换为在线 ASR。")
            }
            let modelPath = dir.appendingPathComponent(pack.primaryModelFile).path
            let tokensPath = dir.appendingPathComponent("tokens.txt").path
            // Both SenseVoice Small and Fun-ASR-Nano CTC use OfflineSenseVoiceModelConfig in say-it.
            let args = [
                "--tokens=\(tokensPath)",
                "--sense-voice-model=\(modelPath)",
                "--sense-voice-use-itn=true",
                "--sense-voice-language=auto",
                "--num-threads=4",
                wavURL.path
            ]
            let output = try await runProcess(binary: binary, args: args)
            let cleaned = extractTranscript(from: output)
            guard !cleaned.isEmpty else { throw Failure("本地 ASR 未识别出文字。") }
            return cleaned

        case .sherpaOnnxOnline:
            guard let binary = findExecutable(named: ["sherpa-onnx"]) else {
                throw Failure("未检测到本地推理引擎 sherpa-onnx。请将其放入 PATH 或应用 Helpers 目录，或切换为在线 ASR。")
            }
            let encoder = dir.appendingPathComponent("encoder.int8.onnx").path
            let decoder = dir.appendingPathComponent("decoder.int8.onnx").path
            let tokens = dir.appendingPathComponent("tokens.txt").path
            let output = try await runProcess(binary: binary, args: [
                "--tokens=\(tokens)",
                "--encoder=\(encoder)",
                "--decoder=\(decoder)",
                "--num-threads=2",
                wavURL.path
            ])
            let cleaned = extractTranscript(from: output)
            guard !cleaned.isEmpty else { throw Failure("本地 ASR 未识别出文字。") }
            return cleaned

        case .transcribeCpp:
            guard let binary = findExecutable(named: ["transcribe-cli", "transcribe-cpp"]) else {
                throw Failure("未检测到本地推理引擎 transcribe-cli。请将其放入 PATH 或应用 Helpers 目录，或切换为在线 ASR。")
            }
            let modelPath = dir.appendingPathComponent(pack.primaryModelFile).path
            let output = try await runProcess(binary: binary, args: ["-m", modelPath, "-f", wavURL.path])
            let cleaned = extractTranscript(from: output)
            guard !cleaned.isEmpty else { throw Failure("本地 ASR 未识别出文字。") }
            return cleaned

        case .llamaCpp:
            throw Failure("所选模型不是语音识别模型。")
        }
    }

    static func polish(
        _ text: String,
        pack: ModelPackSpec,
        level: SayItRules.PolishLevel,
        appName: String = ""
    ) async throws -> String {
        guard ModelDownloadManager.isInstalled(pack) else {
            throw Failure("本地润色模型「\(pack.name)」尚未下载，请在设置中点击下载。")
        }
        guard let binary = findExecutable(named: ["llama-completion", "llama-cli"]) else {
            throw Failure("未检测到本地推理引擎 llama-completion。请执行 brew install llama.cpp 或切换为在线润色。")
        }
        let modelPath = ModelDownloadManager.primaryModelURL(for: pack).path
        let threshold = SayItRules.chunkThreshold(forModelID: pack.id)
        let chunks = SayItRules.splitIntoChunks(text, threshold: threshold)
        var results: [String] = []
        results.reserveCapacity(chunks.count)
        for chunk in chunks {
            try Task.checkCancellation()
            let prompt = SayItRules.renderLocalPrompt(text: chunk, level: level, appName: appName)
            let maxPredict = min(2048, max(512, chunk.count * 4 + 512))
            let ctxSize = min(8192, max(1536, prompt.utf8.count + maxPredict + 256))
            let raw = try await runProcess(binary: binary, args: [
                "-m", modelPath,
                "-c", "\(ctxSize)",
                "-n", "\(maxPredict)",
                "--temp", "0",
                "-no-cnv",
                "--no-display-prompt",
                "-p", prompt
            ])
            let cleaned = SayItRules.stripThinkAndIntentTag(raw)
            results.append(cleaned.isEmpty ? chunk : cleaned)
        }
        return results.joined(separator: "")
    }

    private final class ExecutableCache: @unchecked Sendable {
        private let lock = NSLock()
        private var cache: [String: String] = [:]
        func get(_ key: String) -> String? {
            lock.lock()
            defer { lock.unlock() }
            return cache[key]
        }
        func set(_ key: String, _ value: String) {
            lock.lock()
            cache[key] = value
            lock.unlock()
        }
    }

    private static let executableCache = ExecutableCache()

    private static func findExecutable(named names: [String]) -> String? {
        let fm = FileManager.default
        let cacheKey = names.joined(separator: "|")
        if let cached = executableCache.get(cacheKey), fm.isExecutableFile(atPath: cached) {
            return cached
        }
        let helpersRoot = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers").path
        let cwdHelpers = (fm.currentDirectoryPath as NSString).appendingPathComponent(".helpers")
        let searchDirs = [
            (helpersRoot as NSString).appendingPathComponent("transcribe"),
            (helpersRoot as NSString).appendingPathComponent("sherpa"),
            (helpersRoot as NSString).appendingPathComponent("llama"),
            helpersRoot,
            (cwdHelpers as NSString).appendingPathComponent("transcribe"),
            (cwdHelpers as NSString).appendingPathComponent("sherpa"),
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin"
        ]
        for name in names {
            for dir in searchDirs {
                let candidate = (dir as NSString).appendingPathComponent(name)
                if fm.isExecutableFile(atPath: candidate) {
                    executableCache.set(cacheKey, candidate)
                    return candidate
                }
            }
        }
        return nil
    }

    private static func extractTranscript(from raw: String) -> String {
        let lines = raw
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if let jsonLine = lines.last(where: { $0.hasPrefix("{") && $0.contains("\"text\"") }),
           let data = jsonLine.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let text = obj["text"] as? String {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return lines.last ?? ""
    }

    private static func runProcess(binary: String, args: [String]) async throws -> String {
        let box = ProcessBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: binary)
                    process.arguments = args
                    let stdout = Pipe()
                    let stderr = Pipe()
                    process.standardOutput = stdout
                    process.standardError = stderr
                    if !box.set(process) {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        try process.run()
                        // Drain stdout and stderr concurrently to avoid 64 KB pipe stalls.
                        let group = DispatchGroup()
                        var outData = Data()
                        var errData = Data()
                        group.enter()
                        DispatchQueue.global(qos: .userInitiated).async {
                            outData = stdout.fileHandleForReading.readDataToEndOfFile()
                            group.leave()
                        }
                        group.enter()
                        DispatchQueue.global(qos: .utility).async {
                            errData = stderr.fileHandleForReading.readDataToEndOfFile()
                            group.leave()
                        }
                        process.waitUntilExit()
                        group.wait()
                        if box.isCancelled {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        guard process.terminationStatus == 0 else {
                            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            continuation.resume(throwing: Failure("本地模型运行失败（\(process.terminationStatus)）：\(String(errText.prefix(200)))"))
                            return
                        }
                        continuation.resume(returning: String(data: outData, encoding: .utf8) ?? "")
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    private final class ProcessBox: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func set(_ process: Process) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if cancelled { return false }
            self.process = process
            return true
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let running = process
            lock.unlock()
            if let running, running.isRunning {
                running.terminate()
            }
        }
    }
}
