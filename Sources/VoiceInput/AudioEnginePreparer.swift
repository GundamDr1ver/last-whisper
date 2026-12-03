import Foundation
import AVFoundation

final class PreparedAudioEngine: @unchecked Sendable {
    let engine: AVAudioEngine
    let format: AVAudioFormat

    init(engine: AVAudioEngine, format: AVAudioFormat) {
        self.engine = engine
        self.format = format
    }
}

enum AudioEnginePreparer {
    static func prepare(timeout: TimeInterval = 2) async throws -> PreparedAudioEngine {
        try await run(timeout: timeout, failure: "未找到可用麦克风，已停止录音。") {
            guard AVCaptureDevice.default(for: .audio) != nil else {
                throw Failure("未找到可用麦克风，已停止录音。")
            }
            let engine = AVAudioEngine()
            let format = engine.inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw Failure("麦克风未准备好，已停止录音。")
            }
            engine.prepare()
            return PreparedAudioEngine(engine: engine, format: format)
        }
    }

    static func start(_ engine: AVAudioEngine, timeout: TimeInterval = 2) async throws {
        try await run(timeout: timeout, failure: "麦克风启动超时，已停止录音。") {
            try engine.start()
        }
    }

    private static func run<T: Sendable>(
        timeout: TimeInterval,
        failure: String,
        operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let gate = ContinuationGate(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                do { gate.succeed(try operation()) }
                catch { gate.fail(error) }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                gate.fail(Failure(failure))
            }
        }
    }
}

private final class ContinuationGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func succeed(_ value: T) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }

    func fail(_ error: Error) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(throwing: error)
    }
}
