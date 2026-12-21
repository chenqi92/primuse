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

/// 舞台和详情页上的那一行：取色竖条、「上次听到第 N 首」、歌名和听到的时间。只是提示，不要求选。
struct TVPlaylistResumeLine: View {
    let index: Int
    let title: String
    let position: Double
    let tint: Color

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(tint)
                .frame(width: 4, height: 46)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: String(format: String(localized: "playlist_resume_heading_format"), index + 1))
                    .tvFont(.caption, weight: .semibold)
                    .foregroundStyle(TVColor.textMuted)
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(verbatim: title)
                        .tvFont(size: 26, design: .serif, relativeTo: .body)
                        .foregroundStyle(TVColor.text)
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

/// 歌单封面左下角的「继续听」：这张歌单记着听到一半（不是刚从第一首开头放起）。只看本机的记录和第一首，不为每张卡算整张歌单。
struct TVPlaylistContinueBadge: View {
    @Environment(TVStore.self) private var store
    let playlist: TVPlaylist

    var body: some View {
        if let point = PlaylistResumeLedger.shared.point(for: playlist.id), hasProgress(point) {
            VStack {
                Spacer(minLength: 0)
                HStack {
                    Label(String(localized: "playlist_page_continue_eyebrow"), systemImage: "play.circle.fill")
                        .tvFont(.meta, weight: .semibold)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.black.opacity(0.55), in: Capsule())
                    Spacer(minLength: 0)
                }
            }
            .padding(12)
            .accessibilityHidden(true)
        }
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

// MARK: - 歌单页的主舞台

/// 歌单页顶上要放哪一张：最近从歌单里听、还能接着听的那张；没有就是「我喜欢」。
struct TVPlaylistFeature: Equatable {
    let playlist: TVPlaylist
    // crash-pattern: allow song-id-collection-property 主舞台那一张歌单的可见曲目，上界为单张歌单
    let songIDs: [String]
    let offer: PlaylistResumePolicy.Offer?
    let resumeTitle: String?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.playlist.id == rhs.playlist.id && lhs.playlist.count == rhs.playlist.count
            && lhs.offer == rhs.offer && lhs.resumeTitle == rhs.resumeTitle
            && lhs.playlist.artworkSignature == rhs.playlist.artworkSignature
    }
}

extension TVStore {
    /// 主舞台：最近几张记着进度的歌单里，第一张还在、那首还在、值得问一句的；都不是就放「我喜欢」。
    func playlistFeature(candidates: [TVPlaylist], liked: TVPlaylist) -> TVPlaylistFeature {
        for point in PlaylistResumeLedger.shared.recent(limit: 6) {
            guard let playlist = candidates.first(where: { $0.id == point.playlistID }) else { continue }
            let ids = playlistTrackIDs(playlist)
            guard let offer = playlistResumeOffer(playlist.id, songIDs: ids), offer.prompts else { continue }
            return TVPlaylistFeature(playlist: playlist, songIDs: ids, offer: offer, resumeTitle: song(offer.songID)?.title)
        }
        return TVPlaylistFeature(playlist: liked, songIDs: playlistTrackIDs(liked), offer: nil, resumeTitle: nil)
    }
}

/// 歌单页顶上的全出血舞台，和首页新风格的主舞台同一套：海报铺满靠右、取色光晕、钉在屏幕上的背景、衬线大标题。
/// 有能接着听的歌单时问一句「继续播放 / 从头播放」，没有就是「我喜欢」。
struct TVPlaylistsStage: View {
    @Environment(TVStore.self) private var store
    let feature: TVPlaylistFeature
    let room: TVHomeStageRoom
    let focus: FocusState<String?>.Binding
    let openPlayer: () -> Void
    let open: (TVPlaylist) -> Void

    static let height: CGFloat = 540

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
                    artID: playlist.id + "#" + playlist.artworkSignature,
                    tint: tint, tint2: tint2, width: width, stageHeight: height, room: room
                ) { canvas in
                    TVPlaylistPoster(playlist: playlist, width: canvas.artworkWidth, height: canvas.height, pixels: 900)
                }

                VStack(alignment: .leading, spacing: 14) {
                    Label(feature.offer == nil ? playlist.stageEyebrow.title : String(localized: "playlist_page_continue_eyebrow"),
                          systemImage: feature.offer == nil ? playlist.stageEyebrow.symbol : "play.circle.fill")
                        .tvFont(.caption, weight: .semibold)
                        .foregroundStyle(TVColor.text.opacity(0.85))
                        .lineLimit(1)

                    Text(verbatim: playlist.name)
                        .tvFont(size: 72, weight: .bold, design: .serif, relativeTo: .largeTitle)
                        .tracking(-0.8)
                        .lineLimit(2)
                        .minimumScaleFactor(0.66)

                    Text(verbatim: PMString("ext.tv.songsCount", playlist.count))
                        .tvFont(size: 30, weight: .medium, relativeTo: .title3)
                        .foregroundStyle(TVColor.textMuted)
                        .monospacedDigit()

                    if let offer = feature.offer {
                        TVPlaylistResumeLine(index: offer.index, title: feature.resumeTitle ?? "",
                                             position: offer.position, tint: tint)
                            .padding(.top, 2)
                    }

                    actions(tint: tint)
                        .padding(.top, 10)
                }
                .foregroundStyle(TVColor.text)
                .frame(width: min(900, width * 0.5), alignment: .leading)
                .padding(.leading, TVSpace.pageH)
                .padding(.bottom, 10)
            }
            .frame(width: width, height: height)
        }
        .frame(maxWidth: .infinity)
        .frame(height: Self.height)
        .focusSection()
    }

    private func actions(tint: Color) -> some View {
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
