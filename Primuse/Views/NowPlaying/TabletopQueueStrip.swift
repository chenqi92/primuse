#if os(iOS)
import PrimuseKit
import SwiftUI

/// iPhone Duo 桌面半折时，播放页下半屏控件上方那一排「接下来播放」封面（几何与取哪几首见
/// `TabletopQueueStripPolicy`）。当前曲居中放大，左边露出刚放过的、右边露出接下来的；
/// 左右滑到哪一张停下就放那一首，点一张也放那一首。
struct TabletopQueueStrip: View {
    let player: AudioPlayerService

    var body: some View {
        // 取哪几首只在队列、当前曲变化时重算；滚动时逐帧变的状态在下一层，不带着这里重算。
        let items = TabletopQueueStripItem.items(for: player)
        GeometryReader { proxy in
            if items.count > 1,
               let metrics = TabletopQueueStripPolicy.metrics(
                   width: Double(proxy.size.width),
                   availableHeight: Double(proxy.size.height)
               ) {
                TabletopQueueStripScroller(
                    player: player,
                    items: items,
                    metrics: metrics,
                    width: proxy.size.width
                )
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
    }
}

private struct TabletopQueueStripScroller: View {
    let player: AudioPlayerService
    let items: [TabletopQueueStripItem]
    let metrics: TabletopQueueStripPolicy.Metrics
    let width: CGFloat

    @Environment(MusicLibrary.self) private var library
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 停在中间、或者正滑向中间的那一张（队列条目的身份）。
    @State private var focusedID: UUID?
    @State private var settler = ScrollSettler(.tabletopStrip, keepsAligned: true)
    /// 手指还在拖、或者松手后还在滑：这期间换了歌也不去抢滚动位置。换歌时自己挪过去的不算。
    @State private var isScrolling = false
    /// 划到、点到的那首没放成几次了。
    @State private var missedPlays = 0
    @State private var playRequest = 0

    /// 这一排此刻是哪几张、当前是哪一张。变了就重新摆。
    private struct Lineup: Equatable {
        let ids: [UUID]
        let currentID: UUID?
    }

    private var lineup: Lineup {
        Lineup(ids: items.map(\.id), currentID: items.first(where: \.isCurrent)?.id)
    }

    var body: some View {
        let side = CGFloat(metrics.coverSide)
        let metrics = metrics
        let lineup = lineup
        let grid = ScrollRestGrid(pitch: metrics.coverSide + metrics.spacing, count: items.count)
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                // 最多十来张，一次排好：惰性容器跳到中间时前面几张的位置是估的，会停偏。
                HStack(spacing: CGFloat(metrics.spacing)) {
                    ForEach(items) { item in
                        cover(item, side: side)
                            // 按离中线的远近缩小、变淡：居中那张是当前曲，两侧的越远越小。
                            .visualEffect { content, geometry in
                                tabletopStripEffect(content, geometry: geometry, metrics: metrics)
                            }
                            .onScrollVisibilityChange(threshold: 0.1) { isShown in
                                if isShown, !item.isCurrent { player.noteUpNextEntryShown(item.id) }
                            }
                    }
                }
                // 上下留出阴影，滚动区照内容的高度裁。
                .frame(height: side + 16)
            }
            .scrollIndicators(.hidden)
            // 第一张和最后一张也能停到正中间。
            .contentMargins(.horizontal, max(0, (width - side) / 2), for: .scrollContent)
            .frame(height: side + 16)
            .settlesOnSlots(settler, grid) { move in
                proxy.center(move.slot, of: lineup.ids)
            } report: { change in
                switch change {
                case .moving(let byHand):
                    if byHand { playRequest &+= 1 }
                    isScrolling = byHand
                case .passing:
                    break
                case .settled(let slot, let byHand):
                    isScrolling = false
                    // 手指划到哪一张停下才放那一首；连按几次下一首时，路过的不算。
                    guard byHand, let slot, items.indices.contains(slot) else { return }
                    focusedID = items[slot].id
                    if !items[slot].isCurrent { play(items[slot]) }
                }
            }
            .onChange(of: lineup, initial: true) { _, _ in follow(proxy, on: grid) }
            .onDisappear { playRequest &+= 1 }
            .onChange(of: missedPlays) { _, _ in follow(proxy, on: grid) }
        }
    }

    /// 按了上一首 / 下一首、放完自动换歌：把新的当前曲挪回中间。第一次出现直接放好，那时还没排好版，
    /// 由 `ScrollSettler` 记着补上。滑过去放的那首已经在中间，前后换了几张也让它留在原处。
    private func follow(_ proxy: ScrollViewProxy, on grid: ScrollRestGrid) {
        let lineup = lineup
        guard !isScrolling, let id = lineup.currentID, let slot = lineup.ids.firstIndex(of: id) else { return }
        let previous = focusedID.flatMap { lineup.ids.firstIndex(of: $0) }
        focusedID = id
        func center(_ slot: Int, animation: Animation? = nil) {
            settler.place(slot, on: grid, animation: animation) { proxy.center($0.slot, of: lineup.ids) }
        }
        guard let previous, previous != slot,
              let animation = PMMotion.selection.resolved(reduceMotion: reduceMotion) else { return center(slot) }
        // 换歌时前面几张也跟着换：先让刚才那张留在正中，下一拍再滑到新的这张。
        center(previous)
        Task {
            // 这一拍里又换了一首、或者手指按上去了，就不滑了。
            if !isScrolling, focusedID == id { center(slot, animation: animation) }
        }
    }

    private func cover(_ item: TabletopQueueStripItem, side: CGFloat) -> some View {
        let song = item.song
        let artist = library.artistDisplayName(for: song) ?? song.albumTitle ?? ""
        let title = player.spokenWordQueueTitle(for: song)
        return Button {
            guard !item.isCurrent else { return }
            play(item)
        } label: {
            CachedArtworkView(
                coverRef: song.coverArtFileName,
                songID: song.id,
                size: side,
                cornerRadius: 14,
                sourceID: song.sourceID,
                filePath: song.filePath,
                fileFormat: song.fileFormat
            )
            .frame(width: side, height: side)
            .shadow(color: .black.opacity(0.28), radius: 10, y: 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: artist.isEmpty ? title : "\(title), \(artist)"))
        .accessibilityAddTraits(item.isCurrent ? .isSelected : [])
    }

    private func play(_ item: TabletopQueueStripItem) {
        playRequest &+= 1
        let request = playRequest
        Task { @MainActor in
            guard request == playRequest, !isScrolling else { return }
            guard let index = item.resolvedIndex(in: player.queueEntries) else {
                missedPlays &+= 1
                return
            }
            guard index != player.currentIndex else { return }
            await player.playFromQueue(at: index)
            guard request == playRequest else { return }
            // 没切过去（音乐源连不上、用户在确认框里取消）就回到当前曲，别让中间停着一首没在放的歌。
            let entries = player.queueEntries
            if entries.indices.contains(player.currentIndex),
               entries[player.currentIndex].id != item.id,
               !isScrolling {
                missedPlays &+= 1
            }
        }
    }
}

/// 离正中越远越小、越淡。写成自由函数：`visualEffect` 的闭包不继承视图的 MainActor 隔离。
private func tabletopStripEffect(
    _ content: EmptyVisualEffect, geometry: GeometryProxy, metrics: TabletopQueueStripPolicy.Metrics
) -> some VisualEffect {
    let middle = geometry.size.width / 2
    let distance = middle - (geometry.bounds(of: .scrollView(axis: .horizontal))?.midX ?? middle)
    let scale = TabletopQueueStripPolicy.scale(forDistance: Double(distance), metrics: metrics)
    let emphasis = (scale - metrics.sideScale) / max(0.0001, 1 - metrics.sideScale)
    return content
        .scaleEffect(CGFloat(scale))
        .opacity(0.5 + 0.5 * emphasis)
}

/// 封面条里的一张：队列条目的身份、它此刻在队列里的下标、歌本身。
struct TabletopQueueStripItem: Identifiable {
    let id: UUID
    let queueIndex: Int
    let song: Song
    let isCurrent: Bool

    func resolvedIndex(in entries: [QueueEntry]) -> Int? {
        if entries.indices.contains(queueIndex), entries[queueIndex].id == id { return queueIndex }
        return entries.firstIndex { $0.id == id }
    }

    /// 刚放过的几首 + 当前曲 + 接下来的几首，与「播放队列」页同一套顺序（随机时按本轮的实际顺序）。
    /// 只取当前曲前后几首，不展开整条队列。
    @MainActor
    static func items(for player: AudioPlayerService) -> [TabletopQueueStripItem] {
        let entries = player.queueEntries
        let current = player.currentIndex
        guard entries.indices.contains(current) else { return [] }
        let shuffled = player.usesManagedShuffleOrder ? player.shuffledIndices : nil
        let position = player.shuffleAnchorPosition ?? player.shufflePosition
        let played = TabletopQueueStripPolicy.recentPlayedIndices(
            queueCount: entries.count,
            currentIndex: current,
            shuffledIndices: shuffled,
            shufflePosition: position,
            limit: TabletopQueueStripPolicy.playedLimit
        )
        let upcoming = QueuePresentationPolicy.firstCurrentRoundUpcomingIndices(
            queueCount: entries.count,
            currentIndex: current,
            shuffledIndices: shuffled,
            shufflePosition: position,
            limit: TabletopQueueStripPolicy.upcomingLimit
        )
        return TabletopQueueStripPolicy.stripIndices(
            played: played,
            currentIndex: current,
            upcoming: upcoming,
            queueCount: entries.count
        ).map { index in
            TabletopQueueStripItem(
                id: entries[index].id,
                queueIndex: index,
                song: index == current ? (player.currentSong ?? entries[index].song) : entries[index].song,
                isCurrent: index == current
            )
        }
    }
}

/// 封面条只预取当前轮后面的几首。完整队列仍由 QueueView 负责编辑、定位和续播。
struct DuoUpcomingGallery: View {
    let player: AudioPlayerService
    let items: [TabletopQueueStripItem]
    let showQueue: () -> Void
    @State private var playRequest = 0

    var body: some View {
        GeometryReader { geometry in
            let width = max(64, (geometry.size.width - 72 - 4 * 14 - 44) / 4)
            let showsTitles = geometry.size.height >= 68
            let height = max(0, geometry.size.height - (showsTitles ? 22 : 0))
            HStack(spacing: 14) {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 14) {
                        ForEach(items) { item in
                            Button {
                                playRequest &+= 1
                                let request = playRequest
                                Task { @MainActor in
                                    guard request == playRequest, let index = item.resolvedIndex(in: player.queueEntries),
                                          index != player.currentIndex else { return }
                                    await player.playFromQueue(at: index)
                                }
                            } label: {
                                VStack(spacing: 4) {
                                    CachedArtworkView(
                                        coverRef: item.song.coverArtFileName, songID: item.song.id, size: width, cornerRadius: 10,
                                        sourceID: item.song.sourceID, filePath: item.song.filePath,
                                        fileFormat: item.song.fileFormat, fillsProposedSize: true
                                    )
                                    .frame(width: width, height: height)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    if showsTitles {
                                        Text(verbatim: player.spokenWordQueueTitle(for: item.song)).font(.caption).lineLimit(1)
                                    }
                                }
                                .frame(width: width)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text(verbatim: player.spokenWordQueueTitle(for: item.song)))
                            .onAppear { player.noteUpNextEntryShown(item.id) }
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .onDisappear { playRequest &+= 1 }
                Button(action: showQueue) {
                    Image(systemName: "list.bullet").frame(width: 44, height: height).contentShape(Rectangle())
                }
                .accessibilityLabel(Text("a11y_queue"))
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 36)
        }
        .frame(minHeight: 48, maxHeight: 100)
        .padding(.vertical, 4)
        .accessibilityIdentifier("player.duo.gallery")
    }
}

extension TabletopQueueStripItem {
    @MainActor
    static func upcoming(for player: AudioPlayerService) -> [Self] {
        let entries = player.queueEntries
        guard entries.indices.contains(player.currentIndex) else { return [] }
        let indices = QueuePresentationPolicy.firstCurrentRoundUpcomingIndices(
            queueCount: entries.count, currentIndex: player.currentIndex,
            shuffledIndices: player.usesManagedShuffleOrder ? player.shuffledIndices : nil,
            shufflePosition: player.shuffleAnchorPosition ?? player.shufflePosition, limit: 16
        )
        return indices.map { Self(id: entries[$0].id, queueIndex: $0, song: entries[$0].song, isCurrent: false) }
    }
}
#endif
