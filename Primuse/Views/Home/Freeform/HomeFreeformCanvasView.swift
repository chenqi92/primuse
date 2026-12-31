#if os(iOS) || os(macOS)
import PrimuseKit
import SwiftUI

/// 自由首页画布:承载整套 `HomeFreeformScheme` 的正常浏览态与所见即所得编辑态(iOS / iPadOS / macOS 共用)。
struct HomeFreeformCanvasView: View {
    let scheme: HomeFreeformScheme
    let snapshot: HomeFreeformSnapshotContext
    var books: SpokenWordLibrarySnapshot? = nil
    var editorMode: Bool = false
    var usesWideMetrics: Bool = false
    var isCompactHeight: Bool = false
    var horizontalInset: CGFloat = 20
    /// 宿主说这一刻可以按宽画布排(iOS 首页是 iPad 横屏、Duo 横握);画布自己还要够宽才排。
    /// Mac 的首页窗口只看画布宽度,默认就允许。
    #if os(macOS)
    var allowsWideArrangement = true
    #else
    var allowsWideArrangement = false
    #endif
    /// 网格按哪种画布分列(iOS 首页与编辑页给出);nil 时按画布自己量到的宽度定(Mac)。
    var gridCanvas: HomeGridCanvas? = nil
    var cardSurface: Color
    var onOpenSlice: (HomeFreeformSliceDestination) -> Void
    var onOpenBuiltin: (HomeFreeformBuiltinDestination) -> Void = { _ in }
    #if os(macOS)
    var onOpenAlbum: (Album) -> Void = { NotificationCenter.default.post(name: .primuseDetailOpenAlbum, object: $0) }
    var onOpenArtist: (Artist) -> Void = { NotificationCenter.default.post(name: .primuseDetailOpenArtist, object: $0) }
    var onOpenPlaylist: (Playlist) -> Void = { NotificationCenter.default.post(name: .primuseDetailOpenPlaylist, object: $0) }
    var onOpenSmartPlaylist: (SmartPlaylist) -> Void = { NotificationCenter.default.post(name: .primuseDetailOpenPlaylist, object: $0) }
    #else
    var onOpenAlbum: (Album) -> Void = { _ in }
    var onOpenArtist: (Artist) -> Void = { _ in }
    var onOpenPlaylist: (Playlist) -> Void = { _ in }
    var onOpenSmartPlaylist: (SmartPlaylist) -> Void = { _ in }
    #endif
    var onOpenScopedRoute: ((MediaZoomScopedDestination) -> Void)? = nil
    var onOpenSpace: (ListeningSpace) -> Void = { _ in }
    var onOpenLibraryPodcastShow: (String) -> Void = { _ in }
    /// 编辑态里改一处:宿主在动手那一刻重读存档,在里面找到这一套方案再改。画面上的这一份不整套写回去,
    /// 免得盖掉经 iCloud 刚传来的改动,或者写进已经换过去的另一套方案。
    var onUpdateScheme: (((inout HomeFreeformScheme) -> Void) -> Void)? = nil
    var onRequestAddBlock: (() -> Void)? = nil
    var onRequestEditBlock: ((HomeFreeformBlock) -> Void)? = nil

    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(RadioStationsStore.self) private var radioStore
    @State private var discoveryFallback = HomeDiscoveryModel()
    @State private var canvasWidth: CGFloat = 0
    /// 编辑页里眼下没有内容的区块:首页上不出现,不算半栏区块的邻居。
    @State private var emptyBlockIDs: Set<String> = []

    private var visibleBlocks: [HomeFreeformBlock] {
        editorMode ? scheme.blocks : scheme.blocks.filter(\.isVisible)
    }

    /// Mac 的区块不带左右留白,两栏之间要留一道缝;iOS 各区块自己有留白。
    private var columnSpacing: CGFloat { horizontalInset > 0 ? 0 : 24 }

    /// 首页按宽画布排:横排占整行,列表、网格两两并排(`HomeWideBandsLayout`)。编辑态始终单栏,框里的内容照这个宽窄画。
    private var isWideOnHome: Bool {
        allowsWideArrangement && Double(canvasWidth) >= HomeWideArrangementPolicy.minimumWidth
    }

    /// 一块的网格按哪种画布分列。按 iPad 那档的宿主里,半栏窄得只有手机那么宽时照手机的格子大小排。
    private func blockGridCanvas(usesWideMetrics: Bool) -> HomeGridCanvas {
        if isCompactHeight { return .compactHeight }
        if usesWideMetrics, gridCanvas != .wide { return .pad }
        if let gridCanvas, gridCanvas != .pad { return gridCanvas }
        return Double(canvasWidth) >= HomeGridCanvas.narrowMaximumWidth ? .wide : .narrow
    }

    /// 编辑框里这一块左右各让多少,和首页上一样宽(`HomeEditorBlockMetrics.previewMargin`)。
    private func previewMargin(for block: HomeFreeformBlock, isFull: Bool, canvas: HomeGridCanvas) -> CGFloat {
        HomeEditorBlockMetrics.previewMargin(
            canvasWidth: canvasWidth,
            isHalf: !isFull,
            isGrid: canvas.followsWidth
                && HomeGridPolicy.tracks(for: block.displayStyle, columns: block.columnCount, on: canvas) != nil
        )
    }

    /// 编辑条上的列数:这一块在首页上一行真正排几个,不是存下来的那个数。选哪一档都一样多时是 nil,按钮不出现。
    private func shownColumns(for block: HomeFreeformBlock, isFull: Bool, canvas: HomeGridCanvas) -> Int? {
        let width = (isFull ? canvasWidth : (canvasWidth - columnSpacing) / 2) - 2 * horizontalInset
        return HomeGridPolicy.shownColumns(for: block.displayStyle, picked: block.columnCount, on: canvas, width: Double(width))
    }

    var body: some View {
        let wide = !editorMode && isWideOnHome
        let previewSpans = editorMode && isWideOnHome
            ? HomeWideArrangementPolicy.homeSpans(of: scheme.blocks, arrangement: scheme.wideArrangement, emptyIDs: emptyBlockIDs)
            : [:]
        let layout = wide
            ? AnyLayout(HomeWideBandsLayout(spacing: 24, columnSpacing: columnSpacing))
            : AnyLayout(HomeSingleColumnSectionsLayout(spacing: editorMode ? 12 : 24))
        // 半栏够宽(iPad 横屏约 600 点)时仍按宽尺寸取卡片大小,窄了(Mac 小窗口)按手机的取。
        let halfIsWide = (canvasWidth - columnSpacing) / 2 >= 540
        VStack(alignment: .leading, spacing: editorMode ? 12 : 24) {
            if editorMode {
                HomeFreeformEditorTopControls(
                    horizontalInset: horizontalInset,
                    canAddBlock: scheme.blocks.count < HomeFreeformPolicy.maximumBlocksPerScheme,
                    onAddBlock: { onRequestAddBlock?() },
                    onAddSuggestion: { suggestion in
                        let block = suggestion.makeBlock(style: HomeFreeformPolicy.defaultStyle(for: suggestion.source()))
                        pmWithAnimation(.list) { mutateScheme { $0.addBlock(block) } }
                    }
                )
            }

            if visibleBlocks.isEmpty {
                emptyCanvasView
            } else {
                layout {
                    ForEach(visibleBlocks) { block in
                        let isFull = !isWideOnHome || HomeWideArrangementPolicy.isFullSpan(block, arrangement: scheme.wideArrangement)
                        blockRow(block, isFull: previewSpans[block.id] ?? isFull, usesWideMetrics: usesWideMetrics && (isFull || halfIsWide))
                            .homeFoldSlot(block.id)
                            .homeWideSpan(isFull: isFull)
                    }
                }
                .pmLayoutSwitchAnimation(wide)
                .onPreferenceChange(HomeFreeformEmptyBlocks.self) { emptyBlockIDs = $0 }
            }

            if editorMode, !visibleBlocks.isEmpty {
                addBlockFooterCard
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { canvasWidth = $0 }
        // 先声明成容器再挂标识：直接挂会把里面「添加区块」、卡片各自的标识都盖成画布的。
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home.freeform.canvas")
    }

    private func mutateScheme(_ transform: (inout HomeFreeformScheme) -> Void) {
        onUpdateScheme?(transform)
    }

    /// 菜单里点的改动会把挂着菜单的这一块挪走、换掉或删掉,等菜单收起来再做。每次各等各的,连着点两处两处都改。
    func mutateSchemeFromMenu(_ transform: @escaping @MainActor (inout HomeFreeformScheme) -> Void) {
        DeferredMenuChange().run {
            pmWithAnimation(.list) { mutateScheme { transform(&$0) } }
        }
    }

    private var emptyCanvasView: some View {
        VStack(spacing: 14) {
            Image(systemName: "square.grid.2x2.fill")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)

            Text(HomeFreeformText.string("home_freeform_empty_title"))
                .font(.headline)

            if editorMode {
                Button {
                    onRequestAddBlock?()
                } label: {
                    Label(HomeFreeformText.string("home_freeform_add_block"), systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .clipShape(Capsule())
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .padding(.horizontal, horizontalInset)
    }

    private var addBlockFooterCard: some View {
        Button {
            onRequestAddBlock?()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle.fill")
                    .font(.body.weight(.semibold))
                Text(HomeFreeformText.string("home_freeform_add_block"))
                    .font(.subheadline.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(cardSurface.opacity(0.45), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(.tint.opacity(0.38), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, max(12, horizontalInset - 8))
    }

    // MARK: - 单个区块包装

    @ViewBuilder
    private func blockSection(_ block: HomeFreeformBlock, usesWideMetrics: Bool, canvas: HomeGridCanvas) -> some View {
        let section = HomeFreeformBlockSectionView(
            block: block,
            showsHeaderPlayButton: scheme.showsPlayButton(for: block),
            snapshot: snapshot,
            books: books,
            editorMode: editorMode,
            usesWideMetrics: usesWideMetrics,
            isCompactHeight: isCompactHeight,
            gridCanvas: canvas,
            horizontalInset: horizontalInset,
            cardSurface: cardSurface,
            discoveryFallback: discoveryFallback,
            onOpenSlice: onOpenSlice,
            onOpenBuiltin: onOpenBuiltin,
            onOpenAlbum: onOpenAlbum,
            onOpenArtist: onOpenArtist,
            onOpenPlaylist: onOpenPlaylist,
            onOpenSmartPlaylist: onOpenSmartPlaylist,
            onOpenScopedRoute: onOpenScopedRoute,
            onOpenSpace: onOpenSpace,
            onOpenLibraryPodcastShow: onOpenLibraryPodcastShow
        )
        #if os(iOS)
        if block.source == .dynamicFeed(.allPlaylists) {
            section.id(snapshot.visiblePlaylistTiles)
        } else {
            section
        }
        #else
        section
        #endif
    }

    @ViewBuilder
    private func blockRow(_ block: HomeFreeformBlock, isFull: Bool, usesWideMetrics: Bool) -> some View {
        let canvas = blockGridCanvas(usesWideMetrics: usesWideMetrics)
        let blockView = blockSection(block, usesWideMetrics: usesWideMetrics, canvas: canvas)
        if editorMode {
            editorBlockFrame(visible: block.isVisible) {
                blockEditBar(block, shownColumns: shownColumns(for: block, isFull: isFull, canvas: canvas))
                if block.isVisible {
                    blockView
                        .padding(.horizontal, previewMargin(for: block, isFull: isFull, canvas: canvas))
                        .allowsHitTesting(false)
                }
            }
            // 长按打开「调整顺序」面板,整页的先后一屏看完。
            .homeArrangeOnLongPress(id: block.id)
        } else {
            blockView
        }
    }

    private func editorBlockFrame<Content: View>(
        visible: Bool,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10, content: content)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(cardSurface.opacity(visible ? 0.55 : 0.28))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        .tint.opacity(visible ? 0.45 : 0.18),
                        style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                    )
            }
            .opacity(visible ? 1 : 0.55)
            .padding(.horizontal, max(12, horizontalInset - 8))
    }

    private func blockEditBar(_ block: HomeFreeformBlock, shownColumns: Int?) -> some View {
        let supportedStyles = HomeFreeformPolicy.supportedStyles(for: block.source, showsPlaylistSongs: block.showsPlaylistSongs)
        let limitRange = HomeFreeformPolicy.itemLimitRange(for: block.displayStyle)
        let blockIndex = scheme.blocks.firstIndex(where: { $0.id == block.id }) ?? 0

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "line.3.horizontal")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                Image(systemName: HomeFreeformDataResolver.defaultIcon(for: block))
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color(freeformHex: block.tintHex) ?? .accentColor)

                Text(HomeFreeformDataResolver.defaultTitle(for: block))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)

                Spacer(minLength: 8)

                Button {
                    onRequestEditBlock?(block)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.footnote.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .accessibilityLabel(Text(HomeFreeformText.string("home_freeform_edit_block")))

                Button {
                    pmWithAnimation(.list) {
                        mutateScheme { $0.updateBlock(id: block.id) { $0.isVisible.toggle() } }
                    }
                } label: {
                    Image(systemName: block.isVisible ? "eye" : "eye.slash")
                        .font(.footnote.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)

                Menu {
                    Button {
                        onRequestEditBlock?(block)
                    } label: {
                        Label(HomeFreeformText.string("home_freeform_edit_block"), systemImage: "slider.horizontal.3")
                    }
                    Button {
                        mutateSchemeFromMenu { $0.moveBlock(id: block.id, by: -1) }
                    } label: {
                        Label("home_edit_move_up", systemImage: "arrow.up")
                    }
                    .disabled(blockIndex == 0)

                    Button {
                        mutateSchemeFromMenu { $0.moveBlock(id: block.id, by: 1) }
                    } label: {
                        Label("home_edit_move_down", systemImage: "arrow.down")
                    }
                    .disabled(blockIndex >= scheme.blocks.count - 1)

                    Button {
                        mutateSchemeFromMenu { _ = $0.duplicateBlock(id: block.id, copySuffix: " +") }
                    } label: {
                        Label(HomeFreeformText.string("home_freeform_duplicate_block"), systemImage: "plus.square.on.square")
                    }

                    if block.showsHeader {
                        let showsPlay = scheme.showsPlayButton(for: block)
                        Button { mutateSchemeFromMenu { $0.setBlockHeaderPlayButton(!showsPlay, blockID: block.id) } } label: {
                            Label(HomeFreeformText.string("home_freeform_header_play_button"), systemImage: showsPlay ? "checkmark" : "play.slash")
                        }
                    }

                    Divider()

                    Button(role: .destructive) {
                        mutateSchemeFromMenu { $0.removeBlock(id: block.id) }
                    } label: {
                        Label("delete", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.footnote.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
            }

            if block.isVisible, !supportedStyles.isEmpty {
                ViewThatFits(in: .horizontal) {
                    blockStyleControlsRow(block, styles: supportedStyles, limitRange: limitRange, shownColumns: shownColumns, showsLabels: true)
                    blockStyleControlsRow(block, styles: supportedStyles, limitRange: limitRange, shownColumns: shownColumns, showsLabels: false)
                }
                if block.displayStyle == .artistCards { HomeArtistStylePicker(cardsOnly: true) }
                if block.displayStyle == .editorial { HomeEditorialHint() }
            }
        }
        .padding(.horizontal, horizontalInset)
    }

    private func blockStyleControlsRow(
        _ block: HomeFreeformBlock,
        styles: [HomeFreeformDisplayStyle],
        limitRange: ClosedRange<Int>,
        shownColumns: Int?,
        showsLabels: Bool
    ) -> some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(styles) { style in
                    Button {
                        mutateSchemeFromMenu {
                            $0.updateBlock(id: block.id) { b in
                                b.displayStyle = style
                                b.rowCount = HomeFreeformPolicy.defaultRows(for: style)
                                b.columnCount = HomeFreeformPolicy.defaultColumns(for: style)
                                b.itemLimit = HomeFreeformPolicy.clampedItemLimit(b.itemLimit, style: style)
                            }
                        }
                    } label: {
                        if style == block.displayStyle {
                            Label(HomeFreeformText.string(style.titleKey), systemImage: "checkmark")
                        } else {
                            Label(HomeFreeformText.string(style.titleKey), systemImage: style.icon)
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: block.displayStyle.icon)
                    if showsLabels {
                        Text(HomeFreeformText.string(block.displayStyle.titleKey))
                            .lineLimit(1)
                    }
                }
                .font(.caption.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .accessibilityIdentifier("home.freeform.style.\(block.id)")

            if HomeFreeformPolicy.rowsRange(for: block.displayStyle) != nil {
                Button {
                    pmWithAnimation(.list) {
                        mutateScheme { $0.advanceBlockRows(id: block.id) }
                    }
                } label: {
                    Text(String(format: String(localized: "home_rows_format"), block.rowCount))
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
            }

            if let shownColumns {
                Button {
                    pmWithAnimation(.list) {
                        mutateScheme { $0.advanceBlockColumns(id: block.id) }
                    }
                } label: {
                    Text(String(format: String(localized: "home_columns_format"), shownColumns))
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .accessibilityIdentifier("home.freeform.columns.\(block.id)")
            }

            if HomeFreeformPolicy.supportsCoverSize(block.displayStyle) {
                Button {
                    let toggled: HomeCoverSize = block.coverSize == .large ? .small : .large
                    pmWithAnimation(.list) {
                        mutateScheme { $0.updateBlock(id: block.id) { $0.coverSize = toggled } }
                    }
                } label: {
                    Image(systemName: "square.resize")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
            }

            Spacer(minLength: 4)

            Text(block.itemLimit.formatted())
                .font(.caption.weight(.semibold).monospacedDigit())
                .lineLimit(1)

            Button {
                pmWithAnimation(.list) {
                    mutateScheme { $0.adjustBlockItemLimit(id: block.id, by: -1) }
                }
            } label: {
                Image(systemName: "minus").font(.caption2.weight(.bold))
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .controlSize(.mini)
            .disabled(block.itemLimit <= limitRange.lowerBound)

            Button {
                pmWithAnimation(.list) {
                    mutateScheme { $0.adjustBlockItemLimit(id: block.id, by: 1) }
                }
            } label: {
                Image(systemName: "plus").font(.caption2.weight(.bold))
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .controlSize(.mini)
            .disabled(block.itemLimit >= limitRange.upperBound)
        }
    }
}

/// 编辑页里眼下没有内容的区块。首页上它们不出现,旁边的半栏区块没有伴时会占整行,预览要跟着。
struct HomeFreeformEmptyBlocks: PreferenceKey {
    static let defaultValue: Set<String> = []

    static func reduce(value: inout Set<String>, nextValue: () -> Set<String>) {
        value.formUnion(nextValue())
    }
}

/// 单个自由区块的异步数据求值与渲染宿主。
struct HomeFreeformBlockSectionView: View {
    let block: HomeFreeformBlock
    var showsHeaderPlayButton: Bool = true
    let snapshot: HomeFreeformSnapshotContext
    let books: SpokenWordLibrarySnapshot?
    let editorMode: Bool
    let usesWideMetrics: Bool
    let isCompactHeight: Bool
    let gridCanvas: HomeGridCanvas
    let horizontalInset: CGFloat
    let cardSurface: Color
    let discoveryFallback: HomeDiscoveryModel
    let onOpenSlice: (HomeFreeformSliceDestination) -> Void
    let onOpenBuiltin: (HomeFreeformBuiltinDestination) -> Void
    let onOpenAlbum: (Album) -> Void
    let onOpenArtist: (Artist) -> Void
    let onOpenPlaylist: (Playlist) -> Void
    let onOpenSmartPlaylist: (SmartPlaylist) -> Void
    var onOpenScopedRoute: ((MediaZoomScopedDestination) -> Void)? = nil
    let onOpenSpace: (ListeningSpace) -> Void
    let onOpenLibraryPodcastShow: (String) -> Void

    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(RadioStationsStore.self) private var radioStore
    @Environment(HomeDiscoveryModel.self) private var injectedDiscovery: HomeDiscoveryModel?
    @State private var resolved: HomeFreeformResolvedBlock?

    private var blockZoomScope: String { "home.freeform.\(block.id)" }

    private var refreshKey: String {
        [
            block.id,
            block.title,
            block.subtitle,
            block.tintHex ?? "",
            block.displayStyle.rawValue,
            String(block.itemLimit),
            block.sortOrder.rawValue,
            String(block.hashValue),
            String(library.searchRevision),
            String(library.readableCatalogReader != nil),
            String(library.playlistCollectionRevision),
            String(library.playlistDisplay.revision),
            String(PlaylistHiddenState.shared.revision),
            String(PlayHistoryStore.shared.revision),
            String(LibraryFavoritesStore.shared.revision),
            String(library.libraryReviewRevision),
            String(radioStore.stations.count),
            String(snapshot.recentSongs.count),
            String(snapshot.recentlyAddedAlbums.count),
            String(snapshot.recentlyAddedSongs.count),
            String(snapshot.forYouResults.count),
            snapshot.topArtists.map(\.id).joined(separator: ","),
            HomeFreeformDataResolver.podcastRevision(for: block, library: library),
        ].joined(separator: "|")
    }

    var body: some View {
        Group {
            if case .classicWidget(let widget) = block.source {
                classicWidgetBody(widget)
            } else if let resolved {
                if resolved.items.isEmpty {
                    if editorMode {
                        editorEmptyPlaceholder(title: resolved.headerTitle)
                            .preference(key: HomeFreeformEmptyBlocks.self, value: [block.id])
                    }
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        if shouldShowHeader(resolved: resolved) {
                            sectionHeader(resolved: resolved)
                                .padding(.horizontal, horizontalInset)
                        }
                        HomeFreeformSectionStyleRenderer(
                            block: block,
                            resolved: resolved,
                            usesWideMetrics: usesWideMetrics,
                            isCompactHeight: isCompactHeight,
                            gridCanvas: gridCanvas,
                            horizontalInset: horizontalInset,
                            cardSurface: cardSurface,
                            currentPlayingSongID: player.currentSong?.id,
                            onActivateItem: { handleTap(item: $0, resolved: resolved) },
                            onPlayItem: { item, shuffled in
                                HomeFreeformPlaybackCoordinator.playItem(
                                    item, within: resolved.playableSongIDs, shuffled: shuffled,
                                    library: library, player: player, radioStore: radioStore
                                )
                            },
                            onOpenDetailItem: { openDetail(for: $0, resolved: resolved) },
                            onPlayBlock: { shuffled in
                                HomeFreeformPlaybackCoordinator.playTrackableSongIDs(
                                    resolved.playableSongIDs,
                                    containerID: HomeFreeformPlaybackCoordinator.blockResumeID(block.id),
                                    shuffled: shuffled,
                                    player: player
                                )
                            },
                            onResumeItem: { item in
                                HomeFreeformPlaybackCoordinator.resumeItem(
                                    item, within: resolved.playableSongIDs,
                                    library: library, player: player, radioStore: radioStore
                                )
                            }
                        )
                        .environment(\.freeformBlockZoomScope, editorMode ? nil : FreeformBlockZoomScope(
                            id: blockZoomScope,
                            songsOpenLikedDetail: block.tapBehavior == .openDetail && resolved.viewAllSlice?.isLikedSongs == true
                        ))
                    }
                    // 先声明成容器再给标识：直接挂在 VStack 上会盖掉里面每张卡片自己的标识。
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("home.freeform.section.\(block.id)")
                }
            } else {
                loadingBlockPlaceholder
            }
        }
        .task(id: refreshKey) {
            if case .classicWidget = block.source { return }
            guard let next = await Self.answer(
                block, library: library, snapshot: snapshot, books: books, radioStore: radioStore
            ), !Task.isCancelled else { return }
            resolved = next
        }
    }

    /// 这一块的内容。目录还读不了时,读出来的空(和精选组里每张「0 首」)不算答案,给 nil:占位或原来那份照旧摆着,
    /// 能读了键会变、再来一次 —— 不然启动时先摆出来的首页上,这一块一直不见。
    static func answer(
        _ block: HomeFreeformBlock, library: MusicLibrary, snapshot: HomeFreeformSnapshotContext,
        books: SpokenWordLibrarySnapshot?, radioStore: RadioStationsStore
    ) async -> HomeFreeformResolvedBlock? {
        let waited = library.isWaitingForTheCatalog
        let next = await HomeFreeformDataResolver.resolve(
            block: block, library: library, snapshot: snapshot, books: books, radioStore: radioStore
        )
        guard waited else { return next }
        if case .curatedGroup = block.source { return nil }
        return next.items.isEmpty ? nil : next
    }

    @ViewBuilder
    private func classicWidgetBody(_ widget: HomeFreeformClassicWidgetKind) -> some View {
        switch widget {
        case .continueSpaces:
            HomeContinueSpacesRow(books: books?.listeningEntries ?? [], openSpace: onOpenSpace)
        case .albumPick:
            HomeAlbumPickSection(count: 1)
        case .listeningRanking:
            HomeListeningRankingSection()
                .environment(injectedDiscovery ?? discoveryFallback)
        case .listeningStats:
            HomeListeningSummary(homeCardSurface: cardSurface)
        }
    }

    private var loadingBlockPlaceholder: some View {
        let placeholderHeight: CGFloat = {
            switch block.displayStyle {
            case .heroBanner, .collageCard, .editorial: return 156
            case .coverCarousel, .depthCarousel, .coverGrid, .artistCards: return 148
            case .verticalList, .horizontalList: return 120
            case .colorBlocks, .compactCards: return 92
            }
        }()
        return VStack(alignment: .leading, spacing: 10) {
            if block.showsHeader {
                Text(HomeFreeformDataResolver.defaultTitle(for: block))
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.primary.opacity(0.65))
                    .lineLimit(1)
                    .padding(.horizontal, horizontalInset)
            }
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(cardSurface.opacity(0.45))
                .frame(maxWidth: .infinity)
                .frame(height: placeholderHeight)
                .padding(.horizontal, horizontalInset)
        }
        .accessibilityHidden(true)
    }

    private func editorEmptyPlaceholder(title: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "tray")
                .foregroundStyle(.secondary)
            Text(HomeFreeformText.string("home_freeform_slice_empty"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, horizontalInset)
        .padding(.vertical, 8)
    }

    private func shouldShowHeader(resolved: HomeFreeformResolvedBlock) -> Bool {
        guard block.showsHeader else { return false }
        if block.displayStyle == .heroBanner || block.displayStyle == .collageCard,
           resolved.items.count == 1, case .slice = resolved.items[0].payload { return false }
        return true
    }

    private func sectionHeader(resolved: HomeFreeformResolvedBlock) -> some View {
        let canViewAll = resolved.viewAllSlice != nil || resolved.builtinDestination != nil
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                if canViewAll {
                    Button {
                        triggerViewAll(resolved: resolved)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(resolved.headerTitle)
                                .font(.title3.weight(.bold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.bold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .if(!editorMode && onOpenScopedRoute != nil && resolved.viewAllSlice?.isLikedSongs == true) {
                        $0.mediaZoomSource(.playlist, id: MusicLibrary.likedSongsPlaylistID, scope: blockZoomScope)
                    }
                    .accessibilityIdentifier("home.freeform.viewAll.\(block.id)")
                } else {
                    Text(resolved.headerTitle)
                        .font(.title3.weight(.bold))
                        .lineLimit(1)
                }

                if !resolved.headerSubtitle.isEmpty {
                    Text(resolved.headerSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if showsHeaderPlayButton, !resolved.playableSongIDs.isEmpty {
                let blockContainerID = HomeFreeformPlaybackCoordinator.blockResumeID(block.id)
                let _ = PlaylistResumeLedger.shared.revision
                let resumeOffer = HomeFreeformPlaybackCoordinator.resumeOffer(
                    containerID: blockContainerID,
                    songIDs: resolved.playableSongIDs,
                    player: player
                )
                let blockTintColor = Color(freeformHex: resolved.tintHex ?? block.tintHex) ?? .accentColor
                HStack(spacing: 6) {
                    if let resumeOffer {
                        Button {
                            HomeFreeformPlaybackCoordinator.resumeTrackableSongIDs(
                                resolved.playableSongIDs,
                                containerID: blockContainerID,
                                offer: resumeOffer,
                                player: player
                            )
                        } label: {
                            Label(String(localized: "playlist_resume_continue"), systemImage: "play.circle.fill")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(blockTintColor.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(blockTintColor)
                        .accessibilityIdentifier("home.freeform.resume.\(block.id)")
                    }
                    Button {
                        HomeFreeformPlaybackCoordinator.playTrackableSongIDs(
                            resolved.playableSongIDs,
                            containerID: blockContainerID,
                            shuffled: false,
                            player: player
                        )
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(minWidth: 36, minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(blockTintColor)
                    .contextMenu {
                        if let resumeOffer {
                            Button {
                                HomeFreeformPlaybackCoordinator.resumeTrackableSongIDs(
                                    resolved.playableSongIDs,
                                    containerID: blockContainerID,
                                    offer: resumeOffer,
                                    player: player
                                )
                            } label: {
                                Label(String(localized: "playlist_resume_continue"), systemImage: "play.circle.fill")
                            }
                        }
                        Button {
                            HomeFreeformPlaybackCoordinator.playTrackableSongIDs(
                                resolved.playableSongIDs,
                                containerID: blockContainerID,
                                shuffled: false,
                                player: player
                            )
                        } label: {
                            Label(String(localized: "play"), systemImage: "play.fill")
                        }
                        Button {
                            HomeFreeformPlaybackCoordinator.playTrackableSongIDs(
                                resolved.playableSongIDs,
                                containerID: blockContainerID,
                                shuffled: true,
                                player: player
                            )
                        } label: {
                            Label(String(localized: "shuffle"), systemImage: "shuffle")
                        }
                    }
                }
            }
        }
    }

    private func triggerViewAll(resolved: HomeFreeformResolvedBlock) {
        if let slice = resolved.viewAllSlice {
            openSlice(slice, scope: blockZoomScope)
        } else if let builtin = resolved.builtinDestination {
            onOpenBuiltin(builtin)
        }
    }

    private func openSlice(_ slice: HomeFreeformSliceDestination, scope: String) {
        if let onOpenScopedRoute, slice.isLikedSongs {
            onOpenScopedRoute(.likedSongs(slice, scope: scope))
        } else {
            onOpenSlice(slice)
        }
    }

    private func handleTap(item: HomeFreeformCardItem, resolved: HomeFreeformResolvedBlock) {
        switch block.tapBehavior {
        case .playImmediately:
            HomeFreeformPlaybackCoordinator.playItem(
                item, within: resolved.playableSongIDs, shuffled: false,
                library: library, player: player, radioStore: radioStore
            )
        case .openDetail:
            openDetail(for: item, resolved: resolved)
        case .automatic:
            switch item.payload {
            case .song, .radio, .listeningIntent:
                HomeFreeformPlaybackCoordinator.playItem(
                    item, within: resolved.playableSongIDs, shuffled: false,
                    library: library, player: player, radioStore: radioStore
                )
            default:
                openDetail(for: item, resolved: resolved)
            }
        }
    }

    private func openDetail(for item: HomeFreeformCardItem, resolved: HomeFreeformResolvedBlock) {
        let zoomScope = "\(blockZoomScope).\(item.id)"
        func open(_ route: MediaZoomScopedDestination, fallback: () -> Void) {
            if let onOpenScopedRoute { onOpenScopedRoute(route) } else { fallback() }
        }
        switch item.payload {
        case .slice(let destination, _):
            openSlice(destination, scope: zoomScope)
        case .album(let album):
            open(.album(album, scope: zoomScope)) { onOpenAlbum(album) }
        case .artist(let artist):
            open(.artist(artist, scope: zoomScope)) { onOpenArtist(artist) }
        case .playlist(let playlist, _):
            open(.playlist(playlist, scope: zoomScope)) { onOpenPlaylist(playlist) }
        case .smartPlaylist(let smart, _):
            open(.smartPlaylist(smart, scope: zoomScope)) { onOpenSmartPlaylist(smart) }
        case .audiobook:
            onOpenBuiltin(.audiobooks)
        case .podcastShow:
            onOpenBuiltin(.podcasts)
        case .libraryPodcastShow(let showID):
            onOpenLibraryPodcastShow(showID)
        case .radio:
            onOpenBuiltin(.radio)
        case .song, .listeningIntent:
            if let slice = resolved.viewAllSlice {
                openSlice(slice, scope: zoomScope)
            } else {
                HomeFreeformPlaybackCoordinator.playItem(
                    item, within: resolved.playableSongIDs, shuffled: false,
                    library: library, player: player, radioStore: radioStore
                )
            }
        }
    }
}

struct HomeFreeformArtworkZoomSourceModifier: ViewModifier {
    let payload: HomeFreeformCardItem.Payload
    let itemID: String
    let blockScope: FreeformBlockZoomScope?
    let cornerRadius: CGFloat

    private var target: (kind: MediaZoomTransitionID.Kind, id: String)? {
        switch payload {
        case .song where blockScope?.songsOpenLikedDetail == true: (.playlist, MusicLibrary.likedSongsPlaylistID)
        case .slice(let slice, _) where slice.isLikedSongs: (.playlist, MusicLibrary.likedSongsPlaylistID)
        case .playlist(let playlist, _): (.playlist, playlist.id)
        case .smartPlaylist(let smart, _): (.smartPlaylist, smart.id)
        case .album(let album): (.album, album.id)
        case .artist(let artist): (.artist, artist.id)
        default: nil
        }
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if let blockScope, let target {
            content.mediaZoomSource(target.kind, id: target.id, scope: "\(blockScope.id).\(itemID)", shape: .roundedRect(cornerRadius))
        } else {
            content
        }
    }
}

extension HomeFreeformSectionStyleRenderer {
    @ViewBuilder
    func itemContextMenu(_ item: HomeFreeformCardItem) -> some View {
        if let onResumeItem, HomeFreeformPlaybackCoordinator.hasSavedResumePoint(for: item) {
            Button { onResumeItem(item) } label: {
                Label(String(localized: "playlist_resume_continue"), systemImage: "play.circle.fill")
            }
        }
        Button {
            onPlayItem(item, false)
        } label: {
            Label(String(localized: "play"), systemImage: "play.fill")
        }
        if !isRadioOrPodcast(item) {
            Button {
                onPlayItem(item, true)
            } label: {
                Label(String(localized: "shuffle"), systemImage: "shuffle")
            }
        }
        if !isSongPayload(item) {
            Button {
                onOpenDetailItem(item)
            } label: {
                Label(HomeFreeformText.string("home_freeform_open_detail"), systemImage: "arrow.up.right.square")
            }
        }
    }

    func isItemPlaying(_ item: HomeFreeformCardItem) -> Bool {
        guard let currentPlayingSongID else { return false }
        if case .song(let song) = item.payload {
            return song.id == currentPlayingSongID
        }
        return false
    }

    func isSongPayload(_ item: HomeFreeformCardItem) -> Bool {
        if case .song = item.payload { return true }
        return false
    }

    func isRadioOrPodcast(_ item: HomeFreeformCardItem) -> Bool {
        switch item.payload {
        case .radio, .podcastShow, .libraryPodcastShow: true
        default: false
        }
    }

    func hasArtworkThumb(_ item: HomeFreeformCardItem) -> Bool {
        if !item.coverSongs.isEmpty || item.remoteArtworkURL != nil { return true }
        switch item.payload {
        case .artist, .playlist, .smartPlaylist, .radio: return true
        default: return false
        }
    }
}
#endif
