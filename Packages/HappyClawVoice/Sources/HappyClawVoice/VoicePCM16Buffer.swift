import Foundation
import HappyClawKit

/// 在录音线程收集 16 kHz 单声道样本，在录音结束后生成一个 WAV 请求体。
final class VoicePCM16Buffer: @unchecked Sendable {
    static let sampleRate = 16_000
    static let minimumSamples = 1_600
    static let maximumSamples = sampleRate * 300

    private let lock = NSLock()
    private var samples: [Float] = []
    private let capacity: Int

    init(capacity: Int = VoicePCM16Buffer.maximumSamples) {
        self.capacity = max(0, capacity)
    }

    func append(_ input: [Float]) {
        lock.withLock {
            let remaining = capacity - samples.count
            guard remaining > 0 else { return }
            samples.append(contentsOf: input.prefix(remaining))
        }
    }

    func finish() -> Data? {
        let captured = lock.withLock {
            let snapshot = samples
            samples.removeAll(keepingCapacity: false)
            return snapshot
        }
        guard captured.count >= Self.minimumSamples else { return nil }
        return PCM16WAVEncoder.encodeWAV(samples: captured, sampleRate: Self.sampleRate)
    }

    func discard() {
        lock.withLock { samples.removeAll(keepingCapacity: false) }
    }
}
