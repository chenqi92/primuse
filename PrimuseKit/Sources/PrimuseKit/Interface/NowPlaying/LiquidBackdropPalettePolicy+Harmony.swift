import Foundation

/// 同一张封面读出的两组颜色:背景用的七团色块颜色,和进度条用的代表色(小面积的点缀色也在里面)。
public struct LiquidBackdropPalettes: Equatable, Sendable {
    public var backdrop: [LiquidBackdropColor]
    public var accents: [LiquidBackdropColor]

    public init(backdrop: [LiquidBackdropColor] = [], accents: [LiquidBackdropColor] = []) {
        self.backdrop = backdrop
        self.accents = accents
    }
}

extension LiquidBackdropPalettePolicy {
    public static func palettes(fromRGB pixels: [(UInt8, UInt8, UInt8)]) -> LiquidBackdropPalettes {
        LiquidBackdropPalettes(backdrop: backdropPalette(fromRGB: pixels), accents: palette(fromRGB: pixels))
    }
}

/// 「流动色彩」与 Mesh 背景用的调色板。读的是和 `palette(fromRGB:)` 同一份封面小图,挑法照着 Material You 一类的
/// 取色器:看颜色占多大面积、有多鲜艳,零碎的、发灰的颜色不单独出场,其余颜色都往同一族靠。
///
/// 1. 按面积分色块:七团色块按每种颜色在封面上占的面积分,占得多的多分几团,不到半团的一般分不到。
/// 2. 看整张封面有多「彩」:大半是黑白灰的封面排出来也是灰调,最多带一点封面主色相;彩色封面保留原色。
/// 3. 往一族靠:面积小、色相又离主色相远的颜色收成带主色相的灰调,不会整团亮出来。
/// 4. 深色而带色相的颜色提到深色调,不压成近黑;真正的黑白封面照旧是深灰。
///
/// 只在换歌、封面变了的时候在主线程外算一次,动画逐帧只读算好的颜色。
extension LiquidBackdropPalettePolicy {
    /// - Parameter pixels: 小图的像素,每个是 0…255 的 RGB。透明的像素调用方先去掉。
    /// - Returns: `slotCount` 个颜色,第几个就是第几团色块的颜色,同一种颜色按面积重复出现。第一个是主色,
    ///   第二个是面积第二的颜色(底色由这两个混出);接着是面积小的颜色,先画、被后画的盖住;主色剩下的几团画在最上面。
    ///   像素太少时返回空数组。
    public static func backdropPalette(
        fromRGB pixels: [(UInt8, UInt8, UInt8)],
        slotCount: Int = LiquidBackdropMotion.blobCount
    ) -> [LiquidBackdropColor] {
        guard pixels.count >= 16, slotCount > 0 else { return [] }
        let swatches = Self.swatches(fromRGB: pixels)
        let total = Double(pixels.count)
        let shares = swatches.map { Double($0.population) / total }
        let weights = swatches.map { chromaWeight($0) }

        // 代表色:从面积最大的格子往下挑,和已挑的不像才算新的一种。太零碎的格子(不到千分之五)不单独算。
        let minimumPopulation = max(1, pixels.count / 200)
        let large = swatches.indices.filter { swatches[$0].population >= minimumPopulation }
        var representatives: [Int] = []
        for index in (large.isEmpty ? Array(swatches.indices) : large)
        where !representatives.contains(where: { isSimilar(swatches[$0], swatches[index]) }) {
            representatives.append(index)
            if representatives.count == Harmony.maximumRepresentatives { break }
        }

        // 每个格子(包括零碎的)归到最近的代表色,得出每种颜色在封面上真正占的面积。
        var clusterShares = [Double](repeating: 0, count: representatives.count)
        for (index, swatch) in swatches.enumerated() {
            var nearest = 0
            var nearestDistance = Double.infinity
            for (slot, representative) in representatives.enumerated() {
                let distance = squaredDistance(swatches[representative].color, swatch.color)
                if distance < nearestDistance {
                    nearest = slot
                    nearestDistance = distance
                }
            }
            clusterShares[nearest] += shares[index]
        }

        // 整张封面有多彩:有颜色的像素占多大比例。
        let chromaticShare = zip(shares, weights).reduce(0) { $0 + $1.0 * $1.1 }
        let colourfulness = smoothstep(Harmony.colourfulRange, chromaticShare)

        // 每种彩色的同族面积(色相相近的像素都算上);主色相取同族面积大、又鲜艳的那种。
        let families = representatives.map { representative -> Double in
            guard weights[representative] > 0 else { return 0 }
            let hue = swatches[representative].hue
            var share = 0.0
            for (index, swatch) in swatches.enumerated() where weights[index] > 0 {
                share += shares[index] * weights[index]
                    * (1 - smoothstep(Harmony.familyHueRange, hueDistance(swatch.hue, hue)))
            }
            return share
        }
        func seedScore(_ slot: Int) -> Double {
            families[slot] * (0.5 + 0.5 * swatches[representatives[slot]].saturation)
        }
        let seed = representatives.indices
            .filter { weights[representatives[$0]] > 0 }
            .max { seedScore($0) < seedScore($1) }
        let seedHue = seed.map { swatches[representatives[$0]].hue } ?? 0
        let seedStrength = seed.map { smoothstep(Harmony.seedStrengthRange, families[$0]) } ?? 0

        // 主色:面积大、又带颜色的那种;大片无彩色只有在彩色面积小得多时才当主色。
        func leadScore(_ slot: Int) -> Double {
            clusterShares[slot] * (0.4 + 0.6 * weights[representatives[slot]])
        }
        guard let lead = representatives.indices.max(by: { leadScore($0) < leadScore($1) }) else { return [] }

        // 调色:彩色按同族面积、离主色相多远决定留几分原色,其余收成带主色相的灰调。
        func harmonized(_ slot: Int) -> LiquidBackdropColor {
            let swatch = swatches[representatives[slot]]
            let weight = weights[representatives[slot]]
            let lightness = min(max(swatch.lightness, minimumLightness), maximumLightness)
            let tint = seedStrength * (Harmony.darkTint
                + (Harmony.lightTint - Harmony.darkTint) * smoothstep(Harmony.tintLightnessRange, lightness))
            let neutral = LiquidBackdropColor(hue: seedHue, saturation: tint, lightness: lightness)
            var keep = 0.0
            if weight > 0 {
                let affinity = seed == nil
                    ? 1 : 1 - smoothstep(Harmony.affinityRange, hueDistance(swatch.hue, seedHue))
                keep = max(smoothstep(Harmony.familyKeepRange, families[slot]), colourfulness * affinity)
            }
            let own = LiquidBackdropColor(hue: swatch.hue, saturation: swatch.saturation, lightness: lightness)
            return own.mixed(with: neutral, amount: 1 - weight * keep)
        }
        let leadColor = lifted(harmonized(lead))
        let colors = representatives.indices.map { slot -> LiquidBackdropColor in
            guard slot != lead else { return leadColor }
            // 大半是黑白灰的封面里,面积小的颜色(连同明暗)往主色收,一小块白字不会在黑底上亮成一团。
            let fade = (1 - colourfulness) * (1 - smoothstep(Harmony.presenceRange, clusterShares[slot]))
            return lifted(harmonized(slot).mixed(with: leadColor, amount: fade))
        }

        // 排色块:主色、面积第二的颜色在前;其余从面积小的排起,主色剩下的几团压在最上面。
        let counts = slotCounts(shares: clusterShares, lead: lead, slotCount: slotCount)
        let byShare = representatives.indices.sorted {
            clusterShares[$0] != clusterShares[$1] ? clusterShares[$0] > clusterShares[$1] : $0 < $1
        }
        var remaining = counts
        var sequence = [leadColor]
        remaining[lead] -= 1
        if let second = byShare.first(where: { $0 != lead && counts[$0] > 0 }) {
            sequence.append(colors[second])
            remaining[second] -= 1
        }
        for slot in byShare.reversed() where slot != lead {
            sequence += Array(repeating: colors[slot], count: remaining[slot])
        }
        return sequence + leadTail(leadColor, count: remaining[lead], after: sequence)
    }

    /// 一个颜色最暗能到哪:灰色照旧是 `minimumLightness`,越有色相越往上提,最多再亮 0.12。
    /// 深色封面因此是深色调,不是近黑;黑白封面照旧压得住白字。
    static func darkFloor(forSaturation saturation: Double) -> Double {
        minimumLightness + 0.12 * smoothstep(0.10...0.45, saturation)
    }

    static func smoothstep(_ range: ClosedRange<Double>, _ value: Double) -> Double {
        let t = min(max((value - range.lowerBound) / (range.upperBound - range.lowerBound), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// 每通道 4 位量化,同一格取平均。面积大的在前,一样大时按格子编号排,同一张封面每次结果一样。
    static func swatches(fromRGB pixels: [(UInt8, UInt8, UInt8)]) -> [Swatch] {
        var sums: [Int: (r: Int, g: Int, b: Int, count: Int)] = [:]
        for (r, g, b) in pixels {
            let key = (Int(r) >> 4) << 8 | (Int(g) >> 4) << 4 | (Int(b) >> 4)
            var entry = sums[key] ?? (0, 0, 0, 0)
            entry.r += Int(r)
            entry.g += Int(g)
            entry.b += Int(b)
            entry.count += 1
            sums[key] = entry
        }
        return sums.map { key, entry -> Swatch in
            let color = LiquidBackdropColor(
                red: Double(entry.r) / Double(entry.count) / 255,
                green: Double(entry.g) / Double(entry.count) / 255,
                blue: Double(entry.b) / Double(entry.count) / 255
            )
            let hsl = color.hsl
            return Swatch(color: color, population: entry.count, hue: hsl.hue,
                          saturation: hsl.saturation, lightness: hsl.lightness, key: key)
        }
        .sorted { $0.population != $1.population ? $0.population > $1.population : $0.key < $1.key }
    }
}

private enum Harmony {
    /// 一个格子有没有颜色:RGB 色度(最大减最小)和 HSL 饱和度都够才算,两段之间平滑过渡。
    /// 近黑的格子饱和度算出来很高,靠色度把它们排除。
    static let chromaRange = 0.03...0.09
    static let saturationRange = 0.10...0.25
    /// 有颜色的像素占全图的比例落在这一段时,封面从「黑白灰」渐变到「彩色」。
    static let colourfulRange = 0.04...0.30
    /// 色相相差不到 0.03(一圈为 1)算同一族,0.10 以外不算。
    static let familyHueRange = 0.03...0.10
    /// 同族像素占全图到这一段的上端时保留原色,越少越往灰调里收。
    static let familyKeepRange = 0.02...0.10
    /// 彩色封面里,色相离主色相近的颜色保留原色,远的按距离收。
    static let affinityRange = 0.08...0.25
    /// 主色相这一族占全图到这一段的上端时,灰调带上它的色相。
    static let seedStrengthRange = 0.01...0.06
    /// 灰调带主色相的饱和度:暗处多一点(深色调),亮处少一点(大片浅色不发粉、不发蓝)。
    static let darkTint = 0.40
    static let lightTint = 0.12
    static let tintLightnessRange = 0.2...0.7
    /// 黑白灰封面里,面积到这一段的上端才保留自己的样子,更小的往主色收。
    static let presenceRange = 0.03...0.30
    /// 面积到这么多的颜色至少分到一团色块。
    static let minimumSlotShare = 0.08
    /// 两个颜色 RGB 距离到这么多才看得出不同;看得出的不到三种时,主色剩下的几团排成深浅不同的同色调。
    static let distinctDistance = 0.06
    static let variantStep = 0.05
    static let maximumRepresentatives = 12
}

private extension LiquidBackdropPalettePolicy {
    /// 有颜色的程度,0 是黑白灰,1 是明显的彩色。
    static func chromaWeight(_ swatch: Swatch) -> Double {
        let chroma = max(swatch.color.red, swatch.color.green, swatch.color.blue)
            - min(swatch.color.red, swatch.color.green, swatch.color.blue)
        return smoothstep(Harmony.chromaRange, chroma) * smoothstep(Harmony.saturationRange, swatch.saturation)
    }

    /// 明度压回可用范围:最亮 `maximumLightness`,最暗按色相多少提到 `darkFloor`。
    static func lifted(_ color: LiquidBackdropColor) -> LiquidBackdropColor {
        let hsl = color.hsl
        let floor = darkFloor(forSaturation: hsl.saturation)
        guard hsl.lightness < floor || hsl.lightness > maximumLightness else { return color }
        return LiquidBackdropColor(hue: hsl.hue, saturation: hsl.saturation,
                                   lightness: min(max(hsl.lightness, floor), maximumLightness))
    }

    /// 按面积分色块(最大余数法):面积够 `minimumSlotShare` 的至少一团,主色至少一团。
    static func slotCounts(shares: [Double], lead: Int, slotCount: Int) -> [Int] {
        let quotas = shares.map { $0 * Double(slotCount) }
        var counts = quotas.map { Int($0) }
        let byRemainder = shares.indices.sorted {
            let lhs = quotas[$0] - Double(counts[$0])
            let rhs = quotas[$1] - Double(counts[$1])
            return lhs != rhs ? lhs > rhs : $0 < $1
        }
        var next = 0
        while counts.reduce(0, +) < slotCount {
            counts[byRemainder[next % byRemainder.count]] += 1
            next += 1
        }
        func takeOne(for index: Int) {
            guard let donor = counts.indices.filter({ $0 != index && counts[$0] > 1 })
                .max(by: { counts[$0] != counts[$1] ? counts[$0] < counts[$1] : $0 > $1 }) else { return }
            counts[donor] -= 1
            counts[index] += 1
        }
        for index in shares.indices where counts[index] == 0 && shares[index] >= Harmony.minimumSlotShare {
            takeOne(for: index)
        }
        if counts[lead] == 0 { takeOne(for: lead) }
        return counts
    }

    /// 主色剩下的几团。整组看得出的颜色不到三种时(大片单色、黑白灰封面)排成主色亮一点、暗一点的同色调,
    /// 色块流动起来才看得出层次;最后一团照旧是主色。
    static func leadTail(_ lead: LiquidBackdropColor, count: Int, after sequence: [LiquidBackdropColor]) -> [LiquidBackdropColor] {
        guard count > 0 else { return [] }
        var distinct: [LiquidBackdropColor] = []
        for color in sequence + [lead]
        where !distinct.contains(where: { squaredDistance($0, color) < Harmony.distinctDistance * Harmony.distinctDistance }) {
            distinct.append(color)
        }
        guard distinct.count < 3 else { return Array(repeating: lead, count: count) }
        let hsl = lead.hsl
        let floor = darkFloor(forSaturation: hsl.saturation)
        let step = Harmony.variantStep
        let lightnesses: [Double]
        if hsl.lightness - step < floor {
            lightnesses = [hsl.lightness + step, hsl.lightness + 2 * step]
        } else if hsl.lightness + step > maximumLightness {
            lightnesses = [hsl.lightness - step, hsl.lightness - 2 * step]
        } else {
            lightnesses = [hsl.lightness + step, hsl.lightness - step]
        }
        let variants = lightnesses.map {
            LiquidBackdropColor(hue: hsl.hue, saturation: hsl.saturation,
                                lightness: min(max($0, floor), maximumLightness))
        }
        return (0..<count).map { index in
            count > 1 && index == count - 1 ? lead : variants[index % variants.count]
        }
    }

    static func squaredDistance(_ lhs: LiquidBackdropColor, _ rhs: LiquidBackdropColor) -> Double {
        let dr = lhs.red - rhs.red
        let dg = lhs.green - rhs.green
        let db = lhs.blue - rhs.blue
        return dr * dr + dg * dg + db * db
    }

    static func hueDistance(_ lhs: Double, _ rhs: Double) -> Double {
        let distance = abs(lhs - rhs).truncatingRemainder(dividingBy: 1)
        return min(distance, 1 - distance)
    }
}
