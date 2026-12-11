import Foundation

/// 给段落贴类型、算每段属性、找高潮与蓄力起点、把每拍响度展开成整首的分位。
///
/// 段落类型按下面的顺序判，前面的优先（e 是段内每拍响度分位的平均，0…1）：
/// 1. 副歌组：重复的组（至少出现两次）里平均能量最高的那组，并列取首次出现晚的。没有重复的组时，
///    不在首尾、e ≥ 0.75 的段算副歌。
/// 2. drop：副歌组里一半以上的段满足「比上一段能量跳高 ≥ 0.30、低频占比高于各段平均 0.3 倍标准差、
///    上一段是安静段或者上一段最后几小节在蓄力（响度一路往上走，或者起音越来越密，比如军鼓滚奏）」，
///    整组改叫 drop：也就是蓄力之后能量突然跳高、低频很重。
/// 3. 安静段：不在首尾，e ≤ 0.35，比前后两段的平均低 0.2 以上，起音密度不高于各段中位数；同一组的每一段都得这样
///    （主歌夹在两段副歌中间也会显得安静，但它在别处是正常的主歌）。
/// 4. 前奏：第一段，不属于副歌组，并且这一组只出现这一次或者 e ≤ 0.15。
/// 5. 尾奏：最后一段，不属于副歌组或 e < 0.5，并且 e 不高于各段中位数或者段内响度一路往下走。
/// 6. 桥段：只出现一次、在第一次副歌之后最后一次副歌之前的段。
/// 7. 其余是主歌。
///
/// 高潮：副歌或 drop、能量在各段的前 30%；最后一次副歌只要高于中位数也算。蓄力起点：高潮段之前若有一段响度
/// 持续上升，从高潮往回找上升开始的那一拍（限制在高潮前 4–32 拍）；上一段是安静段时取安静段的最后 4 小节；
/// 都不是就提前一小节。
enum SongScriptSectionLabeler {
    struct Result {
        var segments: [SongScriptSegment]
        var climaxes: [SongScriptClimax]
        var loudness: [UInt8]
    }

    static func label(
        ranges: [Range<Int>],
        groups: [Int],
        features: SongScriptBeatFeatures,
        beatsPerBar: Int
    ) -> Result {
        let loudness = percentiles(features.totalDB)
        let brightness = percentiles(features.centroid)
        let count = ranges.count
        let energy = ranges.map { mean(loudness, $0) }
        let bright = ranges.map { mean(brightness, $0) }
        let density = ranges.map { range in mean(features.onsetCount, range) }
        let lowShare = SongScriptBeatTracker.standardized(ranges.map { mean(features.lowShare, $0) })
        let clarity = ranges.map { range -> Double in
            let atBeat = mean(features.beatOnset, range)
            let average = mean(features.meanOnset, range)
            guard average > 1e-9 else { return 0 }
            return min(max((atBeat / average - 1) / 3, 0), 1)
        }
        var members: [Int: [Int]] = [:]
        for (segment, group) in groups.enumerated() { members[group, default: []].append(segment) }
        let medianEnergy = energy.sorted()[count / 2]
        let medianDensity = density.sorted()[count / 2]
        var kinds = [SongScriptSectionKind?](repeating: nil, count: count)

        // 1. 副歌组。
        let repeated = members.filter { $0.value.count >= 2 }
        let hookGroup = repeated.max { lhs, rhs in
            let left = lhs.value.map { energy[$0] }.reduce(0, +) / Double(lhs.value.count)
            let right = rhs.value.map { energy[$0] }.reduce(0, +) / Double(rhs.value.count)
            if abs(left - right) > 1e-9 { return left < right }
            return (lhs.value.first ?? 0) < (rhs.value.first ?? 0)
        }?.key
        func isQuiet(_ segment: Int) -> Bool {
            guard segment > 0, segment < count - 1 else { return false }
            return energy[segment] <= 0.35
                && energy[segment] <= (energy[segment - 1] + energy[segment + 1]) / 2 - 0.2
                && density[segment] <= medianDensity
        }
        func isBreakdown(_ segment: Int) -> Bool {
            (members[groups[segment]] ?? [segment]).allSatisfy(isQuiet)
        }
        func buildsUp(into segment: Int) -> Bool {
            guard segment > 0 else { return false }
            let previous = ranges[segment - 1]
            let tail = max(previous.lowerBound, previous.upperBound - 2 * beatsPerBar * 2)
            let slope = trend(loudness, tail..<previous.upperBound)
            let half = previous.lowerBound + previous.count / 2
            let early = mean(features.onsetCount, previous.lowerBound..<max(half, previous.lowerBound + 1))
            let late = mean(features.onsetCount, max(previous.upperBound - 4 * beatsPerBar, half)..<previous.upperBound)
            return slope >= 0.015 || (early > 0 && late >= early * 1.5)
        }
        if let hookGroup, let hooks = members[hookGroup] {
            let dropLike = hooks.filter { segment in
                segment > 0 && energy[segment] - energy[segment - 1] >= 0.30 && lowShare[segment] >= 0.3
                    && (isBreakdown(segment - 1) || buildsUp(into: segment))
            }
            let kind: SongScriptSectionKind = dropLike.count * 2 >= hooks.count && !dropLike.isEmpty ? .drop : .chorus
            for segment in hooks { kinds[segment] = kind }
        } else if count >= 3 {
            let middle = 1..<(count - 1)
            if let loudest = middle.max(by: { energy[$0] < energy[$1] }), energy[loudest] >= 0.75 {
                kinds[loudest] = .chorus
            }
        }
        // 3. 安静段。
        for segment in 0..<count where kinds[segment] == nil && isBreakdown(segment) { kinds[segment] = .breakdown }
        // 4. 前奏。
        if count >= 2, kinds[0] == nil, groups[0] != hookGroup,
           (members[groups[0]]?.count ?? 0) == 1 || energy[0] <= 0.15 {
            kinds[0] = .intro
        }
        // 5. 尾奏。
        if count >= 2 {
            let last = count - 1
            let falling = trend(loudness, ranges[last]) < -0.005
            let free = kinds[last] == nil || (kinds[last]?.isHook == true && energy[last] < 0.5)
            if free, energy[last] <= medianEnergy || falling { kinds[last] = .outro }
        }
        // 6. 桥段。
        let hooks = kinds.indices.filter { kinds[$0]?.isHook == true }
        if let firstHook = hooks.first, let lastHook = hooks.last {
            for segment in (firstHook + 1)..<max(lastHook, firstHook + 1)
            where kinds[segment] == nil && (members[groups[segment]]?.count ?? 0) == 1 {
                kinds[segment] = .bridge
            }
        }

        let order = energy.indices.sorted { energy[$0] > energy[$1] }
        var rank = [Int](repeating: 0, count: count)
        for (position, segment) in order.enumerated() { rank[segment] = position }
        var segments: [SongScriptSegment] = []
        for (index, range) in ranges.enumerated() {
            segments.append(SongScriptSegment(
                startBeat: range.lowerBound,
                endBeat: range.upperBound,
                group: groups[index],
                kind: kinds[index] ?? .verse,
                energy: byte(energy[index]),
                energyRank: rank[index],
                brightness: byte(bright[index]),
                onsetDensity: UInt8(min(255, (density[index] * 32).rounded())),
                pulseClarity: byte(clarity[index]),
                mode: mode(of: range, features: features)
            ))
        }
        let climaxes = findClimaxes(segments: segments, energy: energy, loudness: loudness, beatsPerBar: beatsPerBar)
        return Result(segments: segments, climaxes: climaxes, loudness: loudness.map(byte))
    }

    static func findClimaxes(
        segments: [SongScriptSegment],
        energy: [Double],
        loudness: [Double],
        beatsPerBar: Int
    ) -> [SongScriptClimax] {
        let sorted = energy.sorted()
        let top = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.7))]
        let median = sorted[sorted.count / 2]
        let hookIndices = segments.indices.filter { segments[$0].kind.isHook }
        var chosen = Set(hookIndices.filter { energy[$0] >= top })
        if let last = hookIndices.last, energy[last] > median { chosen.insert(last) }
        var climaxes: [SongScriptClimax] = []
        for segment in chosen.sorted() {
            let start = segments[segment].startBeat
            guard segment > 0, !chosen.contains(segment - 1) else {
                climaxes.append(SongScriptClimax(segment: segment, buildStartBeat: start))
                continue
            }
            let previous = segments[segment - 1]
            let earliest = max(previous.startBeat, start - 32, 0)
            // 从高潮前一拍往回走，只要（四拍平滑后的）响度还在一拍拍往下就继续：停下的地方就是开始往上涨的那一拍。
            let smoothed = (0..<start).map { index in mean(loudness, max(0, index - 3)..<(index + 1)) }
            var rampStart = start - 1
            while rampStart - 1 >= earliest, smoothed[rampStart - 1] < smoothed[rampStart] - 0.001 { rampStart -= 1 }
            var buildStart: Int?
            if start - rampStart >= 4, smoothed[start - 1] - smoothed[rampStart] >= 0.1 { buildStart = rampStart }
            if buildStart == nil, previous.kind == .breakdown { buildStart = max(previous.startBeat, start - 16) }
            climaxes.append(SongScriptClimax(segment: segment, buildStartBeat: buildStart ?? max(0, start - beatsPerBar)))
        }
        return climaxes
    }

    // MARK: 调式

    static let majorProfile = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
    static let minorProfile = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]

    /// Krumhansl–Kessler 大小调轮廓（12 个主音）与段内色度总和的相关；两者差不到 0.05 或最大相关不到 0.4 就不给。
    static func mode(of range: Range<Int>, features: SongScriptBeatFeatures) -> SongScriptMode? {
        var sum = [Double](repeating: 0, count: 12)
        for beat in range { for pitch in 0..<12 { sum[pitch] += features.chroma[beat][pitch] } }
        guard sum.contains(where: { $0 > 0 }) else { return nil }
        var bestMajor = -1.0
        var bestMinor = -1.0
        for tonic in 0..<12 {
            let rotated = (0..<12).map { sum[($0 + tonic) % 12] }
            bestMajor = max(bestMajor, correlation(rotated, majorProfile))
            bestMinor = max(bestMinor, correlation(rotated, minorProfile))
        }
        guard max(bestMajor, bestMinor) >= 0.4, abs(bestMajor - bestMinor) >= 0.05 else { return nil }
        return bestMajor > bestMinor ? .major : .minor
    }

    static func correlation(_ a: [Double], _ b: [Double]) -> Double {
        let meanA = a.reduce(0, +) / Double(a.count)
        let meanB = b.reduce(0, +) / Double(b.count)
        var numerator = 0.0, left = 0.0, right = 0.0
        for index in a.indices {
            numerator += (a[index] - meanA) * (b[index] - meanB)
            left += (a[index] - meanA) * (a[index] - meanA)
            right += (b[index] - meanB) * (b[index] - meanB)
        }
        let denominator = (left * right).squareRoot()
        return denominator > 1e-12 ? numerator / denominator : 0
    }

    // MARK: 工具

    /// 每个值在整首里的分位（0…1），并列取平均名次。
    static func percentiles(_ values: [Double]) -> [Double] {
        let count = values.count
        guard count > 1 else { return values.map { _ in 0.5 } }
        let order = values.indices.sorted { values[$0] < values[$1] }
        var result = [Double](repeating: 0, count: count)
        var start = 0
        while start < count {
            var end = start
            while end + 1 < count, values[order[end + 1]] == values[order[start]] { end += 1 }
            let rank = Double(start + end) / 2 / Double(count - 1)
            for position in start...end { result[order[position]] = rank }
            start = end + 1
        }
        return result
    }

    static func mean(_ values: [Double], _ range: Range<Int>) -> Double {
        let clipped = range.clamped(to: 0..<values.count)
        guard !clipped.isEmpty else { return 0 }
        return values[clipped].reduce(0, +) / Double(clipped.count)
    }

    /// 最小二乘斜率（每拍）。
    static func trend(_ values: [Double], _ range: Range<Int>) -> Double {
        let clipped = range.clamped(to: 0..<values.count)
        let count = Double(clipped.count)
        guard clipped.count >= 3 else { return 0 }
        var sumX = 0.0, sumY = 0.0, sumXY = 0.0, sumXX = 0.0
        for (offset, index) in clipped.enumerated() {
            let x = Double(offset)
            sumX += x
            sumY += values[index]
            sumXY += x * values[index]
            sumXX += x * x
        }
        let denominator = count * sumXX - sumX * sumX
        return denominator > 1e-12 ? (count * sumXY - sumX * sumY) / denominator : 0
    }

    static func byte(_ value: Double) -> UInt8 {
        UInt8((min(max(value, 0), 1) * 255).rounded())
    }
}
