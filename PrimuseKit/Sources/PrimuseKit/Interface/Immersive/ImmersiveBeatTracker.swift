import Foundation

/// 全屏效果从频谱里读出来的一帧摘要：整体能量、低频、频谱重心，加上从低频起伏里找到的鼓点、
/// 鼓点后迅速衰减的包络，以及最近几拍推出来的拍速。
///
/// 频段按对数频率从低到高排（手机与 Mac 32 段、电视 96 段），这里只看相对位置，不依赖段数。
public struct ImmersiveAudioFeatures: Equatable, Sendable {
    public var energy: Double = 0
    public var bass: Double = 0
    /// 能量在频率轴上的重心：0 是最低频，1 是最高频。
    public var centroid: Double = ImmersiveBeatTracker.restingCentroid
    /// 这一帧检测到鼓点时是它的力度（0…1），其余帧是 0。
    public var beat: Double = 0
    /// 鼓点那一刻接近 1，之后约 0.2 秒衰减一半。
    public var pulse: Double = 0
    /// 最近几拍的间隔折算出的拍速（每秒几拍，折进 1.3…2.6 这一个八度）；拍数不够时为 nil。
    public var beatsPerSecond: Double?
    /// 最近几拍的间隔有多整齐：1 是严丝合缝，0 是乱的或还没有拍子。
    public var steadiness: Double = 0
    /// 低、中、高三段（`ImmersiveAudioRegister`）这一帧的起音力度（0…1），没有起音时是 0。
    /// 低段就是 `beat`；中段多是军鼓与人声的字头，高段多是镲片。
    public var onsets: [Double] = [0, 0, 0]
    /// 这一刻在这首歌自己的响度范围里排在哪儿：0 是最近最安静的段落，1 是最响的段落，按零点几秒平滑。
    /// 母带压得很平的歌整首的整体电平只差几个百分点，按绝对值看不出主歌与副歌，所以按最近的起伏展开。
    public var intensity: Double = 0
    /// 低、中、高三段各自在自己的范围里排在哪儿，算法同 `intensity`。前奏只有钢琴时中段高、低段低。
    public var registerIntensity: [Double] = [0, 0, 0]
    /// 低、中、高三段这一帧的平均电平（0…1，未展开），用来分辨某一段是真的没声音还是一直很平。
    public var registerLevels: [Double] = [0, 0, 0]
    /// 音色比这首歌最近十几秒的平常亮多少：-1…1（频谱重心偏离均值多少个标准差，压进这个区间）。
    public var brightnessShift: Double = 0

    public init() {}
}

/// 频谱按对数频率分成的三段，全屏效果里按声部分工用。
public enum ImmersiveAudioRegister: Int, CaseIterable, Sendable {
    /// 最低的六分之一：底鼓、贝斯。
    case low
    /// 到八分之五：军鼓、人声、大部分旋律乐器。
    case mid
    /// 其余：镲片、齿音、空气感。
    case high

    /// 这一段在 `count` 个频段里占哪几段。
    public static func range(_ register: ImmersiveAudioRegister, count: Int) -> Range<Int> {
        guard count > 0 else { return 0..<0 }
        let lowEnd = min(count, max(1, count / 6))
        let midEnd = min(count, max(lowEnd + 1, count * 5 / 8))
        switch register {
        case .low: return 0..<lowEnd
        case .mid: return lowEnd..<midEnd
        case .high: return midEnd..<count
        }
    }
}

/// 一个电平在这首歌里的相对位置：此刻的电平（零点几秒平滑）在最近 40 秒里排第几（百分位）。
/// 一直一样响时落在 0.5 附近；主歌接副歌时副歌排在前面，间奏排到最后。几乎静音时不记，
/// 歌与歌之间的停顿不会把后面的都抬成「很响」。
struct ImmersiveDynamicRange: Sendable {
    /// 每隔这么久记一个样本。
    static let sampleInterval: TimeInterval = 0.25
    /// 记最近这么多个样本（40 秒）。
    static let capacity = 160
    /// 相差不到这么多算一样响：整首几乎一样响的歌不会被细小的抖动拉成满幅。
    static let tolerance = 0.012
    /// 样本不够时先报中间值。
    static let minimumSamples = 8

    private(set) var level = 0.0
    private var primed = false
    private var samples: [Double] = []
    private var cursor = 0
    private var sinceSample: TimeInterval = .infinity

    mutating func reset() {
        primed = false
        samples.removeAll(keepingCapacity: true)
        cursor = 0
        sinceSample = .infinity
    }

    /// 喂一帧电平，返回 0…1 的相对位置；`audible` 为 false（几乎静音）时返回 0。
    mutating func update(_ value: Double, dt: TimeInterval, audible: Bool) -> Double {
        guard audible else {
            primed = false
            return 0
        }
        if !primed {
            primed = true
            level = value
        }
        level += (value - level) * (1 - ImmersiveBeatTracker.decay(dt, halfLife: 0.35))
        sinceSample += dt
        if sinceSample >= Self.sampleInterval {
            sinceSample = 0
            if samples.count < Self.capacity {
                samples.append(level)
            } else {
                samples[cursor] = level
                cursor = (cursor + 1) % Self.capacity
            }
        }
        guard samples.count >= Self.minimumSamples else { return 0.5 }
        var below = 0.0
        for sample in samples {
            if sample < level - Self.tolerance {
                below += 1
            } else if sample <= level + Self.tolerance {
                below += 0.5
            }
        }
        return below / Double(samples.count)
    }
}

/// 一段频率上的起音：快慢包络差高过最近一段的均值加自适应标准差，且回落重装后才触发下一次。
struct ImmersiveOnsetDetector: Sendable {
    let refractory: TimeInterval
    private var mean = 0.0
    private var variance = 0.0
    private var lastOnset = -Double.infinity
    private var armed = true

    init(refractory: TimeInterval) {
        self.refractory = refractory
    }

    mutating func reset() {
        lastOnset = -.infinity
        armed = true
    }

    /// 返回这一帧的起音力度（0 是没有）。
    mutating func update(flux: Double, at time: TimeInterval, dt: TimeInterval, audible: Bool) -> Double {
        let deviation = variance.squareRoot()
        let threshold = mean + 1.15 * deviation + 0.014
        if !armed, flux <= mean + 0.55 * deviation + 0.008 {
            armed = true
        }
        var strength = 0.0
        if flux > threshold, audible, time - lastOnset >= refractory,
           armed || time - lastOnset >= refractory * 2.2 {
            strength = min(max((flux - mean) / (2.6 * deviation + 0.035), 0.18), 1)
            lastOnset = time
            armed = false
        }
        // 大峰值限幅后再更新底噪统计，避免一记重拍把阈值顶高导致接下来漏掉一两拍。
        let capped = min(flux, threshold * 1.35)
        let follow = 1 - ImmersiveBeatTracker.decay(dt, halfLife: 0.85)
        mean += (capped - mean) * follow
        variance += ((capped - mean) * (capped - mean) - variance) * follow
        return strength
    }
}

/// 逐帧喂频谱、吐出 `ImmersiveAudioFeatures`。值类型，由渲染层各自持有一份，
/// 同一个舞台里的几层不共享状态。
public struct ImmersiveBeatTracker: Sendable {
    public static let restingCentroid = 0.35

    /// 两个鼓点之间的最短不应期（配合回谷重装，既挡住单次上升沿双触发，也放行 174+ BPM DnB 与 Glitch-Hop 切分双踩）。
    static let refractoryInterval: TimeInterval = 0.115
    /// 同一时刻（或不足 4 ms 的同帧重复重绘）不重复推进内部包络，避免把刚到的瞬态吞掉。
    public static let minimumStepInterval: TimeInterval = 0.004
    /// 低于这个整体能量（几乎静音）不找鼓点。
    static let silenceFloor = 0.035
    /// 只拿最近这些拍算拍速。
    static let onsetMemory = 12
    /// 折算拍间隔的那个八度：0.385…0.77 秒，也就是每分钟 78…156 拍。
    static let foldedIntervalRange = 0.385..<0.77

    private var lastTime: TimeInterval?
    /// 追踪持续伴奏（合成器铺底、Reese 贝斯）的慢攻快放基线包络：持续音被减掉，鼓与军鼓瞬态凸显出来，且对 24…120 fps 帧率不敏感。
    private var trailLevels: [Double] = []
    private var fluxMean = 0.0
    private var fluxVariance = 0.0
    private var lastBeatTime = -Double.infinity
    private var beatArmed = true
    private var onsets: [TimeInterval] = []
    private var centroid = restingCentroid
    private var pulse = 0.0
    private var lowOnsets = ImmersiveOnsetDetector(refractory: 0.115)
    private var midOnsets = ImmersiveOnsetDetector(refractory: 0.105)
    private var highOnsets = ImmersiveOnsetDetector(refractory: 0.085)
    private var loudness = ImmersiveDynamicRange()
    private var registerLoudness = Array(repeating: ImmersiveDynamicRange(), count: 3)
    private var centroidMean = restingCentroid
    private var centroidVariance = 0.0
    private var centroidPrimed = false
    private var cachedFeatures = ImmersiveAudioFeatures()

    public init() {}

    public mutating func update(levels: [Double], at time: TimeInterval) -> ImmersiveAudioFeatures {
        if let previousTime = lastTime {
            let rawElapsed = time - previousTime
            if rawElapsed >= 0, rawElapsed < Self.minimumStepInterval {
                var repeated = cachedFeatures
                repeated.beat = 0
                repeated.onsets = [0, 0, 0]
                return repeated
            }
        }
        let elapsed = lastTime.map { time - $0 } ?? 0
        lastTime = time
        // 暂停、切后台回来时间会跳一大截：旧的拍子已经不算数了。
        if elapsed > 1.5 || elapsed < 0 {
            onsets.removeAll()
            trailLevels.removeAll()
            beatArmed = true
            lowOnsets.reset()
            midOnsets.reset()
            highOnsets.reset()
        }
        // 停了半分钟以上多半已经换了歌：按新的起伏重新展开。
        if elapsed > 30 {
            loudness.reset()
            for index in registerLoudness.indices { registerLoudness[index].reset() }
            centroidPrimed = false
        }
        let dt = min(max(elapsed, 0), 0.25)

        var features = ImmersiveAudioFeatures()
        let clamped = levels.map { min(max($0.isFinite ? $0 : 0, 0), 1) }
        guard !clamped.isEmpty else {
            pulse *= Self.decay(dt, halfLife: 0.18)
            trailLevels.removeAll()
            features.pulse = pulse
            features.centroid = centroid
            cachedFeatures = features
            return features
        }

        let count = clamped.count
        let energy = clamped.reduce(0, +) / Double(count)
        let lowRange = ImmersiveAudioRegister.range(.low, count: count)
        let midRange = ImmersiveAudioRegister.range(.mid, count: count)
        let highRange = ImmersiveAudioRegister.range(.high, count: count)
        let bass = lowRange.isEmpty ? energy : clamped[lowRange].reduce(0, +) / Double(lowRange.count)
        features.energy = energy
        features.bass = bass

        let total = clamped.reduce(0, +)
        if total > 0.01, count > 1 {
            var weighted = 0.0
            for (index, level) in clamped.enumerated() {
                weighted += Double(index) / Double(count - 1) * level
            }
            centroid += (weighted / total - centroid) * (1 - Self.decay(dt, halfLife: 0.45))
        }
        features.centroid = centroid

        let audible = energy > Self.silenceFloor
        if audible, dt > 0 {
            if !centroidPrimed {
                centroidPrimed = true
                centroidMean = centroid
                centroidVariance = 0
            }
            let follow = 1 - Self.decay(dt, halfLife: 12)
            centroidMean += (centroid - centroidMean) * follow
            centroidVariance += ((centroid - centroidMean) * (centroid - centroidMean) - centroidVariance) * follow
            let deviation = max(centroidVariance.squareRoot(), 0.012)
            features.brightnessShift = tanh((centroid - centroidMean) / deviation * 0.6)
        }
        features.intensity = loudness.update(energy, dt: dt, audible: audible)
        for register in ImmersiveAudioRegister.allCases {
            let range = ImmersiveAudioRegister.range(register, count: count)
            let level = range.isEmpty ? 0 : clamped[range].reduce(0, +) / Double(range.count)
            features.registerLevels[register.rawValue] = level
            features.registerIntensity[register.rawValue] = registerLoudness[register.rawValue]
                .update(level, dt: dt, audible: audible)
        }

        // 瞬态提取：对比当前电平与「慢升快降」伴奏基线，滤除持续高能合成器与侧链慢回弹，同时在 24…120 fps 下保持同一量级。
        var beatFlux = 0.0
        var registerFlux = [0.0, 0.0, 0.0]
        if trailLevels.count == count {
            let effectiveDT = dt > 0 ? dt : 1.0 / 30.0
            let riseFollow = 1 - Self.decay(effectiveDT, halfLife: 0.095)
            let fallFollow = 1 - Self.decay(effectiveDT, halfLife: 0.030)

            var lowSum = 0.0
            var midSum = 0.0
            var highSum = 0.0
            let punchEnd = max(lowRange.upperBound + 1, min(midRange.upperBound, count / 2))
            let punchRange = lowRange.upperBound..<punchEnd
            var punchSum = 0.0
            var punchActive = 0

            for index in 0..<count {
                let current = clamped[index]
                let baseline = trailLevels[index]
                let excess = max(0, current - baseline)
                if lowRange.contains(index) {
                    lowSum += excess
                } else if midRange.contains(index) {
                    midSum += excess
                    if punchRange.contains(index) {
                        punchSum += excess
                        if excess > 0.024 { punchActive += 1 }
                    }
                } else if highRange.contains(index) {
                    highSum += excess
                }
                let follow = current >= baseline ? riseFollow : fallFollow
                trailLevels[index] = baseline + (current - baseline) * follow
            }

            let lowFlux = lowRange.isEmpty ? 0 : lowSum / Double(lowRange.count)
            let midFlux = midRange.isEmpty ? 0 : midSum / Double(midRange.count)
            let highFlux = highRange.isEmpty ? 0 : highSum / Double(highRange.count)
            registerFlux = [lowFlux, midFlux, highFlux]

            // 鼓点融合底鼓（low）与军鼓击打（punch 宽频瞬态 + 高频脆响）；纯镲片（punch == 0）不会误触发重拍。
            let punchFlux = punchRange.isEmpty ? 0 : punchSum / Double(punchRange.count)
            let punchSpread = punchRange.isEmpty ? 0 : Double(punchActive) / Double(punchRange.count)
            let snareFlux = punchFlux * (0.45 + 0.55 * punchSpread) + min(punchFlux, highFlux) * 0.45
            beatFlux = lowFlux * 1.25 + snareFlux * 0.85
        } else {
            trailLevels = clamped
        }

        let effectiveStep = dt > 0 ? dt : 1.0 / 30.0
        features.onsets[ImmersiveAudioRegister.low.rawValue] = lowOnsets.update(
            flux: registerFlux[ImmersiveAudioRegister.low.rawValue], at: time, dt: effectiveStep, audible: audible
        )
        features.onsets[ImmersiveAudioRegister.mid.rawValue] = midOnsets.update(
            flux: registerFlux[ImmersiveAudioRegister.mid.rawValue], at: time, dt: effectiveStep, audible: audible
        )
        features.onsets[ImmersiveAudioRegister.high.rawValue] = highOnsets.update(
            flux: registerFlux[ImmersiveAudioRegister.high.rawValue], at: time, dt: effectiveStep, audible: audible
        )

        let deviation = fluxVariance.squareRoot()
        let threshold = fluxMean + 1.12 * deviation + 0.015
        if !beatArmed, beatFlux <= fluxMean + 0.55 * deviation + 0.008 {
            beatArmed = true
        }
        if beatFlux > threshold,
           audible,
           time - lastBeatTime >= Self.refractoryInterval,
           beatArmed || time - lastBeatTime >= Self.refractoryInterval * 2.2 {
            let strength = min(max((beatFlux - fluxMean) / (2.6 * deviation + 0.035), 0.18), 1)
            features.beat = strength
            lastBeatTime = time
            beatArmed = false
            onsets.append(time)
            if onsets.count > Self.onsetMemory { onsets.removeFirst(onsets.count - Self.onsetMemory) }
            pulse = max(pulse, strength)
            if features.onsets[ImmersiveAudioRegister.low.rawValue] == 0,
               registerFlux[ImmersiveAudioRegister.low.rawValue] > 0.02 {
                features.onsets[ImmersiveAudioRegister.low.rawValue] = strength * 0.75
            }
        }
        let cappedBeatFlux = min(beatFlux, threshold * 1.35)
        let follow = 1 - Self.decay(effectiveStep, halfLife: 0.85)
        fluxMean += (cappedBeatFlux - fluxMean) * follow
        fluxVariance += ((cappedBeatFlux - fluxMean) * (cappedBeatFlux - fluxMean) - fluxVariance) * follow

        if features.beat == 0 { pulse *= Self.decay(dt, halfLife: 0.16) }
        features.pulse = pulse

        // 太久没拍子就不再报拍速。
        if let last = onsets.last, time - last > 4 { onsets.removeAll() }
        let tempo = Self.tempo(onsets: onsets)
        features.beatsPerSecond = tempo.map { 1 / $0.interval }
        features.steadiness = tempo?.steadiness ?? 0
        cachedFeatures = features
        return features
    }

    /// 用多跳配对间隔折进同一八度做核密度聚类：既兼容稳拍 4/4，又能在 DnB 两步拍（1、2、3.5、4）与 Glitch-Hop 切分音里滤掉附点伪拍速。
    static func tempo(onsets: [TimeInterval]) -> (interval: Double, steadiness: Double)? {
        guard onsets.count >= 4 else { return nil }
        var folded: [(value: Double, weight: Double)] = []
        for start in 0..<onsets.count {
            let limit = min(onsets.count - 1, start + 6)
            guard start + 1 <= limit else { continue }
            for end in (start + 1)...limit {
                let rawInterval = onsets[end] - onsets[start]
                guard rawInterval > 0.12, rawInterval < 3.2 else { continue }
                var interval = rawInterval
                var folds = 0
                while interval < foldedIntervalRange.lowerBound {
                    interval *= 2
                    folds += 1
                }
                while interval >= foldedIntervalRange.upperBound {
                    interval *= 0.5
                }
                // 半拍/四分拍往上翻倍会把 30fps 离散帧抖动同步放大 2–4 倍；跨 1–4 拍的整拍对相对抖动最小，赋予更高权重。
                let jitterPenalty = folds >= 2 ? 0.35 : (folds == 1 ? 0.75 : 1.0)
                let hopWeight = 1.0 / Double(1 + (end - start - 1) / 2)
                folded.append((interval, jitterPenalty * hopWeight))
            }
        }
        guard folded.count >= 3 else { return nil }

        var bestCenter = folded[0].value
        var bestScore = -1.0
        for candidate in folded {
            let center = candidate.value
            let bandwidth = center * 0.085
            var score = 0.0
            for item in folded {
                let direct = abs(item.value - center)
                let wrapped = min(abs(item.value * 2 - center), abs(item.value - center * 2))
                let distance = min(direct, wrapped)
                if distance < bandwidth {
                    score += item.weight * (1 - distance / bandwidth)
                }
            }
            if score > bestScore {
                bestScore = score
                bestCenter = center
            }
        }

        let tolerance = bestCenter * 0.10
        let harmonicCenter = bestCenter * 0.75
        let harmonicTolerance = bestCenter * 0.06
        var weightedSum = 0.0
        var periodWeight = 0.0
        var steadinessWeight = 0.0
        var totalWeight = 0.0
        var relativeSpreadSum = 0.0
        for item in folded {
            totalWeight += item.weight
            var aligned = item.value
            if abs(aligned * 2 - bestCenter) < abs(aligned - bestCenter) {
                aligned *= 2
            } else if abs(aligned * 0.5 - bestCenter) < abs(aligned - bestCenter) {
                aligned *= 0.5
            }
            let distance = abs(aligned - bestCenter)
            let harmonicDistance = abs(aligned - harmonicCenter)
            if distance <= tolerance {
                weightedSum += aligned * item.weight
                periodWeight += item.weight
                steadinessWeight += item.weight
                relativeSpreadSum += (distance / bestCenter) * item.weight
            } else if harmonicDistance <= harmonicTolerance {
                // 3 拍跨跳与 1.5 拍两步切分经八度折叠后都落在 0.75 * bestCenter：计入稳态置信度，但不拉偏主周期均值。
                let credit = item.weight * 0.75
                steadinessWeight += credit
                relativeSpreadSum += (harmonicDistance / harmonicCenter) * credit
            }
        }
        guard periodWeight > 0, steadinessWeight > 0, totalWeight > 0 else { return nil }
        var period = weightedSum / periodWeight
        while period < foldedIntervalRange.lowerBound { period *= 2 }
        while period >= foldedIntervalRange.upperBound { period *= 0.5 }
        let inlierShare = steadinessWeight / totalWeight
        let shareScore = min(max((inlierShare - 0.34) / 0.38, 0), 1)
        let meanRelativeSpread = relativeSpreadSum / steadinessWeight
        let tightness = min(max(1 - meanRelativeSpread * 4.2, 0), 1)
        return (period, min(max(shareScore * tightness, 0), 1))
    }

    /// 经过 `dt` 秒后剩下的比例。
    static func decay(_ dt: TimeInterval, halfLife: TimeInterval) -> Double {
        guard dt > 0, halfLife > 0 else { return 1 }
        return pow(0.5, dt / halfLife)
    }
}

/// 全屏效果里的模拟共用的确定性随机数（xorshift64*）。同一个种子每次得到同一串数，
/// 设置页缩略图、取证页的静帧因此每次都一样。
public struct ImmersiveRandom: Sendable {
    private var state: UInt64

    public init(seed: UInt64) {
        state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    public mutating func next() -> UInt64 {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return state &* 0x2545_F491_4F6C_DD1D
    }

    /// [0, 1) 均匀分布。
    public mutating func unit() -> Double {
        Double(next() >> 11) * (1.0 / 9_007_199_254_740_992.0)
    }

    /// 均值 0、方差约 1 的近似正态（三个均匀数相加，比 Box-Muller 便宜，尾巴有界）。
    public mutating func centered() -> Double {
        (unit() + unit() + unit() - 1.5) * 2
    }

    /// 把一段文字（例如歌名）变成稳定的种子；不用 `hashValue`，它每次启动都不同。
    public static func seed(for text: String) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return hash
    }
}
