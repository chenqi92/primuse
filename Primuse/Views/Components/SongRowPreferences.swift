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
    case goToAlbum = 7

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

/// iPhone、iPad 歌曲行上可以自己定的几样:多音乐源时的来源、「不喜欢」标记、歌单页的 ⋯、⋯ 的方向、⋯ 菜单里给哪几项,
/// 以及极简模式列表里的音质标签写成文字还是图标。
///
/// 每一项各存一个键,没设过时和原来的样子一样。启动时读一次、改的时候写回;行上读的是已经解开的值,
/// 每行只是一次属性读取,不解析字符串,也不各自监听 `UserDefaults`。读到某一项的视图只在那一项变化时重画。
/// 这几个键随 iCloud 与设置备份走(`InterfaceLayoutSync`):拉下来、恢复备份时值直接写进 UserDefaults,
/// 整个 App 只在这一份上听一次变更,值真变了才跟上,不用重开 App。
/// Mac 的歌曲行和菜单不读这些设置(见下面各个入口)。
@MainActor
@Observable
final class SongRowPreferences {
    var showsSourceBadge: Bool {
        didSet { persist(showsSourceBadge, forKey: Self.showsSourceBadgeKey) }
    }
    /// 只管行尾那枚标记;压暗与整张播放时跳过照旧。
    var showsDislikeMarker: Bool {
        didSet { persist(showsDislikeMarker, forKey: Self.showsDislikeMarkerKey) }
    }
    /// 歌单、「我喜欢」、智能歌单的行尾放不放 ⋯。默认不放,和原来一样。
    var showsActionButtonInPlaylists: Bool {
        didSet { persist(showsActionButtonInPlaylists, forKey: Self.playlistActionButtonKey) }
    }
    /// 歌曲行副标题是否显示专辑名（关闭后仅显示艺人/时长）。
    var showsAlbumName: Bool {
        didSet { persist(showsAlbumName, forKey: Self.showsAlbumNameKey) }
    }
    /// 歌曲行尾部是否显示 ⋯ 按钮（关闭后仍可长按打开完整菜单）。
    var showsActionButton: Bool {
        didSet { persist(showsActionButton, forKey: Self.showsActionButtonKey) }
    }
    var actionButtonAxis: SongRowActionButtonAxis {
        didSet { persist(actionButtonAxis.rawValue, forKey: Self.actionButtonAxisKey) }
    }
    /// 从行尾 ⋯ 里收起的几项。存的是收起的:没设过是空的,以后加的新项也默认显示。
    var hiddenMenuActions: SongRowMenuActions {
        didSet { persist(hiddenMenuActions.rawValue, forKey: Self.hiddenMenuActionsKey) }
    }
    /// 副标题前面的「Hi-Res」「DSD」写成文字还是图标。默认只有文字,和原来一样。
    var qualityBadgeContent: AudioQualityBadgeContent {
        didSet { persist(qualityBadgeContent.rawValue, forKey: Self.qualityBadgeContentKey) }
    }

    @ObservationIgnored private let defaults: UserDefaults
    /// 正照着 UserDefaults 里的值对齐:值本来就在那儿,不再写回去。
    @ObservationIgnored private var isApplyingStoredValues = false
    @ObservationIgnored nonisolated(unsafe) private var observer: NSObjectProtocol?

    /// `defaults` 给测试用;App 里用 `shared`。
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = SongRowStoredPreferences(defaults)
        showsSourceBadge = stored.showsSourceBadge
        showsDislikeMarker = stored.showsDislikeMarker
        showsActionButtonInPlaylists = stored.showsActionButtonInPlaylists
        showsAlbumName = stored.showsAlbumName
        showsActionButton = stored.showsActionButton
        actionButtonAxis = stored.actionButtonAxis
        hiddenMenuActions = stored.hiddenMenuActions
        qualityBadgeContent = stored.qualityBadgeContent
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: nil
        ) { [weak self] _ in
            // 变更通知在写偏好的那条线程上同步送达;不在主线程上时只投递过去,不等。
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.reloadFromDefaults() }
            } else {
                Task { @MainActor in self?.reloadFromDefaults() }
            }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}

extension SongRowPreferences {
    static let shared = SongRowPreferences()

    func showsPlayerStatusItem(_ item: NowPlayingStatusItem, in layout: NowPlayingControlLayout) -> Bool {
        #if os(iOS)
        if item == .source && !showsSourceBadge { return false }
        #endif
        return layout.showsStatusItem(item)
    }

    nonisolated static let showsSourceBadgeKey = "primuse.library.songRow.showsSource"
    nonisolated static let showsDislikeMarkerKey = "primuse.library.songRow.showsDislikeIcon"
    nonisolated static let playlistActionButtonKey = "primuse.library.songRow.playlistMoreButton"
    nonisolated static let showsAlbumNameKey = "primuse.library.songRow.showsAlbumName"
    nonisolated static let showsActionButtonKey = "primuse.library.songRow.showsMoreButton"
    nonisolated static let actionButtonAxisKey = "primuse.library.songRow.moreButtonAxis"
    nonisolated static let hiddenMenuActionsKey = "primuse.library.songRow.hiddenMenuActions"
    nonisolated static let qualityBadgeContentKey = "primuse.library.songRow.qualityBadge"

    /// 设置里改的那一项写回 UserDefaults(`InterfaceLayoutSync` 看到后推 iCloud)。
    private func persist(_ value: Any, forKey key: String) {
        guard !isApplyingStoredValues else { return }
        defaults.set(value, forKey: key)
    }

    /// 别处写了 UserDefaults(iCloud 拉下来、恢复设置备份):和手上不一样的那几项才赋值,只有读到它的视图重画。
    /// 设置里改了一项、写回去时也会走到这里,那时读出来和手上的一样,什么也不做。
    private func reloadFromDefaults() {
        let stored = SongRowStoredPreferences(defaults)
        isApplyingStoredValues = true
        defer { isApplyingStoredValues = false }
        if showsSourceBadge != stored.showsSourceBadge { showsSourceBadge = stored.showsSourceBadge }
        if showsDislikeMarker != stored.showsDislikeMarker { showsDislikeMarker = stored.showsDislikeMarker }
        if showsActionButtonInPlaylists != stored.showsActionButtonInPlaylists {
            showsActionButtonInPlaylists = stored.showsActionButtonInPlaylists
        }
        if showsAlbumName != stored.showsAlbumName { showsAlbumName = stored.showsAlbumName }
        if showsActionButton != stored.showsActionButton { showsActionButton = stored.showsActionButton }
        if actionButtonAxis != stored.actionButtonAxis { actionButtonAxis = stored.actionButtonAxis }
        if hiddenMenuActions != stored.hiddenMenuActions { hiddenMenuActions = stored.hiddenMenuActions }
        if qualityBadgeContent != stored.qualityBadgeContent { qualityBadgeContent = stored.qualityBadgeContent }
    }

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
            showsRowActionButton: shared.showsActionButton,
            isSelecting: isSelecting,
            isReordering: isReordering
        )
        #else
        false
        #endif
    }

    /// 设置里打开、而且不在多选或调整顺序时才放:那两种状态下点行是勾选、拖动,⋯ 只会挡手。
    nonisolated static func showsPlaylistActionButton(
        preference: Bool,
        showsRowActionButton: Bool = true,
        isSelecting: Bool,
        isReordering: Bool
    ) -> Bool {
        preference && showsRowActionButton && !isSelecting && !isReordering
    }

    /// 歌曲行是否显示专辑名（兼顾调用方与 iOS 歌曲行显示设置；Mac 不读该设置）。
    static func showsAlbumName(callerShowsAlbum: Bool) -> Bool {
        #if os(iOS)
        showsAlbumName(callerShowsAlbum: callerShowsAlbum, preference: shared.showsAlbumName)
        #else
        callerShowsAlbum
        #endif
    }

    nonisolated static func showsAlbumName(callerShowsAlbum: Bool, preference: Bool) -> Bool {
        callerShowsAlbum && preference
    }

    /// 歌曲行尾部是否显示 ⋯ 按钮（兼顾调用方与 iOS 歌曲行显示设置；Mac 不显示行尾 ⋯）。
    static func showsTrailingActionButton(callerShowsActions: Bool) -> Bool {
        #if os(iOS)
        showsTrailingActionButton(callerShowsActions: callerShowsActions, preference: shared.showsActionButton)
        #else
        false
        #endif
    }

    nonisolated static func showsTrailingActionButton(callerShowsActions: Bool, preference: Bool) -> Bool {
        callerShowsActions && preference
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

/// UserDefaults 里存着的那几项,启动时和别处写了之后都照这个读。没设过、认不出的值都按原来的样子;
/// iCloud 键值同步把整数当小数推上去,读回来照样是那几位。
private struct SongRowStoredPreferences {
    let showsSourceBadge: Bool
    let showsDislikeMarker: Bool
    let showsActionButtonInPlaylists: Bool
    let showsAlbumName: Bool
    let showsActionButton: Bool
    let actionButtonAxis: SongRowActionButtonAxis
    let hiddenMenuActions: SongRowMenuActions
    let qualityBadgeContent: AudioQualityBadgeContent

    init(_ defaults: UserDefaults) {
        showsSourceBadge = defaults.object(forKey: SongRowPreferences.showsSourceBadgeKey) as? Bool ?? true
        showsDislikeMarker = defaults.object(forKey: SongRowPreferences.showsDislikeMarkerKey) as? Bool ?? true
        showsActionButtonInPlaylists = defaults.object(forKey: SongRowPreferences.playlistActionButtonKey) as? Bool ?? false
        showsAlbumName = defaults.object(forKey: SongRowPreferences.showsAlbumNameKey) as? Bool ?? true
        showsActionButton = defaults.object(forKey: SongRowPreferences.showsActionButtonKey) as? Bool ?? true
        actionButtonAxis = defaults.string(forKey: SongRowPreferences.actionButtonAxisKey)
            .flatMap(SongRowActionButtonAxis.init(rawValue:)) ?? .horizontal
        hiddenMenuActions = SongRowMenuActions(rawValue: defaults.integer(forKey: SongRowPreferences.hiddenMenuActionsKey))
        qualityBadgeContent = .resolved(
            rawValue: defaults.string(forKey: SongRowPreferences.qualityBadgeContentKey), fallback: .words
        )
    }
}

/// 极简模式的歌曲行副标题最前面的「Hi-Res」「DSD」小标(`SongRowStyle.showsQualityBadge`)。只有这一小块读那项设置,
/// 换样子时不重画整行。
struct SongRowQualityBadge: View {
    let quality: AudioQuality

    private static let tint = Color(red: 0.72, green: 0.52, blue: 0.08)

    var body: some View {
        let badge = NowPlayingAudioTagBadgePolicy.tierBadge(for: quality, content: Self.content)
        HStack(spacing: 3) {
            if let symbol = badge.symbol {
                Image(systemName: symbol)
                    .imageScale(.small)
            }
            if let words = badge.words {
                Text(verbatim: words)
            }
        }
        .font(.caption2.weight(.bold))
        .foregroundStyle(Self.tint)
        .padding(.horizontal, 4)
        .padding(.vertical, 1)
        .background(Self.tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: badge.spokenName))
    }

    private static var content: AudioQualityBadgeContent {
        #if os(iOS)
        SongRowPreferences.shared.qualityBadgeContent
        #else
        .words
        #endif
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

/// iOS 歌单详情「隐藏简介与评论」的可见性规则：开启时同时收起歌单简介与评分/评论区；
/// 未开启时保留全局评论开关语义，Mac 不受该开关影响。
enum PlaylistHeaderCommentsVisibility {
    nonisolated static func showsDescription(text: String, hidesHeaderComments: Bool) -> Bool {
        !hidesHeaderComments && !text.isEmpty
    }

    nonisolated static func showsReviewSection(
        hidesHeaderComments: Bool,
        reviewsGloballyEnabled: Bool
    ) -> Bool {
        reviewsGloballyEnabled && !hidesHeaderComments
    }
}
