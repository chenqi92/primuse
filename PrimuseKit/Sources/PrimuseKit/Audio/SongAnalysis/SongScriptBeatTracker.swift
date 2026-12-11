import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

/// 整首一起做的节拍跟踪结果（帧号是 `SongScriptFeatureExtractor` 的帧，可以带小数）。
struct SongScriptBeatGrid: Equatable {
    var beatFrames: [Double]
    /// 每分钟几拍，按拍间隔的中位数算。
    var tempo: Double
    var stability: Double
    /// 拍点上的起音比平均强多少：散板、氛围乐接近 0。
    var clarity: Double
    var reliable: Bool
}

/// 离线节拍跟踪：起音包络 → 整首自相关加梳状求拍速 → 八度判定 → 动态规划定拍点（Ellis 2007）→ 亚帧细化。
///
/// 八度判定（#582：174 拍的鼓打贝斯不能折成 87）：拍速在快档与慢档（一半）之间拿不准时，按快档跟一遍拍，
/// 只看 3500 Hz 以下的起音（底鼓、军鼓，不含镲片），奇数拍与偶数拍各有几成「真有身体起音」。
/// 弱的那一组也有四成以上，说明快档每一拍都真有鼓（鼓打贝斯的底鼓、军鼓交替，四踩舞曲），取快档；
/// 否则快档多出来的那些拍只有镲片（例如 87 拍嘻哈的八分踩镲），取慢档。
enum SongScriptBeatTracker {
    static let minimumTempo = 60.0
    static let maximumTempo = 200.0
    /// 拍速先验：以 120 拍为中心、宽 1.4 个八度的对数高斯。故意很宽，不把 174 拉回 87。
    static let priorCenter = 120.0
    static let priorWidth = 1.4
    /// 动态规划里偏离周期的惩罚（拍速比的对数平方乘它）。
    static let tightness = 300.0
    /// 谱通量的峰相对真实起音的帧偏移：合成鼓点上（174、124、87 拍）拍点一律晚 8–11 ms，约 0.8 帧，这里扣回去。
    static let onsetLatency = -0.8

    static func estimate(
        onset rawOnset: [Float],
        body rawBody: [Float],
        audible: [Bool],
        frameRate: Double
    ) -> SongScriptBeatGrid? {
        let count = rawOnset.count
        guard count > Int(frameRate * 8), rawBody.count == count, audible.count == count else { return nil }
        let onset = normalizedOnset(rawOnset, frameRate: frameRate)
        let body = normalizedOnset(rawBody, frameRate: frameRate)
        guard let first = audible.firstIndex(of: true), let last = audible.lastIndex(of: true), last > first else {
            return nil
        }
        let maximumLag = Int((60 * frameRate / 50).rounded(.up)) * 4 + 2
        let correlation = autocorrelation(onset, maximumLag: maximumLag)
        guard let candidate = tempoCandidate(correlation: correlation, frameRate: frameRate) else { return nil }

        var tempo = candidate
        if tempo * 2 <= maximumTempo,
           fastTempoIsReal(fast: tempo * 2, onset: onset, body: body, frameRate: frameRate, active: first...last) {
            tempo *= 2
        } else if tempo / 2 >= minimumTempo,
                  !fastTempoIsReal(fast: tempo, onset: onset, body: body, frameRate: frameRate, active: first...last) {
            tempo /= 2
        }

        let period = 60 * frameRate / tempo
        let frames = track(onset: onset, period: period)
        let leading = Double(first) - period * 0.5
        let trailing = Double(last) + period
        var beats = frames.map { refine($0, onset: onset) }.filter { $0 >= leading && $0 <= trailing }
        guard beats.count >= 8 else { return nil }
        beats = beats.map { $0 + onsetLatency }

        var intervals: [Double] = []
        for index in 1..<beats.count { intervals.append(beats[index] - beats[index - 1]) }
        let median = intervals.sorted()[intervals.count / 2]
        guard median > 0 else { return nil }
        let regular = intervals.filter { $0 > median * 0.6 && $0 < median * 1.4 }
        let mean = regular.reduce(0, +) / Double(max(regular.count, 1))
        let spread = (regular.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(max(regular.count, 1))).squareRoot()
        let stability = min(max(1 - 5 * spread / max(mean, 1e-9), 0), 1)

        var atBeats = 0.0
        for beat in beats {
            let frame = Int(beat.rounded())
            atBeats += localMaximum(onset, around: frame, radius: 1)
        }
        atBeats /= Double(beats.count)
        let overall = onset[first...last].reduce(0, +) / Double(last - first + 1)
        let ratio = overall > 1e-9 ? atBeats / overall : 0
        let clarity = min(max((ratio - 1) / 3, 0), 1)
        return SongScriptBeatGrid(
            beatFrames: beats,
            tempo: 60 * frameRate / median,
            stability: stability,
            clarity: clarity,
            reliable: ratio >= 1.6 && stability >= 0.3
        )
    }

    // MARK: 起音包络

    /// 减去半秒滑动平均、负值截掉、按整首的标准差归一。
    static func normalizedOnset(_ raw: [Float], frameRate: Double) -> [Double] {
        let count = raw.count
        guard count > 0 else { return [] }
        var prefix = [Double](repeating: 0, count: count + 1)
        for index in 0..<count { prefix[index + 1] = prefix[index] + Double(raw[index]) }
        let half = max(1, Int(frameRate * 0.25))
        var result = [Double](repeating: 0, count: count)
        for index in 0..<count {
            let low = max(0, index - half)
            let high = min(count, index + half + 1)
            let mean = (prefix[high] - prefix[low]) / Double(high - low)
            result[index] = max(0, Double(raw[index]) - mean)
        }
        let mean = result.reduce(0, +) / Double(count)
        let deviation = (result.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(count)).squareRoot()
        guard deviation > 1e-12 else { return result }
        return result.map { $0 / deviation }
    }

    static func autocorrelation(_ values: [Double], maximumLag: Int) -> [Double] {
        let count = values.count
        var result = [Double](repeating: 0, count: maximumLag + 1)
        guard count > maximumLag + 1 else { return result }
        values.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for lag in 0...maximumLag {
                var sum = 0.0
                #if canImport(Accelerate)
                vDSP_dotprD(base, 1, base + lag, 1, &sum, vDSP_Length(count - lag))
                #else
                for index in 0..<(count - lag) { sum += base[index] * base[index + lag] }
                #endif
                result[lag] = sum / Double(count - lag)
            }
        }
        return result
    }

    /// 自相关的梳状和（一倍到四倍周期）乘拍速先验，取 60…200 拍里最大的那个周期，抛物线插值到小数帧。
    static func tempoCandidate(correlation: [Double], frameRate: Double) -> Double? {
        let shortest = max(2, Int((60 * frameRate / maximumTempo).rounded(.down)))
        let longest = Int((60 * frameRate / minimumTempo).rounded(.up))
        guard longest * 4 < correlation.count, shortest < longest else { return nil }
        var scores = [Double](repeating: 0, count: longest + 2)
        for lag in (shortest - 1)...(longest + 1) {
            var comb = 0.0
            for multiple in 1...4 where lag * multiple < correlation.count {
                comb += correlation[lag * multiple] / Double(multiple)
            }
            let bpm = 60 * frameRate / Double(lag)
            let octaves = log2(bpm / priorCenter) / priorWidth
            scores[lag] = comb * exp(-0.5 * octaves * octaves)
        }
        var best = shortest
        for lag in shortest...longest where scores[lag] > scores[best] { best = lag }
        guard scores[best] > 0 else { return nil }
        let left = scores[best - 1]
        let right = scores[best + 1]
        let curvature = left - 2 * scores[best] + right
        let shift = curvature < 0 ? min(max(0.5 * (left - right) / curvature, -0.5), 0.5) : 0
        return 60 * frameRate / (Double(best) + shift)
    }

    // MARK: 八度判定

    /// 按快档跟拍，看奇偶两组拍点上「真有身体起音」的比例，弱的那组够多才算快档是真的。
    static func fastTempoIsReal(
        fast: Double,
        onset: [Double],
        body: [Double],
        frameRate: Double,
        active: ClosedRange<Int>
    ) -> Bool {
        let support = bodySupport(fast: fast, onset: onset, body: body, frameRate: frameRate, active: active)
        guard let support else { return false }
        let slow = fast / 2
        var threshold = 0.4
        if slow < 72 { threshold = 0.3 }
        if fast > 185 { threshold = 0.6 }
        return support.strong >= 0.3 && support.weak >= threshold
    }

    static func bodySupport(
        fast: Double,
        onset: [Double],
        body: [Double],
        frameRate: Double,
        active: ClosedRange<Int>
    ) -> (strong: Double, weak: Double)? {
        let beats = track(onset: onset, period: 60 * frameRate / fast).filter { active.contains($0) }
        guard beats.count >= 8 else { return nil }
        let values = beats.map { localMaximum(body, around: $0, radius: 1) }
        let sorted = values.sorted()
        let reference = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))]
        let floor = max(0.5, 0.35 * reference)
        var hits = [0, 0]
        var totals = [0, 0]
        for (index, value) in values.enumerated() {
            totals[index % 2] += 1
            if value >= floor { hits[index % 2] += 1 }
        }
        let even = Double(hits[0]) / Double(max(totals[0], 1))
        let odd = Double(hits[1]) / Double(max(totals[1], 1))
        return (max(even, odd), min(even, odd))
    }

    // MARK: 动态规划

    /// C(t) = o(t) + max_τ (C(τ) − α·ln²((t−τ)/P))，τ ∈ [t − 2P, t − P/2]；从最后两拍里得分最高的帧回溯。
    static func track(onset: [Double], period: Double) -> [Int] {
        let count = onset.count
        guard count > 0, period >= 2 else { return [] }
        let shortest = max(1, Int((period / 2).rounded()))
        let longest = max(shortest + 1, Int((period * 2).rounded()))
        var penalty = [Double](repeating: 0, count: longest + 1)
        for gap in shortest...longest {
            let ratio = log(Double(gap) / period)
            penalty[gap] = -tightness * ratio * ratio
        }
        var score = [Double](repeating: 0, count: count)
        var back = [Int](repeating: -1, count: count)
        for frame in 0..<count {
            var best = -Double.infinity
            var from = -1
            let high = frame - shortest
            if high >= 0 {
                for previous in max(0, frame - longest)...high {
                    let value = score[previous] + penalty[frame - previous]
                    if value > best {
                        best = value
                        from = previous
                    }
                }
            }
            if from >= 0, best > -1 {
                score[frame] = onset[frame] + best
                back[frame] = from
            } else {
                score[frame] = onset[frame]
            }
        }
        let tail = max(0, count - Int((period * 2).rounded()))
        var end = tail
        for frame in tail..<count where score[frame] > score[end] { end = frame }
        var beats = [end]
        var cursor = end
        while back[cursor] >= 0 {
            cursor = back[cursor]
            beats.append(cursor)
        }
        return beats.reversed()
    }

    /// 在 ±2 帧里找起音包络的峰，抛物线插值到小数帧。
    static func refine(_ frame: Int, onset: [Double]) -> Double {
        let low = max(1, frame - 2)
        let high = min(onset.count - 2, frame + 2)
        guard low <= high else { return Double(frame) }
        var peak = frame
        for index in low...high where onset[index] > onset[min(max(peak, 0), onset.count - 1)] { peak = index }
        guard peak > 0, peak < onset.count - 1 else { return Double(peak) }
        let left = onset[peak - 1]
        let center = onset[peak]
        let right = onset[peak + 1]
        let curvature = left - 2 * center + right
        guard curvature < 0 else { return Double(peak) }
        return Double(peak) + min(max(0.5 * (left - right) / curvature, -0.5), 0.5)
    }

    static func localMaximum(_ values: [Double], around frame: Int, radius: Int) -> Double {
        guard !values.isEmpty else { return 0 }
        let low = min(max(0, frame - radius), values.count - 1)
        let high = min(values.count - 1, max(low, frame + radius))
        return values[low...high].max() ?? 0
    }

    // MARK: 强拍

    /// 每个相位上「色度变化（和弦多在小节头换）+ 低频起音 + 段落新奇度」比其余拍高多少，取最大的相位。
    /// 3/4 要比 4/4 高三成以上才选。
    static func downbeatPhase(
        chromaChange: [Double],
        lowOnset: [Double],
        novelty: [Double]
    ) -> (beatsPerBar: Int, phase: Int) {
        let count = chromaChange.count
        guard count >= 8, lowOnset.count == count, novelty.count == count else { return (4, 0) }
        let a = standardized(chromaChange)
        let b = standardized(lowOnset)
        let c = standardized(novelty)
        let combined = (0..<count).map { a[$0] + 0.6 * b[$0] + 0.6 * c[$0] }
        func best(meter: Int) -> (phase: Int, score: Double) {
            var result = (phase: 0, score: -Double.infinity)
            for phase in 0..<meter {
                var on = 0.0, onCount = 0.0, off = 0.0, offCount = 0.0
                for index in 0..<count {
                    if index % meter == phase {
                        on += combined[index]
                        onCount += 1
                    } else {
                        off += combined[index]
                        offCount += 1
                    }
                }
                let score = on / max(onCount, 1) - off / max(offCount, 1)
                if score > result.score { result = (phase, score) }
            }
            return result
        }
        let four = best(meter: 4)
        let three = best(meter: 3)
        if three.score > 0.3, three.score > four.score * 1.3 { return (3, three.phase) }
        return (4, four.phase)
    }

    static func standardized(_ values: [Double]) -> [Double] {
        guard !values.isEmpty else { return [] }
        let mean = values.reduce(0, +) / Double(values.count)
        let deviation = (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)).squareRoot()
        guard deviation > 1e-12 else { return values.map { _ in 0 } }
        return values.map { ($0 - mean) / deviation }
    }
}
