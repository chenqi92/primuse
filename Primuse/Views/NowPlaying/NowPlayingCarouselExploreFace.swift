#if os(iOS)
import PrimuseKit
import SwiftUI

/// 转轮的「发现」一面:从这首歌出发。这张专辑(点曲目直接放)、这位艺人在曲库里的其他专辑和歌、相似歌曲
/// (本机算法加 Last.fm 命中的曲库内歌曲),有简介时各露几行。
struct NowPlayingCarouselExploreFace: View {
    /// 本地曲目和缓存先显示。离开这一面会取消对应的视图任务，连划时不反复启动补全和相似检索。
    static func canStartLookup() async -> Bool {
        await UserScrollActivityMonitor.shared.waitUntilSettled(maximumHold: 1.25)
        return !Task.isCancelled
    }

    let context: NowPlayingCarouselFaceContext
    let appearance: NowPlayingAppearance
    let state: NowPlayingCarouselState
    let onOpenAlbum: (Album) -> Void
    let onOpenArtist: (Artist) -> Void
    let onShowAllSimilar: () -> Void

    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @State private var resolvedSongLinks = NowPlayingResolvedSongLinks()

    var body: some View {
        Group {
            if player.currentSong == nil {
                NowPlayingCarouselEmptyNote(
                    symbol: "music.note",
                    title: "player_carousel_nothing_playing",
                    message: nil,
                    appearance: appearance
                )
                .frame(maxHeight: .infinity)
            } else {
                NowPlayingCarouselCardStack {
                    ForEach(context.cards) { card in
                        cardView(card)
                    }
                }
            }
        }
        .nowPlayingResolvedSongLinks($resolvedSongLinks, song: player.currentSong, in: library)
    }

    @ViewBuilder
    private func cardView(_ card: NowPlayingCarouselCard) -> some View {
        switch card {
        case .album:
            NowPlayingCarouselAlbumCard(
                isSettled: context.isSettled,
                resolvedLinks: resolvedSongLinks,
                appearance: appearance,
                onOpenAlbum: onOpenAlbum
            )
        case .artist:
            NowPlayingCarouselArtistCard(
                isSettled: context.isSettled,
                resolvedLinks: resolvedSongLinks,
                appearance: appearance,
                onOpenAlbum: onOpenAlbum,
                onOpenArtist: onOpenArtist
            )
        case .similarSongs:
            NowPlayingCarouselSimilarCard(
                isSettled: context.isSettled,
                state: state,
                appearance: appearance,
                onShowAll: onShowAllSimilar
            )
        default:
            EmptyView()
        }
    }
}

// MARK: - 简介摘录

/// 专辑、艺人卡里的简介:露三行,点一下就地展开全文、再点收起。
private struct NowPlayingCarouselInsightExcerpt: View {
    let text: String
    let appearance: NowPlayingAppearance

    @State private var isExpanded = false
    @Environment(\.nowPlayingCarouselTapGuard) private var tapGuard

    var body: some View {
        Button {
            tapGuard.perform { pmWithAnimation(.list) { isExpanded.toggle() } }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: text)
                    .font(.footnote)
                    .foregroundStyle(appearance.secondary)
                    .lineLimit(isExpanded ? nil : 3)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(isExpanded ? LocalizedStringKey("player_carousel_show_less") : LocalizedStringKey("more"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(appearance.primary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text(isExpanded ? LocalizedStringKey("player_carousel_show_less") : LocalizedStringKey("more")))
    }
}

/// 存在曲库里的那段简介(用户写的、AI 填的、从音乐源读回来的都算)。没有就是 nil。
@MainActor
private func carouselInsightSummary(for subject: LibraryInsightSubject, in library: MusicLibrary) -> String? {
    let summary = LibraryInsightStore.shared.record(for: subject, in: library)?.summary
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return summary.isEmpty ? nil : summary
}

private struct NowPlayingCarouselInsightImportKey: Equatable {
    let taskKey: LibraryInsightWriteback.ImportTaskKey?
    let isSettled: Bool
}

// MARK: - 专辑

/// 专辑卡:封面、专辑名、年份,下面是曲目,正在放的那首高亮。点曲目从这首开始放整张;点卡头整屏打开专辑。
private struct NowPlayingCarouselAlbumCard: View {
    let isSettled: Bool
    let resolvedLinks: NowPlayingResolvedSongLinks
    let appearance: NowPlayingAppearance
    let onOpenAlbum: (Album) -> Void

    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager: SourceManager?
    @Environment(SourcesStore.self) private var sourcesStore: SourcesStore?
    /// 横滑从这一面的按钮上起手时,松手那一下不算点(见 `NowPlayingCarouselTapGuard`)。
    @Environment(\.nowPlayingCarouselTapGuard) private var tapGuard
    @State private var showsAllTracks = false
    @State private var remoteCompletion: AppleMusicAlbumCompletion?

    /// 曲目多时先列这么多首(以正在放的那首为中心),其余点「全部」展开。
    private static let collapsedTrackCount = 8

    var body: some View {
        let song = player.currentSong
        let identity = NowPlayingSongLinkIdentity(song: song)
        let isResolvingAlbum = library.catalogHost != nil && identity != nil && resolvedLinks.identity != identity
        let linked = library.catalogHost == nil
            ? song.flatMap { library.linkedAlbum(for: $0) }
            : (resolvedLinks.identity == identity ? resolvedLinks.album : nil)
        let album = linked ?? song.flatMap { CatalogAlbumNavigation.fallbackCatalogAlbum(for: $0, in: library, sources: sourcesStore?.sources) }
        // 曲目在主线程外读(`CatalogSongsReader`):正在播放页常开着,body 里同步读会在主线程上排目录的读连接。
        CatalogSongsReader(group: album.map { .album($0.id) }) { tracks in
            let displayedTracks = remoteCompletion?.songs ?? tracks
            card(song: song, album: album, tracks: displayedTracks, localTracks: tracks, isResolvingAlbum: isResolvingAlbum)
        }
    }

    private func card(song: Song?, album: Album?, tracks: [Song], localTracks: [Song], isResolvingAlbum: Bool) -> some View {
        let subject = album.map { LibraryInsightBatchItem.album($0).subject }
        let importKey = NowPlayingCarouselInsightImportKey(
            taskKey: subject.map { LibraryInsightWriteback.importTaskKey(for: $0, store: .shared, songs: tracks) },
            isSettled: isSettled
        )
        return NowPlayingCarouselCardContainer(card: .album, appearance: appearance, contentPadding: false) {
            if let album {
                VStack(alignment: .leading, spacing: 10) {
                    header(album, trackCount: tracks.count)
                        .padding(.horizontal, 16)
                    if let subject, let summary = carouselInsightSummary(for: subject, in: library) {
                        NowPlayingCarouselInsightExcerpt(text: summary, appearance: appearance)
                            .padding(.horizontal, 16)
                    }
                    if !tracks.isEmpty {
                        trackList(tracks, currentID: song?.id)
                    }
                }
            } else if isResolvingAlbum {
                NowPlayingCarouselLoadingRows(appearance: appearance)
                    .padding(.horizontal, 16)
            } else {
                NowPlayingCarouselEmptyNote(
                    symbol: "square.stack",
                    title: "player_carousel_no_album",
                    message: nil,
                    appearance: appearance
                )
            }
        }
        .task(id: "\(album?.id ?? "")|\(localTracks.map(\.id).joined(separator: ","))|\(isSettled)") {
            guard isSettled, let album else {
                if album == nil { remoteCompletion = nil }
                return
            }
            guard await NowPlayingCarouselExploreFace.canStartLookup() else { return }
            let outcome = await ServerAlbumCompletionService.loadAlbumCompletion(
                album: album,
                librarySongs: localTracks,
                currentPlayingSong: song,
                library: library,
                sources: (sourcesStore ?? AppServices.shared.sourcesStore).sources,
                sourceManager: sourceManager ?? AppServices.shared.sourceManager
            )
            if !Task.isCancelled { remoteCompletion = outcome.completion }
        }
        .task(id: importKey) {
            guard isSettled, let subject, LibraryInsightStore.isIntroducible(subject),
                  await NowPlayingCarouselExploreFace.canStartLookup() else { return }
            await LibraryInsightWriteback.importIfAvailable(
                subject: subject,
                songs: tracks,
                library: library,
                sourceManager: sourceManager ?? AppServices.shared.sourceManager,
                sourcesStore: sourcesStore ?? AppServices.shared.sourcesStore
            )
        }
    }

    private func header(_ album: Album, trackCount: Int) -> some View {
        Button { tapGuard.perform { onOpenAlbum(album) } } label: {
            HStack(spacing: 14) {
                // 和曲库的专辑格一样:专辑自己没缓存封面时用专辑里的歌的封面。
                AlbumArtworkView(album: album, size: 72, cornerRadius: 10)
                .frame(width: 72, height: 72)
                .shadow(color: .black.opacity(0.22), radius: 8, y: 4)

                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: album.displayTitle)
                        .font(.headline)
                        .foregroundStyle(appearance.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let artist = album.artistName, !artist.isEmpty {
                        Text(verbatim: artist)
                            .font(.subheadline)
                            .foregroundStyle(appearance.secondary)
                            .lineLimit(1)
                    }
                    let facts = Self.facts(album, trackCount: trackCount)
                    if !facts.isEmpty {
                        Text(verbatim: facts)
                            .font(.caption)
                            .foregroundStyle(appearance.tertiary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(appearance.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.pmPressable)
        .accessibilityHint(Text("go_to_album"))
    }

    @ViewBuilder
    private func trackList(_ tracks: [Song], currentID: String?) -> some View {
        let visible = showsAllTracks ? tracks : Self.window(of: tracks, around: currentID)
        VStack(spacing: 0) {
            ForEach(Array(visible.enumerated()), id: \.element.id) { _, track in
                let number = track.trackNumber ?? ((tracks.firstIndex { $0.id == track.id } ?? 0) + 1)
                Button { tapGuard.perform { play(tracks, startingAt: track) } } label: {
                    NowPlayingCarouselSongRow(
                        song: track,
                        detail: nil,
                        leading: .trackNumber(number),
                        isCurrent: track.id == currentID,
                        appearance: appearance,
                        horizontalPadding: 16
                    )
                }
                .buttonStyle(NowPlayingCarouselRowButtonStyle(appearance: appearance, inset: 6))
            }
            if tracks.count > Self.collapsedTrackCount {
                Button {
                    tapGuard.perform { pmWithAnimation(.list) { showsAllTracks.toggle() } }
                } label: {
                    HStack(spacing: 4) {
                        Text(showsAllTracks
                             ? LocalizedStringKey("player_carousel_show_less")
                             : LocalizedStringKey("player_carousel_all_tracks \(tracks.count)"))
                        Image(systemName: showsAllTracks ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.bold))
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(appearance.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// 收起时列出来的几首:正在放的那首尽量排在第二、三行,前后各带几首。
    private static func window(of tracks: [Song], around currentID: String?) -> [Song] {
        guard tracks.count > collapsedTrackCount else { return tracks }
        let current = tracks.firstIndex { $0.id == currentID } ?? 0
        let start = min(max(current - 2, 0), tracks.count - collapsedTrackCount)
        return Array(tracks[start..<(start + collapsedTrackCount)])
    }

    private static func facts(_ album: Album, trackCount: Int) -> String {
        var facts: [String] = []
        if let year = album.year, year > 0 { facts.append(String(year)) }
        if trackCount > 0 { facts.append(String(localized: "player_carousel_song_count \(trackCount)")) }
        return facts.joined(separator: " · ")
    }

    private func play(_ songs: [Song], startingAt song: Song) {
        // 按身份找点的那首;它被滤掉了就不放,不从第一首放起。
        let queue = songs.filteredPlayable()
        guard let index = queue.firstIndex(where: { $0.id == song.id }) else { return }
        Task { await player.play(queue: queue, startingAt: index, startsAtChosenSong: true) }
    }
}

// MARK: - 艺人

/// 艺人卡:照片、名字,这位艺人在曲库里的其他专辑(横着滑)和几首别的歌。点卡头去艺人页。
private struct NowPlayingCarouselArtistCard: View {
    let isSettled: Bool
    let resolvedLinks: NowPlayingResolvedSongLinks
    let appearance: NowPlayingAppearance
    let onOpenAlbum: (Album) -> Void
    let onOpenArtist: (Artist) -> Void

    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager: SourceManager?
    @Environment(SourcesStore.self) private var sourcesStore: SourcesStore?
    @Environment(\.nowPlayingCarouselTapGuard) private var tapGuard

    private static let albumLimit = 12
    private static let songLimit = 5

    var body: some View {
        let song = player.currentSong
        let identity = NowPlayingSongLinkIdentity(song: song)
        let isResolvingArtist = library.catalogHost != nil && identity != nil && resolvedLinks.identity != identity
        let artist = library.catalogHost == nil
            ? song.flatMap { library.linkedArtists(for: $0).first }
            : (resolvedLinks.identity == identity ? resolvedLinks.artists.first : nil)
        CatalogSongsReader(group: artist.map { .artist($0.id) }) { songs in
            card(song: song, artist: artist, songs: songs, isResolvingArtist: isResolvingArtist)
        }
    }

    private func card(song: Song?, artist: Artist?, songs: [Song], isResolvingArtist: Bool) -> some View {
        let subject = artist.map { LibraryInsightBatchItem.artist($0).subject }
        let importKey = NowPlayingCarouselInsightImportKey(
            taskKey: subject.map { LibraryInsightWriteback.importTaskKey(for: $0, store: .shared, songs: songs) },
            isSettled: isSettled
        )
        return NowPlayingCarouselCardContainer(card: .artist, appearance: appearance, contentPadding: false) {
            if let artist, let song {
                let catalog = Self.catalog(of: artist, excluding: song, songs: songs, in: library)
                VStack(alignment: .leading, spacing: 12) {
                    header(artist, catalog: catalog)
                        .padding(.horizontal, 16)
                    if let subject, let summary = carouselInsightSummary(for: subject, in: library) {
                        NowPlayingCarouselInsightExcerpt(text: summary, appearance: appearance)
                            .padding(.horizontal, 16)
                    }
                    if !catalog.albums.isEmpty {
                        albumShelf(catalog.albums)
                    }
                    if !catalog.otherSongs.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(catalog.otherSongs) { track in
                                Button { tapGuard.perform { play(catalog.otherSongs, startingAt: track) } } label: {
                                    NowPlayingCarouselSongRow(
                                        song: track,
                                        detail: track.albumTitle,
                                        leading: .artwork,
                                        isCurrent: false,
                                        appearance: appearance,
                                        horizontalPadding: 16
                                    )
                                }
                                .buttonStyle(NowPlayingCarouselRowButtonStyle(appearance: appearance, inset: 6))
                            }
                        }
                    }
                }
            } else if isResolvingArtist {
                NowPlayingCarouselLoadingRows(appearance: appearance)
                    .padding(.horizontal, 16)
            } else {
                NowPlayingCarouselEmptyNote(
                    symbol: "music.mic",
                    title: "player_carousel_no_artist",
                    message: nil,
                    appearance: appearance
                )
            }
        }
        .task(id: importKey) {
            guard isSettled, let subject, LibraryInsightStore.isIntroducible(subject),
                  await NowPlayingCarouselExploreFace.canStartLookup() else { return }
            await LibraryInsightWriteback.importIfAvailable(
                subject: subject,
                songs: songs,
                library: library,
                sourceManager: sourceManager ?? AppServices.shared.sourceManager,
                sourcesStore: sourcesStore ?? AppServices.shared.sourcesStore
            )
        }
    }

    private func header(_ artist: Artist, catalog: Catalog) -> some View {
        Button { tapGuard.perform { onOpenArtist(artist) } } label: {
            HStack(spacing: 14) {
                ArtistArtworkView(artist: artist, size: 60, cornerRadius: 30)
                    .frame(width: 60, height: 60)
                    .shadow(color: .black.opacity(0.18), radius: 6, y: 3)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: artist.name)
                        .font(.headline)
                        .foregroundStyle(appearance.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(verbatim: Self.facts(songCount: catalog.songCount, albumCount: catalog.albumCount))
                        .font(.caption)
                        .foregroundStyle(appearance.tertiary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(appearance.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.pmPressable)
        .accessibilityHint(Text("go_to_artist"))
    }

    private func albumShelf(_ albums: [Album]) -> some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 12) {
                ForEach(albums) { album in
                    Button { tapGuard.perform { onOpenAlbum(album) } } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            AlbumArtworkView(album: album, size: 96, cornerRadius: 10)
                            .frame(width: 96, height: 96)
                            Text(verbatim: album.displayTitle)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(appearance.primary)
                                .lineLimit(1)
                            if let year = album.year, year > 0 {
                                Text(verbatim: String(year))
                                    .font(.caption2)
                                    .foregroundStyle(appearance.tertiary)
                            }
                        }
                        .frame(width: 96, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.pmPressable)
                }
            }
            .padding(.horizontal, 16)
        }
        .scrollIndicators(.hidden)
        .nowPlayingCarouselHorizontalRegion()
    }

    struct Catalog {
        var albums: [Album]
        var otherSongs: [Song] // crash-pattern: allow library-array-property bounded up to songLimit other songs by the current artist
        var songCount: Int
        var albumCount: Int
    }

    /// `songs`:这位艺人的歌(主线程外读好的)。
    private static func catalog(of artist: Artist, excluding song: Song, songs: [Song], in library: MusicLibrary) -> Catalog {
        var albumIDs: [String] = []
        var seenAlbumIDs = Set<String>()
        for track in songs {
            guard let albumID = track.albumID, seenAlbumIDs.insert(albumID).inserted else { continue }
            albumIDs.append(albumID)
        }
        let albums = albumIDs
            .filter { $0 != song.albumID }
            .compactMap { library.visibleAlbum(id: $0) }
            .sorted { ($0.year ?? 0) != ($1.year ?? 0) ? ($0.year ?? 0) > ($1.year ?? 0) : $0.title < $1.title }
        let others = songs.lazy
            .filter { $0.id != song.id && $0.albumID != song.albumID }
            .prefix(songLimit)
        return Catalog(
            albums: Array(albums.prefix(albumLimit)),
            otherSongs: Array(others),
            songCount: songs.count,
            albumCount: albumIDs.count
        )
    }

    private static func facts(songCount: Int, albumCount: Int) -> String {
        var facts: [String] = []
        if songCount > 0 { facts.append(String(localized: "player_carousel_song_count \(songCount)")) }
        if albumCount > 0 { facts.append(String(localized: "player_carousel_album_count \(albumCount)")) }
        return facts.joined(separator: " · ")
    }

    private func play(_ songs: [Song], startingAt song: Song) {
        // 按身份找点的那首;它被滤掉了就不放,不从第一首放起。
        let queue = songs.filteredPlayable()
        guard let index = queue.firstIndex(where: { $0.id == song.id }) else { return }
        Task { await player.play(queue: queue, startingAt: index, startsAtChosenSong: true) }
    }
}

// MARK: - 相似歌曲

/// 相似歌曲:本机按标签算的、Last.fm 听众重叠里曲库有的,两路轮流排(同专辑、同艺人限量),和「更多 › 相似歌曲」
/// 同一份数据。两颗大按钮直接放相似混合或歌曲电台;列表点哪首就从哪首开始放这一串。
private struct NowPlayingCarouselSimilarCard: View {
    let isSettled: Bool
    let state: NowPlayingCarouselState
    let appearance: NowPlayingAppearance
    let onShowAll: () -> Void

    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @Environment(\.nowPlayingCarouselTapGuard) private var tapGuard
    /// 这张卡挂上时的那首歌。在这里点歌播放后列表不跟着换,免得点到一半整列都变了。
    @State private var seed: Song?
    @State private var localResults: [MusicDiscoveryResult]?
    @State private var lastFmSongs: [Song] = [] // crash-pattern: allow library-array-property bounded matched Last.fm similar tracks for current song
    @State private var isLoadingLastFm = false
    /// 电台要等服务器和 Last.fm,头一次可能几十秒:按钮上转圈,再点一下就不等了。
    private let radio = SongRadioStarter.shared

    private static let visibleCount = 8

    var body: some View {
        let mixed = mixedResults
        let isBuildingRadio = radio.isBuilding(from: seed)
        NowPlayingCarouselCardContainer(
            card: .similarSongs,
            appearance: appearance,
            subtitle: seed.map { String(localized: "player_carousel_similar_seed \($0.title)") },
            contentPadding: false
        ) {
            if !mixed.isEmpty {
                Button {
                    tapGuard.perform(onShowAll)
                } label: {
                    Text("player_carousel_see_all")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(appearance.secondary)
                }
                .buttonStyle(.plain)
            }
        } content: {
            VStack(alignment: .leading, spacing: 12) {
                if localResults != nil {
                    if mixed.isEmpty, !isLoadingLastFm {
                        NowPlayingCarouselEmptyNote(
                            symbol: "sparkles",
                            title: "similar_songs_empty",
                            message: "similar_songs_empty_desc",
                            appearance: appearance
                        )
                    } else {
                        HStack(spacing: 10) {
                            NowPlayingCarouselCapsuleButton(
                                title: "start_similar_mix",
                                symbol: "play.fill",
                                isProminent: true,
                                appearance: appearance
                            ) {
                                guard let seed else { return }
                                startQueue(queue(startingWith: seed))
                            }
                            NowPlayingCarouselCapsuleButton(
                                title: isBuildingRadio ? "cancel" : "start_song_radio",
                                symbol: "dot.radiowaves.left.and.right",
                                isProminent: false,
                                isBusy: isBuildingRadio,
                                cancelsWhileBusy: true,
                                appearance: appearance
                            ) {
                                startRadio()
                            }
                        }
                        .padding(.horizontal, 16)

                        VStack(spacing: 0) {
                            ForEach(mixed.prefix(Self.visibleCount)) { result in
                                Button { tapGuard.perform { startQueue(queue(startingWith: result.song)) } } label: {
                                    NowPlayingCarouselSongRow(
                                        song: result.song,
                                        detail: detail(for: result),
                                        leading: .artwork,
                                        isCurrent: player.currentSong?.id == result.song.id,
                                        appearance: appearance,
                                        horizontalPadding: 16,
                                        showsDuration: false
                                    )
                                }
                                .buttonStyle(NowPlayingCarouselRowButtonStyle(appearance: appearance, inset: 6))
                            }
                        }
                    }
                    if isLoadingLastFm {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("similar_loading")
                                .font(.caption)
                                .foregroundStyle(appearance.secondary)
                        }
                        .padding(.horizontal, 16)
                    } else if !lastFmSongs.isEmpty {
                        Text("similar_source_lastfm")
                            .font(.caption2)
                            .foregroundStyle(appearance.tertiary)
                            .padding(.horizontal, 16)
                    }
                } else {
                    NowPlayingCarouselLoadingRows(appearance: appearance)
                        .padding(.horizontal, 16)
                }
            }
        }
        .onAppear {
            if seed == nil { seed = player.currentSong }
        }
        .task(id: TaskKey(seedID: seed?.id, isSettled: isSettled)) {
            await loadLocal()
        }
        .task(id: TaskKey(seedID: seed?.id, isSettled: isSettled)) {
            await loadLastFm()
        }
    }

    private struct TaskKey: Equatable {
        let seedID: String?
        let isSettled: Bool
    }

    /// 两路轮流排出来的那一串(不含种子歌)。
    private var mixedResults: [MusicDiscoveryResult] {
        guard let seed, let localResults else { return [] }
        let lastFm = lastFmSongs.map { MusicDiscoveryResult(song: $0, score: 0, reasons: []) }
        return MusicDiscoveryEngine.mixed(
            seed: seed,
            sources: [lastFm, localResults],
            limit: 40,
            limits: .similarList
        )
    }

    private func detail(for result: MusicDiscoveryResult) -> String {
        if result.reasons.isEmpty { return "Last.fm" }
        return String(localized: LocalizedStringResource(stringLiteral: result.primaryReason.localizationKey))
    }

    private func loadLocal() async {
        guard let seed else {
            localResults = []
            return
        }
        if let cached = state.similarCache.localResults(for: seed.id) {
            localResults = cached
            return
        }
        guard isSettled, await NowPlayingCarouselExploreFace.canStartLookup() else { return }
        guard let computed = await MusicDiscoveryEngine.similarSongsAnswer(to: seed, in: library, limit: 30, fallback: .unanswered),
              !Task.isCancelled else { return }
        state.similarCache.storeLocalResults(computed, for: seed.id)
        localResults = computed
    }

    private func loadLastFm() async {
        guard let seed else { return }
        if let cached = state.similarCache.lastFmSongs(for: seed.id) {
            lastFmSongs = cached
            return
        }
        guard isSettled, !LastFmCredentialsStore.effectiveAPIKey().isEmpty,
              await NowPlayingCarouselExploreFace.canStartLookup() else { return }
        isLoadingLastFm = true
        defer { isLoadingLastFm = false }
        // 歌曲模型放掉了:在曲库目录里对(R1);目录答不了时不对,也不记成「没有」。
        guard let pool = await SimilarTrackLibrary.answering(library, fallback: .unanswered) else { return }
        let candidates = try? await AppServices.shared.similarTracks.fetchSimilar(
            to: seed,
            limit: 30,
            in: pool,
            excluding: library.dislikedSongIDs,
            includeUnmatched: false
        )
        guard !Task.isCancelled else { return }
        let songs = (candidates ?? []).compactMap(\.librarySong)
        state.similarCache.storeLastFmSongs(songs, for: seed.id)
        lastFmSongs = songs
    }

    /// 从 `first` 开始,后面接两路轮流排的相似歌曲。
    private func queue(startingWith first: Song) -> [Song] {
        guard let seed, let localResults else { return [first] }
        let lastFm = lastFmSongs.map { MusicDiscoveryResult(song: $0, score: 0, reasons: []) }
        let tail = MusicDiscoveryEngine.mixed(
            seed: first,
            sources: [lastFm, localResults],
            excluding: first.id == seed.id ? [] : [seed.id],
            limit: 40,
            limits: .similarList
        )
        return ([first] + tail.map(\.song)).filteredPlayable()
    }

    private func startQueue(_ queue: [Song]) {
        guard !queue.isEmpty else { return }
        player.shuffleEnabled = false
        Task { await player.play(queue: queue, startingAt: 0) }
    }

    private func startRadio() {
        guard let seed else { return }
        radio.toggle(from: seed, in: library, on: player, fromPlayerPage: true)
    }
}
#endif
