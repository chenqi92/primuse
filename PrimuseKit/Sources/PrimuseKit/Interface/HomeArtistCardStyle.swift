import Foundation

/// 首页「常听艺术家」里每一位画成什么样。和这一块的排布（横排、网格）是两回事，各选各的。
public enum HomeArtistStyle: String, CaseIterable, Identifiable, Sendable {
    /// 圆形头像，名字在下面。一直以来的样子，也是默认。
    case round
    /// 人像卡片：方形卡片，上面三分之一是从照片里取的一种颜色，下面是照片，名字在卡片外面。
    case portraitCard

    public static let `default` = HomeArtistStyle.round

    public var id: String { rawValue }
    public var titleKey: String { "home_artist_style_" + rawValue }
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
        artistStyle == .portraitCard && style(for: .topArtists) == .carousel
    }
}

/// 人像卡片各部分的尺寸。手机、iPad、Mac 的首页、自由排版和设置里的示意图都按这一份画，示意图才和真的一个样。
public struct HomeArtistCardLayout: Equatable, Sendable {
    /// 颜色那一条占卡片的三分之一。
    public static let bandShare = 1.0 / 3
    /// 照片先让掉最上面这么一点再往下取。歌手照片头顶上多半留着空，不让的话脸落得偏低，肩膀就露不出来。
    public static let topTrimShare = 0.05
    /// 封面视图读到这么多像素为止都和圆形头像一样，用服务器给的缩略图；再大一档它就要另外下载一张大图。
    public static let maximumPicturePixels = 384.0
    public static let gridSpacing = 16.0

    /// 顶栏报头（左上专辑数、右上序号、左下粗体艺人名）的排版尺寸。
    public struct Masthead: Equatable, Sendable {
        public let horizontalPadding: Double
        public let topPadding: Double
        public let bottomPadding: Double
        public let metaFontSize: Double
        public let titleFontSize: Double
        public let showsMetaRow: Bool
    }

    /// 卡片的边长。
    public let side: Double
    public let bandHeight: Double

    public init(side: Double) {
        self.side = side.isFinite ? max(0, side) : 0
        // 取整到点，颜色和照片中间不露缝。
        bandHeight = (self.side * Self.bandShare).rounded()
    }

    /// 颜色下面留给照片的高度，宽度就是卡片的边长。
    public var pictureHeight: Double { side - bandHeight }

    public var masthead: Masthead {
        guard bandHeight > 0 else {
            return Masthead(horizontalPadding: 0, topPadding: 0, bottomPadding: 0,
                            metaFontSize: 0, titleFontSize: 0, showsMetaRow: false)
        }
        let horizontalPadding = max(6, (side * 0.075).rounded())
        let topPadding = max(3, (bandHeight * 0.14).rounded())
        let bottomPadding = max(3, (bandHeight * 0.13).rounded())
        let metaFontSize = min(11, max(8.5, (bandHeight * 0.21).rounded()))
        let titleFontSize = min(16, max(10.5, (bandHeight * 0.29).rounded()))
        return Masthead(
            horizontalPadding: horizontalPadding,
            topPadding: topPadding,
            bottomPadding: bottomPadding,
            metaFontSize: metaFontSize,
            titleFontSize: titleFontSize,
            showsMetaRow: bandHeight >= 28
        )
    }

    /// 顶栏第一行左右文字：有专辑数时左上放专辑数、右上放常听序号；没有专辑数但有常听序号时把序号移到左上，不让左上角空着。
    public static func mastheadTopRow(albumText: String?, rank: Int?) -> (leading: String?, trailing: String?) {
        let cleanedAlbum = albumText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasAlbum = cleanedAlbum?.isEmpty == false
        let formattedRank = rankText(rank)
        if hasAlbum {
            return (cleanedAlbum, formattedRank)
        }
        return (formattedRank, nil)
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
    public func pictureFrame(aspectRatio: Double?) -> PictureFrame {
        let known = aspectRatio.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        // 特别长的图不按原样放大，免得撑出一整屏高。
        let height = max(pictureHeight, side / max(known ?? 1, 0.4))
        return PictureFrame(height: height, offset: -min(height - pictureHeight, height * Self.topTrimShare))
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

/// 人像卡片上的几种颜色。
///
/// 照片只给色相：深浅统一，鲜艳程度收在一个窄区间里，一排卡片一样亮、都不刺眼，深色外观下整体再暗一档。
public struct HomeArtistCardTone: Equatable, Sendable {
    /// 上面那一条。
    public let band: LiquidBackdropColor
    /// 印在顶栏上的艺人名主墨色（带同色相暗调，对比度满足正文可读）。
    public let ink: LiquidBackdropColor
    /// 印在顶栏上的专辑数与序号次墨色。
    public let secondaryInk: LiquidBackdropColor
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
        switch source {
        case .pending, .colorless:
            (hue, chroma) = (0, 0)
        case .picture(let color):
            let seed = PerceptualColor(color)
            (hue, chroma) = (seed.hue, seed.chroma < minimumChroma ? 0 : min(max(seed.chroma * 0.55, 0.035), 0.075))
        case .name(let name):
            // 系统的 `Hasher` 每次启动都换种子，用它的话重新打开 App 颜色就变了。
            let hash = StableFNV1a64.hash(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            let index = (hash ^ (hash >> 32)) % nameHueCount
            (hue, chroma) = (Double(index) / Double(nameHueCount) * 2 * .pi, 0.055)
        }
        func color(_ lightness: Double, _ strength: Double) -> LiquidBackdropColor {
            PerceptualColor(lightness: lightness, chroma: chroma * strength, hue: hue).color
        }
        return isDark
            ? HomeArtistCardTone(
                band: color(0.70, 1),
                ink: color(0.20, 0.70),
                secondaryInk: color(0.32, 0.70),
                ground: color(0.40, 0.6),
                letter: color(0.80, 1.1)
            )
            : HomeArtistCardTone(
                band: color(0.82, 1),
                ink: color(0.24, 0.80),
                secondaryInk: color(0.38, 0.75),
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
