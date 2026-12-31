import PrimuseKit
import SwiftUI

/// 环境音页(资料库的「环境音」分类、首页的「环境音」胶囊、iPad / Mac 侧栏)。
///
/// 白噪音、雨声、海浪这类声音不是「一首歌」,所以不排成歌曲列表:按专辑或目录分组,每段声音一张
/// 「声音卡」,点一下就循环着放。顶上一行快捷定时,选了就带着定时开播。
struct AmbientSoundsView: View {
    var body: some View {
        ScrollView {
            #if os(macOS)
            Text("listening_space_ambient")
                .font(.system(size: 32, weight: .bold))
                .tracking(-0.5)
                .foregroundStyle(PMColor.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, PMSpace.xxxl)
                .padding(.top, 28)
                .padding(.bottom, 16)
            AmbientSoundBoard()
                .padding(.horizontal, PMSpace.xxxl)
                .padding(.bottom, 32)
            #else
            AmbientSoundBoard()
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            #endif
        }
        #if os(macOS)
        .background(PMColor.bg.ignoresSafeArea())
        #endif
        #if os(iOS)
        .navigationTitle("listening_space_ambient")
        .navigationBarTitleDisplayMode(.inline)
        .minimalPageHeader {
            HStack(spacing: 4) {
                MinimalPageTitle("listening_space_ambient")
                Spacer(minLength: 8)
            }
        }
        #endif
    }
}

/// 环境音页的内容。首页筛到「环境音」时也直接摆它。
struct AmbientSoundBoard: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @AppStorage(AmbientQuickTimerRow.storageKey) private var quickTimerMinutes = 0
    @State private var playlistSong: Song?
    @State private var catalogSongs: [Song]? // crash-pattern: allow library-array-property bounded visible ambient sounds loaded from catalog
    /// 超过物化上限、页面上没列出的段数(规则可能一下归进很多首)。
    @State private var unlistedCount = 0
    @State private var showsRules = false
    @State private var showsMixer = false
    @State private var isSelecting = false
    @State private var selectedSongIDs: Set<String> = [] // crash-pattern: allow song-id-collection-property bounded selected visible ambient sound IDs on AmbientSoundBoard

    private var catalogKey: AmbientCatalogKey {
        let revisions = library.catalogHost?.revisions
        return AmbientCatalogKey(readable: revisions?.isReadable == true, revision: revisions?.songs ?? 0)
    }

    var body: some View {
        let loaded = catalogSongs
        let songs = loaded ?? []
        let groups = AmbientSoundGrouping.groups(for: songs)
        let songsByID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let mixIsActive = hasActiveMix
        VStack(alignment: .leading, spacing: 22) {
            if MusicSessionMemoryStore.shared.memory != nil {
                AmbientBackToMusicButton()
            }
            if !songs.isEmpty {
                AmbientQuickTimerRow()
            }
            #if os(iOS)
            // 混音放着(或暂停着)时,声音列表空了也留着那张卡,随时能回到混音器或停掉。
            if !songs.isEmpty || mixIsActive {
                AmbientSoundMixShelf(
                    mixer: AmbientSoundMixer.shared,
                    openMixer: { showsMixer = true },
                    playSavedMix: playSavedMix
                )
            }
            #endif
            if isSelecting, !songs.isEmpty {
                selectionToolbar(songs: songs, songsByID: songsByID)
            } else if groups.count == 1, let onlyGroup = groups.first, onlyGroup.title == nil, songs.count > 1 {
                looseGroupActionsRow(group: onlyGroup, songsByID: songsByID)
            }
            if !groups.isEmpty {
                AmbientSoundGrid(groups: groups) { group in
                    groupHeader(
                        group,
                        isFirstGroup: group.id == groups.first?.id,
                        totalVisibleCount: songs.count,
                        songsByID: songsByID
                    )
                } card: { group, songID in
                    if let song = songsByID[songID] {
                        card(song) { group.songIDs.compactMap { songsByID[$0] } }
                    }
                }
            }
            if !songs.isEmpty {
                footer
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay {
            if loaded == nil, !mixIsActive {
                ProgressView()
                    .padding(.top, 40)
            } else if songs.isEmpty, !mixIsActive {
                ContentUnavailableView {
                    Label("listening_space_ambient", systemImage: ListeningSpace.ambient.systemImage)
                } description: {
                    Text("ambient_empty_hint")
                } actions: {
                    Button("ambient_rules_open_link") { showsRules = true }
                }
                .padding(.top, 40)
            }
        }
        .sheet(item: $playlistSong) { song in
            AddToPlaylistSheet(song: song)
        }
        .sheet(isPresented: $showsRules) {
            AmbientSoundRulesEditorView()
        }
        #if os(iOS)
        .sheet(isPresented: $showsMixer) {
            AmbientSoundMixerView(mixer: AmbientSoundMixer.shared, songs: songs, onMixStarted: startQuickTimerForMix)
        }
        #endif
        .task(id: catalogKey) { await loadCatalogSongs(catalogKey) }
    }

    /// 混音器里有一份混音(放着或暂停着)。只有 iPhone / iPad 有混音器。
    private var hasActiveMix: Bool {
        #if os(iOS)
        return !AmbientSoundMixer.shared.channels.isEmpty
        #else
        return false
        #endif
    }

    #if os(iOS)
    /// 放一份存下的混音,和点声音卡开播一样带上快捷定时。
    private func playSavedMix(_ mix: AmbientSoundMix) {
        AmbientSavedMixPlayback.play(
            mix,
            mixer: AmbientSoundMixer.shared,
            library: library,
            player: player,
            timerMinutes: quickTimerMinutes > 0 ? quickTimerMinutes : nil
        )
    }

    /// 在混音器里从一段都没有到出声:带上快捷定时。
    private func startQuickTimerForMix() {
        if quickTimerMinutes > 0 {
            player.scheduleSleep(minutes: quickTimerMinutes)
        }
    }
    #endif

    /// 页尾:没列出的段数(可以搜到),和一行去「自动归为环境音」规则的小字链接。
    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if unlistedCount > 0 {
                Text(String(format: String(localized: "ambient_more_not_listed_format"), unlistedCount))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Button {
                showsRules = true
            } label: {
                Label("ambient_rules_title", systemImage: "line.3.horizontal.decrease.circle")
                    .font(.footnote)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
    }

    /// 环境音从目录取(按类别的行号列表,再按行号分批物化,不截断)。读失败或目录不可读时退回内存模型。
    private func loadCatalogSongs(_ key: AmbientCatalogKey) async {
        guard key.readable, let reader = library.catalogHost?.reader else {
            catalogSongs = nil
            return
        }
        if catalogSongs != nil {
            // 目录连续在变(扫描)时不必每次都重取。
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
        }
        do {
            let page = try await Self.catalogAmbientPage(reader)
            guard !Task.isCancelled else { return }
            catalogSongs = page.songs
            unlistedCount = max(0, page.total - page.songs.count)
            let visibleIDs = Set(page.songs.map(\.id))
            selectedSongIDs.formIntersection(visibleIDs)
            if page.songs.isEmpty {
                isSelecting = false
            }
        } catch {
            plog("📚 catalog ambient songs failed: \(error)")
            guard !Task.isCancelled else { return }
            catalogSongs = nil
        }
    }

    /// 可见的环境音,库内顺序(同 `ambientSongs`):按类别的行号列表取前 `maxMaterializedRows` 段物化;
    /// `total` 是全部的段数。规则可能一下归进很多首,页面不整库物化,多出来的在页尾写明、可以搜到。
    static func catalogAmbientPage(_ reader: LibraryCatalogReader) async throws -> (songs: [Song], total: Int) {
        try await reader.read { catalog -> (songs: [Song], total: Int) in
            let rowids = try catalog.rowList(LibrarySongScope(kinds: [.ambient])).rowids
            return (try catalog.songs(rowids: rowids.prefix(LibraryScale.maxMaterializedRows)), rowids.count)
        }
    }

    static func catalogAmbientSongs(_ reader: LibraryCatalogReader) async throws -> [Song] {
        try await catalogAmbientPage(reader).songs
    }

    // MARK: 分组与批量归类

    private func groupHeader(
        _ group: AmbientSoundGroup,
        isFirstGroup: Bool,
        totalVisibleCount: Int,
        songsByID: [String: Song]
    ) -> some View {
        let title = group.title ?? String(localized: "ambient_loose_group")
        let allGroupSelected = !group.songIDs.isEmpty && group.songIDs.allSatisfy { selectedSongIDs.contains($0) }
        return HStack(spacing: 10) {
            Text(verbatim: title)
                .font(.title3.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: 8)
            if isSelecting {
                Button(allGroupSelected ? "batch_deselect_all" : "batch_select_all") {
                    toggleGroupSelection(group)
                }
                .font(.subheadline.weight(.medium))
                .buttonStyle(.plain)
                .foregroundStyle(ListeningSpace.ambient.tint)
            } else {
                if isFirstGroup, totalVisibleCount > 1 {
                    selectModeButton
                }
                groupMoveMenu(for: group, songsByID: songsByID)
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            if !isSelecting {
                ListeningKindMoveButtons(current: .ambient) { kind in
                    moveGroup(group, songsByID: songsByID, to: kind)
                }
            }
        }
    }

    private func looseGroupActionsRow(group: AmbientSoundGroup, songsByID: [String: Song]) -> some View {
        HStack(spacing: 12) {
            Spacer(minLength: 0)
            selectModeButton
            groupMoveMenu(for: group, songsByID: songsByID)
        }
    }

    private var selectModeButton: some View {
        Button {
            selectedSongIDs.removeAll()
            isSelecting = true
        } label: {
            Label("batch_select", systemImage: "checkmark.circle")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("ambient.select")
    }

    private func groupMoveMenu(for group: AmbientSoundGroup, songsByID: [String: Song]) -> some View {
        Menu {
            ListeningKindMoveButtons(current: .ambient) { kind in
                moveGroup(group, songsByID: songsByID, to: kind)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel(Text("carplay_content_type"))
        .accessibilityIdentifier("ambient.groupMenu.\(group.id)")
    }

    private func selectionToolbar(songs: [Song], songsByID: [String: Song]) -> some View {
        let tint = ListeningSpace.ambient.tint
        let allSelected = !songs.isEmpty && songs.allSatisfy { selectedSongIDs.contains($0.id) }
        let selectedCount = selectedSongIDs.count
        return HStack(spacing: 12) {
            Text(verbatim: String(format: String(localized: "ambient_selected_count_format"), Int64(selectedCount)))
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Button(allSelected ? "batch_deselect_all" : "batch_select_all") {
                if allSelected {
                    selectedSongIDs.removeAll()
                } else {
                    selectedSongIDs = Set(songs.map(\.id))
                }
            }
            .font(.subheadline.weight(.medium))
            .buttonStyle(.plain)
            .foregroundStyle(tint)
            Spacer(minLength: 4)
            Menu {
                ListeningKindMoveButtons(current: .ambient) { kind in
                    moveSelected(songsByID: songsByID, to: kind)
                }
            } label: {
                Label("carplay_content_type", systemImage: "arrow.turn.up.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(selectedCount > 0 ? Color.white : .secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        Capsule().fill(selectedCount > 0 ? AnyShapeStyle(tint) : AnyShapeStyle(Color.secondary.opacity(0.16)))
                    )
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .disabled(selectedCount == 0)
            .accessibilityIdentifier("ambient.batchMove")
            Button("done") {
                exitSelection()
            }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .accessibilityIdentifier("ambient.selectionDone")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func exitSelection() {
        isSelecting = false
        selectedSongIDs.removeAll()
    }

    private func toggleSelection(_ songID: String) {
        if selectedSongIDs.contains(songID) {
            selectedSongIDs.remove(songID)
        } else {
            selectedSongIDs.insert(songID)
        }
    }

    private func toggleGroupSelection(_ group: AmbientSoundGroup) {
        let allSelected = !group.songIDs.isEmpty && group.songIDs.allSatisfy { selectedSongIDs.contains($0) }
        if allSelected {
            selectedSongIDs.subtract(group.songIDs)
        } else {
            selectedSongIDs.formUnion(group.songIDs)
        }
    }

    private func moveSelected(songsByID: [String: Song], to kind: ListeningContentKind) {
        let chosen = selectedSongIDs.compactMap { songsByID[$0] }
        guard !chosen.isEmpty else { return }
        SpokenWordStore.shared.move(chosen, to: kind)
        exitSelection()
        library.refreshContentClassification()
    }

    private func moveGroup(_ group: AmbientSoundGroup, songsByID: [String: Song], to kind: ListeningContentKind) {
        if unlistedCount > 0, let reader = library.catalogHost?.reader {
            let groupID = group.id
            Task {
                await Self.moveAllCatalogAmbientSongs(inGroup: groupID, using: reader, to: kind)
                library.refreshContentClassification()
            }
            return
        }
        let groupSongs = group.songIDs.compactMap { songsByID[$0] }
        guard !groupSongs.isEmpty else { return }
        SpokenWordStore.shared.move(groupSongs, to: kind)
        library.refreshContentClassification()
    }

    private static func moveAllCatalogAmbientSongs(
        inGroup groupID: String,
        using reader: LibraryCatalogReader,
        to kind: ListeningContentKind
    ) async {
        guard let rowids = try? await reader.read({ try $0.rowList(LibrarySongScope(kinds: [.ambient])).rowids }),
              !rowids.isEmpty else { return }
        let batchSize = 512
        var start = 0
        while start < rowids.count {
            let end = min(start + batchSize, rowids.count)
            let slice = Array(rowids[start..<end])
            start = end
            guard let matched = try? await reader.read({ catalog in
                try catalog.songs(rowids: slice).filter { AmbientSoundGrouping.groupID(for: $0) == groupID }
            }), !matched.isEmpty else { continue }
            SpokenWordStore.shared.move(matched, to: kind)
        }
    }

    // MARK: 声音卡

    private func card(_ song: Song, queue: @escaping () -> [Song]) -> some View {
        let isCurrent = player.currentSong?.id == song.id
        let isSelected = selectedSongIDs.contains(song.id)
        return Button {
            if isSelecting {
                toggleSelection(song.id)
            } else if isCurrent {
                player.togglePlayPause()
            } else {
                AmbientSoundPlayback.play(
                    song,
                    among: queue(),
                    player: player,
                    timerMinutes: quickTimerMinutes > 0 ? quickTimerMinutes : nil
                )
            }
        } label: {
            AmbientSoundCard(
                song: song,
                isCurrent: isCurrent,
                isPlaying: isCurrent && player.isPlaying,
                isSelecting: isSelecting,
                isSelected: isSelected
            )
        }
        .buttonStyle(.plain)
        .loadsOfflineAudioSnapshot(for: song)
        .contextMenu {
            if !isSelecting {
                Button {
                    if isCurrent {
                        player.togglePlayPause()
                    } else {
                        AmbientSoundPlayback.play(song, among: queue(), player: player, timerMinutes: nil)
                    }
                } label: {
                    if isCurrent && player.isPlaying {
                        Label("pause", systemImage: "pause.fill")
                    } else {
                        Label("play", systemImage: "play.fill")
                    }
                }
                Button {
                    playlistSong = song
                } label: {
                    Label("add_to_playlist", systemImage: "text.badge.plus")
                }
                Section {
                    ListeningKindMoveButtons(current: .ambient) { kind in
                        SpokenWordStore.shared.move([song], to: kind)
                        library.refreshContentClassification()
                    }
                }
                SongOfflineMenuSection(song: song)
            }
        }
    }
}

/// 各组共用一个懒加载网格。每组单独估高时，切换播放高亮后继续下滑会把滚动位置拉回上一组。
struct AmbientSoundGrid<Header: View, Card: View>: View {
    let groups: [AmbientSoundGroup]
    @ViewBuilder let header: (AmbientSoundGroup) -> Header
    @ViewBuilder let card: (AmbientSoundGroup, String) -> Card

    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 230), spacing: 14)]

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
            ForEach(groups) { group in
                Section {
                    ForEach(group.songIDs, id: \.self) { songID in
                        card(group, songID)
                    }
                } header: {
                    if groups.count > 1 || group.title != nil {
                        header(group)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, group.id == groups.first?.id ? 0 : 8)
                            .padding(.bottom, -4)
                    }
                }
            }
        }
    }
}

/// 环境音页、Mac 播放页上那一行快捷定时:15 / 30 / 60 分钟、不限时。选了之后点卡开播时带着这个定时;
/// 正放着环境音时马上照它重新定时。放环境音时的睡眠定时面板顶上也是这一行,几处读写同一份选择。
struct AmbientQuickTimerRow: View {
    /// 选的是几分钟;0 是不限时。只存在本机。
    nonisolated static let storageKey = "primuse.ambient.quickTimerMinutes"

    /// 选过一颗之后(定时面板借它切回倒数的样子、Mac 的弹出面板借它收起)。
    var onChoose: (() -> Void)? = nil

    @Environment(AudioPlayerService.self) private var player
    @AppStorage(AmbientQuickTimerRow.storageKey) private var quickTimerMinutes = 0

    var body: some View {
        let highlighted = highlightedMinutes
        // 四颗一样宽、铺满一行:窄屏上也不必横着滑才看得到「不限时」,字长的语言自己缩一点。
        HStack(spacing: 8) {
            Image(systemName: "moon.zzz")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            ForEach(AmbientSoundPlaybackPolicy.quickTimerMinutes, id: \.self) { minutes in
                chip(minutes, isSelected: highlighted == (minutes ?? AmbientQuickTimerSelection.unlimitedMinutes))
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("sleep_timer"))
    }

    /// 亮哪一颗:记下的选择;正放环境音、倒数的又不是这一档时哪颗都不亮。
    private var highlightedMinutes: Int? {
        var runningLength: TimeInterval?
        if isAmbientCurrent,
           let end = player.sleepTimerEndDate,
           let start = player.sleepTimerStartDate {
            runningLength = end.timeIntervalSince(start)
        }
        return AmbientQuickTimerSelection.highlightedMinutes(
            storedMinutes: quickTimerMinutes,
            runningTimerLength: runningLength
        )
    }

    /// 现在听的是环境音:播放器当前这一段是环境音,或者混音正在放(只有 iPhone / iPad 有混音)。
    /// 混音跟着播放器的睡眠定时走,所以选一档也是马上照它定时。
    private var isAmbientCurrent: Bool {
        if player.currentItemIsAmbient { return true }
        #if os(iOS)
        return AmbientSoundMixer.shared.isPlaying
        #else
        return false
        #endif
    }

    private func chip(_ minutes: Int?, isSelected: Bool) -> some View {
        let value = minutes ?? AmbientQuickTimerSelection.unlimitedMinutes
        let title = minutes.map { String(format: String(localized: "minutes_value_format"), $0) }
            ?? String(localized: "ambient_timer_unlimited")
        let tint = ListeningSpace.ambient.tint
        return Button {
            quickTimerMinutes = value
            if isAmbientCurrent {
                if let minutes {
                    player.scheduleSleep(minutes: minutes)
                } else if player.isSleepTimerActive {
                    player.cancelSleep()
                }
            }
            onChoose?()
        } label: {
            Text(verbatim: title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .foregroundStyle(isSelected ? Color.white : tint)
                .padding(.horizontal, 8)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity)
                .background(
                    Capsule().fill(isSelected ? AnyShapeStyle(tint) : AnyShapeStyle(tint.opacity(0.14)))
                )
                .contentShape(Capsule())
                .animation(PMMotion.selection.animation, value: isSelected)
        }
        .buttonStyle(.pmPressable)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// 一段环境音的卡片:封面做底,压上环境音的颜色和声音名。正在放的那张一圈柔光在呼吸。
struct AmbientSoundCard: View {
    let song: Song
    let isCurrent: Bool
    let isPlaying: Bool
    var isSelecting = false
    var isSelected = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let cornerRadius: CGFloat = 22

    var body: some View {
        let tint = ListeningSpace.ambient.tint
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .background {
                // 没有封面的声音画自己的图案(雨、海浪、风扇…各有图标和颜色),有封面时封面盖在上面。
                AmbientSoundArtwork(song: song)
            }
            .overlay {
                CachedArtworkView(
                    coverRef: song.coverArtFileName,
                    songID: song.id,
                    size: 240,
                    cornerRadius: 0,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat,
                    showsPlaceholder: false,
                    fillsProposedSize: true
                )
            }
            .overlay {
                // 只压暗下半截托住字,不给封面整块染色。
                LinearGradient(stops: [
                    .init(color: .black.opacity(0), location: 0.42),
                    .init(color: .black.opacity(0.2), location: 0.66),
                    .init(color: .black.opacity(0.58), location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
            .overlay(alignment: .bottomLeading) {
                Text(song.title)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .shadow(color: .black.opacity(0.3), radius: 4, y: 1)
                    .padding(12)
            }
            .overlay(alignment: .topTrailing) {
                if isSelecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3.weight(.semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(
                            isSelected ? Color.white : Color.white.opacity(0.92),
                            isSelected ? tint : Color.black.opacity(0.32)
                        )
                        .padding(10)
                        .accessibilityHidden(true)
                } else if isCurrent {
                    // 整张卡点了就是播放 / 暂停,画点下去的动作;在不在响看外面那一圈。
                    Image(systemName: PlaybackGlyph.button(isPlaying: isPlaying))
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(7)
                        .background(.black.opacity(0.28), in: Circle())
                        .padding(10)
                        .accessibilityHidden(true)
                }
            }
            .clipShape(shape)
            .overlay {
                if isSelecting, isSelected {
                    shape
                        .strokeBorder(tint, lineWidth: 2.5)
                        .allowsHitTesting(false)
                } else if isCurrent {
                    AmbientBreathingOutline(
                        shape: shape,
                        tint: tint,
                        isAnimating: isPlaying && !reduceMotion
                    )
                }
            }
            .contentShape(shape)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: song.title))
            .accessibilityValue(accessibilityState)
            .accessibilityAddTraits(isSelecting && isSelected ? [.isButton, .isSelected] : [.isButton])
    }
}

extension AmbientSoundCard {
    private var accessibilityState: Text {
        guard isCurrent else { return Text(verbatim: "") }
        return isPlaying ? Text("now_playing") : Text("ambient_mixer_paused")
    }
}

/// 正在放的那张卡外面那一圈:放着时慢慢一明一暗,像呼吸;暂停或减少动态效果时停在中间那一档。
private struct AmbientBreathingOutline<S: InsettableShape>: View {
    let shape: S
    let tint: Color
    let isAnimating: Bool

    var body: some View {
        if isAnimating {
            outline(phase: 0.5)
                .phaseAnimator([0.0, 1.0]) { content, phase in
                    content
                        .opacity(0.45 + phase * 0.55)
                        .scaleEffect(1 + phase * 0.012)
                } animation: { _ in
                    .easeInOut(duration: 2.8)
                }
        } else {
            outline(phase: 0.5).opacity(0.7)
        }
    }

    private func outline(phase: Double) -> some View {
        shape
            .strokeBorder(tint, lineWidth: 2.5)
            .shadow(color: tint.opacity(0.55), radius: 10)
            .allowsHitTesting(false)
    }
}

/// 「回到音乐」:离开音乐来听环境音时记下的那份音乐队列,点一下从停下的地方接着放。
struct AmbientBackToMusicButton: View {
    @Environment(AudioPlayerService.self) private var player
    /// nil 时用音乐的颜色(主题色)。
    var tint: Color? = nil

    var body: some View {
        let color = tint ?? ListeningSpace.music.tint
        if let memory = MusicSessionMemoryStore.shared.memory {
            Button {
                Task { await player.resumeMusicSession() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "music.note")
                        .font(.subheadline.weight(.semibold))
                    VStack(alignment: .leading, spacing: 1) {
                        Text("ambient_back_to_music")
                            .font(.subheadline.weight(.semibold))
                        Text(verbatim: memory.title)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "play.fill")
                        .font(.caption.weight(.bold))
                }
                .foregroundStyle(color)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("ambient.backToMusic")
        }
    }
}

/// 放一段环境音:同一组的几段一起进队列(锁屏、车机上能换着听),从点的这一段开始。
/// 单曲循环、不随机由 `ListeningPlayModeLedger` 在装队列时设好,音乐的设置挂起、回到音乐时还回去。
@MainActor
enum AmbientSoundPlayback {
    static func play(_ song: Song, among queue: [Song], player: AudioPlayerService, timerMinutes: Int?) {
        let songs = queue.contains(where: { $0.id == song.id }) ? queue : [song]
        let index = songs.firstIndex(where: { $0.id == song.id }) ?? 0
        Task {
            await player.play(queue: songs, startingAt: index, startsAtChosenSong: true)
            if let timerMinutes, timerMinutes > 0 {
                player.scheduleSleep(minutes: timerMinutes)
            }
        }
    }
}

/// 一段声音没有封面时的图案:按声音名挑的渐变底(`AmbientSoundMotif`),一角几圈淡淡的涟漪,中间是图标。
/// 声音卡、环境音播放页、搜索结果共用,同一段声音在哪儿都是同一个样子。
struct AmbientSoundArtwork: View {
    let song: Song
    /// 图标占边长的比例。
    var symbolScale: CGFloat = 0.28
    var showsRipples = true

    var body: some View {
        let motif = AmbientSoundMotif.motif(
            title: song.title, album: song.albumTitle, genre: song.genre, seed: song.id
        )
        GeometryReader { geometry in
            let side = min(geometry.size.width, geometry.size.height)
            ZStack {
                LinearGradient(
                    colors: [motif.topColor, motif.bottomColor],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                RadialGradient(
                    colors: [.white.opacity(0.22), .clear],
                    center: UnitPoint(x: 0.3, y: 0.22),
                    startRadius: 0,
                    endRadius: side * 0.7
                )
                if showsRipples {
                    ForEach(0..<3, id: \.self) { ring in
                        Circle()
                            .strokeBorder(.white.opacity(0.14 - Double(ring) * 0.04), lineWidth: max(side * 0.006, 0.75))
                            .frame(width: side * (0.5 + 0.32 * CGFloat(ring)), height: side * (0.5 + 0.32 * CGFloat(ring)))
                            .position(x: geometry.size.width * 0.82, y: geometry.size.height * 0.18)
                    }
                }
                Image(systemName: motif.symbol)
                    .font(.system(size: max(side * symbolScale, 12), weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.white.opacity(0.95))
                    .shadow(color: .black.opacity(0.18), radius: side * 0.04, y: side * 0.015)
                    .position(x: geometry.size.width / 2, y: geometry.size.height * 0.44)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .accessibilityHidden(true)
    }
}

extension AmbientSoundMotif {
    /// 渐变上端的颜色(环境音播放页的光环也用它)。
    var topColor: Color { Self.color(colors.top) }
    var bottomColor: Color { Self.color(colors.bottom) }

    private static func color(_ hex: UInt32) -> Color {
        let rgb = ListeningSpaceTint.components(hex)
        return Color(.sRGB, red: rgb.red, green: rgb.green, blue: rgb.blue, opacity: 1)
    }
}

/// 搜索结果里环境音那一组的一行。
struct AmbientSoundSearchRow: View {
    let song: Song
    let isCurrent: Bool
    var compact = false

    var body: some View {
        let side: CGFloat = compact ? 36 : 44
        HStack(spacing: 12) {
            CachedArtworkView(
                coverRef: song.coverArtFileName,
                songID: song.id,
                size: side,
                cornerRadius: compact ? 6 : 8,
                sourceID: song.sourceID,
                filePath: song.filePath,
                fileFormat: song.fileFormat,
                showsPlaceholder: false
            )
            .frame(width: side, height: side)
            .background {
                AmbientSoundArtwork(song: song, symbolScale: 0.42, showsRipples: false)
                    .clipShape(RoundedRectangle(cornerRadius: compact ? 6 : 8, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(song.title)
                    .font(compact ? .system(size: 13, weight: .medium) : .subheadline)
                    .foregroundStyle(isCurrent ? ListeningSpace.ambient.tint : .primary)
                    .lineLimit(1)
                Text(verbatim: subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: ListeningSpace.ambient.systemImage)
                .font(.caption)
                .foregroundStyle(ListeningSpace.ambient.tint)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
    }

    private var subtitle: String {
        if let album = song.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !album.isEmpty { return album }
        return String(localized: "listening_space_ambient")
    }
}

extension ListeningSpaceSearchPolicy.AmbientCandidate {
    init(song: Song) {
        let folder = song.filePath.split(separator: "/").dropLast().last.map(String.init)
        self.init(
            id: song.id,
            title: song.title,
            album: song.albumTitle,
            artist: song.artistName,
            genre: song.genre,
            folder: folder
        )
    }
}

private struct AmbientCatalogKey: Equatable {
    let readable: Bool
    let revision: UInt64
}
