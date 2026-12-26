import SwiftUI
import PrimuseKit
#if canImport(UIKit)
import UIKit
#endif

/// 批量操作栏的上下文。决定哪些动作对当前页面有意义。
struct SongBatchActionContext {
    /// 非 nil 时多出「从该歌单移除」。
    var playlistID: String?
    /// Apple Music 镜像歌单里的条目移除后下次 sync 又会回来，视觉上就是
    /// "删了又出现"，所以整页不给移除入口。
    var allowsRemoveFromPlaylist = true
    var allowsLibraryRemoval = true
    var allowsSourceFileDeletion = true

    static let library = SongBatchActionContext()
    static let readOnly = SongBatchActionContext(
        allowsRemoveFromPlaylist: false,
        allowsLibraryRemoval: false,
        allowsSourceFileDeletion: false
    )

    static func playlist(id: String, allowsRemoval: Bool) -> Self {
        SongBatchActionContext(playlistID: id, allowsRemoveFromPlaylist: allowsRemoval)
    }
}

extension View {
    /// 给一个歌曲列表页挂上批量操作栏（以及它的表单和确认弹窗）。
    ///
    /// 弹窗宿主是页面而不是操作栏本身 —— 操作栏会随 `selection.deactivate()`
    /// 一起消失，挂在它上面的 sheet 会被半路掐断。
    ///
    /// - Parameters:
    ///   - orderedIDs: 列表当前顺序，用于全选和还原选中项的顺序。
    ///   - resolve: ID → Song。性能敏感的页面传自己的免观察查找。
    ///   - onMoveToTop: 非 nil 时多出「置顶」，把选中的歌交给页面置顶
    ///     （置顶的歌在任何排序下都排在最上面）。
    func songBatchActions(
        selection: SongSelectionModel,
        context: SongBatchActionContext = .library,
        orderedIDs: @escaping () -> [String],
        resolve: @escaping (String) -> Song?,
        onRemoveFromPlaylist: (([Song]) -> Void)? = nil,
        onMoveToTop: (([String]) -> Void)? = nil
    ) -> some View {
        modifier(SongBatchActionsModifier(
            selection: selection,
            context: context,
            orderedIDs: orderedIDs,
            resolve: resolve,
            onRemoveFromPlaylist: onRemoveFromPlaylist,
            onMoveToTop: onMoveToTop
        ))
    }
}

#if os(macOS)
private struct SongBatchActionBarPresentation<Bar: View>: View {
    let selection: SongSelectionModel
    private let bar: () -> Bar

    init(
        selection: SongSelectionModel,
        @ViewBuilder bar: @escaping () -> Bar
    ) {
        self.selection = selection
        self.bar = bar
    }

    var body: some View {
        Group {
            if selection.isActive {
                bar()
                    .pmSlideTransition(edge: .top)
                    .allowsHitTesting(true)
            }
        }
        .pmAnimation(.list, value: selection.isActive)
    }
}
#endif

#if os(iOS)
/// Visible song-list pages report selection mode to the app shell so the mini
/// player and a batch toolbar never compete for the same bottom safe area.
struct SongBatchSelectionActivePreferenceKey: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// The system bottom bar owns safe-area, rotation, Dynamic Type, and Liquid
/// Glass behavior. Keeping the three actions inside one lightweight child also
/// prevents a selection-mode change from rebuilding the page that hosts it.
private struct IOSBatchActionToolbarContent<MoreActions: View>: View {
    let selection: SongSelectionModel
    let queueFeedback: String?
    let onAddToPlaylist: () -> Void
    let onAddToQueue: () -> Void
    private let moreActions: () -> MoreActions

    init(
        selection: SongSelectionModel,
        queueFeedback: String?,
        onAddToPlaylist: @escaping () -> Void,
        onAddToQueue: @escaping () -> Void,
        @ViewBuilder moreActions: @escaping () -> MoreActions
    ) {
        self.selection = selection
        self.queueFeedback = queueFeedback
        self.onAddToPlaylist = onAddToPlaylist
        self.onAddToQueue = onAddToQueue
        self.moreActions = moreActions
    }

    var body: some View {
        // 整排一起决定带不带图标：逐颗判断时窄屏上会一颗有图标、一颗没有。
        ViewThatFits(in: .horizontal) {
            actionRow(showsIcons: true)
            actionRow(showsIcons: false)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
    }

    private func actionRow(showsIcons: Bool) -> some View {
        BatchActionEqualWidthRow {
            Button(action: onAddToPlaylist) {
                actionLabel(
                    Text("add_to_playlist"),
                    systemImage: "text.badge.plus",
                    showsIcon: showsIcons
                )
            }
            .disabled(selection.isEmpty)
            .accessibilityIdentifier("batchAction.addToPlaylist")

            Button(action: onAddToQueue) {
                // 宽度按原来的字量，「已加入」反馈闪一下时整排不跟着换带不带图标。
                actionLabel(
                    Text("add_to_queue"),
                    systemImage: "text.line.last.and.arrowtriangle.forward",
                    showsIcon: showsIcons
                )
                .opacity(queueFeedback == nil ? 1 : 0)
                .accessibilityHidden(queueFeedback != nil)
                .overlay {
                    if let queueFeedback {
                        actionLabel(
                            Text(verbatim: queueFeedback),
                            systemImage: "checkmark",
                            showsIcon: showsIcons
                        )
                    }
                }
            }
            .disabled(selection.isEmpty)
            .accessibilityIdentifier("batchAction.addToQueue")

            Menu {
                moreActions()
            } label: {
                actionLabel(Text("more"), systemImage: "ellipsis", showsIcon: showsIcons)
            }
            // 菜单的标签默认取主题色，和左边两颗不是一个颜色。
            .tint(Color.primary)
            .disabled(selection.isEmpty)
            .accessibilityLabel(Text("a11y_more_actions"))
            .accessibilityIdentifier("batchAction.more")
        }
        .buttonStyle(.plain)
        .overlay { columnDividers }
    }

    /// 三格之间的两条竖线。放进 HStack 里 Divider 才是竖的,单独叠在格子上会画成横线。
    private var columnDividers: some View {
        HStack(spacing: 0) {
            Color.clear
            Divider().frame(height: 24)
            Color.clear
            Divider().frame(height: 24)
            Color.clear
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func actionLabel(_ title: Text, systemImage: String, showsIcon: Bool) -> some View {
        Group {
            if showsIcon {
                Label {
                    title
                } icon: {
                    Image(systemName: systemImage)
                }
                .labelStyle(.titleAndIcon)
            } else {
                title
            }
        }
        .font(.callout.weight(.semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.72)
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(Rectangle())
    }
}

/// 批量操作栏的几颗键等宽排开。理想宽度按最宽那颗乘以颗数算，外面的 `ViewThatFits`
/// 才是按「每一格都放得下」来挑带不带图标的那一排。
private struct BatchActionEqualWidthRow: Layout {
    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let widest = sizes.map(\.width).max() ?? 0
        let tallest = sizes.map(\.height).max() ?? 0
        let idealWidth = widest * CGFloat(subviews.count)
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? idealWidth
        return CGSize(width: width, height: tallest)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard !subviews.isEmpty else { return }
        let width = bounds.width / CGFloat(subviews.count)
        // 按格子中线放:菜单不一定把给它的宽度占满,靠左放会偏到格子左边。
        for (index, subview) in subviews.enumerated() {
            subview.place(
                at: CGPoint(x: bounds.minX + width * (CGFloat(index) + 0.5), y: bounds.midY),
                anchor: .center,
                proposal: ProposedViewSize(width: width, height: bounds.height)
            )
        }
    }
}
#endif

private struct SongBatchActionsModifier: ViewModifier {
    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(MusicScraperService.self) private var scraperService
    @Environment(ScraperSettingsStore.self) private var scraperSettings
    @Environment(SongBatchRemovalService.self) private var removal
    let selection: SongSelectionModel
    let context: SongBatchActionContext
    let orderedIDs: () -> [String]
    let resolve: (String) -> Song?
    let onRemoveFromPlaylist: (([Song]) -> Void)?
    let onMoveToTop: (([String]) -> Void)?

    @State private var showAddToPlaylist = false
    @State private var preparedPlaylistSongs: BatchSongSelection? // 选中的多时在主线程外读好的歌,关页就放掉
    @State private var batchCommandToken = UUID() // 登记给选择模型的批量动作(Mac 右键菜单)
    @State private var pendingDeletion: PendingDeletion?
    /// 从音乐服务器删歌的第二次确认。
    @State private var serverDeletionRequest: ServerSongDeletionRequest?
    @State private var pendingMedleySongs: [Song]? // crash-pattern: allow library-array-property bounded selected songs awaiting medley data confirmation
    /// 选中的歌全都来自没有删除能力的源时，改为提供「仅从本机移除」。
    @State private var noDeletableSourceFallback: [Song]? // crash-pattern: allow library-array-property bounded selected songs offered for local-only removal
    @State private var scrapeNotice: ScrapeStartNotice?
    @State private var queueFeedback: String?
    @State private var queueFeedbackTask: Task<Void, Never>?
    @State private var serverMediaShareTarget: ServerMediaShareTarget?
    @State private var batchEditSelection: BatchSongSelection?
    @State private var tagTidySelection: BatchSongSelection?
    @State private var albumMetadataSelection: BatchSongSelection?

    private struct PendingDeletion: Identifiable {
        let id = UUID()
        let mode: SongBatchRemovalService.Mode
        let songs: [Song] // crash-pattern: allow library-array-property bounded selected songs in pending deletion confirmation
        let skipped: Int
        var wholeFileWarning: SourceFileDeletionPolicy.WholeFileWarning?
        var wholeFileMessage: String?
        /// 非 nil 时覆盖按源类型推导的原因 —— 用于「删除被拒后改为本机移除」。
        var localRemovalReason: SongLocalRemovalReason?
        var localRemovalDetails: [String: String] = [:]

        var confirmButtonTitle: LocalizedStringKey {
            switch wholeFileWarning {
            case .file: "delete_entire_file"
            case .selectionIncludesSegments: "batch_delete_source_files"
            case nil: mode == .sourceFiles ? "delete" : "remove"
            }
        }
    }

    func body(content: Content) -> some View {
        actionPresentation(content)
            .sheet(isPresented: $showAddToPlaylist, onDismiss: { preparedPlaylistSongs = nil }) {
                BatchAddToPlaylistSheet(songs: preparedPlaylistSongs?.songs ?? selectedSongs()) {
                    selection.deactivate()
                }
                #if !os(macOS)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                #endif
            }
            .sheet(item: $serverMediaShareTarget) { target in
                ServerMediaShareSheet(target: target)
            }
            .sheet(item: $batchEditSelection) { batch in
                BatchTagEditorView(songs: batch.songs) {
                    selection.deactivate()
                }
            }
            .sheet(item: $tagTidySelection) { batch in
                TagTidyView(songs: batch.songs) {
                    selection.deactivate()
                }
            }
            .sheet(item: $albumMetadataSelection) { batch in
                AlbumMetadataView(songs: batch.songs)
            }
            .medleyDataUsageConfirmation(pendingSongs: $pendingMedleySongs) { songs in
                playMedley(songs)
            }
            .alert(
                deletionAlertTitle,
                isPresented: Binding(
                    get: { pendingDeletion != nil },
                    set: { if !$0 { pendingDeletion = nil } }
                ),
                presenting: pendingDeletion
            ) { pending in
                Button("cancel", role: .cancel) {}
                Button(pending.confirmButtonTitle, role: .destructive) { confirmDeletion(pending) }
            } message: { pending in
                Text(verbatim: deletionMessage(pending))
            }
            .serverSongDeletionConfirmation($serverDeletionRequest)
            .alert(
                "batch_delete_source_files",
                isPresented: Binding(
                    get: { noDeletableSourceFallback != nil },
                    set: { if !$0 { noDeletableSourceFallback = nil } }
                ),
                presenting: noDeletableSourceFallback
            ) { songs in
                Button("batch_remove_from_device", role: .destructive) {
                    pendingDeletion = PendingDeletion(
                        mode: .deviceLocal,
                        songs: songs,
                        skipped: 0
                    )
                }
                Button("cancel", role: .cancel) {}
            } message: { songs in
                Text(verbatim: String(
                    format: String(localized: "batch_delete_no_deletable_source_format"),
                    songs.count
                ))
            }
            .scrapeStartAlert($scrapeNotice) { if ScrapeStartFeedback.began(scraperService.replaceCovers(songs: $0, in: library)) { selection.deactivate() } }
            .onAppear(perform: registerBatchCommands)
            .onChange(of: selection.isActive) { _, _ in registerBatchCommands() }
            .onDisappear {
                queueFeedbackTask?.cancel()
                queueFeedbackTask = nil
                selection.unregisterBatchCommands(token: batchCommandToken)
            }
    }

    @ViewBuilder
    private func actionPresentation(_ content: Content) -> some View {
        #if os(iOS)
        // 在 body 里读，选择态翻转时这层才会重算、把新值交给下面的闭包。
        let isSelecting = selection.isActive
        content
            // The page reports ownership upward; ContentView is the only
            // layer that decides whether the app's system Tab Bar is visible.
            // 与里层的上报取「或」，不能用 `.preference` 覆盖：搜索页把这层挂在自己的
            // 导航栈外面，覆盖会把栈里专辑、艺人页的「正在多选」盖成搜索页自己的 false，
            // 标签栏和迷你条就压在批量操作栏上（#304）。
            .transformPreference(SongBatchSelectionActivePreferenceKey.self) { value in
                value = value || isSelecting
            }
            .toolbar {
                // 搜索页和推进去的专辑页共用导航栈，只有正在多选的页面提供底栏操作。
                if isSelecting {
                    ToolbarItem(placement: .bottomBar) {
                        IOSBatchActionToolbarContent(
                            selection: selection,
                            queueFeedback: queueFeedback,
                            onAddToPlaylist: presentAddToPlaylist,
                            onAddToQueue: appendSelectionToQueue
                        ) {
                            moreActions(includesAddToQueue: false)
                        }
                    }
                }
            }
        #else
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                SongBatchActionBarPresentation(selection: selection) {
                    MacSongBatchActionBar(
                        selection: selection, queueFeedback: queueFeedback, orderedIDs: orderedIDs,
                        onAddToPlaylist: presentAddToPlaylist, onInsertNext: insertSelectionNext,
                        onAddToQueue: appendSelectionToQueue
                    ) { moreActions(includesAddToQueue: true) }
                }
            }
            // 没在多选时不接 Esc，留给外层的页面。
            .onExitCommand(perform: selection.isActive ? { selection.deactivate() } : nil)
            .modifier(MacSongSelectAllShortcut(selection: selection, orderedIDs: orderedIDs))
        #endif
    }

    @ViewBuilder
    private func moreActions(includesAddToQueue: Bool) -> some View {
        // 三个判断各要遍历一遍选中项，先算好再往下传，别让菜单里的每一项
        // 重新数一次。
        let removesFromPlaylist = context.playlistID != nil && context.allowsRemoveFromPlaylist
        // 选中的多时建菜单不逐首读目录:几项先都给,点下去在主线程外读好再按歌筛(`prepareDeletion`)。
        let large = SongBatchSelectionResolver.isLarge(selection)
        let songs = large ? [] : selectedSongs()
        let removesFromDevice = context.allowsLibraryRemoval && !songs.contains { $0.sourceID == AppleMusicLibraryIdentity.sourceID }
        let removesFromLibrary = removesFromDevice && !songs.contains(where: SourceFileDeletionPolicy.isFileSegment)
        let deletesSourceFiles = context.allowsSourceFileDeletion && (large || hasDeletableSourceSelection(songs))
        // 「从资料库移除」和「从本机移除」是两项。
        let removalCount = (removesFromPlaylist ? 1 : 0)
            + (removesFromLibrary ? 1 : 0) + (removesFromDevice ? 1 : 0)
            + (deletesSourceFiles ? 1 : 0)

        // 歌单里挑几首一起置顶，彼此保持在歌单里原来的先后。
        if let onMoveToTop {
            Section {
                Button {
                    onMoveToTop(Array(selection.selectedIDs))
                    selection.deactivate()
                } label: {
                    Label("radio_manage_pin_top", systemImage: "arrow.up.to.line")
                }
                .disabled(selection.isEmpty)
            }
        }

        Section {
            Button {
                startMedley()
            } label: {
                Label("medley_play_selection", systemImage: "rectangle.stack.badge.play")
            }
            .disabled(selection.count < 2)

            // 写不进源的歌(Apple Music 资料库、只读源)也照样改,改动存在 Primuse。
            Button {
                withSelectedSongs { batchEditSelection = BatchSongSelection(songs: $0) }
            } label: {
                Label("batch_edit_title", systemImage: "square.and.pencil")
            }
            .disabled(songs.isEmpty && !large)

            Button {
                withSelectedSongs { tagTidySelection = BatchSongSelection(songs: $0) }
            } label: {
                Label("tag_tidy_title", systemImage: "wand.and.sparkles")
            }
            .disabled(songs.isEmpty && !large)

            spokenWordMoveButton
        }

        Section {
            if includesAddToQueue {
                Button {
                    appendSelectionToQueue()
                } label: {
                    Label("add_to_queue", systemImage: "text.line.last.and.arrowtriangle.forward")
                }
            }

            Button {
                insertSelectionNext()
            } label: {
                Label("insert_next", systemImage: "text.line.first.and.arrowtriangle.forward")
            }

            if large || !sourcesStore.downloadableSongs(in: songs).isEmpty {
                Button {
                    withSelectedSongs { songs in
                        let downloads = sourcesStore.downloadableSongs(in: songs)
                        if !downloads.isEmpty { sourceManager.downloadForOffline(songs: downloads) }
                    }
                } label: {
                    Label("offline_download", systemImage: "arrow.down.circle")
                }
            }

            Button("album_metadata_search", systemImage: "square.stack") {
                withSelectedSongs { albumMetadataSelection = BatchSongSelection(songs: $0) }
            }
            .disabled(songs.isEmpty && !large)

            Menu {
                Button("scrape_parts_all", systemImage: "wand.and.stars") { startScrape(parts: .all) }
                Button("scrape_parts_lyrics_only", systemImage: "text.quote") { startScrape(parts: .lyrics) }
                Button("scrape_parts_cover_only", systemImage: "photo") { startScrape(parts: .cover) }
                if large || SongBatchSelectionResolver.canReplaceCovers(songs, in: sourcesStore) {
                    Button("scrape_replace_covers", systemImage: "arrow.triangle.2.circlepath") { startScrape(parts: .cover, replacing: true) }
                }
            } label: { Label("scrape_missing_metadata", systemImage: "wand.and.stars") }
            Button("reread_song_tags", systemImage: "tag", action: rereadSelection).disabled(songs.isEmpty && !large)

            if !large, let target = selectedServerMediaShareTarget {
                Button {
                    serverMediaShareTarget = target
                } label: {
                    Label("server_share_action", systemImage: "link.badge.plus")
                }
            }

            #if os(macOS)
            Button {
                selection.clear()
            } label: {
                Label("batch_deselect_all", systemImage: "circle.dashed")
            }
            #endif
        }

        if removalCount > 0 {
            Section {
                if removalCount > 1 {
                    Menu {
                        removalActions(
                            removesFromPlaylist: removesFromPlaylist,
                            removesFromLibrary: removesFromLibrary,
                            removesFromDevice: removesFromDevice,
                            deletesSourceFiles: deletesSourceFiles
                        )
                    } label: {
                        Label("batch_remove_group", systemImage: "trash")
                    }
                } else {
                    // 只剩一项时不套子菜单 —— 那只是给同一个动作多加一次点击。
                    removalActions(
                        removesFromPlaylist: removesFromPlaylist,
                        removesFromLibrary: removesFromLibrary,
                        removesFromDevice: removesFromDevice,
                        deletesSourceFiles: deletesSourceFiles
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func removalActions(
        removesFromPlaylist: Bool,
        removesFromLibrary: Bool,
        removesFromDevice: Bool,
        deletesSourceFiles: Bool
    ) -> some View {
        if removesFromPlaylist, let playlistID = context.playlistID {
            Button(role: .destructive) {
                removeSelection(fromPlaylist: playlistID)
            } label: {
                Label("remove_from_playlist", systemImage: "minus.circle")
            }
        }

        if removesFromLibrary {
            Button(role: .destructive) {
                prepareDeletion(mode: .libraryOnly)
            } label: {
                Label("batch_remove_from_library", systemImage: "trash")
            }
            .disabled(removal.isBusy)
        }

        if removesFromDevice {
            Button(role: .destructive) {
                prepareDeletion(mode: .deviceLocal)
            } label: {
                Label(
                    "batch_remove_from_device",
                    systemImage: "rectangle.portrait.and.arrow.forward"
                )
            }
            .disabled(removal.isBusy)
        }

        if deletesSourceFiles {
            Button(role: .destructive) {
                prepareDeletion(mode: .sourceFiles)
            } label: {
                Label("batch_delete_source_files", systemImage: "trash.slash")
            }
            .disabled(removal.isBusy)
        }
    }

    // MARK: - Actions

    private func selectedSongs() -> [Song] {
        selection.orderedSongs(in: orderedIDs(), resolve: resolve)
    }

    private func withSelectedSongs(_ body: @escaping @MainActor ([Song]) -> Void) {
        SongBatchSelectionResolver.withSongs(selection: selection, orderedIDs: orderedIDs, resolve: resolve, library: library, body)
    }

    private func presentAddToPlaylist() {
        guard SongBatchSelectionResolver.isLarge(selection) else { return showAddToPlaylist = true }
        withSelectedSongs { preparedPlaylistSongs = BatchSongSelection(songs: $0); showAddToPlaylist = true }
    }

    private func removeSelection(fromPlaylist playlistID: String) {
        if let onRemoveFromPlaylist {
            withSelectedSongs { onRemoveFromPlaylist($0) }
        } else {
            library.remove(songIDs: selection.orderedSelectedIDs(in: orderedIDs()), fromPlaylist: playlistID)
        }
        selection.deactivate()
    }

    private func registerBatchCommands() {
        let removal: (() -> Void)? = context.playlistID.flatMap { id in
            context.allowsRemoveFromPlaylist ? { removeSelection(fromPlaylist: id) } : nil
        }
        selection.registerBatchCommands(SongBatchCommandRouting(
            selection: selection, orderedIDs: orderedIDs, library: library, player: player,
            insertNext: insertSelectionNext, addToQueue: appendSelectionToQueue,
            addToPlaylist: presentAddToPlaylist, removeFromPlaylist: removal
        ).handler(token: batchCommandToken))
    }

    private func playableSelection() -> [Song] {
        selectedSongs().filteredPlayable()
    }

    private var selectedServerMediaShareTarget: ServerMediaShareTarget? {
        let songs = selectedSongs()
        guard let sourceID = songs.first?.sourceID,
              let source = sourcesStore.source(id: sourceID) else { return nil }
        return try? ServerMediaShareTargetPolicy.makeTarget(
            kind: .selection,
            title: String(localized: "server_share_kind_selection"),
            songs: songs,
            source: source
        )
    }

    /// 一本书往往是整个文件夹或一张专辑:选中后一次搬过去,不必一首一首地标。
    /// 全都已是同一类时不列那一类;分属几类时三项都给。
    @ViewBuilder
    private var spokenWordMoveButton: some View {
        ListeningKindMoveButtons(
            current: ListeningKindMoveButtons.sharedKind(of: selection.selectedIDs, in: library)
        ) { kind in
            withSelectedSongs { songs in
                SpokenWordStore.shared.move(songs, to: kind)
                library.refreshContentClassification()
                // 搬走的歌会离开当前列表,选择随之结束。
                selection.deactivate()
            }
        }
        .disabled(selection.isEmpty)
    }

    private func startMedley() {
        withSelectedSongs { selected in
            let songs = selected.filteredPlayable()
            guard songs.count >= 2 else { return }
            if player.medleyNeedsDataUsageConfirmation(for: songs) {
                pendingMedleySongs = songs
            } else {
                playMedley(songs)
            }
        }
    }

    private func playMedley(_ songs: [Song]) {
        Task {
            if await player.playMedley(songs) {
                selection.deactivate()
            }
        }
    }

    private func appendSelectionToQueue() {
        if let ids = SongBatchSelectionResolver.largeSelectionIDs(selection, orderedIDs: orderedIDs) {
            Task { await player.appendToQueue(queueIDs: ids) }
            return presentQueueFeedback(songCount: ids.count, action: String(localized: "add_to_queue"))
        }
        let songs = playableSelection()
        guard !songs.isEmpty else { return }
        player.appendToQueue(songs)
        presentQueueFeedback(
            songCount: songs.count,
            action: String(localized: "add_to_queue")
        )
    }

    private func insertSelectionNext() {
        if let ids = SongBatchSelectionResolver.largeSelectionIDs(selection, orderedIDs: orderedIDs) {
            Task { await player.insertNextInQueue(queueIDs: ids) }
            return presentQueueFeedback(songCount: ids.count, action: String(localized: "insert_next"))
        }
        let songs = playableSelection()
        guard !songs.isEmpty else { return }
        player.insertNextInQueue(songs)
        presentQueueFeedback(
            songCount: songs.count,
            action: String(localized: "insert_next")
        )
    }

    private func presentQueueFeedback(songCount: Int, action: String) {
        let countMessage = String(
            format: String(localized: "new_songs_added"),
            songCount
        )
        queueFeedback = countMessage

        #if os(iOS)
        let announcement = "\(action), \(countMessage)"
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        UIAccessibility.post(notification: .announcement, argument: announcement)
        #endif

        queueFeedbackTask?.cancel()
        queueFeedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            queueFeedback = nil
            queueFeedbackTask = nil
        }
    }

    private func hasDeletableSourceSelection(_ songs: [Song]) -> Bool {
        let sourcesByID = Dictionary(sourcesStore.allSources.map { ($0.id, $0) }, uniquingKeysWith: { current, _ in current })
        return songs.contains { SourceFileDeletionPolicy.shouldShowDeleteAction(for: $0, source: sourcesByID[$0.sourceID]) }
    }

    private func startScrape(parts: ScrapeParts, replacing: Bool = false) {
        guard scraperSettings.hasEnabledSource(for: parts) else { return scrapeNotice = .noSource }
        withSelectedSongs { songs in
            if replacing { return scrapeNotice = .replaceCovers(CoverReplacementRequest(selected: songs, in: sourcesStore)) }
            if ScrapeStartFeedback.began(scraperService.scrapeMissingMetadata(songs: songs, in: library, parts: parts)) { selection.deactivate() }
        }
    }

    private func rereadSelection() { TagRereadFlow.run(.songs(selection.orderedSelectedIDs(in: orderedIDs()))) { selection.deactivate() } }

    private func prepareDeletion(mode: SongBatchRemovalService.Mode) {
        guard !removal.isBusy else { return }
        withSelectedSongs { prepareDeletion(mode: mode, songs: $0) }
    }

    private func prepareDeletion(mode: SongBatchRemovalService.Mode, songs selected: [Song]) {
        // 选中的多时菜单没按歌筛过(见 `moreActions`):这里补上同样的条件,不合条件的算跳过。
        let songs = SongBatchSelectionResolver.eligibleForRemoval(selected, mode: mode)
        guard !removal.isBusy, !songs.isEmpty else { return }

        switch mode {
        case .libraryOnly, .deviceLocal:
            pendingDeletion = PendingDeletion(mode: mode, songs: songs, skipped: selected.count - songs.count)
        case .sourceFiles:
            let typesByID = Dictionary(sourcesStore.allSources.map { ($0.id, $0.type) }, uniquingKeysWith: { current, _ in current })
            let readOnly = Set(sourcesStore.allSources.lazy.filter(\.isReadOnly).map(\.id))
            let partition = SongBatchRemovalService.partitionForSourceDeletion(
                songs, sourceTypesByID: typesByID, readOnlySourceIDs: readOnly,
                collectionOnlySongIDs: CollectionOnlySongStore.shared.songIDs
            )
            guard !partition.deletable.isEmpty else {
                // 以前这里是死路一条：弹一句"没有可删除的源"就结束。现在改成
                // 把唯一可行的出口摆出来 —— 仅从本机移除，且可恢复。
                noDeletableSourceFallback = songs
                return
            }
            let warning = SourceFileDeletionPolicy.wholeFileWarning(for: partition.deletable)
            pendingDeletion = PendingDeletion(
                mode: mode,
                songs: partition.deletable,
                skipped: partition.skipped.count,
                wholeFileWarning: warning,
                wholeFileMessage: warning?.message(for: partition.deletable, in: library)
            )
        }
    }

    /// 删源文件时，其中走音乐服务器删除的再确认一次（服务器上的所有用户和客户端都会失去它们）。
    private func confirmDeletion(_ pending: PendingDeletion) {
        guard pending.mode == .sourceFiles,
              let request = ServerSongDeletionRequest.make(
                  deleting: pending.songs,
                  sources: sourcesStore.allSources,
                  perform: { performDeletion(pending) }
              ) else {
            performDeletion(pending)
            return
        }
        Task { @MainActor in
            try? await Task.sleep(for: ServerSongDeletionRequest.presentationDelay)
            serverDeletionRequest = request
        }
    }

    private func performDeletion(_ pending: PendingDeletion) {
        guard removal.remove(
            pending.songs,
            mode: pending.mode,
            skipped: pending.skipped,
            localRemovalReason: pending.localRemovalReason,
            localRemovalDetails: pending.localRemovalDetails
        ) != nil else {
            return
        }
        selection.deactivate()
    }

    private var deletionAlertTitle: Text {
        switch pendingDeletion?.mode {
        case .sourceFiles:
            return Text("batch_delete_source_files")
        case .deviceLocal:
            return Text("batch_remove_from_device")
        default:
            return Text("batch_remove_from_library")
        }
    }

    private func deletionMessage(_ pending: PendingDeletion) -> String {
        var message: String
        switch pending.mode {
        case .libraryOnly:
            message = String(
                format: String(localized: "batch_remove_from_library_message_format"),
                pending.songs.count
            )
        case .deviceLocal:
            message = String(
                format: String(localized: "batch_remove_from_device_message_format"),
                pending.songs.count
            )
        case .sourceFiles:
            message = pending.wholeFileMessage ?? String(
                format: String(localized: "batch_delete_source_files_message_format"),
                pending.songs.count
            )
        }
        if pending.skipped > 0 {
            message += "\n" + String(
                format: String(localized: "batch_delete_skipped_format"),
                pending.skipped
            )
        }
        return message
    }
}

// MARK: - 多选态的顶部按钮

/// 「已选择几首」。单独成一个视图: 计数变化只重画这一格, 不牵动宿主页和它的整张列表。
struct SongSelectionToolbarTitle: View {
    let selection: SongSelectionModel

    var body: some View {
        Text(verbatim: String(
            format: String(localized: "batch_selected_count_format"),
            selection.count
        ))
        .font(.headline)
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        // 勾一首、取消一首时数字逐位翻过去。导航栏条目里只用系统修饰符(曲线取 PMMotion 那一档的值)。
        .contentTransition(.numericText(value: Double(selection.count)))
        .animation(PMMotion.control.animation, value: selection.count)
    }
}

/// 多选态右上角的「⋯」:全选 / 取消全选。全选按页面实际显示的顺序取(`orderedIDs`)。
/// 歌曲页、文件夹页和各详情页共用。
struct SongSelectionOptionsMenu: View {
    let selection: SongSelectionModel
    let orderedIDs: () -> [String]
    /// 只给出菜单项,由系统竖栏的溢出菜单收进去。
    var asOverflowItems = false

    @ViewBuilder
    var body: some View {
        if asOverflowItems {
            items
        } else {
            Menu {
                items
            } label: {
                Image(systemName: "ellipsis")
            }
            .accessibilityLabel(Text("a11y_more_actions"))
        }
    }

    @ViewBuilder
    private var items: some View {
        Button {
            selection.selectAll(orderedIDs())
        } label: {
            Label("batch_select_all", systemImage: "checkmark.circle.fill")
        }

        Button {
            selection.clear()
        } label: {
            Label("batch_deselect_all", systemImage: "circle.dashed")
        }
        .disabled(selection.isEmpty)
    }
}

/// 只在多选态出现的全选菜单。单独成一个视图: 选择态切换只重画这一格, 不让宿主页整页重建。
struct SongSelectionOptionsToolbarItem: View {
    let selection: SongSelectionModel
    let orderedIDs: () -> [String]
    var asOverflowItems = false

    @ViewBuilder
    var body: some View {
        if selection.isActive {
            SongSelectionOptionsMenu(
                selection: selection,
                orderedIDs: orderedIDs,
                asOverflowItems: asOverflowItems
            )
        }
    }
}

struct SongSelectionCancelToolbarItem: View {
    let selection: SongSelectionModel
    /// 系统竖栏里带上标题,其它时候仍是原来的纯图标。
    var titled = false

    @ViewBuilder
    var body: some View {
        if selection.isActive {
            Button {
                selection.deactivate()
            } label: {
                PMToolbarItemLabel("cancel", systemImage: "xmark", titled: titled)
            }
            .accessibilityLabel(Text("cancel"))
            .accessibilityIdentifier("batchSelection.cancel")
        }
    }
}

/// 页面平时的工具栏按钮, iPhone、iPad 上多选时收起, 右上角只留全选和取消, 和歌曲页一样。
/// Mac 多选有自己的顶部操作栏, 工具栏照旧。
struct HiddenWhileSelectingSongs<Content: View>: View {
    let selection: SongSelectionModel
    @ViewBuilder let content: () -> Content

    @ViewBuilder
    var body: some View {
        #if os(iOS)
        if !selection.isActive {
            content()
        }
        #else
        content()
        #endif
    }
}

#if os(iOS)
/// 极简根页没有导航栏, 多选时的页头: 左边已选几首, 右边全选菜单与退出。歌曲页与搜索页共用。
struct SongSelectionMinimalHeader: View {
    let selection: SongSelectionModel
    let orderedIDs: () -> [String]

    var body: some View {
        HStack(spacing: 8) {
            SongSelectionToolbarTitle(selection: selection)
            Spacer(minLength: 8)
            MinimalHeaderActions {
                SongSelectionOptionsMenu(selection: selection, orderedIDs: orderedIDs)
                SongSelectionCancelToolbarItem(selection: selection)
            }
        }
    }
}

/// 详情页、搜索页多选时右上角的「⋯ 全选 / 取消全选」与「取消」。
/// 页面有自己的系统竖栏溢出菜单时(iPhone Duo)传 `includesOptions: false`,
/// 把 `SongSelectionOptionsToolbarItem(asOverflowItems: true)` 放进那份溢出菜单。
struct SongSelectionToolbarItems: ToolbarContent {
    let selection: SongSelectionModel
    let orderedIDs: () -> [String]
    /// 系统竖栏里取消键带上标题。
    var titled = false
    var includesOptions = true

    var body: some ToolbarContent {
        if includesOptions {
            ToolbarItem(placement: .topBarTrailing) {
                SongSelectionOptionsToolbarItem(selection: selection, orderedIDs: orderedIDs)
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            SongSelectionCancelToolbarItem(selection: selection, titled: titled)
        }
    }
}
#endif
