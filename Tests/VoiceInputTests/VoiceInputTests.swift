import XCTest
import AppKit
import AVFoundation
@testable import VoiceInput

final class VoiceInputTests: XCTestCase {
    func testCaptureTimingMeasuresFirstAudioAndIgnoresLaterBuffers() {
        let timing = CaptureStartTiming(requestedAt: 100)
        XCTAssertEqual(timing.receiveFirstBuffer(now: 100.08)!, 0.08, accuracy: 0.00001)
        XCTAssertNil(timing.receiveFirstBuffer(now: 100.16))
    }

    func testSignalGateRejectsSilenceNoiseAndShortClicks() {
        let cases: [[Float]] = [
            Array(repeating: 0, count: 8192),
            Array(repeating: 0.01, count: 8192),
            [0, 0.99, 0.99, 0, 0, 0, 0, 0],
            [.nan, .infinity, 0, 0, 0, 0]
        ]
        for samples in cases {
            XCTAssertFalse(AudioSignalGate.decide(samples: samples).hasSpeech)
        }
    }

    func testSignalGateKeepsSpeechWithBackgroundAndPauses() {
        let background = Array(repeating: Float(0.005), count: 4096)
        let speech = Array(repeating: Float(0.12), count: 4096)
        let samples = background + speech + background + speech + background
        let decision = AudioSignalGate.decide(samples: samples)
        XCTAssertTrue(decision.hasSpeech)
        XCTAssertEqual(decision.ranges.count, 1)
        XCTAssertLessThan(decision.ranges[0].lowerBound, 4096)
        XCTAssertGreaterThan(decision.ranges[0].upperBound, 8192)
    }

    @MainActor
    func testNativeDictationCuesAreDecodableAndNotClipped() throws {
        for cue in [RecordingCue.start, .stop] {
            let fallback = try XCTUnwrap(cue.url)
            let sound = try XCTUnwrap(NSSound(contentsOf: fallback, byReference: false))
            XCTAssertGreaterThan(sound.duration, 0.15)
            XCTAssertLessThan(sound.duration, 0.5)
            XCTAssertNotNil(cue.sound)
            let file = try AVAudioFile(forReading: fallback)
            let buffer = try XCTUnwrap(
                AVAudioPCMBuffer(
                    pcmFormat: file.processingFormat,
                    frameCapacity: AVAudioFrameCount(file.length)
                )
            )
            try file.read(into: buffer)
            let channel = try XCTUnwrap(buffer.floatChannelData?[0])
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            XCTAssertLessThan(samples.map { abs($0) }.max()!, 0.95)
            XCTAssertGreaterThan(
                sqrt(samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)),
                0.02
            )
            XCTAssertLessThan(abs(samples.first!), 0.01)
            XCTAssertLessThan(abs(samples.last!), 0.01)
        }
        XCTAssertNotEqual(RecordingCue.start.url, RecordingCue.stop.url)
    }

    @MainActor
    func testClipboardPreservesMultipleItemsAndFormats() {
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let first = NSPasteboardItem()
        first.setString("original", forType: .string)
        first.setData(Data("<b>original</b>".utf8), forType: .html)
        let second = NSPasteboardItem()
        second.setString("second item", forType: .string)
        clipboard.writeObjects([first, second])
        let saved = ClipboardSnapshot(clipboard)
        clipboard.clearContents()
        clipboard.setString("dictation", forType: .string)
        saved.restore(to: clipboard)
        XCTAssertEqual(clipboard.pasteboardItems?.count, 2)
        XCTAssertEqual(clipboard.pasteboardItems?.first?.string(forType: .string), "original")
        XCTAssertEqual(clipboard.pasteboardItems?.last?.string(forType: .string), "second item")
        XCTAssertEqual(clipboard.pasteboardItems?.first?.data(forType: .html), Data("<b>original</b>".utf8))
    }
}

final class RecordingTests: XCTestCase {
    private final class ErrorBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Error?
        func set(_ error: Error) { lock.lock(); value = error; lock.unlock() }
        func get() -> Error? { lock.lock(); defer { lock.unlock() }; return value }
    }

    func testRecordingExcludesCueAndConvertsTo16kMono() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let format = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)
        )
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        buffer.frameLength = 4800
        buffer.floatChannelData![0].initialize(repeating: 0.8, count: 4800)
        let url = directory.appendingPathComponent("recording.wav")
        let capture = try RecordingCapture(format: format, url: url)
        for _ in 0..<5 { capture.append(buffer) }
        capture.begin()
        buffer.floatChannelData![0].update(repeating: 0.1, count: 4800)
        for _ in 0..<12 { capture.append(buffer) }
        capture.finish()
        let result = try AudioSamples.load(url)
        XCTAssertGreaterThan(result.count, 18800)
        XCTAssertLessThanOrEqual(result.count, 19200)
        XCTAssertLessThan(result.map { abs($0) }.max()!, 0.15)
        let recorded = try AVAudioFile(forReading: url)
        XCTAssertEqual(recorded.processingFormat.sampleRate, 16000)
        XCTAssertEqual(recorded.processingFormat.channelCount, 1)
    }

    func testPCMWaveEncodingPreservesHeaderAndSamples() {
        let data = PCM16.wave([0, 1, -1, .nan])
        XCTAssertEqual(data.count, 44 + 8)
        XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: data[8..<12], as: UTF8.self), "WAVE")
        XCTAssertEqual(Array(data.suffix(8)), [0, 0, 255, 127, 1, 128, 0, 0])
    }

    func testCaptureStopsAtConfiguredDurationLimit() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let format = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)
        )
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
        buffer.frameLength = 512
        let errors = ErrorBox()
        let capture = try RecordingCapture(
            format: format,
            url: directory.appendingPathComponent("limited.wav"),
            maximumDuration: 0.02,
            onFailure: { errors.set($0) }
        )
        capture.begin()
        for _ in 0..<2 { capture.append(buffer) }
        XCTAssertTrue(errors.get()?.localizedDescription.contains("3 分钟") == true)
    }
}

final class BrandingTests: XCTestCase {
    @MainActor
    func testMenuIconUsesSEMonogramAndAdaptsToMenuBar() throws {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "MenuBarIcon", withExtension: "svg", subdirectory: "Resources")
        )
        let svg = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(svg.contains("speakeasy SE"))
        let icon = SpeakeasyBrand.menuIcon
        XCTAssertTrue(icon.isValid)
        XCTAssertTrue(icon.isTemplate)
        XCTAssertEqual(icon.size, NSSize(width: 20, height: 20))
        let data = try XCTUnwrap(icon.tiffRepresentation)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
        var visible = false
        var transparent = false
        for x in stride(from: 0, to: bitmap.pixelsWide, by: 5) {
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 5) {
                let alpha = bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0
                visible = visible || alpha > 0.5
                transparent = transparent || alpha < 0.1
            }
        }
        XCTAssertTrue(visible)
        XCTAssertTrue(transparent)
    }
}
