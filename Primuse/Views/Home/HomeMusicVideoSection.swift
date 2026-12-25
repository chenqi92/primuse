import SwiftUI
import PrimuseKit

enum HomeMusicVideoMetrics {
    /// 一张 MV 卡多宽:手机上露出一张半,iPad 宽一档。骨架估高也按它。
    static func cardWidth(usesPadMetrics: Bool) -> CGFloat {
        usesPadMetrics ? 300 : 246
    }
}

/// 首页「MV」那一排挑哪几支(6c 单元 4 U1b)。
enum HomeMusicVideoPicks {
    /// 挑几支。铺成网格、又没调过条目数时多挑几支,宽画布上用来把最后一行补满;多挑的排在最后,前面那几支和先后不变,
    /// 开合时不用重挑。
    static func limit(shown: Int, style: HomeSectionLayoutStyle, isChosen: Bool) -> Int {
        style == .grid && !isChosen ? shown + 5 : shown
    }

    /// 歌曲模型在内存里时同以前,从 `musicVideoSongs` 挑;不在时候选(id、艺人、加入时间)从曲库目录读,与那份数组
    /// 同一些、同一先后,挑中的再按 id 取歌。目录答不了时为 nil(调用方留着上一排)。
    @MainActor
    static func picks(
        for request: MusicVideoRecommendationPolicy.Request, library: MusicLibrary, now: Date
    ) async -> [Song]? {
        guard let reader = PlaybackCatalogAccess.reader(for: library) else { return nil }
        do {
            let candidates = try await reader.read { try $0.musicVideoCandidates() }
            let ids = request.pickIDs(from: candidates, now: now)
            guard !ids.isEmpty else { return [] }
            let songs = try await reader.songsChunked(ids: ids, scope: .visibleMusic)
            let byID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return ids.compactMap { byID[$0] }
        } catch {
            plog("🎬 Home MV picks: catalog read failed (\(error))")
            return nil
        }
    }
}

/// 首页「MV」:按常听的艺人、新加进来的挑几支 MV(`MusicVideoRecommendationPolicy`),
/// 横着排、网格(手机上两列)或列表(界面编辑里选),点一支从它开始按 MV 连着放,和资料库 MV 页一样。
/// 曲库里没有 MV 时首页不画这一块。
struct HomeMusicVideoSection<Trailing: View>: View {
    let limit: Int
    /// 用户在界面编辑里调过的条目数,没调过是 nil:网格在宽画布上补满最后一行。
    var chosenCount: Int?
    var style: HomeSectionLayoutStyle = .carousel
    let usesPadMetrics: Bool
    /// 常听的艺人,越靠前越常听(首页「常听艺人」那一份)。
    let favoriteArtistIDs: [String]
    /// 最近放过的歌,刚看过的排到后面。
    let recentlyPlayedIDs: Set<String>
    /// 界面编辑里只看版面,不响应点击。
    var isInteractive = true
    @ViewBuilder let trailing: () -> Trailing

    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @State private var picks: [Song] = [] // crash-pattern: allow library-array-property bounded Home MV shelf picks (section item limit plus at most 5 that fill the last grid row)
    @State private var playlistSong: Song?

    var body: some View {
        let width = HomeMusicVideoMetrics.cardWidth(usesPadMetrics: usesPadMetrics)
        let request = MusicVideoRecommendationPolicy.Request(
            catalogRevision: library.musicVideoContentRevision, favoriteArtistIDs: favoriteArtistIDs,
            recentlyPlayedIDs: recentlyPlayedIDs, day: HomeHeroRecommendationPolicy.dayStamp(Date()),
            limit: HomeMusicVideoPicks.limit(shown: limit, style: style, isChosen: chosenCount != nil)
        )
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("home_section_music_videos")
                    .font(.title3)
                    .fontWeight(.bold)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                trailing()
            }
            .padding(.horizontal, 20)

            Group {
                switch style {
                case .carousel:
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 14) {
                            ForEach(picks) { song in
                                card(song, queue: picks[...]).frame(width: width)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 4)
                    }
                    .pmStopsAtVerticalBar()
                case .grid:
                    HomeSectionGrid(
                        section: .musicVideos, items: picks, chosenCount: chosenCount, baseCount: limit,
                        rowSpacing: 18, alignment: .leading
                    ) { song, shown in card(song, queue: shown) }
                    .padding(.horizontal, 20)
                    .pmCoversExtendUnderVerticalBar()
                case .list:
                    VStack(spacing: 0) {
                        ForEach(Array(picks.enumerated()), id: \.element.id) { index, song in
                            MusicVideoListRow(
                                song: song,
                                play: { MusicVideoPlayback.play(song, in: picks, player: player) },
                                addToPlaylist: { playlistSong = song }
                            )
                            if index < picks.count - 1 {
                                Divider().padding(.leading, 140)
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }
            .allowsHitTesting(isInteractive)
            .accessibilityIdentifier("home.musicVideos.shelf")
        }
        .task(id: request) {
            // 6c: 歌曲模型放掉时整份 MV 是空的:候选改从曲库目录读;答不了就留着这一排。
            let next = await HomeMusicVideoPicks.picks(for: request, library: library, now: Date())
            guard !Task.isCancelled, let next else { return }
            picks = next
        }
        .sheet(item: $playlistSong) { song in
            AddToPlaylistSheet(song: song)
        }
    }

    /// 点一支从它起连着放,`queue` 就是和它一起摆出来的那几支。
    private func card(_ song: Song, queue: ArraySlice<Song>) -> some View {
        MusicVideoCard(
            song: song,
            play: { MusicVideoPlayback.play(song, in: Array(queue), player: player) },
            addToPlaylist: { playlistSong = song }
        )
    }
}

/// 首页 MV 列表的一行:左边一小块画面(带时长),右边歌名、艺人。点一行从它开始放。
struct MusicVideoListRow: View {
    let song: Song
    let play: () -> Void
    let addToPlaylist: () -> Void

    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        let isCurrent = player.currentSong?.id == song.id
        PMScrollingButton(action: play) {
            HStack(spacing: 12) {
                MusicVideoThumbnail(song: song, artworkSize: 240, glyphSize: 18)
                    .frame(width: 128)
                    .overlay(alignment: .bottomTrailing) {
                        if song.duration > 0 {
                            Text(song.duration.formattedDuration)
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.black.opacity(0.5), in: Capsule())
                                .padding(5)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(song.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                        .lineLimit(2)
                    Text(library.artistDisplayName(for: song) ?? "—")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                // 暂停时点这一行会接着放,留着三角。两种图标占一样宽,切换时歌名不挪。
                if isCurrent && player.isPlaying {
                    SongRowPlayingWaveform(font: .title3)
                        .frame(minWidth: 26)
                } else {
                    Image(systemName: "play.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.tint)
                        .frame(minWidth: 26)
                }
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .contextMenu {
            Button(action: play) { Label("play", systemImage: "play.fill") }
                .disabled(!song.isPlayable)
            Button { player.insertNextInQueue([song]) } label: {
                Label("insert_next", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            .disabled(!song.isPlayable)
            Button { player.appendToQueue([song]) } label: {
                Label("add_to_queue", systemImage: "text.badge.plus")
            }
            .disabled(!song.isPlayable)
            Button(action: addToPlaylist) { Label("add_to_playlist", systemImage: "music.note.list") }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: song.title))
        .accessibilityAddTraits(.isButton)
    }
}
