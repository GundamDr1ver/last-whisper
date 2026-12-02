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
        guard samples.count >= frameSize * 4 else {
            return SpeechDecision(ranges: [], peakAmplitude: 0)
        }
        var levels: [Float] = []
        levels.reserveCapacity(samples.count / frameSize + 1)
        var peak: Float = 0
        for start in stride(from: 0, to: samples.count, by: frameSize) {
            let end = min(samples.count, start + frameSize)
            var energy: Float = 0
            for index in start..<end {
                let value = samples[index].isFinite ? samples[index] : 0
                peak = max(peak, abs(value))
                energy += value * value
            }
            levels.append(sqrt(energy / Float(end - start)))
        }
        guard peak >= absoluteFloor * 1.5 else {
            return SpeechDecision(ranges: [], peakAmplitude: peak)
        }
        let sorted = levels.sorted()
        let percentileIndex = min(sorted.count - 1, max(0, sorted.count / 5))
        let noiseFloor = sorted[percentileIndex]
        let threshold = max(absoluteFloor, noiseFloor * 1.6)
        var voiceFrames: [Int] = []
        for (index, level) in levels.enumerated() where level >= threshold {
            voiceFrames.append(index)
        }
        guard voiceFrames.count >= 3 else {
            return SpeechDecision(ranges: [], peakAmplitude: peak)
        }
        let lower = max(0, voiceFrames[0] * frameSize - 3200)
        let upper = min(samples.count, (voiceFrames[voiceFrames.count - 1] + 1) * frameSize + 4800)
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
