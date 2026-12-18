#if os(tvOS)
import SwiftUI
import PrimuseKit

struct TVPlaylistDetailView: View {
    @Environment(TVStore.self) private var store
    let playlist: TVPlaylist
    let openPlayer: () -> Void
    @State private var destination: TVBrowseDestination?
    @State private var failed = false
    @State private var request = 0
    @FocusState private var focusedTrack: String?

    private var revision: String {
        let history = playlist.kind == .smart ? store.playHistoryRevision : 0
        return "\(request).\(store.libraryContentRevision).\(store.library.playlistCollectionRevision).\(store.library.libraryReviewRevision).\(history)"
    }

    var body: some View {
        let description = store.library.playlist(id: playlist.id)?.descriptionText ?? ""
        let ids = destination?.songIDs ?? []
        let excluded = playlist.kind == .disliked ? [] : store.library.dislikedSongIDs
        TVPlaylistDetailLayout(title: playlist.name, subtitle: description,
                               count: destination == nil ? nil : ids.count,
                               warmStartSongID: ids.skippingDisliked(excluded).first,
                               retry: failed ? { request += 1 } : nil,
                               play: { shuffled in
            if store.playResolvedQueue(songIDs: ids.skippingDisliked(excluded), shuffled: shuffled, playlistID: playlist.id) {
                openPlayer()
            }
        }) {
            if playlist.kind == .liked || playlist.kind == .rated {
                let liked = playlist.kind == .liked
                let tint = liked ? Color.pink : Color.orange
                ZStack {
                    LinearGradient(colors: [tint, tint.opacity(0.44)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                        .background(.black)
                    Image(systemName: liked ? LikeSymbolStyle.current.filled : "star.fill")
                        .font(.system(size: 130, weight: .medium)).foregroundStyle(.white)
                }
            } else {
                TVPlaylistArtworkView(playlist: playlist, size: 340, height: 340)
            }
        } accessory: {
            TVMedleyButton(songIDs: ids, onStarted: openPlayer)
        } rows: {
            TVPlaylistRows(count: ids.count) { index, onFocus in
                if let song = store.song(ids[index]) {
                    TVSongRow(song: song, ordinal: index + 1, largestOrdinal: ids.count, playInList: { selected in
                        store.playResolvedQueue(songIDs: ids.skippingDisliked(excluded, keeping: selected.id),
                                                shuffled: store.shuffleEnabled, startingAt: selected.id, playlistID: playlist.id)
                    }, action: openPlayer, onFocusChanged: onFocus, focusBinding: $focusedTrack, focusID: "\(index)", serverPlaylistID: playlist.id)
                }
            }
        }
        .task(id: revision) {
            failed = false
            let result = await store.playlistDetailIDs(playlist)
            guard !Task.isCancelled else { return }
            failed = result == nil
            destination = result.map { TVBrowseDestination(id: playlist.id, title: playlist.name, songIDs: $0) }
        }
    }
}

extension TVStore {
    /// 详情只留下当前歌单的可见 ID，保留成员顺序和重复项。读取失败不能当作空歌单。
    func playlistDetailIDs(_ playlist: TVPlaylist) async -> [String]? {
        switch playlist.kind {
        case .smart:
            guard let rule = library.smartPlaylists.first(where: { $0.id == playlist.id }) else { return nil }
            return await SmartPlaylistEngine.matchedSongIDsReportingFailure(rule, in: library, history: .shared)
        case .rated:
            return playlistTrackIDs(playlist)
        case .normal, .liked, .disliked:
            guard let members = await library.playlistMemberIDsOffTheMain(playlist.id) else { return nil }
            var result: [String] = []
            let page = LibraryScale.maxMaterializedRows
            for start in stride(from: 0, to: members.count, by: page) {
                let batch = Array(members[start..<min(start + page, members.count)])
                guard !Task.isCancelled, let visible = await library.visibleSongsOffTheMain(ids: batch) else { return nil }
                result.append(contentsOf: visible.map(\.id))
            }
            return result
        }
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
        TVPlaylistDetailLayout(title: playlist.name, subtitle: playlist.curatorName,
                               count: tracks?.count, retry: failed ? { request += 1 } : nil,
                               play: { shuffled in
            store.playAppleMusicPlaylist(playlist, shuffled: shuffled)
            openPlayer()
        }) {
            TVAppleMusicArtwork(url: playlist.artworkURL, glyph: "music.note.list", side: 340, radius: 20)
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
                            VStack(alignment: .leading, spacing: 5) {
                                Text(song.title).tvFont(.rowTitle).lineLimit(1)
                                Text(song.artist).tvFont(.caption).foregroundStyle(TVColor.textMuted).lineLimit(1)
                            }
                            Spacer()
                        }
                        .padding(20).background(focused ? TVColor.cardElev : TVColor.card, in: .rect(cornerRadius: 16))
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

// 同一首歌可以重复出现，用曲序区分每一行。只为焦点将要到达的行取歌曲。
private struct TVPlaylistRows<Row: View>: View {
    let count: Int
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
            }
        }
    }
}

private struct TVPlaylistDetailLayout<Artwork: View, Accessory: View, Rows: View>: View {
    @Environment(\.dismiss) private var dismiss
    var title: String
    var subtitle: String
    var count: Int?
    var warmStartSongID: String? = nil
    var retry: (() -> Void)? = nil
    var play: (Bool) -> Void
    @ViewBuilder var artwork: () -> Artwork
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var rows: () -> Rows

    var body: some View {
        ZStack {
            TVAmbientBackdrop(strength: 0.42)
            HStack(alignment: .top, spacing: 70) {
                VStack(alignment: .leading, spacing: 22) {
                    artwork()
                        .frame(width: 340, height: 340)
                        .clipShape(.rect(cornerRadius: 20))
                        .shadow(color: .black.opacity(0.22), radius: 24, y: 14)
                        .accessibilityHidden(true)
                    Text(title).tvFont(.pageTitle).lineLimit(2).minimumScaleFactor(0.74)
                    if let count {
                        Text(PMString("ext.tv.songsCount", count)).tvFont(.body).foregroundStyle(TVColor.textMuted)
                        if count > 0 {
                            HStack(spacing: 18) {
                                TVPillButton(title: PMString("ext.tv.home.playAll"), systemImage: "play.fill", style: .solid) {
                                    play(false)
                                }
                                .tvFocusedSpeculativeWarmStart { _ in warmStartSongID }
                                TVPillButton(title: PMString("ext.tv.home.shuffle"), systemImage: "shuffle") { play(true) }
                            }
                            accessory()
                        }
                    }
                    if !subtitle.isEmpty {
                        Text(subtitle).tvFont(.caption).foregroundStyle(TVColor.textMuted).lineLimit(4)
                    }
                }
                .frame(width: 600, alignment: .leading)
                .focusSection()
                Group {
                    if let retry {
                        TVPillButton(title: String(localized: "retry"), systemImage: "arrow.clockwise", action: retry)
                    } else if let count {
                        if count == 0 {
                            TVEmptyState(icon: "music.note.list", title: String(localized: "no_songs"),
                                         subtitle: "", actionTitle: String(localized: "back"),
                                         actionIcon: "chevron.backward", action: { dismiss() })
                        } else {
                            ScrollView {
                                rows().padding(.horizontal, 20).padding(.vertical, 36)
                            }
                            .tvScrollEdgeFade()
                        }
                    } else {
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .focusSection()
            }
            .foregroundStyle(TVColor.text)
            .padding(.horizontal, 90).padding(.vertical, 36)
        }
        .onExitCommand { dismiss() }
    }
}
#endif
