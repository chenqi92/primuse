import PrimuseKit
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// 一次「移除离线下载」要做的事。歌还被开着「始终保持离线」的歌单保持着时,
/// 单独删掉会被马上重新下载, 所以连那些歌单的开关一起关掉。
struct OfflineDownloadRemovalRequest: Identifiable {
    let id = UUID()
    let songs: [Song]
    let byteCount: Int64
    /// 要一并关掉「始终保持离线」的歌单。
    let playlistIDs: Set<String>

    static func make(
        for items: [SourceManager.OfflineDownloadItem],
        enabledPlaylistIDs: Set<String>
    ) -> OfflineDownloadRemovalRequest {
        OfflineDownloadRemovalRequest(
            songs: items.map(\.song),
            byteCount: items.reduce(0) { $0 + $1.byteCount },
            playlistIDs: items.reduce(into: Set<String>()) { owners, item in
                owners.formUnion(item.playlistIDs.intersection(enabledPlaylistIDs))
            }
        )
    }

    @MainActor
    func perform(sourceManager: SourceManager) {
        for playlistID in playlistIDs {
            AppServices.shared.alwaysDownload.setEnabled(false, for: playlistID)
        }
        sourceManager.removeOfflineDownloads(songs)
    }
}

/// 存储管理里的「离线下载」: 单独存放、不计入缓存上限的那些歌, 可以逐首或多选移除。
struct OfflineDownloadsView: View {
    /// Mac 上以表单弹出, 需要自己的「完成」按钮。
    var showsDoneButton = false
    /// 从「音乐源 › 本源占用」进来时只列这个源的离线下载。
    var sourceID: String? = nil

    @Environment(SourceManager.self) private var sourceManager
    @Environment(MusicLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var items: [SourceManager.OfflineDownloadItem] = []
    @State private var hasLoaded = false
    @State private var selection = Set<String>()
    @State private var pendingRemoval: OfflineDownloadRemovalRequest?
    /// 确认从哪儿发起:底栏两颗按钮各挂一份确认框,从按钮长出来;
    /// 其余(行的左滑、长按菜单,Mac 底栏)由整页弹。
    @State private var removalOrigin: RemovalOrigin = .page
    @State private var reloadTask: Task<Void, Never>?
    #if os(iOS)
    @State private var editMode: EditMode = .inactive
    #endif

    var body: some View {
        content
            .navigationTitle("offline_downloads")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { toolbarContent }
            .safeAreaInset(edge: .top, spacing: 0) { offlineBatchBanner }
            #if os(macOS)
            .safeAreaInset(edge: .bottom, spacing: 0) { macActionBar }
            .safeAreaInset(edge: .top, spacing: 0) { macSheetHeader }
            .scrollContentBackground(showsDoneButton ? .hidden : .automatic)
            .background(showsDoneButton ? PMColor.bg : Color.clear)
            .tint(PMColor.brand)
            #endif
            .task { await reload() }
            .onReceive(NotificationCenter.default.publisher(for: .primuseAudioCacheFilesDidChange)) { _ in
                scheduleReload()
            }
            .onDisappear { reloadTask?.cancel() }
            #if os(macOS)
            .confirmationDialog(
                pendingRemoval.map(confirmationTitle) ?? "",
                isPresented: removalPresented(from: .page),
                titleVisibility: .visible,
                presenting: pendingRemoval
            ) { request in
                removalActions(request)
            } message: { request in
                Text(verbatim: confirmationMessage(request))
            }
            #else
            // 行的左滑、长按菜单发起的:惰性长列表不逐行挂确认框,用居中的 alert。
            .alert(
                pendingRemoval.map(confirmationTitle) ?? "",
                isPresented: removalPresented(from: .page),
                presenting: pendingRemoval
            ) { request in
                removalActions(request)
            } message: { request in
                Text(verbatim: confirmationMessage(request))
            }
            #endif
            #if os(iOS)
            .transformPreference(SongBatchSelectionActivePreferenceKey.self) { value in
                value = value || editMode.isEditing
            }
            // 放在最外层: 工具栏里的「编辑」按钮和列表都要读到同一个编辑状态。
            .environment(\.editMode, $editMode)
            #endif
    }

    @ViewBuilder
    private var content: some View {
        if !hasLoaded {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if items.isEmpty {
            EmptyStateView(
                titleKey: "offline_downloads_empty",
                descriptionKey: "offline_downloads_empty_hint",
                systemImage: "arrow.down.circle"
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(selection: $selection) {
                Section {
                    ForEach(items) { item in
                        row(item)
                            .tag(item.id)
                            .accessibilityIdentifier("offline.download.\(item.id)")
                            #if os(iOS)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    requestRemoval([item], confirmsPlainRemoval: false)
                                } label: {
                                    Label("offline_downloads_remove", systemImage: "trash")
                                }
                            }
                            #endif
                            .contextMenu {
                                Button(role: .destructive) {
                                    requestRemoval([item], confirmsPlainRemoval: false)
                                } label: {
                                    Label("offline_downloads_remove", systemImage: "trash")
                                }
                            }
                    }
                } header: {
                    SettingsInfoHeader(verbatim: Self.summaryText(
                        songCount: items.count,
                        byteCount: items.reduce(0) { $0 + $1.byteCount }
                    )) {
                        Text("offline_downloads_footer")
                    }
                }
            }
        }
    }

    /// 歌单、专辑和多选发起的批量下载还在跑时,顶上这一行能一起停下(#336)。多选发起的没有自己的页面,
    /// 只能从这里停。已下好的和下了一半的都留着,再点「下载」接着下。
    @ViewBuilder
    private var offlineBatchBanner: some View {
        if !sourceManager.activeOfflineBatchOwnerIDs.isEmpty {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(verbatim: String(
                    format: String(localized: "offline_batch_in_progress_format"),
                    sourceManager.offlineBatchRemainingSongCount
                ))
                .font(.subheadline)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                Spacer(minLength: 8)
                Button("offline_download_stop") {
                    sourceManager.cancelAllOfflineBatches()
                }
                #if os(macOS)
                .buttonStyle(.macSheet)
                #else
                .buttonStyle(.bordered)
                .controlSize(.small)
                #endif
                .accessibilityIdentifier("offline.batch.stopAll")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            #if os(macOS)
            .background(PMColor.glassBtn)
            #else
            .background(.bar)
            #endif
        }
    }

    private func row(_ item: SourceManager.OfflineDownloadItem) -> some View {
        HStack(spacing: 12) {
            CachedArtworkView(
                coverRef: item.song.coverArtFileName,
                songID: item.song.id,
                size: 40,
                cornerRadius: 6,
                sourceID: item.song.sourceID,
                filePath: item.song.filePath,
                fileFormat: item.song.fileFormat
            )
            .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.song.title)
                    .lineLimit(1)
                if let artist = item.song.artistName, !artist.isEmpty {
                    Text(verbatim: artist)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let owners = ownerNames(item) {
                    Label(
                        String(format: String(localized: "offline_downloads_kept_by_format"), owners),
                        systemImage: "pin.fill"
                    )
                    .font(.caption2)
                    .foregroundStyle(.tint)
                    .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if item.byteCount > 0 {
                Text(verbatim: ByteCountFormatter.string(fromByteCount: item.byteCount, countStyle: .file))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .contentShape(Rectangle())
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        #if os(iOS)
        if !items.isEmpty {
            ToolbarItem(placement: .topBarTrailing) {
                EditButton()
            }
        }
        if editMode.isEditing {
            ToolbarItemGroup(placement: .bottomBar) {
                Button("offline_downloads_remove_all", role: .destructive) {
                    requestRemoval(items, confirmsPlainRemoval: true, from: .removeAll)
                }
                .confirmationDialog(
                    pendingRemoval.map(confirmationTitle) ?? "",
                    isPresented: removalPresented(from: .removeAll),
                    titleVisibility: .visible,
                    presenting: pendingRemoval
                ) { request in
                    removalActions(request)
                } message: { request in
                    Text(verbatim: confirmationMessage(request))
                }
                Spacer()
                Button(role: .destructive) {
                    requestRemoval(selectedItems, confirmsPlainRemoval: true, from: .removeSelected)
                } label: {
                    Text(verbatim: removeSelectedTitle)
                }
                .disabled(selection.isEmpty)
                .confirmationDialog(
                    pendingRemoval.map(confirmationTitle) ?? "",
                    isPresented: removalPresented(from: .removeSelected),
                    titleVisibility: .visible,
                    presenting: pendingRemoval
                ) { request in
                    removalActions(request)
                } message: { request in
                    Text(verbatim: confirmationMessage(request))
                }
            }
        }
        #else
        // 弹框里(设置窗口)「在访达中显示」挂在标题行上, 不放进系统工具栏。
        if !showsDoneButton {
            ToolbarItem {
                Button("offline_downloads_show_in_finder", action: showInFinder)
                    .accessibilityIdentifier("offline.downloads.showInFinder")
            }
        }
        #endif
    }

    #if os(macOS)
    private func showInFinder() {
        let downloads = AudioCacheManager.shared.downloadStore
        try? downloads.prepareDirectory()
        NSWorkspace.shared.open(downloads.directory)
    }

    /// 设置窗口弹出时的标题行: 和其他 Mac 弹框一样, 右上角关闭, 「在访达中显示」放在标题行右边。
    @ViewBuilder
    private var macSheetHeader: some View {
        if showsDoneButton {
            MacSheetHeader(
                Text("offline_downloads"),
                systemImage: "arrow.down.circle",
                onClose: { dismiss() }
            ) {
                Button(action: showInFinder) {
                    Label("offline_downloads_show_in_finder", systemImage: "folder")
                }
                .buttonStyle(.macSheet)
                .accessibilityIdentifier("offline.downloads.showInFinder")
            }
            .background(PMColor.bg)
        }
    }

    /// 底栏: 左边「全部移除」, 右边「移除所选」, 和其他弹框的底栏同一种高度和按钮。
    @ViewBuilder
    private var macActionBar: some View {
        if !items.isEmpty {
            MacSheetFooter {
                Button("offline_downloads_remove_all", role: .destructive) {
                    requestRemoval(items, confirmsPlainRemoval: true)
                }
                .buttonStyle(.macSheetDestructive)
            } trailing: {
                Button(role: .destructive) {
                    requestRemoval(selectedItems, confirmsPlainRemoval: true)
                } label: {
                    Text(verbatim: removeSelectedTitle)
                }
                .buttonStyle(.macSheet)
                .disabled(selection.isEmpty)
            }
            .background(PMColor.bg)
        }
    }
    #endif

    private var selectedItems: [SourceManager.OfflineDownloadItem] {
        items.filter { selection.contains($0.id) }
    }

    private var removeSelectedTitle: String {
        String(format: String(localized: "offline_downloads_remove_selected_format"), selection.count)
    }

    /// 只显示还开着「始终保持离线」的歌单和「保持离线」的书: 刚关掉的那些在下一轮对账前还挂在记录上。
    private func ownerNames(_ item: SourceManager.OfflineDownloadItem) -> String? {
        let alwaysDownload = AppServices.shared.alwaysDownload
        let names = item.playlistIDs
            .intersection(alwaysDownload.enabledOwnerIDs)
            .compactMap { alwaysDownload.ownerName($0, library: library) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        guard !names.isEmpty else { return nil }
        return ListFormatter.localizedString(byJoining: names)
    }

    private func requestRemoval(
        _ targets: [SourceManager.OfflineDownloadItem],
        confirmsPlainRemoval: Bool,
        from origin: RemovalOrigin = .page
    ) {
        guard !targets.isEmpty else { return }
        let request = OfflineDownloadRemovalRequest.make(
            for: targets,
            enabledPlaylistIDs: AppServices.shared.alwaysDownload.enabledOwnerIDs
        )
        if request.playlistIDs.isEmpty && !confirmsPlainRemoval {
            perform(request)
        } else {
            removalOrigin = origin
            pendingRemoval = request
        }
    }

    private enum RemovalOrigin {
        case page
        case removeAll
        case removeSelected
    }

    private func removalPresented(from origin: RemovalOrigin) -> Binding<Bool> {
        Binding(
            get: { pendingRemoval != nil && removalOrigin == origin },
            set: { if !$0 { pendingRemoval = nil } }
        )
    }

    @ViewBuilder
    private func removalActions(_ request: OfflineDownloadRemovalRequest) -> some View {
        Button(
            request.playlistIDs.isEmpty
                ? String(localized: "offline_downloads_remove")
                : String(localized: "offline_downloads_owned_confirm"),
            role: .destructive
        ) {
            perform(request)
        }
        Button("cancel", role: .cancel) {}
    }

    private func perform(_ request: OfflineDownloadRemovalRequest) {
        request.perform(sourceManager: sourceManager)
        let removed = Set(request.songs.map(\.id))
        pmWithAnimation(.list) {
            items.removeAll { removed.contains($0.id) }
            selection.subtract(removed)
        }
        #if os(iOS)
        if items.isEmpty { editMode = .inactive }
        #endif
        // 关掉的歌单里其他歌要等下一轮对账才转为普通缓存, 稍后再刷新一次。
        scheduleReload(after: .seconds(1))
    }

    private func confirmationTitle(_ request: OfflineDownloadRemovalRequest) -> String {
        request.playlistIDs.isEmpty
            ? String(format: String(localized: "offline_downloads_remove_confirm_title_format"), request.songs.count)
            : String(localized: "offline_downloads_owned_title")
    }

    private func confirmationMessage(_ request: OfflineDownloadRemovalRequest) -> String {
        guard !request.playlistIDs.isEmpty else {
            return String(
                format: String(localized: "offline_downloads_remove_confirm_message_format"),
                ByteCountFormatter.string(fromByteCount: request.byteCount, countStyle: .file)
            )
        }
        let names = request.playlistIDs
            .compactMap { AppServices.shared.alwaysDownload.ownerName($0, library: library) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return String(
            format: String(localized: "offline_downloads_owned_message_format"),
            ListFormatter.localizedString(byJoining: names)
        )
    }

    private func scheduleReload(after delay: Duration = .milliseconds(500)) {
        reloadTask?.cancel()
        reloadTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await reload()
        }
    }

    private func reload() async {
        let loaded: [SourceManager.OfflineDownloadItem]
        // 目录可读时从目录流式读、只留下载过的歌;否则照旧把整库(或这个源的)数组交过去。
        if let fromCatalog = await sourceManager.catalogOfflineDownloadItems(sourceID: sourceID) {
            loaded = fromCatalog
        } else {
            // 目录给不了时整库数组可能是空的(模型不在内存里):先装回来;装不回来不刷新,留着上一份(U10)。
            guard let songs = await SongModelArrayRead.read(library, {
                sourceID.map { id in library.songs.filter { $0.sourceID == id } } ?? library.songs
            }) else { return }
            loaded = await sourceManager.offlineDownloadItems(in: songs)
        }
        guard !Task.isCancelled else { return }
        items = loaded
        selection.formIntersection(Set(loaded.map(\.id)))
        hasLoaded = true
    }

    static func summaryText(songCount: Int, byteCount: Int64) -> String {
        String(
            format: String(localized: "offline_downloads_summary_format"),
            songCount,
            ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
        )
    }
}
