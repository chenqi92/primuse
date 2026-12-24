#if os(iOS) || os(macOS)
import PrimuseKit
import SwiftUI
#if os(iOS)
import UIKit
#endif

// MARK: - 入口:长按编辑页里的区块

extension EnvironmentValues {
    /// 首页编辑页请求打开「调整顺序」面板。参数是长按的那一块(默认首页是 `HomeSectionKind.rawValue`,
    /// 自由排版是区块 id);从按钮打开时传 nil。没有宿主(真实首页)时为 nil,长按不做任何事。
    @Entry var homeArrangeRequest: (@MainActor (String?) -> Void)? = nil
}

extension View {
    /// 编辑态里长按一块:打开「调整顺序」面板并定位到这一块。整块被拖着满页跑太难对准,
    /// 面板里每块缩成一行、隐藏的不占位置,一屏就能看完整页的先后。
    func homeArrangeOnLongPress(id: String) -> some View {
        modifier(HomeArrangeLongPressModifier(id: id))
    }
}

private struct HomeArrangeLongPressModifier: ViewModifier {
    let id: String
    @Environment(\.homeArrangeRequest) private var request
    @State private var feedbackTrigger = 0

    func body(content: Content) -> some View {
        if let request {
            content
                .contentShape(.interaction, RoundedRectangle(cornerRadius: 16, style: .continuous))
                .onLongPressGesture(minimumDuration: 0.4) {
                    feedbackTrigger &+= 1
                    request(id)
                }
                .sensoryFeedback(.impact(weight: .medium), trigger: feedbackTrigger)
                .accessibilityAction(named: Text(HomeFreeformText.string("home_arrange_title"))) {
                    request(id)
                }
        } else {
            content
        }
    }
}
#endif

#if os(iOS)
// MARK: - 面板本体

/// 面板里的一行:一块区块缩成示意图加名字。
struct HomeArrangeRow: Identifiable {
    enum Title {
        case key(LocalizedStringKey)
        case verbatim(String)

        var text: Text {
            switch self {
            case .key(let key): Text(key)
            case .verbatim(let string): Text(verbatim: string)
            }
        }
    }

    let id: String
    let title: Title
    let detail: String
    let sketch: HomeFreeformDisplayStyle
    let tintHex: String?
    let isVisible: Bool
    let wideSpan: HomeWideSpan
    /// 跟随方案时实际占整行还是半栏,给「跟随方案」那一项标出当下的结果。
    let followsFullWidth: Bool
}

/// 显示中的区块可拖动排序;隐藏的区块收在最后一组,只能重新打开,不参与排序。
private struct HomeArrangeList: View {
    let rows: [HomeArrangeRow]
    let focusedID: String?
    let showsWideSpans: Bool
    var onMoveVisible: (IndexSet, Int) -> Void
    var onPlace: (String, Int) -> Void
    var onSetVisible: (String, Bool) -> Void
    var onSetSpan: (String, HomeWideSpan) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let visible = rows.filter(\.isVisible)
        let hidden = rows.filter { !$0.isVisible }
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    if let focusedID, let focused = visible.first(where: { $0.id == focusedID }) {
                        Section {
                            focusedQuickMoves(focused, visibleCount: visible.count)
                        }
                    }

                    Section {
                        ForEach(visible) { row in
                            rowView(row)
                                .id(row.id)
                                .listRowBackground(row.id == focusedID ? Color.accentColor.opacity(0.14) : nil)
                        }
                        .onMove(perform: onMoveVisible)
                    } header: {
                        Text(HomeFreeformText.string("home_arrange_visible_header"))
                    } footer: {
                        Text(HomeFreeformText.string(showsWideSpans ? "home_arrange_footer_wide" : "home_arrange_footer"))
                    }

                    if !hidden.isEmpty {
                        Section(HomeFreeformText.string("home_arrange_hidden_header")) {
                            ForEach(hidden) { row in
                                rowView(row)
                                    .moveDisabled(true)
                            }
                        }
                    }
                }
                .environment(\.editMode, .constant(.active))
                .onAppear {
                    guard let focusedID else { return }
                    proxy.scrollTo(focusedID, anchor: .center)
                }
            }
            .navigationTitle(HomeFreeformText.string("home_arrange_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "done")) { dismiss() }
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("home.arrange.done")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func focusedQuickMoves(_ row: HomeArrangeRow, visibleCount: Int) -> some View {
        let position = rows.filter(\.isVisible).firstIndex { $0.id == row.id } ?? 0
        return HStack(spacing: 10) {
            row.title.text
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: 8)
            Button {
                pmWithAnimation(.list) { onPlace(row.id, 0) }
            } label: {
                Label(HomeFreeformText.string("home_arrange_move_top"), systemImage: "arrow.up.to.line")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .disabled(position == 0)
            Button {
                pmWithAnimation(.list) { onPlace(row.id, visibleCount - 1) }
            } label: {
                Label(HomeFreeformText.string("home_arrange_move_bottom"), systemImage: "arrow.down.to.line")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .disabled(position >= visibleCount - 1)
        }
    }

    private func rowView(_ row: HomeArrangeRow) -> some View {
        HStack(spacing: 12) {
            HomeFreeformStyleSchematic(style: row.sketch)
                .frame(width: 44, height: 30)
                .padding(5)
                .background(
                    (Color(freeformHex: row.tintHex) ?? Color.secondary).opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                row.title.text
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if !row.detail.isEmpty {
                    Text(row.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            if showsWideSpans, row.isVisible {
                spanMenu(row)
            }

            Button {
                pmWithAnimation(.list) { onSetVisible(row.id, !row.isVisible) }
            } label: {
                Image(systemName: row.isVisible ? "eye" : "eye.slash")
                    .font(.footnote.weight(.semibold))
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text(HomeFreeformText.string(row.isVisible ? "home_arrange_hide" : "home_arrange_show")))
        }
        .opacity(row.isVisible ? 1 : 0.6)
        .accessibilityIdentifier("home.arrange.row.\(row.id)")
    }

    private func spanMenu(_ row: HomeArrangeRow) -> some View {
        let effective: HomeWideSpan = row.wideSpan == .automatic
            ? (row.followsFullWidth ? .full : .half)
            : row.wideSpan
        return Menu {
            Picker(HomeFreeformText.string("home_wide_span_label"), selection: Binding(
                get: { row.wideSpan },
                set: { span in pmWithAnimation(.list) { onSetSpan(row.id, span) } }
            )) {
                ForEach(HomeWideSpan.allCases) { span in
                    Label(spanTitle(span, followsFullWidth: row.followsFullWidth), systemImage: span.icon)
                        .tag(span)
                }
            }
        } label: {
            Image(systemName: effective.icon)
                .font(.footnote.weight(.semibold))
                .symbolVariant(row.wideSpan == .automatic ? .none : .fill)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(HomeFreeformText.string("home_wide_span_label")))
    }

    private func spanTitle(_ span: HomeWideSpan, followsFullWidth: Bool) -> String {
        guard span == .automatic else { return HomeFreeformText.string(span.titleKey) }
        let resolved = HomeFreeformText.string(followsFullWidth ? HomeWideSpan.full.titleKey : HomeWideSpan.half.titleKey)
        return HomeFreeformText.string(span.titleKey) + " · " + resolved
    }
}

/// 这台设备会不会用到宽画布(iPad、折叠屏 iPhone);普通 iPhone 上不显示占位选项。
@MainActor
enum HomeArrangeDevice {
    static var supportsWideCanvas: Bool {
        UIDevice.current.userInterfaceIdiom == .pad || PMFoldableDevice.isFoldable
    }
}

// MARK: - 默认首页

extension HomeSectionKind {
    /// 首页上这一块的显隐开关存在哪个键里,与 `HomeView` 里各个 `@AppStorage` 同一个键;
    /// 默认值见 `HomeView.defaultSectionVisibility`。
    var homeVisibilityKey: String {
        switch self {
        case .continueSpaces: "primuse.home.showContinueSpaces"
        case .startListening: ListeningIntentService.homeVisibilityKey
        case .albumPick: AlbumRecommendationService.homeVisibilityKey
        case .continueListening: "primuse.home.showContinueListening"
        case .radio: "primuse.home.showRadio"
        case .booksInProgress: "primuse.home.showBooksInProgress"
        case .audiobooks: "primuse.home.showAudiobooks"
        case .podcasts: "primuse.home.showPodcasts"
        case .quickAccess: "primuse.home.showQuickAccess"
        case .forYou: "primuse.home.showForYou"
        case .playlists: "primuse.home.showPlaylists"
        case .folders: "primuse.home.showFolders"
        case .listeningRanking: "primuse.home.showListeningRanking"
        case .topArtists: "primuse.home.showTopArtists"
        case .recentlyAdded: "primuse.home.showRecentlyAdded"
        case .recentlyAddedSongs: "primuse.home.showRecentlyAddedSongs"
        case .stats: "primuse.home.showStatsGlimpse"
        case .musicVideos: "primuse.home.showMusicVideos"
        }
    }

    @MainActor
    func isShownOnHome(defaults: UserDefaults = .standard) -> Bool {
        let key = homeVisibilityKey
        return defaults.object(forKey: key) as? Bool ?? HomeView.defaultSectionVisibility[key] ?? true
    }

    /// 面板里写的名字。「我的歌单」起过别的标题时写那个,和首页上看到的一样。
    func arrangeTitle(playlists stored: String) -> HomeArrangeRow.Title {
        if self == .playlists, let named = HomePlaylistSelection.title(stored) { return .verbatim(named) }
        return .key(title)
    }

    /// 面板里画哪种示意图:按这一块此刻的样式,只有一种样子的区块按它的样子画。
    func arrangeSketch(style: HomeSectionLayoutStyle) -> HomeFreeformDisplayStyle {
        switch self {
        case .stats: .colorBlocks
        case .albumPick: .heroBanner
        case .continueSpaces, .radio, .booksInProgress, .audiobooks, .podcasts: .coverCarousel
        default:
            switch style {
            case .list: .verticalList
            case .carousel: .coverCarousel
            case .grid: .coverGrid
            }
        }
    }
}

/// 默认首页的「调整顺序」面板:顺序、样式、宽屏占位都从存档里读,改了直接写回去,首页编辑页跟着变。
struct HomeClassicArrangeSheet: View {
    let focusedID: String?

    @AppStorage(HomeSectionConfiguration.orderKey) private var orderRawValue = ""
    @AppStorage(HomeSectionLayoutConfiguration.storageKey) private var layoutRawValue = ""
    @AppStorage(HomeWideSpanOverrides.storageKey) private var spansRawValue = ""
    @AppStorage(HomeWideArrangement.storageKey) private var arrangement: HomeWideArrangement = .automatic
    @AppStorage(HomePlaylistSelection.titleStorageKey) private var playlistsTitle = ""
    /// 显隐开关分散在十几个键里,这里不逐个绑;面板自己改了开关之后加一,让列表重读。
    @State private var visibilityRevision = 0

    var body: some View {
        let _ = visibilityRevision
        let order = HomeSectionConfiguration.decode(orderRawValue).filter(\.isUserConfigurable)
        let layout = HomeSectionLayoutConfiguration.decode(layoutRawValue)
        let spans = HomeWideSpanOverrides.decode(spansRawValue)
        let visibility = Dictionary(uniqueKeysWithValues: order.map { ($0, $0.isShownOnHome()) })
        let rows = order.map { section -> HomeArrangeRow in
            let style = layout.style(for: section)
            let configurable = HomeSectionLayoutPolicy.isConfigurable(section)
            let layoutTitle = configurable ? NSLocalizedString(style.titleKey, comment: "") : ""
            // 艺术家画成人像卡片时写明,示意图也换成卡片的。
            let usesArtistCards = section == .topArtists && layout.artistStyle == .portraitCard
            return HomeArrangeRow(
                id: section.rawValue,
                title: section.arrangeTitle(playlists: playlistsTitle),
                detail: usesArtistCards
                    ? layoutTitle + " · " + NSLocalizedString(layout.artistStyle.titleKey, comment: "")
                    : layoutTitle,
                sketch: usesArtistCards ? .artistCards : section.arrangeSketch(style: style),
                tintHex: nil,
                isVisible: visibility[section] ?? true,
                wideSpan: spans.span(for: section.rawValue),
                followsFullWidth: HomeWideArrangementPolicy.isFullSpan(
                    prefersFullWidth: HomeWideArrangementPolicy.prefersFullWidth(section, style: style),
                    override: .automatic,
                    arrangement: arrangement
                )
            )
        }
        HomeArrangeList(
            rows: rows,
            focusedID: focusedID,
            showsWideSpans: HomeArrangeDevice.supportsWideCanvas,
            onMoveVisible: { source, destination in
                updateOrder { order in
                    HomeArrangeOrderPolicy.movingVisible(order, fromOffsets: source, toOffset: destination) {
                        visibility[$0] ?? true
                    }
                }
            },
            onPlace: { id, position in
                guard let section = HomeSectionKind(rawValue: id) else { return }
                updateOrder { order in
                    HomeArrangeOrderPolicy.placingVisible(order, id: section, atVisiblePosition: position) {
                        visibility[$0] ?? true
                    }
                }
            },
            onSetVisible: { id, visible in
                guard let section = HomeSectionKind(rawValue: id) else { return }
                UserDefaults.standard.set(visible, forKey: section.homeVisibilityKey)
                visibilityRevision &+= 1
            },
            onSetSpan: { id, span in
                var next = HomeWideSpanOverrides.decode(spansRawValue)
                next.setSpan(span, for: id)
                spansRawValue = next.encoded()
            }
        )
    }

    /// 只在可配置的区块之间排;完整顺序里其余区块(目前没有)原样留着。
    private func updateOrder(_ transform: ([HomeSectionKind]) -> [HomeSectionKind]) {
        let full = HomeSectionConfiguration.decode(orderRawValue)
        let configurable = full.filter(\.isUserConfigurable)
        let reordered = transform(configurable)
        guard reordered != configurable else { return }
        let next = HomeArrangeOrderPolicy.reorderingVisible(full, visibleOrder: reordered) { $0.isUserConfigurable }
        orderRawValue = HomeSectionConfiguration.encode(next)
    }
}

// MARK: - 自由排版

/// 自由排版方案的「调整顺序」面板,列的是正在用的那一套;每一下改的都是画着这一行的那一套。
struct HomeFreeformArrangeSheet: View {
    let focusedID: String?

    @AppStorage(HomeFreeformWorkspace.storageKey) private var workspaceRawValue = ""

    var body: some View {
        let scheme = HomeFreeformWorkspace.decode(workspaceRawValue).activeFreeformScheme
        let blocks = scheme?.blocks ?? []
        let arrangement = scheme?.wideArrangement ?? .automatic
        let rows = blocks.map { block -> HomeArrangeRow in
            let styles = HomeFreeformPolicy.supportedStyles(for: block.source)
            return HomeArrangeRow(
                id: block.id,
                title: .verbatim(HomeFreeformDataResolver.defaultTitle(for: block)),
                detail: styles.isEmpty ? "" : HomeFreeformText.string(block.displayStyle.titleKey),
                sketch: block.displayStyle,
                tintHex: block.tintHex,
                isVisible: block.isVisible,
                wideSpan: block.wideSpan,
                followsFullWidth: HomeWideArrangementPolicy.isFullSpan(
                    prefersFullWidth: HomeWideArrangementPolicy.prefersFullWidth(block),
                    override: .automatic,
                    arrangement: arrangement
                )
            )
        }
        HomeArrangeList(
            rows: rows,
            focusedID: focusedID,
            showsWideSpans: HomeArrangeDevice.supportsWideCanvas,
            onMoveVisible: { source, destination in
                let visibleIDs = blocks.filter(\.isVisible).map(\.id)
                let moved = HomeArrangeOrderPolicy.moving(visibleIDs, fromOffsets: source, toOffset: destination)
                mutateScheme(scheme?.id) { $0.reorderVisibleBlocks(moved) }
            },
            onPlace: { id, position in
                var visibleIDs = blocks.filter(\.isVisible).map(\.id)
                guard let from = visibleIDs.firstIndex(of: id) else { return }
                visibleIDs.remove(at: from)
                visibleIDs.insert(id, at: min(max(position, 0), visibleIDs.count))
                mutateScheme(scheme?.id) { $0.reorderVisibleBlocks(visibleIDs) }
            },
            onSetVisible: { id, visible in
                mutateScheme(scheme?.id) { $0.updateBlock(id: id) { $0.isVisible = visible } }
            },
            onSetSpan: { id, span in
                mutateScheme(scheme?.id) { $0.updateBlock(id: id) { $0.wideSpan = span } }
            }
        )
    }

    private func mutateScheme(_ id: String?, _ transform: (inout HomeFreeformScheme) -> Void) {
        guard let id, let next = HomeFreeformWorkspace.editing(workspaceRawValue, schemeID: id, transform) else { return }
        workspaceRawValue = next
    }
}
#endif
