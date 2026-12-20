import Foundation
import PrimuseKit
import SwiftUI

/// 歌曲行尾部 ⋯ 菜单里可以收起的几项。基本操作(入队、加入歌单、分享、选择、置顶、喜欢与不喜欢、
/// 歌曲信息、复制歌名、移出与删除)不在这里,一直都在。
///
/// 原始值是存进设置里的位序号:只能往后加,不能改已有的值。
enum SongRowMenuAction: Int, CaseIterable, Identifiable, Sendable {
    case edit = 0
    case radio = 1
    case similar = 2
    case playbackRange = 3
    case clipExport = 4
    case shuffleLink = 5
    case offlineDownload = 6

    var id: Int { rawValue }
}

/// 一组 `SongRowMenuAction`,按位存成一个整数。
struct SongRowMenuActions: OptionSet, Sendable {
    let rawValue: Int

    init(rawValue: Int) {
        self.rawValue = rawValue
    }

    init(_ action: SongRowMenuAction) {
        self.init(rawValue: 1 << action.rawValue)
    }

    static let all: SongRowMenuActions = SongRowMenuAction.allCases.reduce(into: []) {
        $0.formUnion(SongRowMenuActions($1))
    }

    func contains(_ action: SongRowMenuAction) -> Bool {
        contains(SongRowMenuActions(action))
    }

    /// 认识的几项里有几项在这一组里;以后版本加的位、坏数据都不算。
    var knownCount: Int {
        SongRowMenuAction.allCases.count { contains($0) }
    }
}

/// 行尾 ⋯ 横排还是竖排。
enum SongRowActionButtonAxis: String, CaseIterable, Identifiable, Sendable {
    case horizontal
    case vertical

    var id: String { rawValue }
}

/// iPhone、iPad 歌曲行上可以自己定的几样:多音乐源时的来源、「不喜欢」标记、歌单页的 ⋯、⋯ 的方向、⋯ 菜单里给哪几项。
///
/// 每一项各存一个键,没设过时和原来的样子一样。启动时读一次、改的时候写回;行上读的是已经解开的值,
/// 每行只是一次属性读取,不解析字符串,也不各自监听 `UserDefaults`。读到某一项的视图只在那一项变化时重画。
/// Mac 的歌曲行和菜单不读这些设置(见下面各个入口)。
@MainActor
@Observable
final class SongRowPreferences {
    var showsSourceBadge: Bool {
        didSet { defaults.set(showsSourceBadge, forKey: Self.showsSourceBadgeKey) }
    }
    /// 只管行尾那枚标记;压暗与整张播放时跳过照旧。
    var showsDislikeMarker: Bool {
        didSet { defaults.set(showsDislikeMarker, forKey: Self.showsDislikeMarkerKey) }
    }
    /// 歌单、「我喜欢」、智能歌单的行尾放不放 ⋯。默认不放,和原来一样。
    var showsActionButtonInPlaylists: Bool {
        didSet { defaults.set(showsActionButtonInPlaylists, forKey: Self.playlistActionButtonKey) }
    }
    var actionButtonAxis: SongRowActionButtonAxis {
        didSet { defaults.set(actionButtonAxis.rawValue, forKey: Self.actionButtonAxisKey) }
    }
    /// 从行尾 ⋯ 里收起的几项。存的是收起的:没设过是空的,以后加的新项也默认显示。
    var hiddenMenuActions: SongRowMenuActions {
        didSet { defaults.set(hiddenMenuActions.rawValue, forKey: Self.hiddenMenuActionsKey) }
    }

    @ObservationIgnored private let defaults: UserDefaults

    /// `defaults` 给测试用;App 里用 `shared`。
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        showsSourceBadge = defaults.object(forKey: Self.showsSourceBadgeKey) as? Bool ?? true
        showsDislikeMarker = defaults.object(forKey: Self.showsDislikeMarkerKey) as? Bool ?? true
        showsActionButtonInPlaylists = defaults.object(forKey: Self.playlistActionButtonKey) as? Bool ?? false
        actionButtonAxis = defaults.string(forKey: Self.actionButtonAxisKey)
            .flatMap(SongRowActionButtonAxis.init(rawValue:)) ?? .horizontal
        hiddenMenuActions = SongRowMenuActions(rawValue: defaults.integer(forKey: Self.hiddenMenuActionsKey))
    }
}

extension SongRowPreferences {
    static let shared = SongRowPreferences()

    nonisolated static let showsSourceBadgeKey = "primuse.library.songRow.showsSource"
    nonisolated static let showsDislikeMarkerKey = "primuse.library.songRow.showsDislikeIcon"
    nonisolated static let playlistActionButtonKey = "primuse.library.songRow.playlistMoreButton"
    nonisolated static let actionButtonAxisKey = "primuse.library.songRow.moreButtonAxis"
    nonisolated static let hiddenMenuActionsKey = "primuse.library.songRow.hiddenMenuActions"

    func showsMenuAction(_ action: SongRowMenuAction) -> Bool {
        !hiddenMenuActions.contains(action)
    }

    func setMenuAction(_ action: SongRowMenuAction, shown: Bool) {
        var hidden = hiddenMenuActions
        if shown {
            hidden.subtract(SongRowMenuActions(action))
        } else {
            hidden.formUnion(SongRowMenuActions(action))
        }
        hiddenMenuActions = hidden
    }

    /// 歌单页这一行要不要放 ⋯。Mac 上这些页面本来就不画 ⋯,照旧不给。
    static func showsPlaylistActionButton(isSelecting: Bool = false, isReordering: Bool = false) -> Bool {
        #if os(iOS)
        showsPlaylistActionButton(
            preference: shared.showsActionButtonInPlaylists,
            isSelecting: isSelecting,
            isReordering: isReordering
        )
        #else
        false
        #endif
    }

    /// 设置里打开、而且不在多选或调整顺序时才放:那两种状态下点行是勾选、拖动,⋯ 只会挡手。
    nonisolated static func showsPlaylistActionButton(preference: Bool, isSelecting: Bool, isReordering: Bool) -> Bool {
        preference && !isSelecting && !isReordering
    }

    /// 这一份单曲菜单里给哪几项可选操作。只有 iPhone、iPad 上整行尾部的 ⋯ 按设置收起;
    /// 同一行的长按菜单一项不少,收起的操作随时找得到。Mac 的菜单不变。
    static func visibleMenuActions(entryPoint: SingleSongScrapeEntryPoint, isStandaloneMenu: Bool) -> SongRowMenuActions {
        #if os(iOS)
        visibleMenuActions(hidden: shared.hiddenMenuActions, entryPoint: entryPoint, isStandaloneMenu: isStandaloneMenu)
        #else
        .all
        #endif
    }

    /// `isStandaloneMenu`:只有 ⋯、没有整行的地方(搜索结果卡片)。那里没有长按菜单兜底,一项不收。
    nonisolated static func visibleMenuActions(
        hidden: SongRowMenuActions,
        entryPoint: SingleSongScrapeEntryPoint,
        isStandaloneMenu: Bool
    ) -> SongRowMenuActions {
        guard entryPoint == .songRowActionMenu, !isStandaloneMenu else { return .all }
        return SongRowMenuActions.all.subtracting(hidden)
    }
}

/// 副标题末尾的来源。多音乐源时调用方才给名字;设置里关掉后不画。只有这一小块读那项设置,开关时不重画整行。
/// body 是几段并列的内容,放进副标题的 `HStack` 里和别的段落一样按间距排。
struct SongRowSourceBadge: View {
    let name: String?
    let iconName: String?
    /// 前面已经有别的段落时加一个分隔点。
    let leadingSeparator: Bool

    var body: some View {
        if let name, Self.isVisible {
            if leadingSeparator {
                Text("·")
            }
            if let iconName {
                Image(systemName: iconName)
            }
            Text(name)
        }
    }

    private static var isVisible: Bool {
        #if os(iOS)
        SongRowPreferences.shared.showsSourceBadge
        #else
        true
        #endif
    }
}

/// 行尾 ⋯ 的图标,横排或竖排按设置。只有这枚图标读那项设置。
struct SongRowActionMenuLabel: View {
    /// 单独摆的 ⋯(搜索结果卡片)和旁边专辑、艺人的 ⋯ 保持一样,不跟歌曲行的设置。
    var followsPreferences = true

    var body: some View {
        Image(systemName: "ellipsis")
            .rotationEffect(isVertical ? .degrees(90) : .zero)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(width: 32, height: 32)
            .contentShape(Rectangle())
    }

    private var isVertical: Bool {
        #if os(iOS)
        followsPreferences && SongRowPreferences.shared.actionButtonAxis == .vertical
        #else
        false
        #endif
    }
}
