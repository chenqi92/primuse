#if os(tvOS)
import SwiftUI
import PrimuseKit

/// 歌单详情：和首页新风格同一套样子。歌单海报从左边铺满整屏高、往右羽化，衬线大标题、取色光晕；右边是曲目。
/// 上次从这张歌单听到一半时，右边的曲目一打开就滚到那一首、标着「上次听到这里」，左边问一句「继续播放 / 从头播放」，
/// 不选也没关系（各端同一套 `PlaylistResumePolicy`）。往右进曲目时焦点先落在那一首上。
struct TVPlaylistDetailView: View {
    @Environment(TVStore.self) private var store
    let playlist: TVPlaylist
    let openPlayer: () -> Void
    @State private var content: TVPlaylistDetailContent?
    @State private var failed = false
    @State private var request = 0
    @State private var offer: PlaylistResumePolicy.Offer?
    @State private var offerEvaluated = false
    @State private var enteredTracks = false
    /// 打开时焦点先落在左边的「继续播放」上，等它落稳了才让「往右进曲目先到上次那一首」生效：两处的默认焦点不抢。
    @State private var trackFocusArmed = false
    @FocusState private var focusedTrack: String?

    private var revision: String {
        let history = playlist.kind == .smart ? store.playHistoryRevision : 0
        return "\(request).\(store.libraryContentRevision).\(store.library.playlistCollectionRevision).\(store.library.libraryReviewRevision).\(history)"
    }

    var body: some View {
        let description = store.library.playlist(id: playlist.id)?.descriptionText ?? ""
        let ids = content?.songIDs ?? []
        let excluded = playlist.kind == .disliked ? [] : store.library.dislikedSongIDs
        let (tint, tint2) = store.playlistTints(playlist)
        let resume = offer.flatMap { offer in
            offer.prompts ? TVPlaylistDetailResume(
                offer: offer, title: store.song(offer.songID)?.title ?? "",
                resume: { start { store.resumePlaylist(playlist.id, songIDs: ids, offer: offer) } },
                restart: { start { store.playPlaylistFromStart(playlist.id, songIDs: ids, shuffled: false) } }
            ) : nil
        }
        TVPlaylistDetailLayout(
            eyebrow: playlist.stageEyebrow, title: playlist.name, subtitle: description,
            count: content == nil ? nil : ids.count, duration: content?.duration ?? 0,
            tint: tint, tint2: tint2, artID: playlist.id + "#" + playlist.artworkSignature,
            resume: resume, revealIndex: offer?.index,
            warmStartSongID: ids.skippingDisliked(excluded).first,
            retry: failed ? { request += 1 } : nil,
            play: { shuffled in start { store.playPlaylistFromStart(playlist.id, songIDs: ids, shuffled: shuffled) } }
        ) { size in
            TVPlaylistPoster(playlist: playlist, width: size.width, height: size.height, pixels: 1000)
        } accessory: {
            TVMedleyButton(songIDs: ids, onStarted: openPlayer)
        } rows: {
            TVPlaylistRows(count: ids.count, revealing: offer?.index) { index, onFocus in
                if let song = store.song(ids[index]) {
                    VStack(alignment: .leading, spacing: 10) {
                        if index == offer?.index {
                            TVPlaylistResumeMarker(tint: tint)
                        }
                        TVSongRow(song: song, ordinal: index + 1, largestOrdinal: ids.count, playInList: { selected in
                            offer = nil
                            return store.playResolvedQueue(songIDs: ids.skippingDisliked(excluded, keeping: selected.id),
                                                           shuffled: store.shuffleEnabled, startingAt: selected.id, playlistID: playlist.id)
                        }, action: openPlayer, onFocusChanged: { focused in
                            if focused { enteredTracks = true }
                            onFocus(focused)
                        }, focusBinding: $focusedTrack, focusID: "\(index)", serverPlaylistID: playlist.id)
                    }
                }
            }
            .defaultFocus($focusedTrack, trackFocusArmed && !enteredTracks ? offer.map { "\($0.index)" } : nil,
                          priority: .userInitiated)
        }
        .task(id: offer?.index) {
            guard offer != nil, !trackFocusArmed else { return }
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            trackFocusArmed = true
        }
        .task(id: revision) {
            failed = false
            let result = await store.playlistDetailContent(playlist)
            guard !Task.isCancelled else { return }
            failed = result == nil
            content = result
            // 打开时问一次；放着这张歌单时智能歌单会跟着听歌记录变，不再回头重问。
            if let result, !offerEvaluated {
                offerEvaluated = true
                offer = store.playlistResumeOffer(playlist.id, songIDs: result.songIDs)
            }
        }
    }

    /// 从这一页开始放：成功了就收起「继续播放」的提问，盖上播放页。
    private func start(_ play: () -> Bool) {
        guard play() else { return }
        offer = nil
        openPlayer()
    }
}

/// 详情页要的东西：可见曲目（保留成员顺序和重复项）和总时长。
struct TVPlaylistDetailContent: Equatable {
    // crash-pattern: allow song-id-collection-property 单张歌单详情页的可见曲目，上界为单张歌单
    let songIDs: [String]
    let duration: TimeInterval
}

extension TVStore {
    /// 详情只留下当前歌单的可见 ID，保留成员顺序和重复项。读取失败不能当作空歌单。
    func playlistDetailIDs(_ playlist: TVPlaylist) async -> [String]? {
        await playlistDetailContent(playlist)?.songIDs
    }

    /// 可见曲目连同总时长：按批在主线程外读，一批至多 `LibraryScale.maxMaterializedRows` 首，读不出就是 nil。
    func playlistDetailContent(_ playlist: TVPlaylist) async -> TVPlaylistDetailContent? {
        let members: [String]
        switch playlist.kind {
        case .smart:
            guard let rule = library.smartPlaylists.first(where: { $0.id == playlist.id }),
                  let matched = await SmartPlaylistEngine.matchedSongIDsReportingFailure(rule, in: library, history: .shared)
            else { return nil }
            members = matched
        case .rated:
            members = playlistTrackIDs(playlist)
        case .normal, .liked, .disliked:
            guard let stored = await library.playlistMemberIDsOffTheMain(playlist.id) else { return nil }
            members = stored
        }
        let page = LibraryScale.maxMaterializedRows
        if playlist.kind == .smart || playlist.kind == .rated {
            // 匹配结果本来就只有可见的歌，顺序照匹配的；总时长只在一批读得完时才算，大的不为一行字多读几万首。
            guard members.count <= page else { return TVPlaylistDetailContent(songIDs: members, duration: 0) }
            let visible = await library.visibleSongsOffTheMain(ids: members) ?? []
            guard !Task.isCancelled else { return nil }
            return TVPlaylistDetailContent(
                songIDs: members, duration: visible.reduce(0) { $0 + TimeInterval.sanitized($1.duration) }
            )
        }
        var result: [String] = []
        var duration: TimeInterval = 0
        for start in stride(from: 0, to: members.count, by: page) {
            let batch = Array(members[start..<min(start + page, members.count)])
            guard !Task.isCancelled, let visible = await library.visibleSongsOffTheMain(ids: batch) else { return nil }
            result.append(contentsOf: visible.map(\.id))
            duration += visible.reduce(0) { $0 + TimeInterval.sanitized($1.duration) }
        }
        return TVPlaylistDetailContent(songIDs: result, duration: duration)
    }
}

struct TVApplePlaylistDetail: View {
    @Environment(TVStore.self) private var store
    let playlist: AppleMusicPlaylistHit
    let openPlayer: () -> Void
    @State private var tracks: [TVAppleMusicPlayer.PlaylistRow]?
    @State private var failed = false
    @State private var request = 0

    var body: some View {
        let (tint, tint2) = TVLibraryTint.colors(playlist.id)
        TVPlaylistDetailLayout(
            eyebrow: (PMString("ext.tv.playlists.appleMusic"), "music.note.list"),
            title: playlist.name, subtitle: playlist.curatorName,
            count: tracks?.count, duration: 0, tint: tint, tint2: tint2, artID: playlist.id,
            retry: failed ? { request += 1 } : nil,
            play: { shuffled in
                store.playAppleMusicPlaylist(playlist, shuffled: shuffled)
                openPlayer()
            }
        ) { size in
            TVAppleMusicArtwork(url: playlist.artworkURL, glyph: "music.note.list", side: max(size.width, size.height), radius: 0)
                .frame(width: size.width, height: size.height)
                .clipped()
        } accessory: {
            EmptyView()
        } rows: {
            if let tracks {
                TVPlaylistRows(count: tracks.count) { index, onFocus in
                    let song = tracks[index]
                    TVFocusButton(scale: 1.02, lift: 0, action: {
                        store.playAppleMusicPlaylist(playlist, startingAt: song.id)
                        openPlayer()
                    }, onFocusChanged: onFocus) { focused in
                        HStack(spacing: 22) {
                            Text(verbatim: "\(index + 1)").tvFont(.caption).monospacedDigit()
                                .foregroundStyle(TVColor.textFaint)
                                .frame(minWidth: 36, alignment: .trailing)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(song.title).tvFont(.rowTitle).lineLimit(1)
                                Text(song.artist).tvFont(.caption).foregroundStyle(TVColor.textMuted).lineLimit(1)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 22).padding(.vertical, 18)
                        .background(focused ? TVColor.surfaceStrong : TVColor.card, in: .rect(cornerRadius: TVRadius.card))
                    }
                }
            }
        }
        .task(id: request) {
            failed = false
            let result = try? await TVAppleMusicPlayer.libraryPlaylistRows(id: playlist.id)
            guard !Task.isCancelled else { return }
            tracks = result
            failed = result == nil
        }
    }
}

/// 详情页左下那一句「上次听到第 N 首」和两颗按钮要的东西。
struct TVPlaylistDetailResume {
    let offer: PlaylistResumePolicy.Offer
    let title: String
    let resume: () -> Void
    let restart: () -> Void
}

/// 曲目列表里上次停下的那一首上面的小标签。
private struct TVPlaylistResumeMarker: View {
    let tint: Color

    var body: some View {
        Label(String(localized: "playlist_resume_marker"), systemImage: "clock.arrow.circlepath")
            .tvFont(.meta, weight: .semibold)
            .foregroundStyle(TVColor.text)
            .padding(.horizontal, 14).padding(.vertical, 6)
            .background(tint.opacity(0.55), in: Capsule())
            .padding(.leading, 8).padding(.top, 6)
    }
}

// 同一首歌可以重复出现，用曲序区分每一行。只为焦点将要到达的行取歌曲。
private struct TVPlaylistRows<Row: View>: View {
    let count: Int
    /// 打开时要滚到的那一行（上次听到的那首）：先把它渲染出来。
    var revealing: Int? = nil
    @ViewBuilder let row: (Int, @escaping (Bool) -> Void) -> Row
    @State private var limit = TVLongListPagingPolicy.pageSize

    var body: some View {
        let shown = TVLongListPagingPolicy.clamped(limit: limit, totalCount: count)
        LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(0..<shown, id: \.self) { index in
                row(index) { focused in
                    if focused {
                        limit = TVLongListPagingPolicy.limit(after: shown, focusedRow: index, totalCount: count)
                    }
                }
                .id(index)
            }
        }
        .focusSection()
        .onChange(of: revealing, initial: true) { _, target in
            guard let target else { return }
            limit = max(limit, TVLongListPagingPolicy.initialLimit(revealing: target, totalCount: count))
        }
    }
}

/// 详情页整屏的样子：左边海报铺满整屏高并往右羽化，取色光晕，左下托字、右边托曲目的暗晕。不随焦点和滚动动。
private struct TVPlaylistDetailBackdrop<Poster: View>: View {
    let tint: Color
    let tint2: Color
    let artID: String
    @ViewBuilder let poster: (CGSize) -> Poster
    @Environment(\.colorScheme) private var colorScheme

    private static var posterHorizontalStops: [Gradient.Stop] {
        [
            .init(color: .white, location: 0),
            .init(color: .white, location: 0.42),
            .init(color: .white.opacity(0.55), location: 0.7),
            .init(color: .clear, location: 1)
        ]
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let dark = colorScheme == .dark
            let posterSize = CGSize(width: max(1, size.width * 0.6), height: max(1, size.height))
            ZStack(alignment: .topLeading) {
                TVColor.bg
                RadialGradient(colors: [tint.opacity(dark ? 0.44 : 0.22), .clear], center: .init(x: 0.78, y: 0.16),
                               startRadius: 10, endRadius: size.width * 0.52)
                RadialGradient(colors: [tint2.opacity(dark ? 0.42 : 0.2), .clear], center: .init(x: 0.24, y: 0.9),
                               startRadius: 10, endRadius: size.width * 0.46)
                poster(posterSize)
                    .frame(width: posterSize.width, height: posterSize.height)
                    .clipped()
                    .mask {
                        LinearGradient(stops: Self.posterHorizontalStops, startPoint: .leading, endPoint: .trailing)
                    }
                    .id(artID)
                    .transition(.opacity)
                // 左下托住标题和按钮。
                LinearGradient(stops: [
                    .init(color: .clear, location: 0.34),
                    .init(color: TVColor.bg.opacity(dark ? 0.55 : 0.62), location: 0.72),
                    .init(color: TVColor.bg.opacity(dark ? 0.86 : 0.9), location: 1)
                ], startPoint: .top, endPoint: .bottom)
                RadialGradient(colors: [TVColor.bg.opacity(dark ? 0.6 : 0.72), .clear], center: .init(x: 0.18, y: 0.82),
                               startRadius: 20, endRadius: size.width * 0.4)
                // 右边托住曲目：海报到这里已经淡没，再压一点，长列表才不花。
                LinearGradient(stops: [
                    .init(color: .clear, location: 0.38),
                    .init(color: TVColor.bg.opacity(dark ? 0.46 : 0.56), location: 0.6),
                    .init(color: TVColor.bg.opacity(dark ? 0.6 : 0.68), location: 1)
                ], startPoint: .leading, endPoint: .trailing)
            }
            .frame(width: size.width, height: size.height)
            .drawingGroup()
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private enum TVPlaylistDetailFocus {
    static let primary = "playlist.detail.primary"
}

private struct TVPlaylistDetailLayout<Poster: View, Accessory: View, Rows: View>: View {
    @Environment(\.dismiss) private var dismiss
    var eyebrow: (title: String, symbol: String)
    var title: String
    var subtitle: String
    var count: Int?
    var duration: TimeInterval
    var tint: Color
    var tint2: Color
    var artID: String
    var resume: TVPlaylistDetailResume? = nil
    var revealIndex: Int? = nil
    var warmStartSongID: String? = nil
    var retry: (() -> Void)? = nil
    var play: (Bool) -> Void
    @ViewBuilder var poster: (CGSize) -> Poster
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var rows: () -> Rows
    @FocusState private var focusedButton: String?

    var body: some View {
        ZStack {
            TVPlaylistDetailBackdrop(tint: tint, tint2: tint2, artID: artID, poster: poster)
            HStack(alignment: .bottom, spacing: 70) {
                info
                    .frame(width: 700, alignment: .bottomLeading)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .focusSection()
                trackColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .focusSection()
            }
            .foregroundStyle(TVColor.text)
            .padding(.leading, 10).padding(.trailing, 0).padding(.vertical, 6)
            // 只有放得了时才有那颗按钮：空歌单、读取失败时不指定，焦点交给右边的「返回」「重试」。
            .defaultFocus($focusedButton, (count ?? 0) > 0 && retry == nil ? TVPlaylistDetailFocus.primary : nil)
        }
        .onExitCommand { dismiss() }
    }

    private var specs: String {
        var parts: [String] = []
        if let count { parts.append(PMString("ext.tv.songsCount", count)) }
        if duration > 0 { parts.append(duration.formattedDuration) }
        return parts.joined(separator: "  ·  ")
    }

    private var info: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(eyebrow.title, systemImage: eyebrow.symbol)
                .tvFont(.caption, weight: .semibold)
                .foregroundStyle(TVColor.text.opacity(0.9))
                .lineLimit(1)
                .padding(.horizontal, 16).padding(.vertical, 7)
                .background(TVColor.bg.opacity(0.44), in: Capsule())

            Text(verbatim: title)
                .tvFont(size: 76, weight: .bold, design: .serif, relativeTo: .largeTitle)
                .tracking(-0.8)
                .lineLimit(3)
                .minimumScaleFactor(0.6)
                .fixedSize(horizontal: false, vertical: true)

            if !specs.isEmpty {
                Text(verbatim: specs)
                    .tvFont(size: 28, weight: .medium, relativeTo: .title3)
                    .foregroundStyle(TVColor.textMuted)
                    .monospacedDigit()
            }

            if !subtitle.isEmpty {
                HStack(alignment: .top, spacing: 14) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(tint.opacity(0.85))
                        .frame(width: 4)
                    Text(verbatim: subtitle)
                        .tvFont(size: 23, design: .serif, relativeTo: .caption)
                        .foregroundStyle(TVColor.text.opacity(0.86))
                        .lineLimit(3)
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
            }

            if let resume {
                TVPlaylistResumeLine(index: resume.offer.index, title: resume.title,
                                     position: resume.offer.position, tint: tint)
                    .padding(.top, 6)
            }

            if let count, count > 0 {
                buttons(resume: resume)
                    .padding(.top, 12)
            }
        }
    }

    private func buttons(resume: TVPlaylistDetailResume?) -> some View {
        TVButtonFlow(spacing: 12, lineSpacing: 12) {
            if let resume {
                TVPillButton(title: String(localized: "playlist_resume_continue"), systemImage: "play.fill", style: .solid,
                             focusBinding: $focusedButton, focusID: TVPlaylistDetailFocus.primary, action: resume.resume)
                    .tvFocusedSpeculativeWarmStart { _ in resume.offer.songID }
                    .accessibilityIdentifier("tv.playlist.detail.resume")
                TVPillButton(title: String(localized: "playlist_resume_restart"), systemImage: "arrow.counterclockwise",
                             action: resume.restart)
                    .accessibilityIdentifier("tv.playlist.detail.restart")
            } else {
                TVPillButton(title: PMString("ext.tv.home.playAll"), systemImage: "play.fill", style: .solid,
                             focusBinding: $focusedButton, focusID: TVPlaylistDetailFocus.primary) { play(false) }
                    .tvFocusedSpeculativeWarmStart { _ in warmStartSongID }
            }
            TVPillButton(title: PMString("ext.tv.home.shuffle"), systemImage: "shuffle") { play(true) }
            accessory()
        }
    }

    private var trackColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if let retry {
                    VStack(alignment: .leading, spacing: 20) {
                        Spacer()
                        TVPillButton(title: String(localized: "retry"), systemImage: "arrow.clockwise", action: retry)
                        Spacer()
                    }
                } else if let count {
                    if count == 0 {
                        TVEmptyState(icon: "music.note.list", title: String(localized: "no_songs"),
                                     subtitle: "", actionTitle: String(localized: "back"),
                                     actionIcon: "chevron.backward", action: { dismiss() })
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView(.vertical, showsIndicators: false) {
                                rows()
                                    .padding(.horizontal, 20)
                                    .padding(.top, 40)
                                    .padding(.bottom, TVScrollEdgeFade.bottom)
                            }
                            .tvScrollEdgeFade()
                            .task(id: revealIndex) {
                                // 等行先排出来再滚：上次停下的那一首放到中间。
                                guard let revealIndex else { return }
                                try? await Task.sleep(for: .milliseconds(120))
                                guard !Task.isCancelled else { return }
                                proxy.scrollTo(revealIndex, anchor: .center)
                            }
                        }
                    }
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
#endif
