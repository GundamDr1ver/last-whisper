import Foundation
import AVFoundation

/// Convert microphone audio once to 16 kHz mono Float32 directly in memory,
/// avoiding disk WAV write/flush/read/re-resample overhead on the critical stop path.
final class RecordingCapture: @unchecked Sendable {
    static let maximumDuration: TimeInterval = 180
    let url: URL?
    private var file: AVAudioFile?
    private let converter: AVAudioConverter?
    private let target: AVAudioFormat
    private var conversionBuffer: AVAudioPCMBuffer?
    private let lock = NSLock()
    private var accepting = false
    private var finished = false
    private var samples: [Float] = []
    private let maximumSamples: Int
    private let onFailure: @Sendable (Error) -> Void

    init(
        format: AVAudioFormat,
        url: URL? = nil,
        maximumDuration: TimeInterval = RecordingCapture.maximumDuration,
        onFailure: @escaping @Sendable (Error) -> Void = { _ in }
    ) throws {
        self.url = url
        self.onFailure = onFailure
        self.maximumSamples = max(1, Int(maximumDuration * 16000))
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false) else {
            throw Failure("麦克风音频格式无法转换。")
        }
        self.target = target
        let alreadyTarget = format.sampleRate == 16000
            && format.channelCount == 1
            && format.commonFormat == .pcmFormatFloat32
            && !format.isInterleaved
        if alreadyTarget {
            self.converter = nil
        } else {
            guard let converter = AVAudioConverter(from: format, to: target) else {
                throw Failure("麦克风音频格式无法转换。")
            }
            self.converter = converter
        }
        if let url {
            self.file = try AVAudioFile(
                forWriting: url,
                settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 16000,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false
                ]
            )
        }
        // Pre-reserve ~10 seconds of 16 kHz mono audio (~640 KB) to avoid early reallocations.
        self.samples.reserveCapacity(min(maximumSamples, 160_000))
    }

    func begin() {
        lock.lock()
        accepting = true
        lock.unlock()
    }

    func append(_ input: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, accepting else { return }
        do {
            let output: AVAudioPCMBuffer
            if let converter {
                let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * 16000 / input.format.sampleRate)) + 32
                let reusable: AVAudioPCMBuffer
                if let existing = conversionBuffer, existing.frameCapacity >= capacity {
                    existing.frameLength = 0
                    reusable = existing
                } else {
                    guard let allocated = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
                        throw Failure("无法分配录音缓冲。")
                    }
                    conversionBuffer = allocated
                    reusable = allocated
                }
                var supplied = false
                var error: NSError?
                let status = converter.convert(to: reusable, error: &error) { _, state in
                    if supplied { state.pointee = .noDataNow; return nil }
                    supplied = true
                    state.pointee = .haveData
                    return input
                }
                if status == .error { throw error ?? Failure("录音转换失败。") as NSError }
                output = reusable
            } else {
                output = input
            }

            let frameCount = Int(output.frameLength)
            guard frameCount > 0 else { return }
            guard samples.count + frameCount <= maximumSamples else {
                throw Failure("单次录音不能超过 3 分钟，请缩短后重试。")
            }
            if let channel = output.floatChannelData?[0] {
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: frameCount))
            }
            if let file {
                try file.write(from: output)
            }
        } catch {
            finished = true
            file = nil
            samples.removeAll(keepingCapacity: false)
            onFailure(error)
        }
    }

    /// Freezes capture immediately and moves the in-memory 16 kHz Float32 samples out in O(1) time.
    func finishAndTakeSamples() -> [Float] {
        lock.lock()
        finished = true
        file = nil
        var taken: [Float] = []
        swap(&taken, &samples)
        lock.unlock()
        return taken
    }

    func finish() {
        lock.lock()
        finished = true
        file = nil
        samples.removeAll(keepingCapacity: false)
        lock.unlock()
    }
}

enum AudioSamples {
    static func load(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0 else { return [] }
        guard file.length <= AVAudioFramePosition(RecordingCapture.maximumDuration * 16000 + 16000),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw Failure("录音过长或无法读取。")
        }
        try file.read(into: buffer)
        if buffer.format.sampleRate == 16000,
           buffer.format.channelCount == 1,
           buffer.format.commonFormat == .pcmFormatFloat32,
           !buffer.format.isInterleaved,
           let channel = buffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: buffer.format, to: target),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(ceil(Double(buffer.frameLength) * 16000 / buffer.format.sampleRate)) + 32) else {
            throw Failure("音频格式无法转换。")
        }
        var used = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if used { state.pointee = .endOfStream; return nil }
            used = true
            state.pointee = .haveData
            return buffer
        }
        guard status != .error, let channel = output.floatChannelData?[0] else {
            throw error ?? Failure("音频转换失败。") as NSError
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }
}

enum RecordingRecognition {
    static func transcribe(
        _ samples: [Float],
        wavURL: URL? = nil,
        settings: AppSettings,
        key: String,
        session: URLSession = CloudClient.sharedSession
    ) async throws -> String {
        let decision = AudioSignalGate.decide(samples: samples)
        guard let first = decision.ranges.first, let last = decision.ranges.last else { return "" }
        let speech = samples[first.lowerBound..<last.upperBound]
        try Task.checkCancellation()
        switch settings.asrMode {
        case .local:
            guard let pack = settings.asrLocalPack else {
                throw Failure("未选择有效的本地语音识别模型。")
            }
            let leadSilence: Int
            let trailSilence: Int
            switch pack.engine {
            case .sherpaOnnxOffline:
                // say-it rule (`pad_silence_for_sherpa`): 160 ms lead + 320 ms trail silence at 16 kHz.
                leadSilence = 2560
                trailSilence = 5120
            case .sherpaOnnxOnline:
                // say-it rule: 400 ms trailing silence at 16 kHz before finishing stream.
                leadSilence = 0
                trailSilence = 6400
            default:
                leadSilence = 0
                trailSilence = 0
            }
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("speakeasy-asr-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: tempURL) }
            try PCM16.wave(speech, leadSilenceSamples: leadSilence, trailSilenceSamples: trailSilence).write(to: tempURL)
            return try await LocalInference.transcribe(wavURL: tempURL, pack: pack)
        case .online:
            let wave = PCM16.wave(speech)
            return try await CloudClient.transcribe(wave: wave, settings: settings, key: key, session: session)
        }
    }
}

enum PCM16 {
    static func encode(_ samples: [Float]) -> Data {
        encode(samples[...])
    }

    static func encode(_ samples: ArraySlice<Float>) -> Data {
        let count = samples.count
        var data = Data(count: count * 2)
        guard count > 0 else { return data }
        data.withUnsafeMutableBytes { dstRaw in
            let dst = dstRaw.bindMemory(to: Int16.self)
            samples.withUnsafeBufferPointer { src in
                writeSamples(src: src, dst: dst.baseAddress!)
            }
        }
        return data
    }

    static func wave(_ samples: [Float]) -> Data {
        wave(samples[...])
    }

    /// Single-allocation 16 kHz mono 16-bit PCM WAV encoder with optional zero-cost silence padding.
    static func wave(
        _ samples: ArraySlice<Float>,
        leadSilenceSamples: Int = 0,
        trailSilenceSamples: Int = 0
    ) -> Data {
        let lead = max(0, leadSilenceSamples)
        let trail = max(0, trailSilenceSamples)
        let totalSamples = lead + samples.count + trail
        let pcmByteCount = totalSamples * 2
        var data = Data(count: 44 + pcmByteCount)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            let header = base.assumingMemoryBound(to: UInt8.self)
            // "RIFF"
            header[0] = 0x52; header[1] = 0x49; header[2] = 0x46; header[3] = 0x46
            writeLE(UInt32(pcmByteCount + 36), to: base, offset: 4)
            // "WAVEfmt "
            header[8] = 0x57; header[9] = 0x41; header[10] = 0x56; header[11] = 0x45
            header[12] = 0x66; header[13] = 0x6D; header[14] = 0x74; header[15] = 0x20
            writeLE(UInt32(16), to: base, offset: 16)
            writeLE(UInt16(1), to: base, offset: 20)
            writeLE(UInt16(1), to: base, offset: 22)
            writeLE(UInt32(16000), to: base, offset: 24)
            writeLE(UInt32(32000), to: base, offset: 28)
            writeLE(UInt16(2), to: base, offset: 32)
            writeLE(UInt16(16), to: base, offset: 34)
            // "data"
            header[36] = 0x64; header[37] = 0x61; header[38] = 0x74; header[39] = 0x61
            writeLE(UInt32(pcmByteCount), to: base, offset: 40)

            if !samples.isEmpty {
                let pcmDst = base.advanced(by: 44 + lead * 2).assumingMemoryBound(to: Int16.self)
                samples.withUnsafeBufferPointer { src in
                    writeSamples(src: src, dst: pcmDst)
                }
            }
        }
        return data
    }

    @inline(__always)
    private static func writeLE<T: FixedWidthInteger>(_ value: T, to base: UnsafeMutableRawPointer, offset: Int) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { src in
            base.advanced(by: offset).copyMemory(from: src.baseAddress!, byteCount: MemoryLayout<T>.size)
        }
    }

    @inline(__always)
    private static func writeSamples(src: UnsafeBufferPointer<Float>, dst: UnsafeMutablePointer<Int16>) {
        guard let srcBase = src.baseAddress else { return }
        let count = src.count
        for i in 0..<count {
            let s = srcBase[i]
            let scaled = (s.isFinite ? s : 0) * 32767.0
            let clamped = scaled >= 32767.0 ? Int16(32767) : (scaled <= -32768.0 ? Int16(-32768) : Int16(scaled))
            dst[i] = clamped.littleEndian
        }
    }
}
