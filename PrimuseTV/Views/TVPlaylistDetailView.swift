#if os(tvOS)
import SwiftUI
import PrimuseKit

/// 歌单详情，拼贴海报的样子：这张歌单各张专辑的封面斜着铺满整屏（`TVPlaylistCoverWall`），左下是杂志封面式的
/// 衬线大标题，右边曲目压在半透明的暗底上。上次从这张歌单听到一半时，那首的专辑在墙上亮一圈，右边的曲目一打开就滚到
/// 那一首、标着「上次听到这里」，左边问一句「继续播放 / 从头播放」，不选也没关系（各端同一套 `PlaylistResumePolicy`）。
/// 往右进曲目时焦点先落在那一首上。
struct TVPlaylistDetailView: View {
    @Environment(TVStore.self) private var store
    let playlist: TVPlaylist
    let openPlayer: () -> Void
    @State private var content: TVPlaylistDetailContent?
    @State private var failed = false
    @State private var request = 0
    @State private var offer: PlaylistResumePolicy.Offer?
    @State private var offerEvaluated = false
    @State private var resumeCover: PlaylistWallCover?
    @State private var enteredTracks = false
    /// 打开时焦点先落在左边的「继续播放」上，等它落稳了才让「往右进曲目先到上次那一首」生效：两处的默认焦点不抢。
    @State private var trackFocusArmed = false
    @FocusState private var focusedTrack: String?

    private var revision: String {
        let history = playlist.kind == .smart ? store.playHistoryRevision : 0
        return "\(request).\(store.library.playlistPendingRevision).\(store.libraryContentRevision).\(store.library.playlistCollectionRevision).\(store.library.libraryReviewRevision).\(history)"
    }

    var body: some View {
        let description = store.library.playlist(id: playlist.id)?.descriptionText ?? ""
        let ids = content?.songIDs ?? []
        let rows = content?.rows ?? []
        let excluded = playlist.kind == .disliked ? [] : store.library.dislikedSongIDs
        let (tint, tint2) = store.playlistTints(playlist)
        let resume = offer.flatMap { offer in
            offer.prompts ? TVPlaylistDetailResume(
                offer: offer, title: store.song(offer.songID)?.title ?? "",
                resume: { start { store.resumePlaylist(playlist.id, songIDs: ids, offer: offer) } },
                restart: { start { store.playPlaylistFromStart(playlist.id, songIDs: ids, shuffled: false) } }
            ) : nil
        }
        let covers = PlaylistCoverWallPolicy.promoting(resumeCover, in: content?.wall.covers ?? [])
        TVPlaylistDetailLayout(
            kicker: playlist.stageEyebrow.title, title: playlist.name, subtitle: description,
            count: content?.rows.count, canPlay: !ids.isEmpty, duration: content?.wall.duration ?? 0,
            albumCount: content?.wall.albumCount, tint: tint, tint2: tint2,
            covers: covers, litResume: resumeCover != nil && offer != nil,
            resume: resume, revealIndex: offer?.index,
            warmStartSongID: ids.skippingDisliked(excluded).first,
            retry: failed ? { request += 1 } : nil,
            play: { shuffled in start { store.playPlaylistFromStart(playlist.id, songIDs: ids, shuffled: shuffled) } }
        ) { size in
            TVPlaylistPoster(playlist: playlist, width: size.width, height: size.height, pixels: 1000)
        } accessory: {
            TVMedleyButton(songIDs: ids, onStarted: openPlayer)
        } rows: { proxy in
            TVPlaylistRows(count: rows.count, revealing: offer?.index, scroll: proxy, focus: $focusedTrack) { index, onFocus in
                if let entry = content?.pending[rows[index]] {
                    HStack(spacing: 24) {
                        Text("\(index + 1)").monospacedDigit()
                        Text(entry.title.isEmpty ? entry.externalID ?? String(localized: "unknown_title") : entry.title)
                        if !entry.artistLine.isEmpty { Text(entry.artistLine) }
                        Spacer()
                    }
                    .tvFont(.body).lineLimit(1).padding(20).foregroundStyle(TVColor.textMuted)
                    .background(focusedTrack == "\(index)" ? TVColor.surfaceStrong : TVColor.bg.opacity(0.62),
                                in: RoundedRectangle(cornerRadius: TVRadius.card, style: .continuous))
                    .focusable().focused($focusedTrack, equals: "\(index)")
                    .onChange(of: focusedTrack == "\(index)") { _, focused in
                        if focused { enteredTracks = true }
                        onFocus(focused)
                    }
                } else if let song = store.song(rows[index]) {
                    let isResume = index == offer?.index
                    VStack(alignment: .leading, spacing: 10) {
                        if isResume {
                            TVPlaylistResumeMarker(tint: tint)
                        }
                        TVSongRow(song: song, ordinal: index + 1, largestOrdinal: rows.count, playInList: { selected in
                            offer = nil
                            return store.playResolvedQueue(songIDs: ids.skippingDisliked(excluded, keeping: selected.id),
                                                           shuffled: store.shuffleEnabled, startingAt: selected.id, playlistID: playlist.id)
                        }, action: openPlayer, onFocusChanged: { focused in
                            if focused { enteredTracks = true }
                            onFocus(focused)
                        }, focusBinding: $focusedTrack, focusID: "\(index)", serverPlaylistID: playlist.id)
                        // 封面墙上的曲目：先垫一层暗底，字才不和后面的封面打架。上次那首垫取色。
                        .background(isResume ? tint.opacity(0.3) : TVColor.bg.opacity(0.62),
                                    in: RoundedRectangle(cornerRadius: TVRadius.card, style: .continuous))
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
                offer = store.playlistResumeOffer(playlist.id, songIDs: result.rows)
            }
            if let current = offer {
                offer = result?.visibleOffer(current)
                resumeCover = offer.flatMap { store.playlistWallCover(songID: $0.songID) }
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

/// 置灰条目占用行号，不进入播放队列、封面墙或总时长。
struct TVPlaylistDetailContent: Equatable {
    let rows: [String]
    let pending: [String: PlaylistPendingEntry]
    // crash-pattern: allow song-id-collection-property 单张歌单详情页的可见曲目，上界为单张歌单
    let songIDs: [String]
    let wall: TVPlaylistWallScan

    init(rows: [String], pending: [String: PlaylistPendingEntry] = [:], wall: TVPlaylistWallScan) {
        self.rows = rows
        self.pending = pending
        songIDs = pending.isEmpty ? rows : rows.filter { pending[$0] == nil }
        self.wall = wall
    }

    /// 匹配结果变化时只移动原来的标记，不能把续播目标换成占位或另一首歌。
    func visibleOffer(_ offer: PlaylistResumePolicy.Offer) -> PlaylistResumePolicy.Offer? {
        guard pending[offer.songID] == nil else { return nil }
        if rows.indices.contains(offer.index), rows[offer.index] == offer.songID { return offer }
        guard let index = rows.firstIndex(of: offer.songID) else { return nil }
        return .init(songID: offer.songID, index: index, position: offer.position, prompts: offer.prompts)
    }
}

extension TVStore {
    /// 详情只留下当前歌单的可见 ID，保留成员顺序和重复项。读取失败不能当作空歌单。
    func playlistDetailIDs(_ playlist: TVPlaylist) async -> [String]? {
        await playlistDetailContent(playlist)?.songIDs
    }

    /// 可见曲目连同封面墙：按批在主线程外读，一批至多 `LibraryScale.maxMaterializedRows` 首，读不出就是 nil。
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
        if playlist.kind == .smart || playlist.kind == .rated {
            // 匹配结果本来就只有可见的歌，顺序照匹配的；封面墙只读前面一段（`playlistWallScan`）。
            let wall = await playlistWallScan(members)
            guard !Task.isCancelled else { return nil }
            return TVPlaylistDetailContent(rows: members, wall: wall)
        }
        // 自己的歌单本来就要一批批读出可见的歌：顺手取封面、数专辑、加时长，不另读一遍。
        let waiting = library.pendingCloudEntries(forPlaylist: playlist.id)
        var rows: [String] = []
        var pending: [String: PlaylistPendingEntry] = [:]
        var wall = TVPlaylistWallScan(albumCount: 0, duration: 0)
        var albums = Set<String>()
        let page = LibraryScale.maxMaterializedRows
        for start in stride(from: 0, to: members.count, by: page) {
            let batch = Array(members[start..<min(start + page, members.count)])
            guard !Task.isCancelled, let visible = await library.visibleSongsOffTheMain(ids: batch) else { return nil }
            if visible.count == batch.count {
                rows.append(contentsOf: batch)
            } else {
                let playable = Set(visible.map(\.id))
                for id in batch {
                    if !playable.contains(id) {
                        guard let entry = library.pendingEntry(id: id) ?? waiting[id] else { continue }
                        pending[id] = entry
                    }
                    rows.append(id)
                }
            }
            for song in visible {
                let cover = PlaylistWallCover(song: song)
                if albums.insert(cover.id).inserted, wall.covers.count < PlaylistCoverWallPolicy.coverLimit {
                    wall.covers.append(cover)
                }
                wall.duration = (wall.duration ?? 0) + TimeInterval.sanitized(song.duration)
            }
        }
        wall.albumCount = albums.count
        return TVPlaylistDetailContent(rows: rows, pending: pending, wall: wall)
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
            kicker: PMString("ext.tv.playlists.appleMusic"), title: playlist.name, subtitle: playlist.curatorName,
            count: tracks?.count, duration: 0, albumCount: nil, tint: tint, tint2: tint2, covers: [], litResume: false,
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
        } rows: { _ in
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
                        .background(focused ? TVColor.surfaceStrong : TVColor.bg.opacity(0.62),
                                    in: .rect(cornerRadius: TVRadius.card))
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
            .foregroundStyle(tint.tvPrefersDarkText ? Color(hex: "#1b1816") : .white)
            .padding(.horizontal, 14).padding(.vertical, 6)
            .background(tint, in: Capsule())
            .padding(.leading, 8).padding(.top, 6)
    }
}

/// The consecutive rows of a track list that exist right now. A list normally starts at its first row and grows a page
/// at a time. Resuming far down starts half a page above that row instead of building every row before it, and grows
/// in both directions. Rows are always whole-list positions, so ids and row numbers do not depend on the window.
struct TVPlaylistRowWindow: Equatable {
    private var start: Int
    private var limit: Int

    init(revealing target: Int?, totalCount: Int) {
        let page = TVLongListPagingPolicy.pageSize
        let target = target.flatMap { $0 >= 0 && $0 < totalCount ? $0 : nil }
        // Within two pages the whole beginning is cheap to build: keep the list unbroken from the top.
        let start = target.map { $0 < page * 2 ? 0 : $0 - page / 2 } ?? 0
        self.start = start
        limit = TVLongListPagingPolicy.initialLimit(revealing: target.map { $0 - start }, totalCount: totalCount - start)
    }

    /// If the list shrank to before the window, falls back to its last page.
    func rows(totalCount: Int) -> Range<Int> {
        let total = max(totalCount, 0)
        let lower = start < total ? start : max(0, total - TVLongListPagingPolicy.pageSize)
        return lower..<(lower + TVLongListPagingPolicy.clamped(limit: limit, totalCount: total - lower))
    }

    mutating func focus(_ row: Int, totalCount: Int) {
        let shown = rows(totalCount: totalCount)
        start = shown.lowerBound
        limit = TVLongListPagingPolicy.limit(
            after: shown.count, focusedRow: row - start, totalCount: max(totalCount, 0) - start
        )
    }

    /// Adds the page above. Returns the row directly above the previous first one, where focus continues.
    mutating func revealEarlier(totalCount: Int) -> Int? {
        let shown = rows(totalCount: totalCount)
        guard shown.lowerBound > 0 else { return nil }
        start = max(0, shown.lowerBound - TVLongListPagingPolicy.pageSize)
        limit = shown.upperBound - start
        return shown.lowerBound - 1
    }

    /// The row to reveal moved because the list changed. `keepsRows`: the user is already among the rows, so none of
    /// them may be taken away for it.
    mutating func follow(_ target: Int, totalCount: Int, keepsRows: Bool) {
        guard target >= 0, target < totalCount else { return }
        let shown = rows(totalCount: totalCount)
        if target >= shown.lowerBound, target < shown.upperBound + TVLongListPagingPolicy.pageSize {
            focus(target, totalCount: totalCount)
        } else if !keepsRows {
            self = TVPlaylistRowWindow(revealing: target, totalCount: totalCount)
        }
    }
}

enum TVPlaylistRowsFocus {
    static let earlier = "playlist.rows.earlier"
}

/// The row above a window that starts partway down. Moving up onto it, or pressing it, adds the previous page and starts
/// passing focus to the row directly above the previous first one. If that fails, the target is kept: pressing again
/// tries the same row, instead of adding another page and skipping the rows in between.
struct TVPlaylistEarlierRow: Equatable {
    struct Transfer: Equatable {
        /// 约一秒半。设备忙着扫描、解封面时上面那一页排出来要多等一会儿;焦点离开「更早」那一行就停,不会抢焦点。
        static let attempts = 10
        let target: Int
        /// Tells a retry from the transfer that failed.
        let serial: Int

        /// A lazy row can take focus only after it has been scrolled into range and laid out, hence the pauses and the
        /// repetition. `isCurrent` turns false once focus has left the "earlier" row, wherever it went; from then on
        /// nothing scrolls or moves focus. Returns whether that happened before the attempts ran out.
        @MainActor
        func run(
            isCurrent: @MainActor () -> Bool,
            pause: @MainActor () async throws -> Void,
            scroll: @MainActor (Int) -> Void,
            focus: @MainActor (Int) -> Void
        ) async throws -> Bool {
            for _ in 0..<Self.attempts {
                try await pause()
                guard isCurrent() else { return true }
                scroll(target)
                try await pause()
                guard isCurrent() else { return true }
                focus(target)
                try await pause()
                guard isCurrent() else { return true }
            }
            return false
        }
    }

    private(set) var isFocused = false
    /// The transfer under way, if any. Focus leaving the row ends it.
    private(set) var transfer: Transfer?
    private var target: Int?
    private var serial = 0

    /// Stays while focused, even when there is nothing left above: a view holding focus is not removed.
    func isShown(above rows: Range<Int>) -> Bool {
        rows.lowerBound > 0 || isFocused
    }

    /// `fromRow`: a row had focus last, so this is a move up. Otherwise it is a plain button, so that entering the list
    /// next to it does not lead away from the resumed row and coming back after a failed transfer does not add a page.
    mutating func focusArrived(fromRow: Bool, window: inout TVPlaylistRowWindow, totalCount: Int) {
        isFocused = true
        guard fromRow else { return }
        target = nil
        reveal(in: &window, totalCount: totalCount)
    }

    mutating func focusLeft() {
        isFocused = false
        transfer = nil
    }

    mutating func reveal(in window: inout TVPlaylistRowWindow, totalCount: Int) {
        guard transfer == nil else { return }
        let shown = window.rows(totalCount: totalCount)
        // A target that is still there is one that the last transfer failed to reach.
        let isRetry = target.map { shown.contains($0) } ?? false
        if !isRetry {
            // Nothing above (the list shrank under the focused row): continue with the first row.
            target = window.revealEarlier(totalCount: totalCount) ?? shown.first
        }
        guard let target else { return }
        serial += 1
        transfer = Transfer(target: target, serial: serial)
    }

    mutating func transferFailed(_ failed: Transfer) {
        if transfer == failed { transfer = nil }
    }
}

/// Where focus has been in the track list. A plain reference: it changes with every step and must not re-evaluate the
/// rows.
private final class TVPlaylistRowTrail {
    private(set) var hasVisitedRow = false
    private var endsOnRow = false

    func enterRow() {
        hasVisitedRow = true
        endsOnRow = true
    }

    /// Returns whether a row had focus last.
    func enterEarlierRow() -> Bool {
        defer { endsOnRow = false }
        return endsOnRow
    }
}

// 同一首歌可以重复出现，用曲序区分每一行。只为焦点将要到达的行取歌曲。
struct TVPlaylistRows<Row: View>: View {
    let count: Int
    /// 打开时要滚到的那一行（上次听到的那首）：先把它渲染出来。
    let revealing: Int?
    let scroll: ScrollViewProxy?
    /// Rows are bound to it by position ("0", "1", …).
    let focus: FocusState<String?>.Binding?
    private let row: (Int, @escaping (Bool) -> Void) -> Row
    @State private var window: TVPlaylistRowWindow
    @State private var trail = TVPlaylistRowTrail()
    /// Changes only when focus enters or leaves the "earlier" row and when a transfer starts or fails.
    @State private var earlier = TVPlaylistEarlierRow()

    init(
        count: Int,
        revealing: Int? = nil,
        scroll: ScrollViewProxy? = nil,
        focus: FocusState<String?>.Binding? = nil,
        @ViewBuilder row: @escaping (Int, @escaping (Bool) -> Void) -> Row
    ) {
        self.count = count
        self.revealing = revealing
        self.scroll = scroll
        self.focus = focus
        self.row = row
        _window = State(initialValue: TVPlaylistRowWindow(revealing: revealing, totalCount: count))
    }

    var body: some View {
        let shown = window.rows(totalCount: count)
        VStack(alignment: .leading, spacing: 10) {
            if earlier.isShown(above: shown) {
                earlierRow(hidden: shown.lowerBound)
                    .id(TVPlaylistRowsFocus.earlier)
            }
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(shown, id: \.self) { index in
                    row(index) { focused in
                        guard focused else { return }
                        trail.enterRow()
                        window.focus(index, totalCount: count)
                    }
                    .id(index)
                }
            }
        }
        .focusSection()
        .onChange(of: revealing) { _, target in
            guard let target else { return }
            window.follow(target, totalCount: count, keepsRows: trail.hasVisitedRow)
        }
        .task(id: earlier.transfer) { await transferFocus() }
    }

    /// Same as the "earlier" row of `TVIndexedGrid`; see `TVPlaylistEarlierRow` for what it does when.
    private func earlierRow(hidden: Int) -> some View {
        TVFocusButton(
            radius: 14, scale: 1, lift: 0, action: { earlier.reveal(in: &window, totalCount: count) },
            onFocusChanged: { focused in
                if focused {
                    earlier.focusArrived(fromRow: trail.enterEarlierRow(), window: &window, totalCount: count)
                } else {
                    earlier.focusLeft()
                }
            },
            focusBinding: focus, focusID: TVPlaylistRowsFocus.earlier
        ) { focused in
            HStack(spacing: 12) {
                Image(systemName: "chevron.up").font(.system(size: 22, weight: .semibold))
                if hidden > 0 {
                    Text(verbatim: "1–\(hidden)").tvFont(.caption, weight: .semibold).monospacedDigit()
                }
            }
            .foregroundStyle(focused ? TVColor.onBrand : TVColor.textMuted)
            .frame(maxWidth: .infinity, minHeight: 40)
            .background(focused ? TVColor.brand : TVColor.surfaceSubtle, in: .rect(cornerRadius: 14))
        }
        .accessibilityLabel(Text(verbatim: "↑ 1–\(max(hidden, 1))"))
    }

    private func transferFocus() async {
        guard let transfer = earlier.transfer else { return }
        let movedOn: Bool
        do {
            movedOn = try await transfer.run(
                isCurrent: { earlier.transfer == transfer },
                pause: { try await Task.sleep(for: .milliseconds(50)) },
                scroll: { scroll?.scrollTo($0, anchor: .center) },
                focus: { focus?.wrappedValue = "\($0)" }
            )
        } catch { return }
        guard !movedOn else { return }
        // Focus is still on the "earlier" row, which the attempts scrolled away from. Back into view, to press it again.
        earlier.transferFailed(transfer)
        scroll?.scrollTo(TVPlaylistRowsFocus.earlier, anchor: .center)
    }
}

private enum TVPlaylistDetailFocus {
    static let primary = "playlist.detail.primary"
}

/// 详情页整屏：封面墙铺满（拼不成墙时是一张大图），左边从上到下压暗托住标题，右边压暗托住曲目。
private struct TVPlaylistDetailLayout<Fallback: View, Accessory: View, Rows: View>: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    var kicker: String
    var title: String
    var subtitle: String
    var count: Int?
    var canPlay = true
    var duration: TimeInterval
    var albumCount: Int?
    var tint: Color
    var tint2: Color
    var covers: [PlaylistWallCover]
    /// `covers` 的第一张是上次听到那首的专辑：墙上那一格亮起来。
    var litResume: Bool
    var resume: TVPlaylistDetailResume? = nil
    var revealIndex: Int? = nil
    var warmStartSongID: String? = nil
    var retry: (() -> Void)? = nil
    var play: (Bool) -> Void
    @ViewBuilder var fallback: (CGSize) -> Fallback
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var rows: (ScrollViewProxy) -> Rows
    @FocusState private var focusedButton: String?

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            GeometryReader { geometry in
                TVPlaylistCoverWall(covers: covers, size: geometry.size, columns: 9, tint: tint, tint2: tint2,
                                    highlight: litResume ? UnitPoint(x: 0.34, y: 0.34) : nil) {
                    fallback(geometry.size)
                }
            }
            .ignoresSafeArea()
            scrim.ignoresSafeArea()
            HStack(alignment: .bottom, spacing: 70) {
                info
                    .frame(width: 720, alignment: .bottomLeading)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .focusSection()
                trackColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .focusSection()
            }
            .foregroundStyle(TVColor.text)
            .padding(.leading, 10).padding(.vertical, 6)
            // 只有放得了时才有那颗按钮：空歌单、读取失败时不指定，焦点交给右边的「返回」「重试」。
            .defaultFocus($focusedButton, canPlay && (count ?? 0) > 0 && retry == nil ? TVPlaylistDetailFocus.primary : nil)
        }
        .onExitCommand { dismiss() }
    }

    /// 封面墙上的两层压暗：左边整列从上到下压深托住大标题，中间留一道让墙透出来，右边托住曲目。
    private var scrim: some View {
        let strength = colorScheme == .dark ? 1.0 : 1.08
        return ZStack {
            LinearGradient(stops: [
                .init(color: TVColor.bg.opacity(0.88 * strength), location: 0),
                .init(color: TVColor.bg.opacity(0.5 * strength), location: 0.36),
                .init(color: TVColor.bg.opacity(0.78 * strength), location: 0.56),
                .init(color: TVColor.bg.opacity(0.9 * strength), location: 1)
            ], startPoint: .leading, endPoint: .trailing)
            LinearGradient(stops: [
                .init(color: .clear, location: 0.42),
                .init(color: TVColor.bg.opacity(0.7), location: 1)
            ], startPoint: .top, endPoint: .bottom)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var specs: String {
        var parts: [String] = []
        if let count { parts.append(PMString("ext.tv.songsCount", count)) }
        if duration > 0 { parts.append(duration.formattedDuration) }
        if let albumCount, albumCount > 1 {
            parts.append(String(format: String(localized: "playlist_page_album_count_format"), albumCount))
        }
        return parts.joined(separator: "  ·  ")
    }

    private var info: some View {
        VStack(alignment: .leading, spacing: 14) {
            TVPlaylistKicker(text: kicker, tint: tint)

            Text(verbatim: title)
                .tvFont(size: 100, weight: .heavy, design: .serif, relativeTo: .largeTitle)
                .tracking(-2)
                .lineLimit(3)
                .minimumScaleFactor(0.5)
                .fixedSize(horizontal: false, vertical: true)
                .shadow(color: .black.opacity(0.35), radius: 18, y: 6)

            if !specs.isEmpty {
                Text(verbatim: specs)
                    .tvFont(size: 28, weight: .medium, relativeTo: .title3)
                    .foregroundStyle(TVColor.textMuted)
                    .monospacedDigit()
                    .lineLimit(1)
            }

            if !subtitle.isEmpty {
                Text(verbatim: subtitle)
                    .tvFont(size: 25, design: .serif, relativeTo: .body)
                    .foregroundStyle(TVColor.text.opacity(0.88))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let resume {
                TVPlaylistResumeLine(songID: resume.offer.songID, index: resume.offer.index, title: resume.title,
                                     position: resume.offer.position, tint: tint)
                    .padding(.top, 6)
            }

            if let count, count > 0, canPlay {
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
                                rows(proxy)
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
