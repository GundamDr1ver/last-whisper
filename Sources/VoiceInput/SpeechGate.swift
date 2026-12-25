import Foundation

struct SpeechDecision: Sendable {
    let ranges: [Range<Int>]
    let peakAmplitude: Float
    var hasSpeech: Bool { !ranges.isEmpty }
}

/// Lightweight deterministic gate: no CoreML model, no startup weight loading.
enum AudioSignalGate {
    static let frameSize = 512
    static let absoluteFloor: Float = 0.0015

    static func decide(samples: [Float]) -> SpeechDecision {
        let total = samples.count
        guard total >= frameSize * 4 else {
            return SpeechDecision(ranges: [], peakAmplitude: 0)
        }
        let frameCount = (total + frameSize - 1) / frameSize
        var levels = [Float]()
        levels.reserveCapacity(frameCount)
        var peak: Float = 0

        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var start = 0
            while start < total {
                let end = min(total, start + frameSize)
                var energy: Float = 0
                var localPeak: Float = peak
                var i = start
                while i < end {
                    let raw = base[i]
                    let value = raw.isFinite ? raw : 0
                    let mag = abs(value)
                    if mag > localPeak { localPeak = mag }
                    energy += value * value
                    i += 1
                }
                peak = localPeak
                levels.append(sqrt(energy / Float(end - start)))
                start = end
            }
        }

        guard peak >= absoluteFloor * 1.5 else {
            return SpeechDecision(ranges: [], peakAmplitude: peak)
        }

        let sorted = levels.sorted()
        let percentileIndex = min(sorted.count - 1, max(0, sorted.count / 5))
        let noiseFloor = sorted[percentileIndex]
        let threshold = max(absoluteFloor, noiseFloor * 1.6)

        var firstVoice = -1
        var lastVoice = -1
        var voiceCount = 0
        for index in 0..<levels.count where levels[index] >= threshold {
            if firstVoice == -1 { firstVoice = index }
            lastVoice = index
            voiceCount += 1
        }
        guard voiceCount >= 3 else {
            return SpeechDecision(ranges: [], peakAmplitude: peak)
        }

        let lower = max(0, firstVoice * frameSize - 3200)
        let upper = min(total, (lastVoice + 1) * frameSize + 4800)
        return SpeechDecision(ranges: [lower..<upper], peakAmplitude: peak)
    }
}

enum SpeechGate {
    static let shared = SignalGate()
}

actor SignalGate {
    func analyze(_ samples: [Float]) -> SpeechDecision {
        AudioSignalGate.decide(samples: samples)
    }
}
