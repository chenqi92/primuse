import Accelerate
import Foundation

/// Find distinct local rises in the peak envelope, keeping only the strongest
/// examples. The time is measured on the envelope, never on raw zero crossings.
final class TrackInspectionAttacks {
    private static let width = 96
    private static let center = 32
    private let step: Int
    private let seconds: Double
    private var envelope = [Float](repeating: 0, count: width * 2)
    private var position = 0
    private var steps = 0
    private var pending = 0
    private var peak: Float = 0
    private var examples: [TrackInspection.Attack] = []

    init(rate: Double) {
        step = Int((rate / 1000).rounded())
        seconds = Double(step) / rate
    }

    func append(_ samples: [Float], count: Int) {
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < count {
                let size = min(count - offset, step - pending)
                var local: Float = 0
                vDSP_maxmgv(base + offset, 1, &local, vDSP_Length(size))
                peak = max(local, peak)
                offset += size
                pending += size
                if pending == step {
                    push(peak)
                    peak = 0
                    pending = 0
                }
            }
        }
    }

    func finish() -> [TrackInspection.Attack] {
        if pending > 0 { push(peak) }
        for _ in 1..<(Self.width - Self.center) { push(0) }
        return examples.sorted { $0.time < $1.time }
    }

    private func push(_ value: Float) {
        envelope[position] = value
        envelope[position + Self.width] = value
        position = (position + 1) % Self.width
        steps += 1
        let index = steps - Self.width + Self.center
        guard index >= Self.center else { return }
        let hit = position + Self.center
        let level = envelope[hit]
        guard level > 0.0001, level > envelope[hit - 1], level >= envelope[hit + 1] else { return }
        var baseline: Float = 0, localMax: Float = 0
        envelope.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            vDSP_maxv(base + position, 1, &baseline, 12)
            vDSP_maxv(base + position + 12, 1, &localMax, 37)
        }
        let rise = level - baseline
        guard level == localMax, rise > level * 0.25 else { return }
        let time = Double(index) * seconds
        let near = examples.firstIndex { abs($0.time - time) < 0.75 }
        if let near, examples[near].rise >= rise { return }
        if near == nil, examples.count == 12, examples.allSatisfy({ $0.rise >= rise }) { return }

        let trace = Array(envelope[position..<(position + Self.width)])
        let lower = baseline + rise * 0.1
        let upper = baseline + rise * 0.9
        var start = Self.center
        while start > 0, trace[start - 1] > lower { start -= 1 }
        let end = (start...Self.center).first { trace[$0] >= upper } ?? Self.center
        let attack = TrackInspection.Attack(time: time, envelope: trace, sampleSeconds: seconds,
                                            peakIndex: Self.center, riseStart: start, riseEnd: end, rise: rise)
        if let near { examples[near] = attack }
        else {
            examples.append(attack)
            if examples.count > 12, let weakest = examples.indices.min(by: { examples[$0].rise < examples[$1].rise }) {
                examples.remove(at: weakest)
            }
        }
    }
}
