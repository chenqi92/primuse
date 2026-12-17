import Foundation

/// 筛选菜单里能选的一档,连同菜单上要写的字(本地化键)。
public protocol MusicVideoFilterValue: Hashable, Sendable {
    /// 菜单的名字:「曲风」「地区」。
    static var menuTitleKey: String { get }
    /// 不筛的那一项:「全部曲风」「全部地区」。
    static var anyTitleKey: String { get }
    var titleKey: String { get }
}

/// MV 页「曲风」筛选里的一档。一支 MV 可以同时在几档里(「民谣摇滚」)。先后就是菜单里的先后。
public enum MusicVideoStyle: String, CaseIterable, Identifiable, MusicVideoFilterValue {
    case pop
    case rock
    case hipHop
    case rnb
    case electronic
    case folk
    /// 国风、古风、民乐、戏曲。
    case chineseTraditional
    case country
    case jazzBlues
    case classical
    case latin
    case reggae
    /// 影视原声、动漫、游戏。
    case soundtrack
    case easyListening
    case world
    case children
    case religious

    public var id: String { rawValue }
    public var titleKey: String { "music_video_style_" + rawValue }
    public static let menuTitleKey = "music_video_style"
    public static let anyTitleKey = "music_video_style_all"
}

/// MV 页「地区」筛选里的一档。和曲风是两件事:「华语流行」说得清地区,说不清风格。
public enum MusicVideoRegion: String, CaseIterable, Identifiable, MusicVideoFilterValue {
    /// 华语。粤语歌也是华语歌,选「华语」时一起列出(见 `includes`)。
    case chinese
    case cantonese
    case western
    case japanese
    case korean
    case other

    public var id: String { rawValue }
    public var titleKey: String { "music_video_region_" + rawValue }
    public static let menuTitleKey = "music_video_region"
    public static let anyTitleKey = "music_video_region_all"

    /// 筛选选了这一档时,`region` 的 MV 列不列出来。
    public func includes(_ region: MusicVideoRegion) -> Bool {
        region == self || (self == .chinese && region == .cantonese)
    }
}

/// 一支 MV 归到哪些曲风、哪个地区。只用来浏览,不写回歌曲的流派字段(那个字段会写回文件和服务器)。
public struct MusicVideoClassification: Equatable, Sendable {
    /// 依据,按可信程度排。`nil` 表示没有依据,归「未分类」。
    public enum Evidence: String, CaseIterable, Sendable {
        /// 这支 MV 自己的流派标签。
        case tag
        /// 曲库里的同一首歌。
        case sameSong
        /// 文件名里写明的字样(「粤语版」「【国风】」)。
        case fileName
        /// 曲库里这位艺人的歌多数是什么。
        case artist
        /// 所在文件夹的名字(「摇滚」「欧美 MV」)。
        case folder
        /// 歌名、艺人用的是哪种文字(只用于地区)。
        case script
    }

    /// 归不进任何曲风时卡在哪一步。只进日志:看得出该补文件名的写法、补同义词,还是曲库里就没有依据。
    public enum StyleGap: String, Sendable {
        /// 文件名、标签里看不出艺人。
        case unnamedArtist
        /// 曲库里没有这位艺人的歌。
        case unknownArtist
        /// 有这位艺人的歌,都没写流派。
        case untagged
        /// 写了流派,一个也认不出。
        case unreadGenre
        /// 认得出的流派太杂,说不准。
        case mixed
    }

    public var styles: [MusicVideoStyle]
    public var styleEvidence: Evidence?
    public var region: MusicVideoRegion?
    public var regionEvidence: Evidence?
    public var styleGap: StyleGap?

    public init(
        styles: [MusicVideoStyle] = [], styleEvidence: Evidence? = nil,
        region: MusicVideoRegion? = nil, regionEvidence: Evidence? = nil
    ) {
        self.styles = styles
        self.styleEvidence = styles.isEmpty ? nil : styleEvidence
        self.region = region
        self.regionEvidence = region == nil ? nil : regionEvidence
    }

    public static let unclassified = MusicVideoClassification()
}

/// MV 页选中的筛选。`.any` 不筛;`.unclassified` 只列没有归类的。
public struct MusicVideoFilter: Equatable, Sendable {
    public enum Choice<Value: MusicVideoFilterValue>: Hashable, Sendable {
        case any
        case value(Value)
        case unclassified

        public var titleKey: String {
            switch self {
            case .any: Value.anyTitleKey
            case .value(let value): value.titleKey
            case .unclassified: "music_video_unclassified"
            }
        }
    }

    public var style: Choice<MusicVideoStyle>
    public var region: Choice<MusicVideoRegion>

    public init(style: Choice<MusicVideoStyle> = .any, region: Choice<MusicVideoRegion> = .any) {
        self.style = style
        self.region = region
    }

    public var isActive: Bool { style != .any || region != .any }

    public func matches(_ classification: MusicVideoClassification) -> Bool {
        Self.matches(style, classification) && Self.matches(region, classification)
    }

    static func matches(_ choice: Choice<MusicVideoStyle>, _ classification: MusicVideoClassification) -> Bool {
        switch choice {
        case .any: true
        case .value(let style): classification.styles.contains(style)
        case .unclassified: classification.styles.isEmpty
        }
    }

    static func matches(_ choice: Choice<MusicVideoRegion>, _ classification: MusicVideoClassification) -> Bool {
        switch choice {
        case .any: true
        case .value(let region): classification.region.map(region.includes) ?? false
        case .unclassified: classification.region == nil
        }
    }
}

/// 筛选菜单里列哪些档、各有几支。一档的数目按另一项当前的选择算,菜单上写几支,点了就是几支;
/// 一支都没有的档不列(正选着的那一档留着,免得菜单里找不到当前的选择)。
public struct MusicVideoFilterOptions: Equatable, Sendable {
    public struct Option<Value: MusicVideoFilterValue>: Equatable, Sendable {
        public let choice: MusicVideoFilter.Choice<Value>
        public let count: Int

        public init(choice: MusicVideoFilter.Choice<Value>, count: Int) {
            self.choice = choice
            self.count = count
        }
    }

    public let styles: [Option<MusicVideoStyle>]
    public let regions: [Option<MusicVideoRegion>]
    /// 一支都归不进任何曲风(地区)时,那颗菜单不用出现:里面只会有「未分类」。
    public let offersStyles: Bool
    public let offersRegions: Bool

    public init(_ classifications: some Collection<MusicVideoClassification>, filter: MusicVideoFilter) {
        var styleCounts: [MusicVideoFilter.Choice<MusicVideoStyle>: Int] = [:]
        var regionCounts: [MusicVideoFilter.Choice<MusicVideoRegion>: Int] = [:]
        var hasStyle = false
        var hasRegion = false
        for classification in classifications {
            hasStyle = hasStyle || !classification.styles.isEmpty
            hasRegion = hasRegion || classification.region != nil
            if MusicVideoFilter.matches(filter.region, classification) {
                styleCounts[.any, default: 0] += 1
                if classification.styles.isEmpty { styleCounts[.unclassified, default: 0] += 1 }
                for style in Set(classification.styles) { styleCounts[.value(style), default: 0] += 1 }
            }
            if MusicVideoFilter.matches(filter.style, classification) {
                regionCounts[.any, default: 0] += 1
                if let region = classification.region {
                    for option in MusicVideoRegion.allCases where option.includes(region) {
                        regionCounts[.value(option), default: 0] += 1
                    }
                } else {
                    regionCounts[.unclassified, default: 0] += 1
                }
            }
        }
        styles = Self.options(MusicVideoStyle.allCases, counts: styleCounts, selected: filter.style)
        regions = Self.options(MusicVideoRegion.allCases, counts: regionCounts, selected: filter.region)
        offersStyles = hasStyle || filter.style != .any
        offersRegions = hasRegion || filter.region != .any
    }

    private static func options<Value>(
        _ values: [Value], counts: [MusicVideoFilter.Choice<Value>: Int], selected: MusicVideoFilter.Choice<Value>
    ) -> [Option<Value>] {
        let choices = [.any] + values.map(MusicVideoFilter.Choice.value) + [.unclassified]
        return choices.compactMap { choice in
            let count = counts[choice] ?? 0
            guard count > 0 || choice == .any || choice == selected else { return nil }
            return Option(choice: choice, count: count)
        }
    }
}
