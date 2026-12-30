import Foundation

/// 首页里铺开的网格排在哪一种画布上（`HomeCanvasTraits.grid`）。
public enum HomeGridCanvas: String, CaseIterable, Sendable {
    /// 手机竖着拿，含 iPhone Duo 外屏和分屏半幅：列数固定。
    case narrow
    /// 手机横屏。
    case compactHeight
    /// 比手机宽、卡片尺寸仍照手机那档：iPhone Duo 内屏横握，iPad 的窄窗口。
    case wide
    /// 按 iPad 那档取尺寸。
    case pad

    /// 从这个宽度起不再算窄画布。最宽的 iPhone 竖着拿是 440，Duo 外屏 466，内屏分屏半幅 475 上下。
    public static let narrowMaximumWidth: Double = 500

    /// 列数跟着网格真正拿到的宽度走。只有窄画布固定列数。
    public var followsWidth: Bool { self != .narrow }
}

/// 一面网格怎么分列。
public struct HomeGridTracks: Equatable, Sendable {
    public enum Rule: Equatable, Sendable {
        /// 固定这么多列，等宽。
        case fixed(Int)
        /// 一行尽量多放，每格不窄于 `minimum`。
        case fitting(minimum: Double)
    }

    public let rule: Rule
    public let spacing: Double
    /// 没单独调过条目数时把最后一行补满（见 `itemCount`）。窄画布不补，手机上和原来一样。
    public let fillsLastRow: Bool
    /// 按宽度分列时再窄也不少于这么多列。
    public let leastColumns: Int

    public init(rule: Rule, spacing: Double, fillsLastRow: Bool, leastColumns: Int = 1) {
        self.rule = rule
        self.spacing = max(0, spacing)
        self.fillsLastRow = fillsLastRow
        self.leastColumns = max(1, leastColumns)
    }

    /// 这么宽能排几列，和 `GridItem(.adaptive(minimum:), spacing:)` 的算法一样，不少于 `leastColumns`。
    public func columnCount(width: Double) -> Int {
        switch rule {
        case .fixed(let count):
            return max(1, count)
        case .fitting(let minimum):
            guard width.isFinite, width > 0, minimum > 0 else { return leastColumns }
            return max(leastColumns, ((width + spacing) / (minimum + spacing)).rounded(.down).finiteInt())
        }
    }

    /// 这么宽时每格多宽。
    public func cellWidth(width: Double) -> Double {
        let columns = columnCount(width: width)
        guard width.isFinite else { return 0 }
        return max(0, (width - spacing * Double(columns - 1)) / Double(columns))
    }

    /// 摆几项。
    ///
    /// - Parameters:
    ///   - chosen: 用户在界面编辑里调过的条目数，照着摆；没调过是 nil。
    ///   - base: 没调过时至少摆几项。宽画布上从它起把最后一行补满 —— 五列里放六张，第二行孤零零一张，
    ///     看着像没加载完。补的是最后一行空着的格子，行数不变，下面的区块不会挪位。
    ///   - width: 网格量到的宽度；还没量到时先摆 `base` 项。
    ///   - available: 一共有几项。
    public func itemCount(chosen: Int?, base: Int, width: Double, available: Int) -> Int {
        let available = max(0, available)
        if let chosen { return min(max(0, chosen), available) }
        let base = max(0, base)
        guard fillsLastRow, base > 0, width.isFinite, width > 0 else { return min(base, available) }
        let columns = columnCount(width: width)
        let rows = (base + columns - 1) / columns
        return min(rows * columns, available)
    }
}

/// 首页里铺开的网格（专辑、歌曲、歌单、艺人、收藏、MV，以及自由排版的封面网格、块状与小卡片）排几列。
///
/// 同一块在宽屏首页上可能占整行，也可能只占半栏；前后都是整行时，单独夹着的半栏还会改成整行。以前按「是不是 iPad」
/// 二选一，iPhone Duo 内屏横握算手机、固定两列，占到整行时一张封面就有半个屏幕宽（MSG-203）。现在只有手机竖着拿
/// 固定列数 —— 换成「每格至少多宽」的话，开了显示放大的小屏（逻辑宽 320）会少掉一列 —— 更宽的画布按网格真正
/// 拿到的宽度分列，半栏里和手机一样多，整行里跟着多排几列。
public enum HomeGridPolicy {
    /// 默认首页的一块铺成网格时怎么分列。`coverWidth` 是歌单、文件夹那种固定边长的卡片有多宽。
    ///
    /// `.wide` 的最窄宽度按 Duo 内屏的半栏定（扣掉竖栏和留白约 363–435）：半栏里刚好排得下手机那么多列。
    public static func tracks(
        for section: HomeSectionKind, on canvas: HomeGridCanvas, coverWidth: Double, artistStyle: HomeArtistStyle = .default
    ) -> HomeGridTracks {
        switch section {
        case .recentlyAddedSongs:
            switch canvas {
            case .narrow: return fixed(3, spacing: 12)
            case .compactHeight, .wide: return fitting(110, spacing: 14, on: canvas)
            case .pad: return fitting(130, spacing: 14, on: canvas)
            }
        case .musicVideos:
            switch canvas {
            case .narrow: return fixed(2, spacing: 12)
            case .compactHeight, .wide: return fitting(170, spacing: 16, on: canvas)
            case .pad: return fitting(220, spacing: 16, on: canvas)
            }
        case .quickAccess:
            // 一格是 52 点的图标加一行名字，手机上三列时每格也就一百来点。
            switch canvas {
            case .narrow: return fixed(3, spacing: 10)
            case .compactHeight, .wide: return fitting(100, spacing: 10, on: canvas)
            // iPad 上格子宽一些，名字不会七八个字就截断。开着侧边栏时半栏只有三百多点，仍和以前一样三列。
            case .pad: return fitting(150, spacing: 10, on: canvas, atLeast: 3)
            }
        case .topArtists:
            guard artistStyle.isCard else { return fitting(92, spacing: 14, on: canvas) }
            return fitting(HomeArtistCardLayout.minimumGridSide(isWide: canvas != .narrow),
                           spacing: HomeArtistCardLayout.gridSpacing, on: canvas)
        case .playlists, .folders:
            return fitting(coverWidth, spacing: 16, on: canvas)
        case .recentlyAdded, .continueSpaces, .startListening, .albumPick, .continueListening, .radio, .booksInProgress,
             .audiobooks, .podcasts, .forYou, .listeningRanking, .stats:
            switch canvas {
            case .narrow: return fixed(2, spacing: 16)
            // 手机横屏下每列三百多点的话，一张方形封面就占满整屏。
            case .compactHeight: return fitting(120, spacing: 16, on: canvas)
            case .wide, .pad: return fitting(150, spacing: 16, on: canvas)
            }
        }
    }

    /// 自由排版的一块铺成网格时怎么分列；不是网格的样式返回 nil。`columns` 是用户在那一块上选的列数：手机竖着拿照选的排，
    /// 更宽时它定疏密 —— 选多一列的，每格小一档，一行多放几个。
    public static func tracks(
        for style: HomeFreeformDisplayStyle, columns: Int, on canvas: HomeGridCanvas
    ) -> HomeGridTracks? {
        let isDense = columns >= 3
        switch style {
        case .coverGrid:
            switch canvas {
            case .narrow: return fixed(max(2, columns), spacing: 12)
            case .compactHeight: return fitting(isDense ? 100 : 120, spacing: 12, on: canvas)
            case .wide: return fitting(isDense ? 110 : 164, spacing: 14, on: canvas)
            case .pad: return fitting(isDense ? 136 : 164, spacing: 14, on: canvas)
            }
        case .colorBlocks:
            switch canvas {
            case .narrow: return fixed(max(2, columns), spacing: 10)
            case .compactHeight, .wide: return fitting(isDense ? 110 : 160, spacing: 10, on: canvas)
            case .pad: return fitting(isDense ? 150 : 165, spacing: 10, on: canvas)
            }
        case .compactCards:
            let isSingle = columns <= 1
            switch canvas {
            case .narrow: return fixed(max(1, columns), spacing: 10)
            case .compactHeight, .wide: return fitting(isSingle ? 300 : 165, spacing: 10, on: canvas)
            case .pad: return fitting(isSingle ? 250 : 220, spacing: 10, on: canvas)
            }
        case .verticalList, .horizontalList, .coverCarousel, .depthCarousel, .editorial, .heroBanner, .collageCard, .artistCards:
            return nil
        }
    }

    /// 自由排版编辑条上的列数按钮写几列：这一块在首页上一行真正排几个。`width` 是它的网格在首页上多宽。
    ///
    /// 列数换哪一档都排出一样多时（宽度说了算）返回 nil，按钮不出现，和默认首页的「开始听」一样；不是网格的样式也是 nil。
    public static func shownColumns(
        for style: HomeFreeformDisplayStyle, picked: Int, on canvas: HomeGridCanvas, width: Double
    ) -> Int? {
        func drawn(_ columns: Int) -> Int? {
            tracks(for: style, columns: columns, on: canvas)?.columnCount(width: width)
        }
        guard let choices = HomeFreeformPolicy.columnsRange(for: style), Set(choices.map { drawn($0) }).count > 1 else {
            return nil
        }
        return drawn(picked)
    }

    private static func fixed(_ count: Int, spacing: Double) -> HomeGridTracks {
        HomeGridTracks(rule: .fixed(count), spacing: spacing, fillsLastRow: false)
    }

    private static func fitting(
        _ minimum: Double, spacing: Double, on canvas: HomeGridCanvas, atLeast leastColumns: Int = 1
    ) -> HomeGridTracks {
        HomeGridTracks(
            rule: .fitting(minimum: minimum), spacing: spacing, fillsLastRow: canvas.followsWidth, leastColumns: leastColumns
        )
    }
}

/// Mac 上铺满窗口的封面网格：窗口多宽就排几列。默认大小的窗口（1280 宽，侧栏 220）里和以前固定的列数一样；
/// 拉窄了不再把固定几列挤成小图，拉宽了多排几列，封面不跟着越撑越大。
public enum MacCoverGridPolicy {
    /// 「歌曲」页的网格视图，以前固定六列。
    public static let songs = HomeGridTracks(rule: .fitting(minimum: 140), spacing: 20, fillsLastRow: false)
    /// 首页「最近添加」的「查看全部」，以前固定五列。
    public static let recentlyAdded = HomeGridTracks(rule: .fitting(minimum: 150), spacing: 24, fillsLastRow: false)
}
