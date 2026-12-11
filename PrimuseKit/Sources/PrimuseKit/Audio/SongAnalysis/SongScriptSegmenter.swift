import Foundation

/// 拍同步特征：每拍一份，段落切分、分组、贴类型都读它。
struct SongScriptBeatFeatures {
    /// 拼好的 28 维向量：色度（L2 归一）、音色（逐维 z 分数）、低中高与总电平（z 分数），按权重缩放。
    var vectors: [[Double]]
    /// L2 归一后的色度。
    var chroma: [[Double]]
    /// 逐维 z 分数后的音色。
    var timbre: [[Double]]
    var totalDB: [Double]
    var lowShare: [Double]
    var centroid: [Double]
    /// 这一拍里有几个起音峰。
    var onsetCount: [Double]
    /// 拍点上的起音强度（±1 帧最大）。
    var beatOnset: [Double]
    /// 这一拍里起音包络的平均。
    var meanOnset: [Double]
    var lowOnset: [Double]
    /// 和上一拍的色度差（1 − 余弦）。
    var chromaChange: [Double]

    var count: Int { vectors.count }

    static let chromaWeight = 1.0
    static let timbreWeight = 0.8
    static let levelWeight = 0.6

    /// `beats` 是帧号（可带小数），`onset` 是归一后的起音包络。
    init(beats: [Double], features: SongScriptFeatureExtractor, onset: [Double], lowOnset rawLow: [Double]) {
        let count = beats.count
        let frames = features.frameCount
        let period = count > 1 ? (beats[count - 1] - beats[0]) / Double(count - 1) : 40
        var bounds: [(Int, Int)] = []
        for index in 0..<count {
            let start = Int(beats[index].rounded(.down))
            let end = index + 1 < count ? Int(beats[index + 1].rounded(.down)) : Int((beats[index] + period).rounded(.down))
            let low = min(max(start, 0), max(frames - 1, 0))
            bounds.append((low, min(max(end, low + 1), frames)))
        }
        func mean(_ values: [Float], _ range: (Int, Int)) -> Double {
            guard range.1 > range.0 else { return Double(values[min(range.0, values.count - 1)]) }
            var sum = 0.0
            for index in range.0..<range.1 { sum += Double(values[index]) }
            return sum / Double(range.1 - range.0)
        }
        let total = bounds.map { mean(features.totalDB, $0) }
        totalDB = total
        let low = bounds.map { mean(features.lowDB, $0) }
        lowShare = zip(low, total).map { $0 - $1 }
        let mid = bounds.map { mean(features.midDB, $0) }
        let high = bounds.map { mean(features.highDB, $0) }
        centroid = bounds.map { mean(features.centroid, $0) }

        var onsetCounts: [Double] = []
        var beatOnsets: [Double] = []
        var meanOnsets: [Double] = []
        var lowOnsets: [Double] = []
        for (index, range) in bounds.enumerated() {
            var peaks = 0.0
            var sum = 0.0
            for frame in range.0..<range.1 where frame < onset.count {
                sum += onset[frame]
                if frame > 0, frame + 1 < onset.count, onset[frame] >= 1.5,
                   onset[frame] >= onset[frame - 1], onset[frame] > onset[frame + 1] {
                    peaks += 1
                }
            }
            onsetCounts.append(peaks)
            meanOnsets.append(sum / Double(max(range.1 - range.0, 1)))
            let frame = Int(beats[index].rounded())
            beatOnsets.append(SongScriptBeatTracker.localMaximum(onset, around: frame, radius: 1))
            lowOnsets.append(SongScriptBeatTracker.localMaximum(rawLow, around: frame, radius: 1))
        }
        onsetCount = onsetCounts
        beatOnset = beatOnsets
        meanOnset = meanOnsets
        lowOnset = lowOnsets

        // 色度与音色：落在这一拍里的色度帧取平均，一个都没有就用最近的那个。
        var chromaRows: [[Double]] = []
        var timbreRows: [[Double]] = []
        let chromaCount = features.chroma.count
        var cursor = 0
        for range in bounds {
            var chromaSum = [Double](repeating: 0, count: 12)
            var timbreSum = [Double](repeating: 0, count: SongScriptFeatureExtractor.timbreCoefficients)
            var used = 0
            while cursor < chromaCount, features.chromaFrameHop(cursor) < range.0 { cursor += 1 }
            var probe = cursor
            while probe < chromaCount, features.chromaFrameHop(probe) < range.1 {
                for pitch in 0..<12 { chromaSum[pitch] += Double(features.chroma[probe][pitch]) }
                for index in timbreSum.indices { timbreSum[index] += Double(features.timbre[probe][index]) }
                used += 1
                probe += 1
            }
            if used == 0, chromaCount > 0 {
                let nearest = min(cursor, chromaCount - 1)
                chromaSum = features.chroma[nearest].map(Double.init)
                timbreSum = features.timbre[nearest].map(Double.init)
                used = 1
            }
            chromaRows.append(Self.unit(chromaSum))
            timbreRows.append(timbreSum.map { $0 / Double(max(used, 1)) })
        }
        let timbreZ = Self.columnStandardized(timbreRows)
        chroma = chromaRows
        timbre = timbreZ
        chromaChange = chromaRows.indices.map { index in
            index == 0 ? 0 : 1 - Self.dot(chromaRows[index], chromaRows[index - 1])
        }

        let levels = Self.columnStandardized((0..<count).map { [low[$0], mid[$0], high[$0], total[$0]] })
        let timbreScale = Self.timbreWeight / Double(SongScriptFeatureExtractor.timbreCoefficients).squareRoot()
        let levelScale = Self.levelWeight / 2
        vectors = (0..<count).map { index in
            chromaRows[index].map { $0 * Self.chromaWeight }
                + timbreZ[index].map { $0 * timbreScale }
                + levels[index].map { $0 * levelScale }
        }
    }

    /// 直接给每拍的值（测试贴类型的规则用）：色度与音色按给的用，拼向量的方式同上。
    init(totalDB: [Double], lowShare: [Double], onsetCount: [Double], chroma: [[Double]], timbre: [[Double]]) {
        let count = totalDB.count
        self.totalDB = totalDB
        self.lowShare = lowShare
        centroid = [Double](repeating: 0.5, count: count)
        self.onsetCount = onsetCount
        beatOnset = [Double](repeating: 2, count: count)
        meanOnset = [Double](repeating: 1, count: count)
        lowOnset = [Double](repeating: 0, count: count)
        let chromaRows = chroma.map(Self.unit)
        self.chroma = chromaRows
        self.timbre = timbre
        chromaChange = chromaRows.indices.map { $0 == 0 ? 0 : 1 - Self.dot(chromaRows[$0], chromaRows[$0 - 1]) }
        let levels = Self.columnStandardized(totalDB.map { [$0] })
        vectors = (0..<count).map { chromaRows[$0] + timbre[$0] + levels[$0] }
    }

    // MARK: 工具

    static func dot(_ a: [Double], _ b: [Double]) -> Double {
        var sum = 0.0
        for index in 0..<min(a.count, b.count) { sum += a[index] * b[index] }
        return sum
    }

    static func unit(_ values: [Double]) -> [Double] {
        let norm = dot(values, values).squareRoot()
        guard norm > 1e-12 else { return values.map { _ in 0 } }
        return values.map { $0 / norm }
    }

    static func cosine(_ a: [Double], _ b: [Double]) -> Double {
        let denominator = (dot(a, a) * dot(b, b)).squareRoot()
        guard denominator > 1e-12 else { return 0 }
        return dot(a, b) / denominator
    }

    static func columnStandardized(_ rows: [[Double]]) -> [[Double]] {
        guard let width = rows.first?.count, !rows.isEmpty else { return rows }
        var result = rows
        for column in 0..<width {
            let values = rows.map { $0[column] }
            let standardized = SongScriptBeatTracker.standardized(values)
            for row in result.indices { result[row][column] = standardized[row] }
        }
        return result
    }
}

/// 段落切分与重复分组。
///
/// - 新奇度：拍同步特征的余弦相似度上做 Foote 棋盘核（半宽 16 拍为主、8 拍减半相加，高斯衰减），只用对角线附近，
///   不建整张自相似矩阵。16 拍（4 小节）这一档看不见 4 小节一循环的和弦进行，段落里面不会被切碎。
/// - 切点：新奇度的局部极大，高于附近 32 拍的均值加 0.4 倍标准差，并且不低于整首最高峰的 35%；按高度收，
///   互相至少隔 4 小节；吸附到最近的强拍。
/// - 分组：段与段的相似度 = 0.65 × 逐拍对齐的序列相似（允许错开一小节）+ 0.35 × 平均色度与音色的相似，
///   长度差太多打折扣；全连接聚类（组里两两都过门槛），门槛取 max(0.75, 均值 + 1 倍标准差)。
enum SongScriptSegmenter {
    static let kernels: [(halfWidth: Int, weight: Double)] = [(16, 1), (8, 0.5)]
    static let minimumBars = 4

    static func novelty(_ features: SongScriptBeatFeatures) -> [Double] {
        let count = features.count
        guard count > 2 else { return [Double](repeating: 0, count: count) }
        let reach = (kernels.map(\.halfWidth).max() ?? 16) * 2
        // band[i][d] = sim(i, i + d)
        var band = [[Double]](repeating: [], count: count)
        var norms = features.vectors.map { SongScriptBeatFeatures.dot($0, $0).squareRoot() }
        for index in norms.indices where norms[index] < 1e-12 { norms[index] = 1 }
        for index in 0..<count {
            var row = [Double](repeating: 0, count: reach + 1)
            for distance in 0...reach where index + distance < count {
                row[distance] = SongScriptBeatFeatures.dot(features.vectors[index], features.vectors[index + distance])
                    / (norms[index] * norms[index + distance])
            }
            band[index] = row
        }
        func similarity(_ a: Int, _ b: Int) -> Double {
            let low = min(a, b)
            return band[low][abs(a - b)]
        }
        var result = [Double](repeating: 0, count: count)
        for (half, kernelWeight) in kernels {
            let sigma = Double(half) / 2
            let weights = (-half..<half).map { offset -> Double in
                let x = (Double(offset) + 0.5) / sigma
                return exp(-0.5 * x * x)
            }
            for center in 0..<count {
                var sum = 0.0
                var total = 0.0
                for a in -half..<half {
                    let i = center + a
                    guard i >= 0, i < count else { continue }
                    for b in -half..<half {
                        let j = center + b
                        guard j >= 0, j < count else { continue }
                        let sign: Double = (a < 0) == (b < 0) ? 1 : -1
                        let weight = weights[a + half] * weights[b + half]
                        sum += sign * weight * similarity(i, j)
                        total += weight
                    }
                }
                result[center] += total > 0 ? kernelWeight * sum / total : 0
            }
        }
        return result
    }

    /// 段落切点（拍号），含 0 和拍数。
    static func boundaries(novelty: [Double], beatsPerBar: Int, phase: Int) -> [Int] {
        let count = novelty.count
        let minimumLength = minimumBars * beatsPerBar
        guard count >= minimumLength * 2 else { return [0, count] }
        var smoothed = novelty
        for index in 1..<(count - 1) {
            smoothed[index] = 0.25 * novelty[index - 1] + 0.5 * novelty[index] + 0.25 * novelty[index + 1]
        }
        let strongest = smoothed.max() ?? 0
        var candidates: [(index: Int, value: Double)] = []
        for index in 1..<(count - 1) where smoothed[index] >= smoothed[index - 1] && smoothed[index] > smoothed[index + 1] {
            let low = max(0, index - 16)
            let high = min(count, index + 17)
            let window = Array(smoothed[low..<high])
            let mean = window.reduce(0, +) / Double(window.count)
            let deviation = (window.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(window.count)).squareRoot()
            if smoothed[index] > mean + 0.4 * deviation, smoothed[index] > 0, smoothed[index] >= 0.35 * strongest {
                candidates.append((index, smoothed[index]))
            }
        }
        candidates.sort { $0.value > $1.value }
        var accepted: [Int] = []
        for candidate in candidates {
            let snapped = snapToDownbeat(candidate.index, beatsPerBar: beatsPerBar, phase: phase, novelty: smoothed)
            guard snapped >= minimumLength, count - snapped >= minimumLength else { continue }
            guard accepted.allSatisfy({ abs($0 - snapped) >= minimumLength }) else { continue }
            accepted.append(snapped)
            if accepted.count >= maximumSegments(count: count, beatsPerBar: beatsPerBar) - 1 { break }
        }
        return [0] + accepted.sorted() + [count]
    }

    static func maximumSegments(count: Int, beatsPerBar: Int) -> Int {
        min(64, max(2, count / (beatsPerBar * minimumBars)))
    }

    /// ±2 拍里最近的强拍；两边一样近取新奇度高的。
    static func snapToDownbeat(_ index: Int, beatsPerBar: Int, phase: Int, novelty: [Double]) -> Int {
        let offset = ((index - phase) % beatsPerBar + beatsPerBar) % beatsPerBar
        let back = index - offset
        let forward = back + beatsPerBar
        let backDistance = offset
        let forwardDistance = beatsPerBar - offset
        func value(_ beat: Int) -> Double { novelty.indices.contains(beat) ? novelty[beat] : -.infinity }
        if backDistance < forwardDistance { return max(back, 0) }
        if forwardDistance < backDistance { return min(forward, novelty.count) }
        return value(back) >= value(forward) ? max(back, 0) : min(forward, novelty.count)
    }

    // MARK: 分组

    /// 每段的组号，按首次出现的顺序编号。
    static func groups(segments: [Range<Int>], features: SongScriptBeatFeatures, beatsPerBar: Int) -> [Int] {
        let count = segments.count
        guard count > 1 else { return Array(repeating: 0, count: count) }
        let summaries = segments.map { summary(of: $0, features: features) }
        var similarity = [[Double]](repeating: [Double](repeating: 1, count: count), count: count)
        var pairs: [Double] = []
        for a in 0..<count {
            for b in (a + 1)..<count {
                let value = segmentSimilarity(segments[a], segments[b], summaries[a], summaries[b],
                                              features: features, beatsPerBar: beatsPerBar)
                similarity[a][b] = value
                similarity[b][a] = value
                pairs.append(value)
            }
        }
        let mean = pairs.reduce(0, +) / Double(pairs.count)
        let deviation = (pairs.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(pairs.count)).squareRoot()
        let threshold = max(0.75, pairs.count >= 3 ? mean + deviation : 0.75)

        var clusters = (0..<count).map { [$0] }
        while true {
            var best: (Int, Int, Double)?
            for a in 0..<clusters.count {
                for b in (a + 1)..<clusters.count {
                    var linkage = Double.infinity
                    for i in clusters[a] { for j in clusters[b] { linkage = min(linkage, similarity[i][j]) } }
                    if linkage >= threshold, linkage > (best?.2 ?? -.infinity) { best = (a, b, linkage) }
                }
            }
            guard let (a, b, _) = best else { break }
            clusters[a] += clusters[b]
            clusters.remove(at: b)
        }
        var label = [Int](repeating: -1, count: count)
        for cluster in clusters { for member in cluster { label[member] = cluster.min() ?? member } }
        var renumbered: [Int: Int] = [:]
        return label.map { key in
            if let existing = renumbered[key] { return existing }
            let next = renumbered.count
            renumbered[key] = next
            return next
        }
    }

    struct Summary {
        var chroma: [Double]
        var timbre: [Double]
    }

    static func summary(of range: Range<Int>, features: SongScriptBeatFeatures) -> Summary {
        var chroma = [Double](repeating: 0, count: 12)
        var timbre = [Double](repeating: 0, count: SongScriptFeatureExtractor.timbreCoefficients)
        for beat in range {
            for index in chroma.indices { chroma[index] += features.chroma[beat][index] }
            for index in timbre.indices { timbre[index] += features.timbre[beat][index] }
        }
        let scale = 1 / Double(max(range.count, 1))
        return Summary(chroma: SongScriptBeatFeatures.unit(chroma), timbre: timbre.map { $0 * scale })
    }

    static func segmentSimilarity(
        _ a: Range<Int>,
        _ b: Range<Int>,
        _ summaryA: Summary,
        _ summaryB: Summary,
        features: SongScriptBeatFeatures,
        beatsPerBar: Int
    ) -> Double {
        let shortest = min(a.count, b.count)
        var sequence = -1.0
        for shift in [-beatsPerBar, 0, beatsPerBar] {
            var sum = 0.0
            var used = 0
            for step in 0..<shortest {
                let i = a.lowerBound + step
                let j = b.lowerBound + step + shift
                guard b.contains(j) else { continue }
                sum += SongScriptBeatFeatures.cosine(features.vectors[i], features.vectors[j])
                used += 1
            }
            if used * 2 >= shortest, used > 0 { sequence = max(sequence, sum / Double(used)) }
        }
        let timbreScale = 1 / Double(SongScriptFeatureExtractor.timbreCoefficients).squareRoot()
        let average = SongScriptBeatFeatures.cosine(
            summaryA.chroma + summaryA.timbre.map { $0 * timbreScale },
            summaryB.chroma + summaryB.timbre.map { $0 * timbreScale }
        )
        var value = 0.65 * sequence + 0.35 * average
        if Double(max(a.count, b.count)) / Double(max(shortest, 1)) > 1.6 { value *= 0.85 }
        return value
    }
}
