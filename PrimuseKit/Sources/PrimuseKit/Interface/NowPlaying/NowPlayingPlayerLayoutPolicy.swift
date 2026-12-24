import Foundation

public enum NowPlayingLandscapeMode: Equatable, Sendable {
    case none
    case standardLyrics
    case immersiveLyrics
    case musicVideo
}

/// Keeps landscape presentation priority deterministic. Video always owns the
/// screen while active; lyrics use their immersive composition only after the
/// explicit full-screen action, never merely because normal lyrics are visible.
public enum NowPlayingLandscapePolicy {
    public static func mode(
        viewportWidth: Double,
        viewportHeight: Double,
        isMusicVideoActive: Bool,
        areLyricsVisible: Bool,
        areLyricsImmersive: Bool
    ) -> NowPlayingLandscapeMode {
        guard viewportWidth > viewportHeight else { return .none }
        if isMusicVideoActive { return .musicVideo }
        guard areLyricsVisible else { return .none }
        return areLyricsImmersive ? .immersiveLyrics : .standardLyrics
    }
}

public enum NowPlayingPlayerLayoutMode: Equatable, Sendable {
    case portrait
    case compactLandscape
    case wideLandscape
}

/// Chooses the regular player composition independently from lyrics/video
/// takeovers. Compact-width landscape windows need a dedicated horizontal
/// layout; squeezing the portrait stack below a phone's short edge clips the
/// volume/footer rows and places metadata under the sensor housing.
public enum NowPlayingPlayerLayoutPolicy {
    /// Plus/Pro Max phones report a regular width class in landscape, so the
    /// width class alone sends them into the iPad two-column composition that
    /// is laid out for a full-height canvas. The height class is what actually
    /// separates a phone in landscape from a tablet.
    ///
    /// iPhone Duo 展开的内屏也是常规宽度、常规高度，但它仍是手持的 iPhone：iPad 那套两栏
    /// 按一千多点的高度标定，放到六百多点的内屏上会压扁、互相重叠。iPhone 上一律走手机的横屏骨架。
    public static func prefersWideColumns(
        isRegularWidth: Bool,
        isCompactHeight: Bool,
        isPhone: Bool = false
    ) -> Bool {
        isRegularWidth && !isCompactHeight && !isPhone
    }

    /// 横屏时封面、歌词、全屏歌词共用同一副骨架（顶部圆钮排、左栏、右栏进度与传输键），
    /// 三种模式之间切换时控件原地不动。MV 横屏另有整屏的版式。
    public static func usesLandscapeSkeleton(
        layoutMode: NowPlayingPlayerLayoutMode,
        landscapeMode: NowPlayingLandscapeMode
    ) -> Bool {
        layoutMode == .compactLandscape && landscapeMode != .musicVideo
    }

    public static func mode(
        viewportWidth: Double,
        viewportHeight: Double,
        prefersWideColumns: Bool
    ) -> NowPlayingPlayerLayoutMode {
        guard viewportWidth > viewportHeight else { return .portrait }
        return prefersWideColumns ? .wideLandscape : .compactLandscape
    }
}

/// 播放页传输键那一行（上一首 · 播放 · 下一首，两侧各有可以换掉、藏起来的键）的大小与位置。
/// 竖屏、手机横屏、iPad 横屏左栏、iPhone Duo 的几种姿势和设置里的预览都照这里排，视图层不另外写数。
public enum NowPlayingTransportRowPolicy {

    // MARK: 大小

    public struct Sizes: Equatable, Sendable {
        /// 播放键的边长：实心圆的直径，无框三角的字号也从它算。
        public let playDiameter: Double
        /// 上一首 / 下一首相对标准字号（28 点）的倍数。
        public let scale: Double

        public init(playDiameter: Double, scale: Double) {
            self.playDiameter = playDiameter
            self.scale = scale
        }

        /// 播放键另有自己边长的页面（有声书、电台、全屏歌词）按同样的比例收小。
        public func scaled(_ diameter: Double) -> Double {
            (diameter * scale).rounded()
        }
    }

    public static let standard = Sizes(playDiameter: 56, scale: 1)
    /// iPad 横屏左栏。
    public static let wideColumn = Sizes(playDiameter: 60, scale: 1)
    /// iPhone Duo 高度不足 `foldableTallHeight` 的窗口（外屏、内屏横握）：封面只有两百多到三百多点，
    /// 照普通 iPhone 的大小画，三颗键比旁边的歌名和按钮重得多。三颗一起收，彼此的比例不变。
    public static let foldableShort = Sizes(playDiameter: 48, scale: 48.0 / 56.0)
    public static let foldableTallHeight = 800.0

    /// - Parameters:
    ///   - isFoldable: iPhone Duo 的内外屏。普通 iPhone 与 iPad 不论多高都是标准大小。
    ///   - height: 这一行所在画布的高度；分栏时和窗口一样高，桌面半折挤着封面条时给下半屏的高度。
    public static func sizes(isFoldable: Bool, height: Double) -> Sizes {
        isFoldable && height < foldableTallHeight ? foldableShort : standard
    }

    // MARK: 位置

    /// 上一首 / 下一首的点按宽度，以及两侧那两格的宽度。
    public static let skipWidth = 56.0
    public static let sideWidth = 44.0
    /// 两侧都空着时，上一首 / 下一首的中心离播放键这么远（占这一行的比例）：正好落在 23% 与 77%。
    public static let threeKeyFraction = 0.27
    /// 宽窗口上最多往外挪到这里，再宽就散开了。
    public static let threeKeyMaximumOffset = 144.0
    /// iPad 竖屏这样的窗口上两侧有键时就已经比上面那个数开，藏掉两侧时再往外这么多倍，看得出挪开就够。
    public static let threeKeyWideSpread = 1.125

    /// 各颗键的中心，从这一行前沿量起，按先后顺序：前侧的键（由外往里）、上一首、播放、下一首、后侧的键（由里往外）。
    ///
    /// 播放键恒在正中，左右总是对称：只有一侧有键时另一侧照样留出那一格，上一首 / 下一首不偏。
    /// 两侧都空时上一首 / 下一首往外挪一截，只会比有键时更靠外。
    /// - Parameter fitsSides: 这一行放得下两侧的键。手机横屏右栏太窄、两侧让了出来时为假，三颗键平均排开。
    public static func centers(
        width: Double,
        play: Double,
        skip: Double = skipWidth,
        leading: [Double] = [],
        trailing: [Double] = [],
        fitsSides: Bool = true
    ) -> [Double] {
        let middle = width / 2
        let half = max(0, (width - play) / 2)
        // 由里往外一层一层配对，每层按两侧较宽的那颗留位。
        let layers: [Double] = (0..<max(leading.count, trailing.count)).map { index in
            max(
                index < leading.count ? leading[leading.count - 1 - index] : 0,
                index < trailing.count ? trailing[index] : 0
            )
        }
        guard !layers.isEmpty else {
            let offset = threeKeyOffset(width: width, half: half, play: play, skip: skip, fitsSides: fitsSides)
            return [middle - offset, middle, middle + offset]
        }
        // 放不下时（320 宽的手机上播客七颗键）键与键之间均摊挤一点，最外面那两颗贴着两头、不画出屏幕。
        let room = half - skip - layers.reduce(0, +)
        let gap = room / Double(layers.count + (room < 0 ? 1 : 2))
        let skipOffset = play / 2 + gap + skip / 2
        var edge = skipOffset + skip / 2
        let sides: [Double] = layers.map { side in
            let center = edge + gap + side / 2
            edge += gap + side
            return center
        }
        let before: [Double] = sides.prefix(leading.count).reversed().map { middle - $0 }
        let after: [Double] = sides.prefix(trailing.count).map { middle + $0 }
        let keys: [Double] = [middle - skipOffset, middle, middle + skipOffset]
        return before + keys + after
    }

    /// 全屏歌词底下那一排：三颗键按固定间距收在正中，两侧的键贴着两头。窄到会碰着两侧的键时间距先让。
    public static func dockCenters(
        width: Double,
        play: Double,
        skip: Double,
        spacing: Double,
        leading: [Double] = [],
        trailing: [Double] = []
    ) -> [Double] {
        let middle = width / 2
        let touching = (play + skip) / 2
        let side = (leading + trailing).max() ?? 0
        let offset = side > 0 ? max(touching, min(touching + spacing, middle - side - skip / 2)) : touching + spacing
        let before: [Double] = leading.map { $0 / 2 }
        let after: [Double] = trailing.map { width - $0 / 2 }
        return before + [middle - offset, middle, middle + offset] + after
    }

    private static func threeKeyOffset(
        width: Double, half: Double, play: Double, skip: Double, fitsSides: Bool
    ) -> Double {
        let touching = (play + skip) / 2
        guard fitsSides else { return max(touching, (play + half) / 2) }
        let withSides = touching + max(0, (half - skip - sideWidth) / 3)
        let limit = max(threeKeyMaximumOffset, withSides * threeKeyWideSpread)
        return max(withSides, min(width * threeKeyFraction, limit))
    }
}
