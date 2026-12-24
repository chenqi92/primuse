#if os(tvOS)
import SwiftUI
import PrimuseKit

// MARK: - 歌单的取色、眉标与海报

extension TVStore {
    /// 歌单页的两种取色：「我喜欢」粉、星级按档、「不喜欢」灰；别的取封面里第一张已取过色的专辑，
    /// 还没取到就按歌单 id 给一组固定色（同一张歌单每次一样）。
    func playlistTints(_ playlist: TVPlaylist) -> (Color, Color) {
        switch playlist.kind {
        case .liked: return (Color(hex: "#d4386f"), Color(hex: "#4a1830"))
        case .rated:
            // 三档星级各一种：五星金、四星珊瑚、三星青。
            switch playlist.id {
            case "rating:5": return (Color(hex: "#d89a32"), Color(hex: "#4a3010"))
            case "rating:4": return (Color(hex: "#cf6a45"), Color(hex: "#47200f"))
            default: return (Color(hex: "#2f8c86"), Color(hex: "#10302e"))
            }
        case .disliked: return (Color(hex: "#6f6a66"), Color(hex: "#232120"))
        case .normal, .smart: break
        }
        for candidate in playlist.artworkCandidates.prefix(4) {
            if let albumID = song(candidate.songID)?.albumID, !albumID.isEmpty,
               let palette = artworkPalettes[albumID] {
                return (TVLibraryTint.color(palette.primary), TVLibraryTint.color(palette.secondary))
            }
        }
        return TVLibraryTint.colors(playlist.id)
    }

    /// 打开这张歌单时可以接着听的地方（`PlaylistResumePolicy`）。`songIDs` 是这张歌单眼前的顺序。
    func playlistResumeOffer(_ playlistID: String, songIDs: [String]) -> PlaylistResumePolicy.Offer? {
        PlaylistResumePolicy.offer(
            point: PlaylistResumeLedger.shared.point(for: playlistID),
            songIDs: songIDs,
            currentSongID: hasNowPlaying ? nowPlaying.songID : nil
        )
    }

    /// 「继续播放」：从记下的那一首（和那一秒）按歌单顺序接着放。
    @discardableResult
    func resumePlaylist(_ playlistID: String, songIDs: [String], offer: PlaylistResumePolicy.Offer) -> Bool {
        let excluded = playlistID == MusicLibrary.dislikedSongsPlaylistID ? [] : library.dislikedSongIDs
        playlistResume.arm(playlistID: playlistID, songID: offer.songID, position: offer.position)
        return playResolvedQueue(songIDs: songIDs.skippingDisliked(excluded, keeping: offer.songID), shuffled: false,
                                 startingAt: offer.songID, playlistID: playlistID)
    }

    /// 「从头播放」「随机播放」：整张歌单，跳过不喜欢的歌（「不喜欢的歌」这张本身不跳）。
    @discardableResult
    func playPlaylistFromStart(_ playlistID: String, songIDs: [String], shuffled: Bool) -> Bool {
        let excluded = playlistID == MusicLibrary.dislikedSongsPlaylistID ? [] : library.dislikedSongIDs
        return playResolvedQueue(songIDs: songIDs.skippingDisliked(excluded), shuffled: shuffled, playlistID: playlistID)
    }
}

extension TVPlaylist {
    /// 舞台和详情页左上角的眉标。
    var stageEyebrow: (title: String, symbol: String) {
        switch kind {
        case .liked: (String(localized: "playlist_liked_name"), LikeSymbolStyle.current.filled)
        case .rated: (PMString("ext.tv.playlists.rated"), "star.fill")
        case .smart: (String(localized: "smart_playlists_section"), "sparkles")
        case .disliked: (String(localized: "tab_playlists"), "hand.thumbsdown.fill")
        case .normal: (String(localized: "tab_playlists"), "music.note.list")
        }
    }

    /// 没有封面图可用、要画字形的几种（「我喜欢」、星级、「不喜欢」）。
    var drawsGlyphArtwork: Bool { kind == .liked || kind == .rated || kind == .disliked }
}

/// 歌单的海报：有图的画封面（自选、上传或曲目拼贴，同 `TVPlaylistArtworkView`），「我喜欢」、星级、「不喜欢」画一张取色渐变加大字形。
/// 舞台背景、详情页背景和卡片都用它；`pixels` 限制解码尺寸（背景会被羽化，不需要原图那么清楚）。
struct TVPlaylistPoster: View {
    @Environment(TVStore.self) private var store
    let playlist: TVPlaylist
    let width: CGFloat
    let height: CGFloat
    var pixels: Int? = nil

    var body: some View {
        if playlist.drawsGlyphArtwork {
            let (tint, tint2) = store.playlistTints(playlist)
            let side = min(width, height)
            // 铺满半屏的背景上字形收小、压淡，只作底纹；卡片大小时照旧醒目。
            let backdrop = side > 600
            ZStack {
                LinearGradient(colors: [tint, tint2], startPoint: .topLeading, endPoint: .bottomTrailing)
                RadialGradient(colors: [.white.opacity(0.22), .clear], center: .init(x: 0.3, y: 0.25),
                               startRadius: 4, endRadius: side * 0.8)
                Image(systemName: playlist.stageEyebrow.symbol)
                    .font(.system(size: side * (backdrop ? 0.22 : 0.38), weight: .medium))
                    .foregroundStyle(.white.opacity(backdrop ? 0.42 : 0.92))
                    .shadow(color: .black.opacity(0.25), radius: side * 0.05, y: side * 0.03)
                    // 背景画布比舞台高出一截：字形往上挪进舞台那一段，不压在下面的方块后面。
                    .offset(y: backdrop ? -height * 0.12 : 0)
            }
            .frame(width: width, height: height)
            .accessibilityHidden(true)
        } else {
            TVPlaylistArtworkView(playlist: playlist, size: width, height: height, pixelLimit: pixels)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - 「上次听到这里」

/// 舞台和详情页上的那一小块：那首歌的封面（取色描边）、「上次听到第 N 首」、歌名和听到的时间。只是提示，不要求选。
struct TVPlaylistResumeLine: View {
    @Environment(TVStore.self) private var store
    let songID: String
    let index: Int
    let title: String
    let position: Double
    let tint: Color

    var body: some View {
        let song = store.song(songID)
        let album = song.flatMap(store.albumOf)
        HStack(alignment: .center, spacing: 16) {
            TVArtworkView(coverKey: album?.id ?? songID, artist: album?.artist ?? song?.artist ?? "",
                          album: album?.title ?? "", songID: songID, coverRef: song?.coverRef,
                          tint: album?.tint ?? tint, tint2: album?.tint2 ?? .black,
                          glyph: album?.glyph ?? "♪", size: 64, radius: 8)
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(tint.tvLifted(0.55), lineWidth: 3)
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: String(format: String(localized: "playlist_resume_heading_format"), index + 1))
                    .tvFont(.caption, weight: .semibold)
                    .foregroundStyle(TVColor.text)
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(verbatim: title)
                        .tvFont(.caption)
                        .foregroundStyle(TVColor.textMuted)
                        .lineLimit(1)
                    if position > 0 {
                        Text(verbatim: TVFmt.time(position))
                            .tvFont(.meta, weight: .semibold)
                            .monospacedDigit()
                            .foregroundStyle(TVColor.text.opacity(0.88))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3)
                            .background(TVColor.surfaceStrong, in: Capsule())
                            .fixedSize()
                    }
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// 舞台和详情页标题上面那一行：一道取色短线加字距拉开的小字（杂志封面的栏目名）。
struct TVPlaylistKicker: View {
    let text: String
    let tint: Color

    var body: some View {
        HStack(spacing: 14) {
            Rectangle().fill(tint.tvLifted(0.5)).frame(width: 44, height: 2).accessibilityHidden(true)
            Text(verbatim: text)
                .tvFont(.caption, weight: .semibold)
                .tracking(3)
                .foregroundStyle(tint.tvLifted(0.6))
                .lineLimit(1)
        }
    }
}

// MARK: - 封面墙要的数据

/// 一张歌单前面一段的封面（按专辑去重）、专辑数和总时长。歌单比 `PlaylistCoverWallPolicy.scanLimit` 长时
/// 只看前面那一段，专辑数和时长不算（nil），不为一面墙读完整张。
struct TVPlaylistWallScan: Equatable {
    var covers: [PlaylistWallCover] = []
    var albumCount: Int?
    var duration: TimeInterval?
}

extension TVStore {
    /// 在主线程外读这张歌单前面一段的歌，取封面墙要的东西。
    func playlistWallScan(_ songIDs: [String]) async -> TVPlaylistWallScan {
        let scanLimit = PlaylistCoverWallPolicy.scanLimit
        let prefix = Array(songIDs.prefix(scanLimit))
        guard !prefix.isEmpty, let songs = await library.visibleSongsOffTheMain(ids: prefix, limit: scanLimit) else {
            return TVPlaylistWallScan()
        }
        let whole = songIDs.count <= scanLimit
        return TVPlaylistWallScan(
            covers: PlaylistCoverWallPolicy.covers(from: songs),
            albumCount: whole ? Set(songs.map { PlaylistWallCover(song: $0).id }).count : nil,
            duration: whole ? songs.reduce(0) { $0 + TimeInterval.sanitized($1.duration) } : nil
        )
    }

    /// 墙上要亮的那一格：上次听到那首的专辑。
    func playlistWallCover(songID: String) -> PlaylistWallCover? {
        library.visibleSong(id: songID).map(PlaylistWallCover.init(song:))
    }
}

// MARK: - 歌单页的主舞台

/// 歌单页顶上要放哪一张：最近从歌单里听、还能接着听的那张；没有就是「我喜欢」。
struct TVPlaylistFeature: Equatable {
    let playlist: TVPlaylist
    // crash-pattern: allow song-id-collection-property 主舞台那一张歌单的可见曲目，上界为单张歌单
    let songIDs: [String]
    let offer: PlaylistResumePolicy.Offer?
    let resumeTitle: String?
    let wall: TVPlaylistWallScan
    /// 主舞台下面「歌单续播」那一排（不含舞台上这一张），至多 `TVPlaylistProgress.limit` 张。
    let inProgress: [TVPlaylistProgress]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.playlist.id == rhs.playlist.id && lhs.playlist.name == rhs.playlist.name && lhs.playlist.count == rhs.playlist.count
            && lhs.offer == rhs.offer && lhs.resumeTitle == rhs.resumeTitle && lhs.wall == rhs.wall
            && lhs.playlist.artworkSignature == rhs.playlist.artworkSignature && lhs.inProgress == rhs.inProgress
    }
}

extension TVPlaylistFeature {
    /// Where focus lands when the page is entered from the tab bar. With nothing to play, Play and Shuffle are
    /// disabled and cannot take focus, so Open is the only stage button that can.
    var entryFocusID: String {
        offer == nil && songIDs.isEmpty ? TVPlaylistsStage.FocusID.open : TVPlaylistsStage.FocusID.primary
    }
}

/// 「歌单续播」里的一张：听到第几首、一共几首。
struct TVPlaylistProgress: Identifiable, Equatable {
    static let limit = 6
    let playlist: TVPlaylist
    let index: Int
    let total: Int
    var id: String { playlist.id }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.playlist.id == rhs.playlist.id && lhs.playlist.name == rhs.playlist.name && lhs.index == rhs.index && lhs.total == rhs.total
            && lhs.playlist.artworkSignature == rhs.playlist.artworkSignature
    }
}

extension TVStore {
    /// 主舞台：最近几张记着进度的歌单里，第一张还在、那首还在、值得问一句的；都不是就放「我喜欢」。
    /// 顺带排出「歌单续播」，再在主线程外读舞台那张的封面墙。
    func playlistFeature(candidates: [TVPlaylist], liked: TVPlaylist) async -> TVPlaylistFeature {
        var featured: (TVPlaylist, [String], PlaylistResumePolicy.Offer)?
        var inProgress: [TVPlaylistProgress] = []
        for point in PlaylistResumeLedger.shared.recent(limit: TVPlaylistProgress.limit + 2) {
            guard let playlist = candidates.first(where: { $0.id == point.playlistID }) else { continue }
            let ids = await playlistTrackIDsOffTheMain(playlist)
            guard let offer = playlistResumeOffer(playlist.id, songIDs: ids) else { continue }
            if featured == nil, offer.prompts {
                featured = (playlist, ids, offer)
            } else if inProgress.count < TVPlaylistProgress.limit {
                inProgress.append(TVPlaylistProgress(playlist: playlist, index: offer.index, total: ids.count))
            }
        }
        let playlist = featured?.0 ?? liked
        let ids = featured?.1 ?? playlistTrackIDs(liked)
        let offer = featured?.2
        var wall = await playlistWallScan(ids)
        if let offer {
            wall.covers = PlaylistCoverWallPolicy.promoting(playlistWallCover(songID: offer.songID), in: wall.covers)
        }
        return TVPlaylistFeature(
            playlist: playlist, songIDs: ids, offer: offer, resumeTitle: offer.flatMap { song($0.songID)?.title },
            wall: wall, inProgress: inProgress
        )
    }
}

/// 歌单页顶上的全出血舞台，拼贴海报的样子：这张歌单各张专辑的封面斜着铺成一面墙（靠右，往左淡进底色），
/// 左边是栏目名、衬线大标题和「上次听到」那一小块。背景钉在屏幕上、往下滚时压暗，同首页新风格（`TVStageBackdrop`）。
struct TVPlaylistsStage: View {
    @Environment(TVStore.self) private var store
    let feature: TVPlaylistFeature
    let room: TVHomeStageRoom
    let focus: FocusState<String?>.Binding
    let openPlayer: () -> Void
    let open: (TVPlaylist) -> Void

    static let height: CGFloat = 600

    enum FocusID {
        static let primary = "playlists.stage.primary"
        static let secondary = "playlists.stage.secondary"
        static let open = "playlists.stage.open"
    }

    var body: some View {
        let playlist = feature.playlist
        let (tint, tint2) = store.playlistTints(playlist)
        GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            let height = max(1, geometry.size.height)
            ZStack(alignment: .leading) {
                TVStageBackdrop(
                    artID: playlist.id + "#" + playlist.artworkSignature + "#" + (feature.wall.covers.first?.id ?? ""),
                    tint: tint, tint2: tint2, width: width, stageHeight: height, room: room, artworkFraction: 0.8
                ) { canvas in
                    TVPlaylistCoverWall(
                        covers: feature.wall.covers, size: CGSize(width: canvas.artworkWidth, height: canvas.height),
                        columns: 7, tint: tint, tint2: tint2,
                        highlight: feature.offer == nil ? nil : UnitPoint(x: 0.5, y: 0.32)
                    ) {
                        TVPlaylistPoster(playlist: playlist, width: canvas.artworkWidth, height: canvas.height, pixels: 900)
                    }
                }

                VStack(alignment: .leading, spacing: 14) {
                    TVPlaylistKicker(
                        text: feature.offer == nil ? playlist.stageEyebrow.title : String(localized: "playlist_page_continue_eyebrow"),
                        tint: tint
                    )

                    Text(verbatim: playlist.name)
                        .tvFont(size: 92, weight: .heavy, design: .serif, relativeTo: .largeTitle)
                        .tracking(-1.5)
                        .lineLimit(2)
                        .minimumScaleFactor(0.55)
                        .shadow(color: .black.opacity(0.35), radius: 18, y: 6)

                    Text(verbatim: specs)
                        .tvFont(size: 28, weight: .medium, relativeTo: .title3)
                        .foregroundStyle(TVColor.textMuted)
                        .monospacedDigit()
                        .lineLimit(1)

                    if let offer = feature.offer {
                        TVPlaylistResumeLine(songID: offer.songID, index: offer.index, title: feature.resumeTitle ?? "",
                                             position: offer.position, tint: tint)
                            .padding(.top, 4)
                    }

                    actions
                        .padding(.top, 10)
                }
                .foregroundStyle(TVColor.text)
                .frame(width: min(760, width * 0.42), alignment: .leading)
                .padding(.leading, TVSpace.pageH)
                .padding(.bottom, 10)
            }
            .frame(width: width, height: height)
        }
        .frame(maxWidth: .infinity)
        .frame(height: Self.height)
        .focusSection()
    }

    /// 「42 首 · 2 小时 51 分 · 来自 18 张专辑」：大歌单只看了前面一段时不写后两项。
    private var specs: String {
        var parts = [PMString("ext.tv.songsCount", feature.playlist.count)]
        if let duration = feature.wall.duration, duration > 0 { parts.append(duration.formattedDuration) }
        if let albums = feature.wall.albumCount, albums > 1 {
            parts.append(String(format: String(localized: "playlist_page_album_count_format"), albums))
        }
        return parts.joined(separator: "  ·  ")
    }

    private var actions: some View {
        let playlist = feature.playlist
        let ids = feature.songIDs
        return TVButtonFlow(spacing: 12, lineSpacing: 12) {
            if let offer = feature.offer {
                TVPillButton(title: String(localized: "playlist_resume_continue"), systemImage: "play.fill", style: .solid,
                             focusBinding: focus, focusID: FocusID.primary) {
                    if store.resumePlaylist(playlist.id, songIDs: ids, offer: offer) { openPlayer() }
                }
                .tvFocusedSpeculativeWarmStart { _ in offer.songID }
                .accessibilityIdentifier("tv.playlists.stage.resume")
                TVPillButton(title: String(localized: "playlist_resume_restart"), systemImage: "arrow.counterclockwise",
                             focusBinding: focus, focusID: FocusID.secondary) {
                    if store.playPlaylistFromStart(playlist.id, songIDs: ids, shuffled: false) { openPlayer() }
                }
            } else {
                TVPillButton(title: PMString("ext.tv.home.playAll"), systemImage: "play.fill", style: .solid,
                             focusBinding: focus, focusID: FocusID.primary) {
                    if store.playPlaylistFromStart(playlist.id, songIDs: ids, shuffled: false) { openPlayer() }
                }
                .tvFocusedSpeculativeWarmStart { _ in ids.first }
                .disabled(ids.isEmpty)
                TVPillButton(title: PMString("ext.tv.home.shuffle"), systemImage: "shuffle",
                             focusBinding: focus, focusID: FocusID.secondary) {
                    if store.playPlaylistFromStart(playlist.id, songIDs: ids, shuffled: true) { openPlayer() }
                }
                .disabled(ids.isEmpty)
            }
            TVPillButton(title: String(localized: "playlist_open"), systemImage: "list.bullet",
                         focusBinding: focus, focusID: FocusID.open) {
                open(playlist)
            }
            .accessibilityIdentifier("tv.playlists.stage.open")
        }
    }
}
#endif
