#if os(macOS)
import SwiftUI
import PrimuseKit

/// 新设计的 macOS 侧栏 — 不再用 SwiftUI `List`,改成纯 ScrollView + VStack,
/// 这样能精确控制行高 (24pt)、分组 header 字号 (10.5pt uppercase)、
/// 当前项的 accent 着色与圆角背景, 跟设计稿的 sidebar 节奏完全一致。
/// 侧栏只放「去哪儿」: 首页、资料库、歌单、音乐源。搜索在标题栏正中; 收藏、智能推荐、
/// 听歌统计、工具在标题栏右侧 —— 它们是临时看一眼或用完就关的, 不占导航。
struct MacSidebar: View {
    /// 当前高亮哪一行由各行自己读(`MacSidebarRow`), 侧栏的 body 不读它。
    let routeSwitch: MacRouteSwitch
    let onSelectRoute: (MacRoute) -> Void
    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(AppleMusicService.self) private var appleMusic
    @Environment(RadioStationsStore.self) private var radioStationsStore
    @Environment(MusicScraperService.self) private var scraperService
    @Environment(\.pmAppearance) private var mode
    /// 「艺术家」行的数字跟着艺术家页的列法。
    @AppStorage(ArtistBrowseMode.storageKey)
    private var artistBrowseModeRaw = ArtistBrowseMode.allArtists.rawValue
    @AppStorage(AlbumArtistReleaseFilter.storageKey)
    private var hidesSingleOnlyAlbumArtists = false

    /// 上一次显示的数:歌曲模型放掉、目录这会儿又答不出时沿用,不显示成 0。
    @State private var shownCounts = MacSidebarCounts()

    /// 侧栏的数:目录可读时从目录读(与资料库入口同一份,见 `LibraryHubCatalogCountsModel`),否则歌曲模型
    /// 在内存里时数内存模型;都答不出的那几项沿用上一次显示的(`MacSidebarCounts`)。
    private var counts: MacSidebarCounts {
        MacSidebarCounts.current(
            library: library,
            artistMode: .resolved(artistBrowseModeRaw),
            hidesSingleOnlyAlbumArtists: hidesSingleOnlyAlbumArtists,
            sourceIDs: sourcesStore.sources.prefix(6).map(\.id)
        ).filling(from: shownCounts)
    }
    @AppStorage(LibraryDisplayConfiguration.sectionOrderKey)
    private var librarySectionOrderRawValue = ""
    @AppStorage(LibraryDisplayConfiguration.hiddenSectionsKey)
    private var hiddenLibrarySectionsRawValue = ""
    @AppStorage(PlaylistListOrder.storageKey)
    private var playlistListOrderRawValue = PlaylistListOrder.custom.rawValue
    @AppStorage(DislikedSongsPlaylistPolicy.showsInPlaylistListKey)
    private var showsDislikedPlaylist = DislikedSongsPlaylistPolicy.showsInPlaylistListByDefault
    @State private var copyToServerPlaylist: Playlist?
    /// 右键「重命名」的那一个歌单。
    @State private var renamingPlaylist: Playlist?
    @State private var pendingRemoval: PlaylistRemovalRequest?

    private var visibleLibrarySections: [LibrarySection] {
        LibraryDisplayConfiguration.visibleSections(
            orderRawValue: librarySectionOrderRawValue,
            hiddenRawValue: hiddenLibrarySectionsRawValue
        )
        // 环境音只在真有环境音时占一行。
        .filter { $0 != .ambient || library.hasAmbientContent }
        // MV 也是。
        .filter { $0 != .musicVideos || library.hasMusicVideoContent }
    }

    /// 「资料库」分组里的行: 照设置 › 外观里排好的顺序与显隐, 设置页那张列表就是这一组的样子。
    /// 歌单是下面单独的分区, 收藏、智能推荐、听歌统计在标题栏, 都不在这一组里。
    private var sidebarLibrarySections: [LibrarySection] {
        visibleLibrarySections.filter(MacSidebarLibraryLayout.isLibraryGroupRow)
    }

    /// 有声内容按「书」计数: 一部 200 集的评书是一本, 不是 200 条。分组在曲库
    /// 发布时算好一次, 这里不读收听位置, 听书时侧栏也不跟着重算。
    private var spokenWordBookCount: Int {
        catalogShelfCounts?.books ?? library.spokenWordBookCount
    }
    /// 这次启动没装过歌曲模型时,书架的本数从曲库目录数(U8a,`spokenWordCatalogShelfCounts`)。
    @State private var catalogShelfCounts: SpokenWordShelfCounts?
    @Namespace private var selectionNamespace

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                brandHeader
                    .padding(.horizontal, 12)
                    .padding(.bottom, 16)

                homeItem
                librarySection
                if showsPlaylistsSection {
                    playlistsSection
                        .pmFadeTransition()
                }
                // 一个源都没有时不出这一组: 侧栏只列能去的地方, 加源的入口在标题栏右上角
                // (`MacTitleBarAddSourceButton`), 首页、资料库的空状态也指向它。
                if hasSources {
                    sourcesSection
                        .pmFadeTransition()
                }

                Spacer(minLength: 16)
            }
            .padding(.top, 8)
            .padding(.bottom, 16)
            // 只盯「歌单分区可见性」这一个开关 —— 它一变整列都要重新排, 所以
            // 动画挂在这层; 其余分区各自用自己的 id 列表(见下)。
            .pmAnimation(.list, value: showsPlaylistsSection)
            .pmAnimation(.list, value: sidebarLibrarySections)
            .pmAnimation(.list, value: hasSources)
        }
        .onChange(of: counts, initial: true) { _, counts in shownCounts = counts }
        .spokenWordCatalogShelfCounts($catalogShelfCounts)
        .environment(\.macSidebarSelectionNamespace, selectionNamespace)
        .frame(maxHeight: .infinity)
        // 底色接到窗口顶: 播放页开着时标题栏褪透明, 侧栏的封面色从红绿灯那一角就开始。
        .background(MacSidebarBackdrop().macExtendsUnderTitleBar().ignoresSafeArea())
        .sheet(item: $copyToServerPlaylist) { playlist in
            PlaylistCopyToServerSheet(playlistIDs: [playlist.id])
        }
        .playlistRenameAlert($renamingPlaylist)
        .playlistRemovalAlert($pendingRemoval) { removal in
            switch routeSwitch.requested {
            case .playlist(let playlist) where removal.playlistIDs.contains(playlist.id):
                select(.home)
            case .smartPlaylist(let smart) where removal.smartPlaylistIDs.contains(smart.id):
                select(.home)
            default:
                break
            }
        }
    }

    // MARK: - Brand header

    private var brandHeader: some View {
        HStack(spacing: 10) {
            BrandMonogram(slot: .sidebar)

            Text(verbatim: PMAppDisplayName())
                .font(.system(size: 16, weight: .semibold))
                .tracking(-0.3)
                .foregroundStyle(PMColor.text)
            Spacer()
        }
    }

    // MARK: - Home

    private var homeItem: some View {
        VStack(alignment: .leading, spacing: 1) {
            item(route: .home, icon: "house.fill", title: "home_title")
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 8)
    }

    // MARK: - Library section

    private var librarySection: some View {
        let counts = self.counts
        return VStack(alignment: .leading, spacing: 1) {
            sectionHeader("library_title")

            ForEach(sidebarLibrarySections) { section in
                libraryNavigationItems(for: section, counts: counts)
            }
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private func libraryNavigationItems(for section: LibrarySection, counts: MacSidebarCounts) -> some View {
        switch section {
        case .folders, .releaseDate:
            item(route: .section(section), icon: section.icon, title: section.title)
        case .playlists, .favorites, .recommendations, .statistics:
            // 不在这一组 (见 `MacSidebarLibraryLayout.isLibraryGroupRow`)。
            EmptyView()
        case .songs:
            item(
                route: .section(.songs),
                icon: section.icon,
                title: "sidebar_all_songs",
                // 「歌曲」只数音乐, 有声内容按书计在自己那一行。
                trailing: countLabel(counts.music)
            )
        case .radio:
            item(
                route: .section(.radio),
                icon: section.icon,
                title: ListeningSpace.radio.titleKey,
                trailing: countLabel(radioStationsStore.stations.count)
            )
        case .spokenWord:
            // 没有内容时也留着入口 (设置里能关): 有声页自己会说明哪些内容
            // 会出现在这里, 比整行消失、让人以为功能没了要好。
            item(
                route: .section(.spokenWord),
                icon: section.icon,
                title: ListeningSpace.spokenWord.titleKey,
                trailing: countLabel(spokenWordBookCount)
            )
        case .podcasts:
            item(
                route: .section(.podcasts),
                icon: section.icon,
                title: ListeningSpace.podcast.titleKey,
                trailing: countLabel(PodcastStore.shared.shows.count)
            )
        case .ambient:
            item(
                route: .section(.ambient),
                icon: section.icon,
                title: ListeningSpace.ambient.titleKey,
                trailing: countLabel(counts.ambient)
            )
        case .musicVideos:
            item(
                route: .section(.musicVideos),
                icon: section.icon,
                title: "library_music_videos_title",
                trailing: countLabel(counts.musicVideos)
            )
        case .albums:
            item(
                route: .section(.albums),
                icon: section.icon,
                title: section.title,
                trailing: countLabel(counts.albums)
            )
        case .artists:
            item(
                route: .section(.artists),
                icon: section.icon,
                title: section.title,
                trailing: countLabel(counts.artists)
            )
        case .genres:
            item(
                route: .section(.genres),
                icon: section.icon,
                title: section.title,
                trailing: countLabel(counts.genres)
            )
        }
    }

    // MARK: - Playlists section

    private var playlistsSection: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                sectionHeader("playlists_title")
                Spacer()
                newPlaylistMenu
            }

            // 「我喜欢」就是系统歌单, 像 Apple Music 的「喜爱的歌曲」一样钉在歌单最上面;
            // 下面列歌单时把它滤掉, 不出现两次。
            item(route: .liked, icon: LikeSymbolStyle.current.filled,
                 title: "sidebar_liked_songs",
                 trailing: countLabel(library.songCount(forPlaylist: MusicLibrary.likedSongsPlaylistID)))

            // 「不喜欢的歌」也是系统歌单, 紧跟在「我喜欢」后面; 有歌、没藏起来时才列。
            if let disliked = library.listedDislikedPlaylist(showsInPlaylistList: showsDislikedPlaylist) {
                item(route: .playlist(disliked), icon: "hand.thumbsdown", title: "playlist_disliked_name",
                     trailing: countLabel(library.dislikedPlaylistEntryCount))
                .contextMenu { dislikedPlaylistContextMenu(disliked) }
            }

            // 智能歌单排在普通歌单上面 (跟歌单总览页的分区顺序一致)。侧栏只列前
            // 几个保持节奏, 全部歌单从末尾「查看全部」进总览页。
            ForEach(sidebarSmartPlaylists.prefix(sidebarPlaylistLimit), id: \.id) { smart in
                verbatimItem(route: .smartPlaylist(smart),
                             icon: smart.effectiveKind == .ai ? "sparkles" : "slider.horizontal.3",
                             title: smart.name)
                .contextMenu {
                    smartPlaylistContextMenu(for: smart)
                }
            }

            ForEach(shownSidebarPlaylists, id: \.id) { playlist in
                playlistItem(playlist)
                .contextMenu {
                    playlistContextMenu(for: playlist)
                }
            }

            if sidebarPlaylists.isEmpty && sidebarSmartPlaylists.isEmpty {
                Text("sidebar_playlists_empty")
                    .font(.system(size: 11))
                    .foregroundStyle(PMColor.textFaint)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .pmFadeTransition()
            } else {
                // 歌单总览(排序、管理)只从这一行进, 没截断时也留着。
                showAllPlaylistsItem
                    .pmFadeTransition()
            }
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 8)
        .pmAnimation(.list, value: playlistRowIDs)
    }

    /// 侧栏歌单区当前列出来的那几行。歌单量级几十到几百, 而这里只取前几条,
    /// 用 id 数组当动画的触发值足够小。
    private var playlistRowIDs: [String] {
        sidebarSmartPlaylists.prefix(sidebarPlaylistLimit).map(\.id)
            + shownSidebarPlaylists.map(\.id)
            + (sidebarPlaylists.isEmpty && sidebarSmartPlaylists.isEmpty ? [] : ["show-all"])
    }

    /// 歌单分区的末行: 文字弱一档, 右侧给出总数, 点进歌单总览页。
    private var showAllPlaylistsItem: some View {
        Button {
            select(.section(.playlists))
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(PMColor.textFaint)
                    .frame(width: 18, height: 18)

                Text("see_all")
                    .font(.system(size: 12.5))
                    .foregroundStyle(PMColor.textMuted)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let trailing = countLabel(sidebarPlaylists.count + sidebarSmartPlaylists.count) {
                    trailing
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .pmRowBackground(selected: false)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var newPlaylistMenu: some View {
        Menu {
            Button {
                select(.section(.playlists))
            } label: {
                Label("manage_playlists", systemImage: "rectangle.stack")
            }

            Divider()

            Button {
                NotificationCenter.default.post(name: .primuseSidebarRequestNewPlaylist, object: nil)
            } label: {
                Label("new_playlist", systemImage: "music.note.list")
            }
            Button {
                NotificationCenter.default.post(name: .primuseSidebarRequestNewSmartPlaylist, object: nil)
            } label: {
                Label("new_rule_smart_playlist", systemImage: "slider.horizontal.3")
            }
            Button {
                NotificationCenter.default.post(name: .primuseSidebarRequestNewAIPlaylist, object: nil)
            } label: {
                Label("new_ai_smart_playlist", systemImage: "sparkles")
            }
        } label: {
            MacSidebarSectionAccessoryIcon(systemImage: "plus")
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(Text("playlists_title"))
        .accessibilityLabel(Text("new_playlist"))
        .padding(.trailing, 4)
    }

    // MARK: - Sources section

    private var hasSources: Bool {
        !sourcesStore.sources.isEmpty
    }

    /// 音乐源分区: 标题行右侧一颗「音乐源管理」小键(和歌单分区标题的「+」同一种), 下面列前 6 个源。
    /// 添加、编辑、超出 6 个的音乐源都在那一页; 以前末尾单独一行「音乐源管理」, 看着像第 7 个源。
    private var sourcesSection: some View {
        let sourceCounts = counts.bySource
        return VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                sectionHeader("sources_title")
                Spacer()
                MacSidebarManageSourcesButton(highlight: routeSwitch.rowHighlight(for: .sources)) {
                    select(.sources)
                }
                .padding(.trailing, 4)
            }

            ForEach(sourcesStore.sources.prefix(6), id: \.id) { source in
                let isUnauthorizedAppleMusic = source.type == .appleMusic && source.isEnabled && appleMusic.authState != .authorized
                let dotColor = !source.isEnabled
                    ? PMColor.textFaint.opacity(0.45)
                    : (isUnauthorizedAppleMusic ? Color.orange : sourceDotColor(for: source))
                // 设计稿: 音乐源行右侧显示该源的歌曲数 (mono 字体 + textFaint); 答不出时「—」。
                let count = sourceCounts[source.id]
                let route = MacRoute.source(source.id)
                MacSidebarRow(route: route, highlight: routeSwitch.rowHighlight(for: route), onSelectRoute: onSelectRoute) { selected in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 7, height: 7)
                        Text(verbatim: source.name)
                            .font(selected ? .system(size: 13, weight: .medium) : .system(size: 13))
                            .foregroundStyle(
                                !source.isEnabled
                                    ? PMColor.textFaint
                                    : (selected ? PMColor.text : PMColor.text.opacity(0.85))
                            )
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        if !source.isEnabled {
                            Image(systemName: "eye.slash")
                                .font(.system(size: 10))
                                .foregroundStyle(PMColor.textFaint)
                                .accessibilityHidden(true)
                        } else if isUnauthorizedAppleMusic {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.orange)
                                .accessibilityHidden(true)
                        } else if let label = countLabel(count) {
                            label
                        }
                    }
                    .accessibilityValue(Text(
                        !source.isEnabled
                            ? "source_disabled_on_this_device"
                            : (isUnauthorizedAppleMusic ? "source_state_unauthorized" : "")
                    ))
                }
            }

        }
        .padding(.horizontal, 6)
        .padding(.bottom, 8)
        .pmAnimation(.list, value: sourceRowIDs)
    }

    /// 侧栏音乐源区当前列出来的那几行(最多 6 条)。
    private var sourceRowIDs: [String] {
        sourcesStore.sources.prefix(6).map(\.id)
    }

    // MARK: - Helpers

    @ViewBuilder
    private func sectionHeader(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.system(size: 10.5, weight: .semibold))
            .tracking(0.8)
            .textCase(.uppercase)
            .foregroundStyle(PMColor.textFaint)
            .padding(.horizontal, 10)
            .padding(.top, 12)
            .padding(.bottom, 4)
    }

    private func item(route: MacRoute, icon: String, title: LocalizedStringKey,
                      trailing: AnyView? = nil) -> some View {
        MacSidebarRow(route: route, highlight: routeSwitch.rowHighlight(for: route), onSelectRoute: onSelectRoute) { selected in
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? PMColor.brand : PMColor.text.opacity(0.78))
                    .frame(width: 18, height: 18)

                Text(title)
                    .font(selected ? .system(size: 13, weight: .medium) : .system(size: 13))
                    .foregroundStyle(selected ? PMColor.text : PMColor.text.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if let trailing { trailing }
            }
        }
    }

    private func verbatimItem(route: MacRoute, icon: String, title: String,
                              trailing: AnyView? = nil) -> some View {
        MacSidebarRow(route: route, highlight: routeSwitch.rowHighlight(for: route), onSelectRoute: onSelectRoute) { selected in
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? PMColor.brand : PMColor.text.opacity(0.78))
                    .frame(width: 18, height: 18)

                Text(verbatim: title)
                    .font(selected ? .system(size: 13, weight: .medium) : .system(size: 13))
                    .foregroundStyle(selected ? PMColor.text : PMColor.text.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if let trailing { trailing }
            }
        }
    }

    private func playlistItem(_ playlist: Playlist) -> some View {
        let trailing = countLabel(library.songCount(forPlaylist: playlist.id))
        let route = MacRoute.playlist(playlist)
        return MacSidebarRow(route: route, highlight: routeSwitch.rowHighlight(for: route), onSelectRoute: onSelectRoute) { selected in
            HStack(spacing: 9) {
                PlaylistArtworkView(
                    playlist: playlist,
                    size: 18,
                    cornerRadius: 4
                )

                Text(verbatim: playlist.name)
                    .font(selected ? .system(size: 13, weight: .medium) : .system(size: 13))
                    .foregroundStyle(selected ? PMColor.text : PMColor.text.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if let trailing { trailing }
            }
        }
    }

    /// nil 是「答不出」(歌曲模型放掉了、目录也还没答过):显示「—」,不当成 0 把数字藏掉。
    private func countLabel(_ n: Int?) -> AnyView? {
        guard let n else {
            return AnyView(
                Text(verbatim: "—")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(PMColor.textFaint)
            )
        }
        guard n > 0 else { return nil }
        return AnyView(
            Text("\(n)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(PMColor.textFaint)
        )
    }

    @ViewBuilder
    private func playlistContextMenu(for playlist: Playlist) -> some View {
        // 侧栏每次重绘都会给每一行求一遍菜单, 这里只数个数; 歌在点下去时才取。
        let isEmpty = library.songCount(forPlaylist: playlist.id) == 0

        Button {
            select(.playlist(playlist))
        } label: {
            Label("open", systemImage: "arrow.right.circle")
        }

        Button {
            playPlaylist(playlist)
        } label: {
            Label("play_all", systemImage: "play.fill")
        }
        .disabled(isEmpty)

        Button {
            playPlaylist(playlist, shuffled: true)
        } label: {
            Label("shuffle", systemImage: "shuffle")
        }
        .disabled(isEmpty)

        Button {
            player.appendPlaylistMembers(playlist.id, in: library)
        } label: {
            Label("add_to_queue", systemImage: "text.line.last.and.arrowtriangle.forward")
        }
        .disabled(isEmpty)

        Button {
            player.insertNextPlaylistMembers(playlist.id, in: library)
        } label: {
            Label("up_next", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        .disabled(isEmpty)

        Button {
            scraperService.scrapeMissingMetadata(playlistID: playlist.id, in: library)
        } label: {
            Label("scrape_missing_metadata", systemImage: "wand.and.stars")
        }
        .disabled(isEmpty || scraperService.isScraping)

        PlaylistRenameButton(playlist: playlist) { renamingPlaylist = playlist }

        if ServerPlaylistCopyService.hasTarget(for: playlist.id, sourcesStore: sourcesStore) {
            Button {
                copyToServerPlaylist = playlist
            } label: {
                Label("server_playlist_copy_action", systemImage: "server.rack")
            }
            .disabled(isEmpty)
        }

        if canDeletePlaylist(playlist.id) {
            Divider()
            Button(role: .destructive) {
                deletePlaylist(playlist)
            } label: {
                Label("delete_playlist", systemImage: "trash")
            }
        }
    }

    /// 「不喜欢的歌」: 能打开、播放、同步到服务器、从侧栏藏起来; 不能改名、删除。
    @ViewBuilder
    private func dislikedPlaylistContextMenu(_ playlist: Playlist) -> some View {
        let isEmpty = library.songCount(forPlaylist: playlist.id) == 0
        Button { select(.playlist(playlist)) } label: { Label("open", systemImage: "arrow.right.circle") }
        Button { playPlaylist(playlist) } label: { Label("play_all", systemImage: "play.fill") }
            .disabled(isEmpty)
        Button { playPlaylist(playlist, shuffled: true) } label: { Label("shuffle", systemImage: "shuffle") }
            .disabled(isEmpty)
        if ServerPlaylistCopyService.hasTarget(for: playlist.id, sourcesStore: sourcesStore) {
            Button { copyToServerPlaylist = playlist } label: {
                Label("server_playlist_copy_action", systemImage: "server.rack")
            }
        }
        Divider()
        DislikedPlaylistHideButton()
    }

    @ViewBuilder
    private func smartPlaylistContextMenu(for smart: SmartPlaylist) -> some View {
        // 右键菜单在侧栏建行时就整个构造: 只看有没有能播的(目录可读时用后台在目录上算好的那份,
        // 还没算好时先让点), 要放进队列的列表等点下去再取。
        let summary = SmartPlaylistEngine.summary(smart, in: library, history: PlayHistoryStore.shared)
        let hasPlayable = summary?.hasPlayable ?? true

        Button {
            select(.smartPlaylist(smart))
        } label: {
            Label("open", systemImage: "arrow.right.circle")
        }

        Button {
            playSmart(smart)
        } label: {
            Label("play_all", systemImage: "play.fill")
        }
        .disabled(!hasPlayable)

        Button {
            playSmart(smart, shuffled: true)
        } label: {
            Label("shuffle", systemImage: "shuffle")
        }
        .disabled(!hasPlayable)

        Button {
            Task {
                guard let songs = await smartSongs(smart) else { return LibraryReadFailureNotice.show() }
                player.appendToQueue(songs.filteredPlayable())
            }
        } label: {
            Label("add_to_queue", systemImage: "text.line.last.and.arrowtriangle.forward")
        }
        .disabled(!hasPlayable)

        Button {
            Task {
                guard let songs = await smartSongs(smart) else { return LibraryReadFailureNotice.show() }
                player.insertNextInQueue(songs.filteredPlayable())
            }
        } label: {
            Label("up_next", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        .disabled(!hasPlayable)

        Button {
            Task {
                guard let songs = await smartSongs(smart) else { return LibraryReadFailureNotice.show() }
                scraperService.scrapeMissingMetadata(songs: songs, in: library)
            }
        } label: {
            Label("scrape_missing_metadata", systemImage: "wand.and.stars")
        }
        .disabled(summary?.count == 0 || scraperService.isScraping)

        SmartPlaylistIntentPinButton(playlistID: smart.id)

        Divider()
        Button(role: .destructive) {
            deleteSmart(smart)
        } label: {
            Label("delete", systemImage: "trash")
        }
    }

    private func select(_ route: MacRoute) {
        onSelectRoute(route)
    }

    private func playPlaylist(_ playlist: Playlist, shuffled: Bool = false) {
        player.playPlaylistMembers(playlist.id, in: library, shuffled: shuffled)
    }

    /// 「歌单」分区展示的歌单 —— 过滤掉 liked 系统歌单, 因为它已经作为
    /// 「资料库 · 我喜欢的」固定入口出现了, 不重复。
    private var sidebarPlaylists: [Playlist] {
        library.playlists.filter { $0.id != MusicLibrary.likedSongsPlaylistID }
    }

    /// 歌单分区列出来的那几行, 跟歌单页同一个排序方式。
    private var shownSidebarPlaylists: ArraySlice<Playlist> {
        PlaylistListOrder.resolved(playlistListOrderRawValue)
            .sorted(sidebarPlaylists) { library.songCount(forPlaylist: $0) }
            .prefix(sidebarPlaylistLimit)
    }

    private var sidebarSmartPlaylists: [SmartPlaylist] {
        library.smartPlaylists
    }

    /// 侧栏每个歌单列表最多直接展示的条数, 超出的折叠进「全部歌单」入口。
    private var sidebarPlaylistLimit: Int { 6 }

    private var showsPlaylistsSection: Bool {
        visibleLibrarySections.contains(.playlists)
    }

    private func canDeletePlaylist(_ playlistID: String) -> Bool {
        !MusicLibrary.isSystemPlaylist(playlistID)
    }

    private func deletePlaylist(_ playlist: Playlist) {
        guard canDeletePlaylist(playlist.id) else { return }
        pendingRemoval = PlaylistRemovalRequest(playlists: [playlist])
    }

    /// 智能歌单命中的歌:在曲库目录上匹配出 id,再按 id 取(同内存匹配给的那些歌)。
    /// nil = 算不出来(曲库读不了):动作给提示,不当成空歌单。
    private func smartSongs(_ smart: SmartPlaylist) async -> [Song]? {
        await SmartPlaylistEngine.matchedSongsReportingFailure(smart, in: library, history: PlayHistoryStore.shared)
    }

    private func playSmart(_ smart: SmartPlaylist, shuffled: Bool = false) {
        Task {
            // 在曲库目录上匹配(主线程外),按 id 排队:筛能放的、打乱、只物化第一窗都在后台。
            let ids = await SmartPlaylistEngine.matchedSongIDsReportingFailure(smart, in: library, history: PlayHistoryStore.shared)
            guard let ids else { return LibraryReadFailureNotice.show() }
            guard !ids.isEmpty else { return }
            if shuffled { player.shuffleEnabled = true }
            await player.play(
                queueIDs: ids.skippingDisliked(library.dislikedSongIDs), order: shuffled ? .shuffled : .asGiven,
                recentItem: .init(kind: .playlist, entityID: smart.id)
            )
        }
    }

    private func deleteSmart(_ smart: SmartPlaylist) {
        pendingRemoval = PlaylistRemovalRequest(smartPlaylistIDs: [smart.id])
    }

    private func sourceDotColor(for source: MusicSource) -> Color {
        // 用源类型 hash 出一个稳定颜色,但限定在调色板里。
        let palette: [Color] = [
            PMColor.flac, PMColor.dsd, PMColor.warn, PMColor.brand,
            Color(red: 0.4, green: 0.7, blue: 0.95),  // sky
            Color(red: 0.7, green: 0.6, blue: 0.95),  // lilac
        ]
        let h = source.type.rawValue.utf8.reduce(0) { ($0 + Int($1)) % palette.count }
        return palette[h]
    }

}

struct MacSidebarBackdrop: View {
    @Environment(\.pmAppearance) private var mode
    @Environment(\.macSidebarFollowsPlayer) private var followsPlayer

    var body: some View {
        ZStack {
            if mode == .glass {
                // 玻璃模式: NSVisualEffectView 提供模糊底, 上面盖一层暗色让对比够。
                NSVisualEffectBackdrop(material: .sidebar, blending: .behindWindow)
                Rectangle().fill(PMColor.sidebarGlass)
            } else {
                Rectangle().fill(PMColor.sidebarClassic)
            }
            if followsPlayer {
                MacSidebarPlayerTint()
                    .transition(.opacity)
            }
        }
        // 播放页开合时侧栏比面板滑动慢半拍地染上、褪掉,像播放页的光漫过来。
        .pmAnimation(.ambient, value: followsPlayer)
    }
}

extension EnvironmentValues {
    /// 播放页开着、侧栏挨着它:侧栏底色跟着染上封面颜色(`MacSidebarPlayerTint`),标题栏底色褪掉。
    /// 只有 `MacSidebarBackdrop` 和标题栏的底色层读它,开合播放页时侧栏的各行、标题栏的按钮不跟着重算。
    @Entry var macSidebarFollowsPlayer = false
}

/// 播放页开着时铺在侧栏底上的封面色。来向跟播放页色场一致 —— 主色在上、往下沉进深色 ——
/// 浓度只取播放页的一半左右:侧栏上还要读字;两边色差收小了,播放页左缘那道过渡才接得住。
/// 跟着设置里的氛围强度走;「增强对比度」时再减半,不让底色抢字。换歌换色时和播放页同一档慢慢过渡。
private struct MacSidebarPlayerTint: View {
    @Environment(ThemeService.self) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var preferences = MacUIPreferences.shared

    var body: some View {
        let levels = tintLevels
        LinearGradient(
            stops: [
                .init(color: theme.accentColor.opacity(levels.top), location: 0),
                .init(color: theme.darkAccent.opacity(levels.bottom), location: 0.7),
                .init(color: theme.darkAccent.opacity(levels.bottom * 0.8), location: 1)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .pmAnimation(.ambient, value: theme.colorID)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 上沿、下沿的浓度。数值约是播放页色场(`MacNowPlayingView.backdrop`)同一档的一半;
    /// 没有封面色时播放页自己也淡,这里跟着淡。
    private var tintLevels: (top: Double, bottom: Double) {
        let strength = AppThemePreferences.normalizedAmbientStrength(preferences.ambientStrength)
        let hasArtwork = theme.hasArtworkAmbient
        let top: Double
        let bottom: Double
        if colorScheme == .light {
            top = hasArtwork ? 0.18 : 0.07
            bottom = hasArtwork ? 0.11 : 0.04
        } else {
            top = hasArtwork ? 0.40 : 0.18
            bottom = hasArtwork ? 0.30 : 0.13
        }
        let contrastScale = colorSchemeContrast == .increased ? 0.5 : 1
        return (top * strength * contrastScale, bottom * strength * contrastScale)
    }
}

/// 侧栏「资料库」分组的行 = 设置里可见的分类按原顺序 (歌单也是其中一行),
/// Mac 设置页的排序列表就是这份完整顺序, 两边必然一致。
enum MacSidebarLibraryLayout {
    /// 侧栏「资料库」组里有没有这一行。歌单是自己的分区; 收藏、智能推荐、听歌统计在标题栏
    /// 右侧 —— 它们在 iPhone 上仍是资料库里的分类, 共用的顺序与显隐只是 Mac 这组不列。
    static func isLibraryGroupRow(_ section: LibrarySection) -> Bool {
        switch section {
        case .playlists, .favorites, .recommendations, .statistics: false
        default: true
        }
    }

    /// 侧栏上这一行叫什么; 设置页的排序列表用同一个名字。
    static func localizedTitle(for section: LibrarySection) -> String {
        switch section {
        case .songs: return String(localized: "sidebar_all_songs")
        case .radio: return String(localized: "listening_space_radio")
        case .spokenWord: return String(localized: "listening_space_spoken_word")
        default: return section.localizedTitle
        }
    }
}

// MARK: - Notification

extension Notification.Name {
    static let primuseSidebarRequestNewPlaylist = Notification.Name("primuse.sidebar.newPlaylist")
    static let primuseSidebarRequestNewSmartPlaylist = Notification.Name("primuse.sidebar.newSmartPlaylist")
    static let primuseSidebarRequestNewAIPlaylist = Notification.Name("primuse.sidebar.newAIPlaylist")
}

/// 侧栏分区标题行右端的小图标键(歌单的「+」、音乐源的「管理」): 平时淡, 悬停时浮出一层底;
/// `isActive` 时(正停在它打开的那一页)是品牌色, 代替以前那一整行的选中态。
private struct MacSidebarSectionAccessoryIcon: View {
    let systemImage: String
    var isActive = false
    @State private var hover = false

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(isActive ? PMColor.brand : (hover ? PMColor.text : PMColor.textFaint))
            .frame(width: 20, height: 20)
            .background((hover || isActive) ? PMColor.rowHover : .clear, in: .rect(cornerRadius: 5))
            .contentShape(Rectangle())
            .onHover { hover = $0 }
            .pmAnimation(.hover, value: hover)
    }
}

/// 「音乐源」标题右端的管理键。选没选中在这里自己读(`MacRouteRowHighlight`), 换页时侧栏其余部分不跟着重算。
private struct MacSidebarManageSourcesButton: View {
    let highlight: MacRouteRowHighlight
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            MacSidebarSectionAccessoryIcon(systemImage: "slider.horizontal.3", isActive: highlight.isSelected)
        }
        .buttonStyle(.plain)
        .help(Text("manage_sources"))
        .accessibilityLabel(Text("manage_sources"))
        .accessibilityAddTraits(highlight.isSelected ? .isSelected : [])
        .accessibilityIdentifier("sidebar.manageSources")
    }
}

private extension EnvironmentValues {
    @Entry var macSidebarSelectionNamespace: Namespace.ID? = nil
}

/// 侧栏里能点进某一页的一行。选没选中在这一行自己的 body 里读(`MacRouteRowHighlight`): 换页时
/// 重画的只有新旧两行, 侧栏其余部分 —— 各行的计数、歌单列表、每行的右键菜单 —— 不跟着再求一遍。
private struct MacSidebarRow<Label: View>: View {
    let route: MacRoute
    let highlight: MacRouteRowHighlight
    let onSelectRoute: (MacRoute) -> Void
    @ViewBuilder let label: (_ selected: Bool) -> Label
    @Environment(\.macSidebarSelectionNamespace) private var selectionNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hover = false

    var body: some View {
        let selected = highlight.isSelected
        Button {
            onSelectRoute(route)
        } label: {
            label(selected)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background {
                    ZStack {
                        if selected {
                            let pill = RoundedRectangle(cornerRadius: PMRadius.s, style: .continuous)
                                .fill(PMColor.brand.opacity(0.22))
                            if let selectionNamespace, !reduceMotion {
                                pill.matchedGeometryEffect(id: "macSidebarSelection", in: selectionNamespace)
                            } else {
                                pill
                            }
                        }
                    }
                    .transaction(value: selected) { transaction in
                        transaction.disablesAnimations = false
                        transaction.animation = PMMotion.selection.resolved(reduceMotion: reduceMotion)
                    }
                }
                .background {
                    RoundedRectangle(cornerRadius: PMRadius.s, style: .continuous)
                        .fill(hover && !selected ? PMColor.rowHover : .clear)
                        .pmAnimation(.hover, value: hover)
                }
                .onHover { hover = $0 }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

#endif
