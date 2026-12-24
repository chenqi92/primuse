#if os(tvOS)
import ImageIO
import SwiftUI
import PrimuseKit

struct TVPrivatePlaylistsView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var appleSelection: AppleMusicPlaylistHit?
    var openPlayer: () -> Void = {}
    @State private var filter = 0
    @State private var appleMusic = TVAppleMusicCatalog()
    @AppStorage(PlaylistListOrder.storageKey) private var orderRawValue = PlaylistListOrder.custom.rawValue
    /// 「不喜欢的歌」在歌单页列不列(长按卡片可以藏,设置里再打开)。
    @AppStorage(DislikedSongsPlaylistPolicy.showsInPlaylistListKey)
    private var showsDislikedPlaylist = DislikedSongsPlaylistPolicy.showsInPlaylistListByDefault
    @FocusState private var focusedFilter: Int?
    @FocusState private var isOrderMenuFocused: Bool
    @FocusState private var isCreateFocused: Bool
    @State private var showsCreate = false
    private let cols = 5
    private let gap: CGFloat = 36

    var body: some View {
        let stored = store.playlists(ordered: order)
            .filter { filter == 0 || (filter == 2 ? $0.kind == .smart : $0.kind != .smart) }
            .filter { $0.kind != .disliked || showsDislikedPlaylist }
        let playlists = stored.filter { $0.kind != .liked }
        ZStack {
            TVAmbientBackdrop(tint: TVColor.brand, tint2: TVColor.brandSecondary, strength: 0.32)
            GeometryReader { geo in
                let contentW = geo.size.width - TVSpace.pageH * 2
                let cell = (contentW - gap * CGFloat(cols - 1)) / CGFloat(cols)
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 30) {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(PMString("ext.tv.playlists.collection"), systemImage: "music.note.list")
                                .tvFont(.caption, weight: .semibold)
                                .foregroundStyle(TVColor.text.opacity(0.85))
                            Text(PMString("ext.tv.playlists.title", playlists.count))
                                .tvFont(size: 60, weight: .bold, design: .serif, relativeTo: .largeTitle)
                                .tracking(-0.6)
                                .foregroundStyle(TVColor.text)
                        }
                        HStack(spacing: 16) {
                            TVSelectionButton(title: PMString("ext.tv.library.filter.all"), selected: filter == 0) { filter = 0 }
                                .focused($focusedFilter, equals: 0)
                                .accessibilityIdentifier("tv.playlists.filter.0")
                            TVSelectionButton(title: String(localized: "tab_playlists"), selected: filter == 1) { filter = 1 }
                                .focused($focusedFilter, equals: 1)
                                .accessibilityIdentifier("tv.playlists.filter.1")
                            TVSelectionButton(title: PMString("ext.tv.library.filter.smart"), selected: filter == 2) { filter = 2 }
                                .focused($focusedFilter, equals: 2)
                                .accessibilityIdentifier("tv.playlists.filter.2")
                            Spacer(minLength: 16)
                            // 只排普通歌单:只看智能歌单、普通歌单不到两个时没得排。
                            if filter != 2, store.normalPlaylists.lazy.filter({ $0.kind == .normal }).count >= 2 {
                                orderMenu
                            }
                            createButton
                        }
                        // 焦点区撑满整行:顶栏「歌单」在页面中部,只有胶囊宽度时往下的搜索
                        // 落不到这一行和下面的歌单,会越过去落在 Apple Music 那一排。
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .focusSection()
                        if playlists.isEmpty {
                            TVEmptyState(
                                icon: "music.note.list",
                                title: String(localized: "no_playlists")
                            )
                            .frame(minHeight: 500)
                        } else {
                            LazyVGrid(columns: Array(repeating: GridItem(.fixed(cell), spacing: gap, alignment: .top), count: cols),
                                      alignment: .leading, spacing: gap) {
                                ForEach(playlists) { p in
                                    TVPlaylistCard(
                                        playlist: p,
                                        width: cell,
                                        action: openPlayer
                                    )
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .focusSection()
                        }
                        appleMusicSection(cell: cell)
                    }
                    .tvPage()
                }
            }
        }
        // 打开时焦点落在选中的筛选上，往下就是第一排海报。
        .defaultFocus($focusedFilter, filter)
        .onExitCommand { dismiss() }
        .tvFullScreenCover(item: $appleSelection) { playlist in
            TVApplePlaylistDetail(playlist: playlist, openPlayer: openPlayer)
        }
        .task { await appleMusic.loadPlaylists() }
        .tvFullScreenCover(isPresented: $showsCreate) {
            TVPlaylistNameView(mode: .create)
                .environment(store)
        }
    }

    /// 筛选行最右端的「新建歌单」(看板 PRIM-35)。电视上只建、改名;往里加歌还在 iPhone、iPad、Mac 上。
    private var createButton: some View {
        Button {
            showsCreate = true
        } label: {
            TVFilterChipLabel(
                title: String(localized: "new_playlist"),
                systemImage: "plus",
                isFocused: isCreateFocused
            )
        }
        .buttonStyle(TVBareButtonStyle())
        .focused($isCreateFocused)
        .focusEffectDisabled()
        .accessibilityIdentifier("tv.playlists.create")
    }

    private var order: PlaylistListOrder { .resolved(orderRawValue) }

    /// 筛选行右端的排序菜单, 和手机歌单页一样分两段: 先选按什么排(最前面是自定义顺序),
    /// 再选升序还是降序。外观同资料库筛选行右端的菜单按钮, 选项用 `Toggle`, 当前那一项带勾。
    private var orderMenu: some View {
        Menu {
            Section(String(localized: "sort_by")) {
                orderToggle(nil)
                ForEach(PlaylistListOrder.Criterion.allCases, id: \.self) { criterion in
                    orderToggle(criterion)
                }
            }
            if order != .custom {
                Section(String(localized: "smart_sort_direction")) {
                    directionToggle(ascending: true)
                    directionToggle(ascending: false)
                }
            }
        } label: {
            TVFilterChipLabel(
                title: order.label,
                systemImage: "arrow.up.arrow.down",
                isFocused: isOrderMenuFocused
            )
        }
        .menuStyle(.button)
        .buttonStyle(TVBareButtonStyle())
        .focused($isOrderMenuFocused)
        .focusEffectDisabled()
        .accessibilityLabel(Text("sort_by"))
        .accessibilityValue(Text(order.label))
        .accessibilityIdentifier("tv.playlists.order")
    }

    private func orderToggle(_ criterion: PlaylistListOrder.Criterion?) -> some View {
        Toggle(isOn: Binding(
            get: { order.criterion == criterion },
            set: { _ in orderRawValue = order.selecting(criterion).rawValue }
        )) {
            Label(
                PlaylistListOrder.defaultOrder(for: criterion).label,
                systemImage: PlaylistListOrder.systemImage(for: criterion)
            )
        }
    }

    private func directionToggle(ascending: Bool) -> some View {
        Toggle(isOn: Binding(
            get: { order.isAscending == ascending },
            set: { _ in orderRawValue = order.withAscending(ascending).rawValue }
        )) {
            Label(
                String(localized: ascending ? "smart_sort_ascending" : "smart_sort_descending"),
                systemImage: ascending ? "arrow.up" : "arrow.down"
            )
        }
    }

    /// Apple Music 上的歌单单独成段:它们不进本机曲库,由系统播放器接管点播,
    /// 与本地歌单的编辑、智能规则无关,混进同一个网格只会让人以为能改。
    @ViewBuilder
    private func appleMusicSection(cell: CGFloat) -> some View {
        if !appleMusic.playlists.isEmpty || appleMusic.isLoadingPlaylists {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    TVEyebrow(text: PMString("ext.tv.playlists.appleMusic"))
                    if appleMusic.isLoadingPlaylists {
                        ProgressView().tint(TVColor.brand)
                    }
                }
                if appleMusic.playlists.isEmpty {
                    Text(PMString("ext.tv.playlists.appleMusicLoading"))
                        .tvFont(.caption).foregroundStyle(TVColor.textFaint)
                } else {
                    LazyVGrid(
                        columns: Array(
                            repeating: GridItem(.fixed(cell), spacing: gap, alignment: .top),
                            count: cols
                        ),
                        alignment: .leading,
                        spacing: gap
                    ) {
                        ForEach(appleMusic.playlists) { playlist in
                            TVAppleMusicTileCard(
                                title: playlist.name,
                                subtitle: playlist.curatorName.isEmpty
                                    ? PMString("ext.tv.search.appleMusicBadge")
                                    : playlist.curatorName,
                                artworkURL: playlist.artworkURL,
                                glyph: "music.note.list",
                                width: cell,
                                action: {
                                    appleSelection = playlist
                                }
                            )
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()
            .padding(.top, 12)
        }
    }
}

extension PlaylistListOrder {
    var label: String {
        switch criterion {
        case nil: return String(localized: "playlist_sort_custom")
        case .name: return String(localized: "playlist_sort_name")
        case .dateAdded: return String(localized: "playlist_sort_date_added")
        case .dateUpdated: return String(localized: "playlist_sort_date_updated")
        case .songCount: return String(localized: "playlist_sort_song_count")
        }
    }

    static func systemImage(for criterion: Criterion?) -> String {
        switch criterion {
        case nil: return "line.3.horizontal"
        // 不用 textformat:它在中文环境下被系统换成「格式」两个字。
        case .name: return "abc"
        case .dateAdded: return "calendar"
        case .dateUpdated: return "clock"
        case .songCount: return "music.note.list"
        }
    }
}

/// 歌单海报：上面是这张歌单里四张专辑的封面拼成的方块（自选封面、服务端封面或不到四张时就是那一张），
/// 下面一条取色的标题栏，写名字、首数，听到一半的再写一句「继续听」。长按管理歌单，按下进入曲目详情。
struct TVPlaylistCard: View {
    @Environment(TVStore.self) private var store
    let playlist: TVPlaylist
    @State private var pendingMedleyIDs: [String]?
    @State private var tapRead = TVTapRead()
    @State private var showsDetail = false
    @State private var showsRename = false
    @State private var showsDescription = false
    var width: CGFloat = 300
    var action: () -> Void = {}
    var onModalPresentationChanged: (Bool) -> Void = { _ in }

    /// 标题栏的高度。
    static let bandHeight: CGFloat = 96

    var body: some View {
        let (tint, _) = store.playlistTints(playlist)
        let ink: Color = tint.tvPrefersDarkText ? Color(hex: "#1b1816") : .white
        VStack(alignment: .leading, spacing: 0) {
            Button { showsDetail = true } label: {
                VStack(alignment: .leading, spacing: 0) {
                    ZStack {
                        TVPlaylistMosaic(playlist: playlist, side: width)
                        if playlist.kind == .smart {
                            VStack {
                                HStack {
                                    Spacer()
                                    HStack(spacing: 5) {
                                        Image(systemName: "sparkles").font(.system(size: 20))
                                        Text(PMString("ext.tv.playlists.smart")).tvFont(.meta, weight: .medium)
                                    }
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10).padding(.vertical, 4)
                                    .background(.black.opacity(0.5), in: Capsule())
                                }
                                Spacer()
                            }
                            .padding(12)
                        }
                        if playlist.kind == .disliked {
                            LinearGradient(colors: [Color.gray.opacity(0.75), .clear],
                                           startPoint: .topLeading, endPoint: .bottomTrailing)
                            Image(systemName: "hand.thumbsdown.fill").font(.system(size: 64))
                                .foregroundStyle(.white.opacity(0.92))
                        }
                    }
                    .frame(width: width, height: width)
                    .clipped()
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: playlist.name)
                            .tvFont(size: 26, weight: .heavy, design: .serif, relativeTo: .headline)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Text(verbatim: subtitle)
                            .tvFont(.caption)
                            .monospacedDigit()
                            .opacity(0.86)
                            .lineLimit(1)
                    }
                    .foregroundStyle(ink)
                    .padding(.horizontal, 18)
                    .frame(width: width, height: Self.bandHeight, alignment: .leading)
                    .background(tint)
                }
                .frame(width: width, alignment: .leading)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.card)
            .contextMenu {
                TVDeferredMenuContent {
                    Button("medley_play_selection", systemImage: "shuffle") {
                        tapRead.start { await store.playlistDetailIDs(playlist) } then: { pendingMedleyIDs = $0 }
                    }
                    .disabled(!store.canPlayMedley(playlist: playlist))
                    if store.canEditPlaylistDescription(playlist)
                        || !(store.library.playlist(id: playlist.id)?.descriptionText ?? "").isEmpty {
                        Button("library_insight_editor_summary", systemImage: "text.alignleft") {
                            showsDescription = true
                        }
                    }
                    if playlist.kind == .disliked {
                        Button("disliked_playlist_hide_from_list", systemImage: "eye.slash") {
                            UserDefaults.standard.set(false, forKey: DislikedSongsPlaylistPolicy.showsInPlaylistListKey)
                        }
                    }
                    let serverEdit = SongloftPlaylistTarget.find(playlist.id, in: store.sourcesStore) != nil
                    let canRenameOnServer = store.library.playlist(id: playlist.id).flatMap {
                        NavidromePlaylistRename.find($0, in: store.sourcesStore)
                    } != nil
                    if serverEdit || canRenameOnServer || store.canRename(playlist) {
                        Button(serverEdit ? String(localized: "edit") : String(localized: "playlist_rename"), systemImage: "pencil") {
                            showsRename = true
                        }
                    }
                }
            }
            .accessibilityLabel(Text(playlist.name))
            .accessibilityValue(Text(PMString("ext.tv.songsCount", playlist.count)))

        }
        .frame(width: width, alignment: .leading)
        .tvFullScreenCover(isPresented: $showsDetail) {
            TVPlaylistDetailView(playlist: playlist, openPlayer: action)
        }
        .onChange(of: showsDetail) { _, shows in onModalPresentationChanged(shows) }
        .tvFullScreenCover(isPresented: $showsRename) {
            TVPlaylistNameView(mode: .rename(playlist))
                .environment(store)
        }
        .tvFullScreenCover(isPresented: $showsDescription) {
            TVPlaylistDescriptionView(playlist: playlist)
                .environment(store)
        }
        .onChange(of: showsDescription) { _, shows in onModalPresentationChanged(shows) }
        .onChange(of: showsRename) { _, shows in onModalPresentationChanged(shows) }
        .onDisappear {
            if showsRename || showsDescription || showsDetail { onModalPresentationChanged(false) }
        }
        .modifier(TVMedleyConfirmation(pendingIDs: $pendingMedleyIDs, tapRead: tapRead, onStarted: action))
        .accessibilityLabel(Text(playlist.name))
        .accessibilityValue(Text(PMString("ext.tv.songsCount", playlist.count)))
    }

    /// 「26 首」，听到一半的写成「26 首 · 继续听」（只看本机的记录和第一首，不为每张卡读整张歌单）。
    private var subtitle: String {
        let count = PMString("ext.tv.songsCount", playlist.count)
        guard let point = PlaylistResumeLedger.shared.point(for: playlist.id), hasProgress(point) else { return count }
        return count + " · " + String(localized: "playlist_page_continue_eyebrow")
    }

    private func hasProgress(_ point: PlaylistResumePoint) -> Bool {
        guard PlaylistResumePolicy.startPosition(point) == 0 else { return true }
        switch playlist.kind {
        case .normal, .liked, .disliked:
            return store.library.playlistMemberIDs(playlist.id).first != point.songID
        case .smart, .rated:
            return true
        }
    }

}

/// 电视上新建、重命名歌单(看板 PRIM-35),和电台改名同一套面板。取消或名字是空的不建、不改,
/// 改名不动歌单里的曲目和顺序。
struct TVPlaylistNameView: View {
    enum Mode {
        case create
        case rename(TVPlaylist)
    }

    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let mode: Mode
    @State private var name: String
    @FocusState private var fieldFocused: Bool
    @State private var navidrome: NavidromePlaylistRename?
    @State private var remote: SongloftPlaylistTarget?
    @State private var editing: SongloftPlaylistEdit?
    @State private var audiobook = false
    @State private var failure: String?
    @State private var saving = false

    private var serverID: String? {
        guard case .rename(let playlist) = mode,
              ServerPlaylistIdentity.isMirrorPlaylist(playlist.id) else { return nil }
        return playlist.id
    }

    private var title: String {
        if serverID != nil && navidrome == nil { return String(localized: "edit") }
        return isCreating ? String(localized: "new_playlist") : String(localized: "playlist_rename_title")
    }

    init(mode: Mode) {
        self.mode = mode
        switch mode {
        case .create: _name = State(initialValue: "")
        case .rename(let playlist): _name = State(initialValue: playlist.name)
        }
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canEdit: Bool { !saving && (serverID == nil || editing != nil || navidrome != nil) }
    private var canSave: Bool { canEdit && !trimmedName.isEmpty && trimmedName != navidrome?.original }

    private var isCreating: Bool {
        if case .create = mode { return true }
        return false
    }

    var body: some View {
        ZStack {
            TVAmbientBackdrop(tint: TVColor.brand, tint2: TVColor.brandSecondary, strength: 0.35)
            TVColor.bg.opacity(0.5).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 24) {
                Text(verbatim: title)
                    .tvFont(.sectionTitle)
                    .foregroundStyle(TVColor.text)
                    .lineLimit(2)
                VStack(alignment: .leading, spacing: 10) {
                    Text(String(localized: "playlist_name"))
                        .tvFont(.caption)
                        .foregroundStyle(fieldFocused ? TVColor.text : TVColor.textFaint)
                    TVTextFieldBox {
                        TextField("", text: $name)
                            .focused($fieldFocused)
                            .submitLabel(.done)
                            .onSubmit(save)
                            .accessibilityLabel(Text("playlist_name"))
                    }
                }
                .disabled(!canEdit)
                if editing?.canMarkAudiobook == true {
                    TVSwitchRow(icon: "book", title: String(localized: "home_section_audiobooks"), isOn: $audiobook)
                        .disabled(saving)
                }
                if let failure { Text(verbatim: failure).tvFont(.caption).foregroundStyle(.red) }
                HStack(spacing: 18) {
                    TVPillButton(
                        title: isCreating ? String(localized: "create") : PMString("ext.tv.sources.form.save"),
                        systemImage: "checkmark",
                        style: .solid,
                        action: save
                    )
                    .disabled(!canSave)
                    TVPillButton(title: PMString("ext.tv.sources.cancel"), systemImage: "xmark") {
                        dismiss()
                    }.disabled(saving)
                }
                .padding(.top, 8)
            }
            .padding(40)
            .frame(width: 900, alignment: .leading)
            .tvPanel(radius: 22)
        }
        // crash-pattern: allow swallowed-exit-command 正在保存时有意不让退出，存完就能退
        .onExitCommand { if !saving { dismiss() } }
        .task(id: serverID) {
            guard let serverID, editing == nil, navidrome == nil else { return }
            if let stored = store.library.playlist(id: serverID),
               let rename = NavidromePlaylistRename.find(stored, in: store.sourcesStore) {
                navidrome = rename
                name = rename.original
                return
            }
            do {
                guard let target = SongloftPlaylistTarget.find(serverID, in: store.sourcesStore) else {
                    throw ServerPlaylistAppendError.readOnly
                }
                let loaded = try await store.loadSongloftEdit(target)
                remote = target
                editing = loaded
                name = loaded.playlist.name
                audiobook = loaded.playlist.isAudiobook
            } catch { failure = SourceErrorPresentation.userFacingDescription(error) }
        }
    }

    private func save() {
        guard canSave else { return }
        if serverID != nil {
            saving = true
            failure = nil
            Task {
                defer { saving = false }
                do {
                    if let navidrome {
                        try await store.renameNavidromePlaylist(navidrome, to: trimmedName)
                    } else if let remote, let editing {
                        try await store.saveSongloftEdit(remote, editing: editing, name: trimmedName, audiobook: audiobook)
                    }
                    dismiss()
                } catch { failure = SourceErrorPresentation.userFacingDescription(error) }
            }
            return
        }
        switch mode {
        case .create:
            store.createPlaylist(named: trimmedName)
        case .rename(let playlist):
            if trimmedName != playlist.name {
                store.renamePlaylist(id: playlist.id, to: trimmedName)
            }
        }
        dismiss()
    }
}

/// tvOS consumes the same deterministic PrimuseKit plan as the phone and Mac,
/// but resolves each entry with its target-specific cache/client loader.
struct TVPlaylistArtworkView: View {
    @Environment(TVStore.self) private var store
    let playlist: TVPlaylist
    let size: CGFloat
    let height: CGFloat
    /// 解码的最大边长（像素）。铺满半屏的背景会被羽化、压暗，用不着按原尺寸的两倍去解。
    var pixelLimit: Int? = nil

    @State private var image: UIImage?
    @State private var reloadRevision = 0

    private var overrideResolution: LibraryArtworkOverrideResolution {
        store.library.artworkPresentation(
            for: LibraryArtworkOwner(kind: .playlist, id: playlist.id)
        ).resolution
    }

    private var overrideIdentity: String {
        switch overrideResolution {
        case .automatic: return "automatic"
        case .selectedSong(let songID): return "song:\(songID)"
        case .uploaded(let contentID): return "upload:\(contentID)"
        }
    }

    private var cacheIdentity: String {
        "\(playlist.artworkSignature)#\(overrideIdentity)#\(store.library.artworkOverrideRevision)#v\(TVDecodedArtworkCache.shared.playlistVersionTag())"
    }

    private var loadIdentity: String {
        "\(cacheIdentity)#\(reloadRevision)"
    }

    var body: some View {
        let maxPixelSize = min(pixelLimit ?? .max, max(320, Int((max(size, height) * 2).rounded(.up))))
        let cacheKey = "playlist:\(cacheIdentity)@\(maxPixelSize)"
        let displayed = image ?? TVDecodedArtworkCache.shared.image(forKey: cacheKey)
        ZStack {
            TVMusicPlaceholder(
                tint: TVColor.brand,
                tint2: .black,
                kind: .playlist,
                size: size,
                height: height
            )
            if let displayed {
                Image(uiImage: displayed)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: height)
                    .clipped()
            }
        }
        .frame(width: size, height: height)
        .task(id: loadIdentity) {
            let identity = loadIdentity
            let targetKey = "playlist:\(cacheIdentity)@\(maxPixelSize)"
            if let cached = TVDecodedArtworkCache.shared.image(forKey: targetKey) {
                image = cached
                return
            }
            image = nil
            switch overrideResolution {
            case .uploaded(let contentID):
                if let data = await MetadataAssetStore.tvCustomArtworkData(contentID: contentID),
                   let customImage = await Self.decodeImage(data, maxPixelSize: maxPixelSize) {
                    guard !Task.isCancelled, loadIdentity == identity else { return }
                    TVDecodedArtworkCache.shared.store(customImage, forKey: targetKey)
                    image = customImage
                    return
                }
            case .selectedSong(let songID):
                if let song = store.library.song(id: songID) {
                    if let data = await store.songArtworkData(
                        songID: song.id,
                        coverRef: song.coverArtFileName,
                        maximumPixels: maxPixelSize
                    ), let selectedImage = await Self.decodeImage(data, maxPixelSize: maxPixelSize) {
                        guard !Task.isCancelled, loadIdentity == identity else { return }
                        TVDecodedArtworkCache.shared.store(selectedImage, forKey: targetKey)
                        image = selectedImage
                        return
                    }
                }
            case .automatic:
                break
            }
            let corePlan = PlaylistArtworkResolutionPlan(
                signature: playlist.artworkSignature,
                candidates: playlist.artworkCandidates.map {
                    PlaylistArtworkCandidate(
                        kind: $0.kind,
                        id: $0.id,
                        songID: $0.songID,
                        artworkReference: $0.coverRef
                    )
                }
            )
            let dedicatedSourceID = playlist.artworkCandidates.first { $0.kind == .dedicated }?.sourceID
            let resolved: PlaylistArtworkResolution<UIImage>? = await PlaylistArtworkResolver
                .resolve(plan: corePlan) { candidate -> UIImage? in
                guard let songID = candidate.songID else { return nil }
                guard let data = await store.songArtworkData(
                    songID: songID,
                    coverRef: candidate.artworkReference,
                    sourceID: candidate.kind == .dedicated ? dedicatedSourceID : nil,
                    maximumPixels: maxPixelSize
                ) else { return nil }
                return await Self.decodeImage(data, maxPixelSize: maxPixelSize)
            }
            guard !Task.isCancelled, loadIdentity == identity else { return }
            if let value = resolved?.value {
                TVDecodedArtworkCache.shared.store(value, forKey: targetKey)
            }
            image = resolved?.value
            if image == nil {
                try? await Task.sleep(
                    nanoseconds: UInt64(TVArtworkLoader.negativeCacheTTL * 1_000_000_000)
                )
                guard !Task.isCancelled, loadIdentity == identity, image == nil else { return }
                reloadRevision &+= 1
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidCache)) { note in
            guard notificationAffectsPlaylist(note) else { return }
            reloadRevision &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidInvalidate)) { note in
            guard notificationAffectsPlaylist(note) else { return }
            reloadRevision &+= 1
        }
    }

    private func notificationAffectsPlaylist(_ note: Notification) -> Bool {
        if note.userInfo?["all"] as? Bool == true { return true }
        if let batch = ArtworkInvalidationBatch.from(note) {
            let overrideToken: String? = switch overrideResolution {
            case .automatic: nil
            case .selectedSong(let songID): songID
            case .uploaded(let contentID): contentID
            }
            return playlist.artworkCandidates.contains { candidate in
                batch.songIDs.contains(candidate.songID)
                    || candidate.coverRef.map(batch.references.contains) == true
            } || overrideToken.map(batch.contains) == true
        }
        let songIDs = Set(playlist.artworkCandidates.map(\.songID))
        if let songID = note.object as? String, songIDs.contains(songID) { return true }
        if let songID = note.userInfo?["songID"] as? String, songIDs.contains(songID) {
            return true
        }
        if let changed = note.userInfo?["songIDs"] as? [String],
           changed.contains(where: songIDs.contains) {
            return true
        }
        let references = Set(playlist.artworkCandidates.compactMap(\.coverRef))
        if let tokens = note.userInfo?["tokens"] as? [String],
           tokens.contains(where: { references.contains($0) || overrideIdentity.contains($0) }) {
            return true
        }
        return false
    }

    private static func decodeImage(_ data: Data, maxPixelSize: Int) async -> UIImage? {
        await Task.detached(priority: .utility) {
            guard let source = CGImageSourceCreateWithData(
                data as CFData,
                [kCGImageSourceShouldCache: false] as CFDictionary
            ), let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ] as CFDictionary) else {
                return UIImage(data: data)
            }
            return UIImage(cgImage: cgImage)
        }.value
    }
}
#endif

private struct TVPlaylistDescriptionView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let playlist: TVPlaylist
    @State private var text = ""
    @State private var saving = false
    @State private var errorMessage: String?

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 24) {
                Text(playlist.name).tvFont(.sectionTitle)
                ScrollView {
                    Text(verbatim: text).tvFont(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 300)
                if store.canEditPlaylistDescription(playlist) {
                    TVTextFieldBox {
                        TextField(String(localized: "library_insight_editor_summary"), text: $text)
                    }
                }
                if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
                HStack(spacing: 18) {
                    if store.canEditPlaylistDescription(playlist) {
                        TVPillButton(title: String(localized: "save"), systemImage: "checkmark", style: .solid) {
                            saving = true
                            errorMessage = nil
                            Task {
                                do {
                                    try await store.savePlaylistDescription(text, playlist: playlist)
                                    dismiss()
                                } catch { errorMessage = SourceErrorPresentation.userFacingDescription(error) }
                                saving = false
                            }
                        }.disabled(saving)
                    }
                    TVPillButton(title: String(localized: "cancel"), systemImage: "xmark") { dismiss() }
                        .disabled(saving)
                }
            }.padding(40).frame(width: 1000).tvPanel(radius: 22)
        }
        .onAppear { text = store.library.playlist(id: playlist.id)?.descriptionText ?? "" }
        // crash-pattern: allow swallowed-exit-command 正在保存时有意不让退出，存完就能退
        .onExitCommand { if !saving { dismiss() } }
    }
}
