import Foundation

/// 首页「常听艺术家」里每一位画成什么样。和这一块的排布（横排、网格）是两回事，各选各的。
public enum HomeArtistStyle: String, CaseIterable, Identifiable, Sendable {
    /// 圆形头像，名字在下面。一直以来的样子，也是默认。
    case round
    /// 折影卡片：方形卡片，顶栏是取自照片色相的几何斜切色带（印艺人名、专辑数与序号暗纹），人像头顶可破界压过斜切线。
    case portraitCard
    /// 品牌顶栏：方形卡片，顶部水平浅色带左下印粗体艺人名、右上印 Primuse 音符标识，下方铺满照片。
    case brandBand
    /// THIS IS 撞色：上白下彩双色分割，顶部印音符标识与 THIS IS，居中内嵌方形照片，底部彩底居中印艺人名。
    case thisIs

    public static let `default` = HomeArtistStyle.round

    public var id: String { rawValue }
    public var titleKey: String { "home_artist_style_" + rawValue }

    /// 是否画成方形人像卡片（三种方形卡片共用网格列宽、尺寸档位与外侧曲目数高度）。
    public var isCard: Bool { self != .round }

    /// 自由首页区块明确选了「人像卡片」时，若全局仍是圆形头像则按折影卡片画，选了具体卡片样式则直接跟随。
    public var resolvedCardStyle: HomeArtistStyle { isCard ? self : .portraitCard }
}

extension HomeSectionLayoutConfiguration {
    /// 和这一块的排布存在同一本 `styles` 字典里，单独占一个键。
    ///
    /// 不另开字段：老版本只认得它那几个字段，新加的会忽略，别的设备上随便改一下首页就把它丢了；而 `styles` 里认不出的
    /// 键它原样留着，存回去也还在。也不写进 `topArtists` 那个键：那里仍是横排或网格，老版本照着排它的圆形头像，
    /// 这一块和它的排布都不受影响。
    static let artistStyleKey = HomeSectionKind.topArtists.rawValue + ".artistStyle"

    public var artistStyle: HomeArtistStyle {
        get { styles[Self.artistStyleKey].flatMap(HomeArtistStyle.init(rawValue:)) ?? .default }
        // 选回默认时把这一项删掉，以后调整默认值，没主动改过的人跟着走。
        set { styles[Self.artistStyleKey] = newValue == .default ? nil : newValue.rawValue }
    }

    /// 人像卡片横着排时边长固定，能调大小；铺成网格时跟着列宽，圆形头像只有一种大小。
    var artistCardsHaveCoverSize: Bool {
        artistStyle.isCard && style(for: .topArtists) == .carousel
    }
}

/// 人像卡片各部分的尺寸。手机、iPad、Mac 的首页、自由排版和设置里的示意图都按这一份画，示意图才和真的一个样。
public struct HomeArtistCardLayout: Equatable, Sendable {
    /// 顶栏斜切色带左边落到卡片高度的 43%，右边扬起到 30%，平均仍占卡片约三分之一。
    public static let bandLeadingShare = 0.43
    public static let bandTrailingShare = 0.30
    /// 照片视口从 25% 处起铺满下半截：高于斜切线右端（30%）故斜线下方绝不露缝，同时搭配 5% 顶裁把破界发顶稳稳落在左上两行文字下方。
    public static let photoTopShare = 0.25
    /// 品牌顶栏样式（平切色带）顶栏占卡片高度的三分之一。
    public static let flatBandShare = 1.0 / 3.0
    /// THIS IS 撞色样式上白下彩分界线与居中内嵌方图比例。
    public static let thisIsSplitShare = 0.52
    public static let thisIsInsetShare = 0.57
    public static let thisIsInsetTopShare = 0.22
    /// 照片先让掉最上面这么一点再往下取。歌手照片头顶上多半留着空，不让的话脸落得偏低，肩膀就露不出来。
    public static let topTrimShare = 0.05
    /// 封面视图读到这么多像素为止都和圆形头像一样，用服务器给的缩略图；再大一档它就要另外下载一张大图。
    public static let maximumPicturePixels = 384.0
    public static let gridSpacing = 16.0

    /// 斜切顶栏内的排版尺寸（左上粗体艺人名、第二行专辑数、右上出血大号序号暗纹）。
    public struct Masthead: Equatable, Sendable {
        public let horizontalPadding: Double
        public let topPadding: Double
        public let lineSpacing: Double
        public let titleFontSize: Double
        public let metaFontSize: Double
        public let watermarkFontSize: Double
        public let watermarkReserve: Double
        public let showsMetaRow: Bool
    }

    /// 卡片的边长。
    public let side: Double
    /// 斜切色带左边（x = 0）的高度。
    public let bandLeadingHeight: Double
    /// 斜切色带右边（x = side）的高度。
    public let bandTrailingHeight: Double
    /// 照片容器顶边距离卡片顶边的点数。
    public let photoTopY: Double

    public init(side: Double) {
        let validSide = side.isFinite ? max(0, side) : 0
        self.side = validSide
        bandLeadingHeight = (validSide * Self.bandLeadingShare).rounded()
        bandTrailingHeight = (validSide * Self.bandTrailingShare).rounded()
        photoTopY = (validSide * Self.photoTopShare).rounded()
    }

    /// 斜切色带中线高度（用于无照片时计算下方首字视觉中心）。
    public var bandHeight: Double {
        ((bandLeadingHeight + bandTrailingHeight) * 0.5).rounded()
    }

    /// 照片容器的高度（从 `photoTopY` 一直铺到底边 `side`，宽度就是卡片的边长）。
    public var pictureHeight: Double { side - photoTopY }

    /// 品牌顶栏样式的平切顶栏高度与下方照片容器高度。
    public var flatBandHeight: Double { (side * Self.flatBandShare).rounded() }
    public var flatPictureHeight: Double { side - flatBandHeight }

    /// THIS IS 撞色样式的分界线与内嵌方图尺寸。
    public var thisIsSplitY: Double { (side * Self.thisIsSplitShare).rounded() }
    public var thisIsInsetSide: Double { (side * Self.thisIsInsetShare).rounded() }
    public var thisIsInsetTopY: Double { (side * Self.thisIsInsetTopShare).rounded() }

    /// 横坐标 `x` 处斜切色带底边的纵坐标。
    public func bandBottomY(atX x: Double) -> Double {
        guard side > 0 else { return 0 }
        let t = min(max(x / side, 0), 1)
        return bandLeadingHeight + (bandTrailingHeight - bandLeadingHeight) * t
    }

    public var masthead: Masthead {
        guard bandLeadingHeight > 0 else {
            return Masthead(
                horizontalPadding: 0, topPadding: 0, lineSpacing: 0,
                titleFontSize: 0, metaFontSize: 0, watermarkFontSize: 0,
                watermarkReserve: 0, showsMetaRow: false
            )
        }
        let horizontalPadding = max(6, (side * 0.072).rounded())
        let topPadding = max(4, (side * 0.046).rounded())
        let lineSpacing = max(1, (side * 0.010).rounded())
        let titleFontSize = min(15, max(10.5, (side * 0.102).rounded()))
        let metaFontSize = min(11, max(8.5, (side * 0.076).rounded()))
        let watermarkFontSize = min(40, max(20, (side * 0.245).rounded()))
        let watermarkReserve = (side * 0.20).rounded()
        return Masthead(
            horizontalPadding: horizontalPadding,
            topPadding: topPadding,
            lineSpacing: lineSpacing,
            titleFontSize: titleFontSize,
            metaFontSize: metaFontSize,
            watermarkFontSize: watermarkFontSize,
            watermarkReserve: watermarkReserve,
            showsMetaRow: bandLeadingHeight >= 34
        )
    }

    public static func rankText(_ rank: Int?) -> String? {
        guard let rank, rank > 0 else { return nil }
        return rank < 100 ? String(format: "%02d", rank) : String(rank)
    }

    /// 照片放多大、往上挪多少（负数是往上）。
    public struct PictureFrame: Equatable, Sendable {
        public let height: Double
        public let offset: Double
    }

    /// 照片总是占满卡片的宽度。比留给它的地方高出来的，上面少裁、下面多裁，停在肩膀附近；
    /// 比这块地方还宽的按高度放满，两边居中裁掉。`aspectRatio` 是照片的宽除以高，还没读出来时按正方形算。
    public func pictureFrame(aspectRatio: Double?, viewportHeight: Double? = nil) -> PictureFrame {
        let targetHeight = viewportHeight ?? pictureHeight
        let known = aspectRatio.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        // 特别长的图不按原样放大，免得撑出一整屏高。
        let height = max(targetHeight, side / max(known ?? 1, 0.4))
        return PictureFrame(height: height, offset: -min(height - targetHeight, height * Self.topTrimShare))
    }

    /// 照片按多大去读（点）。三倍屏上最大的卡片比缩略图宽出一点，看不出来，不为它多下载一遍。
    public static func pictureSide(cardSide: Double, displayScale: Double) -> Double {
        guard cardSide.isFinite, cardSide > 0 else { return 0 }
        guard displayScale.isFinite, displayScale > 0 else { return cardSide }
        return min(cardSide, (maximumPicturePixels / displayScale).rounded(.down))
    }

    /// 铺成网格时一张卡片至少多宽。手机竖着拿一行三张，和圆形头像的网格一样；iPad 上大一些。
    public static func minimumGridSide(isWide: Bool) -> Double { isWide ? 116 : 100 }
}

/// 判断一张人像前景蒙版是否适合在斜切顶栏上做「3D 破界」覆叠。
///
/// 只有真实人像（前景占比适中）、头顶确实越过斜切线、且不会大面积盖住左侧专辑数文字时才启用破界层；
/// 贴纸封面、远景小人、满画幅特写大脸或无人物图片自动保持干净的几何斜切卡片。
public enum HomeArtistCutoutPolicy {
    public static let minimumForegroundRatio = 0.04
    public static let maximumForegroundRatio = 0.82
    public static let minimumPopOutRatio = 0.006
    public static let maximumPopOutRatio = 0.65
    public static let maximumAlbumLabelOcclusion = 0.12
    /// 原图最顶行本身已把人物头顶横着截断时不做破界，避免在色带半空露出平齐切口。
    public static let maximumTopEdgeForegroundRatio = 0.04

    public static func shouldPopOut(
        maskWidth: Int,
        maskHeight: Int,
        aspectRatio: Double,
        hasAlbumSubtitle: Bool,
        isForeground: (Int, Int) -> Bool
    ) -> Bool {
        guard maskWidth > 0, maskHeight > 0 else { return false }

        let photoTop = HomeArtistCardLayout.photoTopShare
        let picHeight = 1.0 - photoTop
        let cleanAspect = aspectRatio.isFinite && aspectRatio > 0 ? aspectRatio : 1.0
        let frameHeight = max(picHeight, 1.0 / max(cleanAspect, 0.4))
        let frameOffset = -min(frameHeight - picHeight, frameHeight * HomeArtistCardLayout.topTrimShare)
        let renderW = max(1.0, frameHeight * cleanAspect)
        let renderH = max(frameHeight, 1.0 / cleanAspect)
        let imgLeft = (1.0 - renderW) * 0.5
        let imgTop = (frameHeight - renderH) * 0.5

        let stepX = max(1, maskWidth / 96)
        let stepY = max(1, maskHeight / 96)

        var visibleTotal = 0
        var visibleFg = 0
        var popZoneTotal = 0
        var popZoneFg = 0
        var albumZoneTotal = 0
        var albumZoneFg = 0
        var topEdgeTotal = 0
        var topEdgeFg = 0
        var firstVisibleRow: Int?

        let cutoutTop = max(0, photoTop + frameOffset)
        var row = 0
        while row < maskHeight {
            let v = (Double(row) + 0.5) / Double(maskHeight)
            let frameY = imgTop + v * renderH
            let cardY = photoTop + frameOffset + frameY
            if frameY >= 0, frameY <= frameHeight, cardY >= cutoutTop, cardY <= 1.0 {
                let isTopRow = (firstVisibleRow == nil)
                if isTopRow { firstVisibleRow = row }
                var col = 0
                while col < maskWidth {
                    let u = (Double(col) + 0.5) / Double(maskWidth)
                    let cardX = imgLeft + u * renderW
                    if cardX >= 0, cardX <= 1.0 {
                        let fg = isForeground(col, row)
                        visibleTotal += 1
                        if fg { visibleFg += 1 }
                        if isTopRow {
                            topEdgeTotal += 1
                            if fg { topEdgeFg += 1 }
                        }

                        let bandY = HomeArtistCardLayout.bandLeadingShare
                            + (HomeArtistCardLayout.bandTrailingShare - HomeArtistCardLayout.bandLeadingShare) * cardX
                        if cardY < bandY {
                            popZoneTotal += 1
                            if fg { popZoneFg += 1 }
                        }
                        if cardX < 0.50, cardY < (hasAlbumSubtitle ? 0.255 : 0.175) {
                            albumZoneTotal += 1
                            if fg { albumZoneFg += 1 }
                        }
                    }
                    col += stepX
                }
            }
            row += stepY
        }

        guard visibleTotal > 0, popZoneTotal > 0 else { return false }
        if topEdgeTotal > 0,
           Double(topEdgeFg) / Double(topEdgeTotal) > maximumTopEdgeForegroundRatio {
            return false
        }
        let fgRatio = Double(visibleFg) / Double(visibleTotal)
        guard fgRatio >= minimumForegroundRatio, fgRatio <= maximumForegroundRatio else { return false }

        let popRatio = Double(popZoneFg) / Double(popZoneTotal)
        guard popRatio >= minimumPopOutRatio, popRatio <= maximumPopOutRatio else { return false }

        if albumZoneTotal > 0,
           Double(albumZoneFg) / Double(albumZoneTotal) > (hasAlbumSubtitle ? maximumAlbumLabelOcclusion : 0.05) {
            return false
        }
        return true
    }
}

/// 人像卡片上的几种颜色。
///
/// 照片只给色相：深浅统一，鲜艳程度收在一个窄区间里，一排卡片一样亮、都不刺眼，深色外观下整体再暗一档。
public struct HomeArtistCardTone: Equatable, Sendable {
    /// 上面那一条斜切或水平色带。
    public let band: LiquidBackdropColor
    /// 印在顶栏上的艺人名主墨色（带同色相暗调，对比度满足正文可读）。
    public let ink: LiquidBackdropColor
    /// 印在顶栏上的专辑数与序号次墨色。
    public let secondaryInk: LiquidBackdropColor
    /// THIS IS 撞色样式下半截的鲜明海报色块与深墨字色。
    public let posterBlock: LiquidBackdropColor
    public let posterInk: LiquidBackdropColor
    /// 照片还没来、或者根本没有照片时，下面那块的底色。
    public let ground: LiquidBackdropColor
    /// 没有照片时写在底色上的首字。
    public let letter: LiquidBackdropColor

    /// 颜色从哪来。
    public enum Source: Equatable, Sendable {
        /// 照片还没读出来。
        case pending
        /// 从这张照片里取出来的主色。
        case picture(LiquidBackdropColor)
        /// 有照片，但它是黑白的，或者只能由系统来画、又没给颜色。
        case colorless
        /// 没有照片也没有封面：按名字定一种，同一位每次都一样。
        case name(String)

        /// 读不到像素、只知道封面上有哪几种颜色时：占得多的排在前面，取第一种看得出颜色的；全是黑白灰就当成黑白照片。
        public init(artworkColors: [LiquidBackdropColor]) {
            if let color = artworkColors.first(where: { PerceptualColor($0).chroma >= HomeArtistCardTone.minimumChroma }) {
                self = .picture(color)
            } else {
                self = .colorless
            }
        }
    }

    /// 没有照片时按名字从这么多种色相里挑一种。
    static let nameHueCount: UInt64 = 12
    /// 比这还淡的当成灰色，本来就发灰的照片不硬凑颜色。
    static let minimumChroma = 0.02

    public static func tone(for source: Source, isDark: Bool) -> HomeArtistCardTone {
        let hue: Double
        let chroma: Double
        let posterChroma: Double
        switch source {
        case .pending, .colorless:
            (hue, chroma, posterChroma) = (0, 0, 0)
        case .picture(let color):
            let seed = PerceptualColor(color)
            if seed.chroma < minimumChroma {
                (hue, chroma, posterChroma) = (seed.hue, 0, 0)
            } else {
                hue = seed.hue
                chroma = min(max(seed.chroma * 0.55, 0.035), 0.075)
                posterChroma = min(max(seed.chroma * 0.92, 0.095), 0.145)
            }
        case .name(let name):
            // 系统的 `Hasher` 每次启动都换种子，用它的话重新打开 App 颜色就变了。
            let hash = StableFNV1a64.hash(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            let index = (hash ^ (hash >> 32)) % nameHueCount
            (hue, chroma, posterChroma) = (Double(index) / Double(nameHueCount) * 2 * .pi, 0.055, 0.125)
        }
        func color(_ lightness: Double, _ strength: Double) -> LiquidBackdropColor {
            PerceptualColor(lightness: lightness, chroma: chroma * strength, hue: hue).color
        }
        let vividPoster = PerceptualColor(lightness: isDark ? 0.73 : 0.75, chroma: posterChroma, hue: hue).color
        let darkPosterInk = PerceptualColor(lightness: 0.14, chroma: chroma * 0.35, hue: hue).color
        return isDark
            ? HomeArtistCardTone(
                band: color(0.70, 1),
                ink: color(0.20, 0.70),
                secondaryInk: color(0.32, 0.70),
                posterBlock: vividPoster,
                posterInk: darkPosterInk,
                ground: color(0.40, 0.6),
                letter: color(0.80, 1.1)
            )
            : HomeArtistCardTone(
                band: color(0.82, 1),
                ink: color(0.24, 0.80),
                secondaryInk: color(0.38, 0.75),
                posterBlock: vividPoster,
                posterInk: darkPosterInk,
                ground: color(0.90, 0.6),
                letter: color(0.46, 1.1)
            )
    }

    /// 没有照片时写在卡片上的字：名字里第一个字母、数字或汉字，前面的引号、空格跳过。一个都没有时是 nil。
    public static func monogram(for name: String) -> String? {
        name.first { $0.isLetter || $0.isNumber }.map { String($0).uppercased() }
    }
}

/// 按人眼看到的深浅、浓淡表示的颜色（OKLCH）。同样的 `lightness` 换哪种色相看上去都一样亮；HSB、HSL 做不到，
/// 同一组数字黄色会比蓝色亮出一大截，一排卡片就深浅不一。
private struct PerceptualColor {
    var lightness: Double
    var chroma: Double
    /// 弧度。
    var hue: Double

    init(lightness: Double, chroma: Double, hue: Double) {
        self.lightness = lightness
        self.chroma = chroma
        self.hue = hue
    }

    init(_ color: LiquidBackdropColor) {
        func linear(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let (red, green, blue) = (linear(color.red), linear(color.green), linear(color.blue))
        let long = cbrt(0.4122214708 * red + 0.5363325363 * green + 0.0514459929 * blue)
        let medium = cbrt(0.2119034982 * red + 0.6806995451 * green + 0.1073969566 * blue)
        let short = cbrt(0.0883024619 * red + 0.2817188376 * green + 0.6299787005 * blue)
        let a = 1.9779984951 * long - 2.4285922050 * medium + 0.4505937099 * short
        let b = 0.0259040371 * long + 0.7827717662 * medium - 0.8086757660 * short
        lightness = 0.2104542553 * long + 0.7936177850 * medium - 0.0040720468 * short
        chroma = hypot(a, b)
        hue = atan2(b, a)
    }

    var color: LiquidBackdropColor {
        let a = chroma * cos(hue)
        let b = chroma * sin(hue)
        let long = pow(lightness + 0.3963377774 * a + 0.2158037573 * b, 3)
        let medium = pow(lightness - 0.1055613458 * a - 0.0638541728 * b, 3)
        let short = pow(lightness - 0.0894841775 * a - 1.2914855480 * b, 3)
        func encoded(_ value: Double) -> Double {
            value <= 0.0031308 ? 12.92 * value : 1.055 * pow(value, 1 / 2.4) - 0.055
        }
        return LiquidBackdropColor(
            red: encoded(4.0767416621 * long - 3.3077115913 * medium + 0.2309699292 * short),
            green: encoded(-1.2684380046 * long + 2.6097574011 * medium - 0.3413193965 * short),
            blue: encoded(-0.0041960863 * long - 0.7034186147 * medium + 1.7076147010 * short)
        )
    }
}
