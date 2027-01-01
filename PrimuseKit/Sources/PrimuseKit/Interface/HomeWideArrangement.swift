import Foundation

/// 宽画布(iPad 横屏、iPhone Duo 内屏横握、Mac 宽窗口)上首页区块怎么排。
///
/// 默认首页存一份(`storageKey`),每套自由排版方案各存一份。窄画布(手机、竖着拿)始终单栏,这里的设置不起作用。
public enum HomeWideArrangement: String, Codable, CaseIterable, Identifiable, Sendable {
    /// 横着滑的区块(横排、轮播、焦点大卡、听歌排行)和「开始听」占整行,一眼铺满屏宽;列表、网格、卡片这类纵向区块相邻的两两并排。
    case automatic
    /// 每块都占整行。
    case fullWidth
    /// 每块都分进左右两栏(旧版 iPhone Duo 横握的排法)。
    case twoColumns

    public static let storageKey = "primuse.home.wideArrangement.v1"

    public var id: String { rawValue }
    public var titleKey: String { "home_wide_arrangement_" + rawValue }

    public var icon: String {
        switch self {
        case .automatic: "rectangle.3.group"
        case .fullWidth: "rectangle.grid.1x2"
        case .twoColumns: "rectangle.split.2x1"
        }
    }
}

/// 单个区块在宽画布上占多宽。`automatic` 跟着所在方案的 `HomeWideArrangement` 走。
public enum HomeWideSpan: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic
    case full
    case half

    public var id: String { rawValue }
    public var titleKey: String { "home_wide_span_" + rawValue }

    public var icon: String {
        switch self {
        case .automatic: "wand.and.rays"
        case .full: "rectangle"
        case .half: "rectangle.lefthalf.filled"
        }
    }
}

/// 默认首页各区块在宽画布上的占位,只存用户改过的那几块(键是 `HomeSectionKind.rawValue`)。
public struct HomeWideSpanOverrides: Equatable, Sendable {
    public static let storageKey = "primuse.home.wideSpans.v1"

    public private(set) var spans: [String: HomeWideSpan]

    public init(spans: [String: HomeWideSpan] = [:]) {
        self.spans = spans.filter { $0.value != .automatic }
    }

    public func span(for id: String) -> HomeWideSpan {
        spans[id] ?? .automatic
    }

    public mutating func setSpan(_ span: HomeWideSpan, for id: String) {
        spans[id] = span == .automatic ? nil : span
    }

    public static func decode(_ rawValue: String) -> HomeWideSpanOverrides {
        guard !rawValue.isEmpty,
              let data = rawValue.data(using: .utf8),
              let raw = try? JSONDecoder().decode([String: String].self, from: data) else {
            return HomeWideSpanOverrides()
        }
        // 认不出的值(更新的版本写进来的)当成没改过,不让整份解不出来。
        return HomeWideSpanOverrides(spans: raw.compactMapValues(HomeWideSpan.init(rawValue:)))
    }

    public func encoded() -> String {
        guard !spans.isEmpty,
              let data = try? JSONEncoder().encode(spans.mapValues(\.rawValue)) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

public enum HomeWideArrangementPolicy {
    /// 画布至少这么宽才按宽画布排,和 Duo 两栏同一个门槛:Duo 内屏横握、iPad 横屏能排,手机与竖着拿的内屏不排。
    public static var minimumWidth: Double { WideCanvasColumnsPolicy.minimumWidth }

    /// iOS 首页这一刻是不是宽画布:常规宽度、不是矮屏、横着拿、够宽。iPhone Duo 与 iPad 同一条规则;
    /// iPad 竖着拿时仍是单栏(竖屏单栏本来就排得开)。
    public static func usesWideArrangement(
        isRegularWidth: Bool,
        isCompactHeight: Bool,
        width: Double,
        height: Double
    ) -> Bool {
        guard width.isFinite, height.isFinite else { return false }
        return isRegularWidth && !isCompactHeight && width > height && width >= minimumWidth
    }

    /// 一块在宽画布上是不是占整行。区块自己改过占位的听它的,否则跟着方案:
    /// 自动时横着滑的区块占整行,其余半栏;「整行」全部整行;「两栏」全部半栏。
    public static func isFullSpan(
        prefersFullWidth: Bool,
        override: HomeWideSpan,
        arrangement: HomeWideArrangement
    ) -> Bool {
        switch override {
        case .full:
            return true
        case .half:
            return false
        case .automatic:
            switch arrangement {
            case .automatic: return prefersFullWidth
            case .fullWidth: return true
            case .twoColumns: return false
            }
        }
    }

    /// 默认首页的一块在宽画布上占不占整行:按它此刻的样式、用户单独改过的占位和首页的宽屏排布。
    public static func isFullSpan(
        _ section: HomeSectionKind,
        style: HomeSectionLayoutStyle,
        overrides: HomeWideSpanOverrides,
        arrangement: HomeWideArrangement
    ) -> Bool {
        isFullSpan(
            prefersFullWidth: prefersFullWidth(section, style: style),
            override: overrides.span(for: section.rawValue),
            arrangement: arrangement
        )
    }

    /// 自由排版的一块在宽画布上占不占整行。
    public static func isFullSpan(_ block: HomeFreeformBlock, arrangement: HomeWideArrangement) -> Bool {
        isFullSpan(prefersFullWidth: prefersFullWidth(block), override: block.wideSpan, arrangement: arrangement)
    }

    /// 默认首页的区块哪些是横着滑的:选了横排的,以及只有横排一种样子的那几块(接着听、电台、书、播客、情景推荐专辑)。
    /// 「开始听」网格也占整行:整行时「接着上次」是左边的大卡、小块排在右边,半栏只能排成一条加两列小块,
    /// 旁边那栏短时还会空出半屏(MSG-160、MSG-173)。听歌排行两种样子都是横着翻的:整行时领奖台在左、名次分列
    /// 排在右边,只有领奖台那么高;半栏只能上下叠,高出旁边一大截(MSG-234)。统计是一张固定卡片,放半栏正好。
    public static func prefersFullWidth(_ section: HomeSectionKind, style: HomeSectionLayoutStyle) -> Bool {
        switch section {
        case .stats:
            return false
        case .continueSpaces, .albumPick, .radio, .booksInProgress, .audiobooks, .podcasts, .startListening,
             .listeningRanking:
            return true
        case .continueListening, .forYou, .playlists, .topArtists, .recentlyAdded, .recentlyAddedSongs,
             .musicVideos, .quickAccess, .folders:
            return style == .carousel
        }
    }

    /// 自由排版区块哪些是横着滑的。焦点大卡、封面拼贴汇总成一张卡片时(精选单卡)放半栏。
    public static func prefersFullWidth(_ block: HomeFreeformBlock) -> Bool {
        switch block.source {
        case .classicWidget(let widget):
            return widget != .listeningStats
        default:
            break
        }
        switch block.displayStyle {
        case .horizontalList, .coverCarousel, .depthCarousel, .editorial, .artistCards:
            return true
        case .heroBanner, .collageCard:
            return !isSummaryCard(block.source)
        case .colorBlocks, .compactCards, .verticalList, .coverGrid:
            return false
        }
    }

    /// 前后都是整行区块、单独夹在中间的一块半栏区块没有能并排的,改成整行,免得右边空出半屏。
    public static func resolvedFullSpans(_ isFull: [Bool]) -> [Bool] {
        var result = isFull
        var start = 0
        while start < result.count {
            guard !result[start] else {
                start += 1
                continue
            }
            var end = start
            while end < result.count, !result[end] {
                end += 1
            }
            if end - start == 1 {
                result[start] = true
            }
            start = end
        }
        return result
    }

    /// 默认首页上依次出现的几块各占整行(true)还是半栏(false)。加载骨架照它画,换上真内容时不换排法。
    public static func homeSpans(
        of sections: [HomeSectionKind],
        layout: HomeSectionLayoutConfiguration,
        overrides: HomeWideSpanOverrides,
        arrangement: HomeWideArrangement
    ) -> [HomeSectionKind: Bool] {
        let resolved = resolvedFullSpans(sections.map {
            isFullSpan($0, style: layout.style(for: $0), overrides: overrides, arrangement: arrangement)
        })
        return Dictionary(zip(sections, resolved), uniquingKeysWith: { first, _ in first })
    }

    /// 自由排版的编辑页要画的每一块在首页上占整行(true)还是半栏(false),键是区块 id。编辑页自己始终单栏,
    /// 框里的内容照这个宽窄画。隐藏的、眼下没有内容的块首页上不出现,不列出来,也不算邻居。
    public static func homeSpans(
        of blocks: [HomeFreeformBlock],
        arrangement: HomeWideArrangement,
        emptyIDs: Set<String> = []
    ) -> [String: Bool] {
        let shown = blocks.filter { $0.isVisible && !emptyIDs.contains($0.id) }
        let resolved = resolvedFullSpans(shown.map { isFullSpan($0, arrangement: arrangement) })
        return Dictionary(zip(shown.map(\.id), resolved), uniquingKeysWith: { first, _ in first })
    }

    /// 一块放在哪:`column` 为 nil 是整行,0 是左栏,1 是右栏;`y` 是顶边离画布顶的距离。
    public struct Placement: Equatable, Sendable {
        public var column: Int?
        public var y: Double

        public init(column: Int?, y: Double) {
            self.column = column
            self.y = y
        }
    }

    /// 按先后排:整行区块独占一行;相邻的半栏区块合成一段,段内分进左右两栏、底部尽量齐平
    /// (`WideCanvasColumnsPolicy.homeColumns`),下一块整行区块从较长那栏下面接着排。
    ///
    /// `isFull` 应先经过 `resolvedFullSpans`;`heights` 是各块按自己的宽度(整行或半栏)量出来的高度。
    public static func placements(isFull: [Bool], heights: [Double], spacing: Double) -> [Placement] {
        let count = min(isFull.count, heights.count)
        guard count > 0 else { return [] }
        let gap = spacing.isFinite ? max(0, spacing) : 0
        let sizes = heights.prefix(count).map { $0.isFinite ? max(0, $0) : 0 }
        var result = Array(repeating: Placement(column: nil, y: 0), count: count)
        var y = 0.0
        var placedAny = false
        var band: [Int] = []

        func flushBand() {
            guard !band.isEmpty else { return }
            if placedAny { y += gap }
            let columns = WideCanvasColumnsPolicy.homeColumns(heights: band.map { sizes[$0] }, spacing: gap)
            var bottom = y
            for (column, members) in [columns.leading, columns.trailing].enumerated() {
                var columnY = y
                for (position, member) in members.enumerated() {
                    if position > 0 { columnY += gap }
                    let index = band[member]
                    result[index] = Placement(column: column, y: columnY)
                    columnY += sizes[index]
                }
                bottom = max(bottom, columnY)
            }
            y = bottom
            placedAny = true
            band.removeAll()
        }

        for index in 0..<count {
            if isFull[index] {
                flushBand()
                if placedAny { y += gap }
                result[index] = Placement(column: nil, y: y)
                y += sizes[index]
                placedAny = true
            } else {
                band.append(index)
            }
        }
        flushBand()
        return result
    }

    /// 按 `placements` 排完的总高度。
    public static func totalHeight(of placements: [Placement], heights: [Double]) -> Double {
        zip(placements, heights).reduce(0) { bottom, pair in
            max(bottom, pair.0.y + (pair.1.isFinite ? max(0, pair.1) : 0))
        }
    }

    private static func isSummaryCard(_ source: HomeFreeformBlockSource) -> Bool {
        switch source {
        case .customRule(_, let granularity, _),
             .genre(_, _, let granularity),
             .tagValue(_, _, let granularity),
             .smartPlaylist(_, _, let granularity),
             .folder(_, _, let granularity),
             .artist(_, _, let granularity):
            return granularity == .summaryCard
        case .playlist, .curatedGroup, .dynamicFeed, .classicWidget:
            return false
        }
    }
}
