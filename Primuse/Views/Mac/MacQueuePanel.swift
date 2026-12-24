#if os(macOS)
import SwiftUI
import PrimuseKit

/// 右侧 slide-in 队列面板,模仿 Apple Music 的「正在播放」队列。跟 sheet
/// 版 (`QueueView`) 唯一的区别是布局——侧栏紧贴 detail 右边,不劫持
/// 整个窗口。内部 list / 拖拽逻辑跟 sheet 版保持一致,源数据来自同一个
/// AudioPlayerService。
struct MacQueuePanel: View {
    var onClose: () -> Void

    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    // 同 iOS 的 QueueView: 拖拽预览宿主要用, 行里的 CachedArtworkView 同时读
    // MusicLibrary 与 SourceManager。
    @Environment(SourceManager.self) private var sourceManager
    @State private var dropTarget: QueueReorderOccurrenceID?
    @FocusState private var focusedUpcomingID: QueueReorderOccurrenceID?
    /// 已播放最多画几首(从最近的往前数),点「显示更早的」往上加一页。
    @State private var historyLimit = QueueHistoryLayout.pageSize

    var body: some View {
        let isEmpty = player.queueEntries.isEmpty
        VStack(spacing: 0) {
            header(isEmpty: isEmpty)
            list
            // 空队列时「清除已播放 / 保存为歌单」都无事可做, 整条底栏不画。
            if !isEmpty {
                footer
            }
        }
        // 面板永远占满右侧整列: 空态只有一小块内容, 不撑满的话会缩成一个灰块
        // 悬在窗口中间, 上下露出正文的底色。
        .frame(maxHeight: .infinity, alignment: .top)
        // 容器不另起名字: 里面的标题「队列」已经标成标题, 再起一遍旁白会连读两次。
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("macQueuePanel")
        .background {
            ZStack {
                NSVisualEffectBackdrop(material: .sidebar, blending: .behindWindow)
                Rectangle().fill(PMColor.sidebarGlass.opacity(0.6))
            }
            // 播放页开着时标题栏褪透明, 面板的底和分隔线一直接到窗口顶。
            .macExtendsUnderTitleBar()
            .ignoresSafeArea()
        }
        .overlay(alignment: .leading) {
            Rectangle().fill(PMColor.divider).frame(width: 0.5)
                .macExtendsUnderTitleBar()
                .ignoresSafeArea(edges: .vertical)
        }
    }

    // MARK: - List

    @ViewBuilder
    private var list: some View {
        let entries = player.queueEntries
        if entries.isEmpty {
            emptyState
        } else {
            // currentIndex 在切歌/换队列瞬间可能越界, 钳到合法区间。
            let cur = min(max(player.currentIndex, 0), entries.count - 1)
            let currentEntry = entries[cur]
            // In shuffle mode raw queue offsets are not playback history: Played
            // and Up Next follow the player's real traversal order of this round.
            // 分段(默认)或「播放列表保持」时的一整列,见 `QueueListOrder`。
            let list = player.queueList(historyLimit: historyLimit)
            let layout = list.layout
            let order = list.order
            // 播完后自动续上的相似歌曲单独一段,和自己排的歌分开。
            let upNext = QueueContinuationPolicy.splitUpcoming(list.upcoming) {
                player.isAutoContinuationEntry($0.entry)
            }
            let revealsCurrent = player.currentSong != nil && layout.revealsCurrentOnAppear
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    // A large library can put thousands of songs in the queue.
                    // Eager stacks instantiate every row (including its artwork)
                    // as soon as the panel opens, which made a 2K-song queue add
                    // roughly 600 MB of resident memory. Each section's rows stay
                    // lazy (`QueueSectionStack`) so only visible artwork is decoded
                    // and retained.
                    // 几段本身用普通的 VStack 叠:段若也是惰性的,没露出来的已播放只能按估计的高度排,
                    // 定位到正在播放后往上翻,一行行建出来、估计一路在改,整列跟着跳。
                    // 保持时整张一列不分段,行接着行。
                    VStack(alignment: .leading, spacing: order.showsSectionHeaders ? 12 : 0) {
                        // 从上往下:已播放 → 正在播放 → 接下来(见 `QueueHistoryLayout`)。
                        if layout.playedCount > 0 {
                            historySection(list.rowsBeforeCurrent, layout: layout, order: order)
                        }

                        if let current = player.currentSong {
                            queueSection(title: order.showsSectionHeaders ? "now_playing" : nil, accent: true) {
                                queueRow(entry: currentEntry, ordinal: layout.currentOrdinal, totalCount: layout.totalCount, displayedSong: current, isPlaying: true)
                                    .id(currentEntry.id)
                            }
                            .id(Self.nowPlayingAnchor)
                        }

                        if !upNext.queued.isEmpty {
                            queueSection(title: order.showsSectionHeaders ? "up_next" : nil) {
                                ForEach(EnumeratedRows(upNext.queued), id: \.element.id) { index, entry in
                                    upcomingRow(entry, currentEntryID: currentEntry.id, ordinal: layout.upcomingOrdinal(offset: index), totalCount: layout.totalCount)
                                }
                            }
                        }
                        if !upNext.autoplay.isEmpty {
                            queueSection(title: "queue_autoplay_section") {
                                ForEach(EnumeratedRows(upNext.autoplay), id: \.element.id) { index, entry in
                                    upcomingRow(entry, currentEntryID: currentEntry.id, ordinal: layout.upcomingOrdinal(offset: upNext.queued.count + index), totalCount: layout.totalCount)
                                }
                            }
                            .padding(.top, order.showsSectionHeaders ? 0 : 12)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 14)
                }
                // 「已播放」排在最上面, 听了一阵再打开面板, 看到的是一屏旧歌。
                // 打开时直接停在正在播放这一段, 往上翻才是历史, 和 Apple Music 一样; 保持时正在播放停在中间。
                // 只在打开时(停稳之前, 见 `QueueRevealSettling`)和换排法时定位, 面板开着时切歌不去抢用户正在看的位置。
                // 已播放只画最近一段, 惰性列表找定位目标时不会把整库的旧歌逐格建一遍。
                .revealsCurrentQueueEntryOnAppear(revealsCurrent) {
                    revealCurrent(proxy, order: order)
                }
                .onChange(of: order) { _, newOrder in
                    revealCurrent(proxy, order: newOrder)
                }
            }
        }
    }

    private func revealCurrent(_ proxy: ScrollViewProxy, order: QueueListOrder) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            proxy.scrollTo(Self.nowPlayingAnchor, anchor: order.centersCurrentOnReveal ? .center : .top)
        }
    }

    /// 已播放:最早的在上,刚放完的紧挨正在播放。更早的收在顶上的「显示更早的」里,点一下往上加一页。
    /// 保持时这一段只是列表里排在正在播放前面的那些:不带标题、不压暗。
    private func historySection(_ played: [QueuePresentationEntry], layout: QueueHistoryLayout, order: QueueListOrder) -> some View {
        QueueSectionStack {
            if order.showsSectionHeaders { sectionTitle("played", accent: false) }
            if layout.nextRevealCount > 0 {
                PMScrollingButton {
                    historyLimit = layout.expandedHistoryLimit
                } label: {
                    Label("queue_show_earlier \(layout.nextRevealCount)", systemImage: "chevron.up")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(PMColor.brand)
                        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                        .padding(.horizontal, 6)
                        .contentShape(Rectangle())
                }
            }
        } rows: {
            ForEach(EnumeratedRows(played), id: \.element.id) { index, entry in
                queueRow(entry: entry.entry, ordinal: layout.historyOrdinal(visibleOffset: index), totalCount: layout.totalCount, dimmed: order.dimsRowsBeforeCurrent)
            }
        }
    }

    private static let nowPlayingAnchor = "queue.nowPlaying"

    /// 空队列: 说清楚队列从哪来, 再给一个马上能听的入口。
    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "music.note.list")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(PMColor.textFaint)
                .frame(width: 56, height: 56)
                .background(PMColor.glassBtn, in: .circle)
                .accessibilityHidden(true)

            VStack(spacing: 6) {
                Text("queue_empty")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                Text(verbatim: String(
                    format: String(localized: "queue_empty_mac_hint_format"),
                    String(localized: "insert_next")
                ))
                .font(.system(size: 11.5))
                .foregroundStyle(PMColor.textMuted)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
            }

            // 资料库里一首歌都没有时, 这个按钮按下去什么也不会发生, 不给。
            if PlaybackSurfaceCountsModel.musicSongCount(in: library) != 0 {
                QueueEmptyShuffleButton(action: shuffleLibrary)
                    .padding(.top, 4)
            }
        }
        .padding(.horizontal, 36)
        // 视觉重心略高于几何中心, 底下还压着播放条。
        .padding(.bottom, 48)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .pmAppearFade(.contentAppear)
    }

    private func upcomingRow(_ entry: QueuePresentationEntry, currentEntryID: UUID, ordinal: Int, totalCount: Int) -> some View {
        queueRow(
            entry: entry.entry,
            ordinal: ordinal,
            totalCount: totalCount,
            reorderID: QueueReorderOccurrenceID(
                queueEntryID: entry.id.queueEntryID,
                roundOffset: entry.id.roundOffset
            ),
            allowsRemoval: player.canRemoveUpcomingQueueEntries
                && entry.id.queueEntryID != currentEntryID,
            unreachable: isUnreachable(entry.entry.song),
            restriction: player.appleMusicPlaybackRestriction(for: entry.entry.song)
        )
        .onAppear {
            if entry.id.roundOffset == 0 {
                player.noteUpNextEntryShown(entry.entry.id)
            }
        }
    }

    private func header(isEmpty: Bool) -> some View {
        HStack(spacing: 8) {
            Text("queue_title")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(PMColor.text)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("queue.header.title")
            // 空队列时「0 首歌曲 · 0:00」没有意义; 更多菜单针对当前歌曲, 没歌在播也不给。
            if !isEmpty {
                Text(verbatim: queueSummaryText)
                    .font(.system(size: 11))
                    .foregroundStyle(PMColor.textFaint)
            }
            Spacer(minLength: 0)
            if !isEmpty || player.currentSong != nil {
                PlayerMoreMenu(surface: .queuePanel) {
                    PMRoundBtnIcon(symbol: "ellipsis")
                }
                .frame(width: 24, height: 24)
            }
            Button(action: onClose) {
                PMRoundBtnIcon(symbol: "xmark")
            }
            .buttonStyle(.plain)
            .help(Text("close"))
            .accessibilityLabel(Text("close"))
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 8)
        .accessibilityElement(children: .contain)
    }

    /// 段标题在惰性列表外面,惰性列表里只放一样高的行(见 `QueueSectionStack`)。标题为 nil 时不画(保持时不分段)。
    private func queueSection<Content: View>(
        title: LocalizedStringKey?,
        accent: Bool = false,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let rows = content()
        return QueueSectionStack {
            if let title { sectionTitle(title, accent: accent) }
        } rows: {
            rows
        }
    }

    private func sectionTitle(_ title: LocalizedStringKey, accent: Bool) -> some View {
        Text(title)
            .font(.system(size: 10.5, weight: .semibold))
            .tracking(0.6)
            .textCase(.uppercase)
            .foregroundStyle(accent ? PMColor.brand : PMColor.textFaint)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func queueRow(entry: QueueEntry,
                          ordinal: Int,
                          totalCount: Int,
                          displayedSong: Song? = nil,
                          isPlaying: Bool = false,
                          dimmed: Bool = false,
                          reorderID: QueueReorderOccurrenceID? = nil,
                          allowsRemoval: Bool = false,
                          unreachable: Bool = false,
                          restriction: AppleMusicPlaybackRestriction? = nil) -> some View {
        let song = displayedSong ?? entry.song
        let title = player.spokenWordQueueTitle(for: song, besideNumber: ordinal)
        let isDropTarget = dropTarget == reorderID && reorderID != nil
        // 这一行对旁白是一个整体(子元素收起), 源连不上、没订阅放不了时行里那句说明要一起读出来。
        let playbackNotice: String? = unreachable
            ? String(localized: "song_row_source_unreachable")
            : restriction?.rowLabel
        let origin = player.songRadioOrigin(for: entry)?.queueLabel
        let accessibilityLabel = [ordinal.formatted(), title, library.artistDisplayName(for: song), origin, playbackNotice]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: ", ")
        let playbackTarget = HStack(alignment: .center, spacing: 8) {
            CachedArtworkView(
                coverRef: song.coverArtFileName,
                songID: song.id,
                size: 32,
                cornerRadius: 4,
                sourceID: song.sourceID,
                filePath: song.filePath,
                fileFormat: song.fileFormat
            )
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    SongRowTrackNumber(number: ordinal, largestNumber: totalCount, respectsLibraryPreference: false)
                    Text(verbatim: title)
                        .font(.system(size: 12, weight: isPlaying ? .semibold : .medium))
                        .foregroundStyle(isPlaying ? PMColor.brand : PMColor.text)
                        .lineLimit(1)
                    if let origin {
                        Text(verbatim: origin)
                            .font(.system(size: 10.5)).foregroundStyle(PMColor.textFaint)
                            .lineLimit(1).layoutPriority(1)
                    }
                }
                if unreachable || restriction != nil {
                    // Playback steps over this entry until its source answers
                    // (or, for a subscription-only Apple Music row, until there is one).
                    Label(
                        unreachable ? String(localized: "song_row_source_unreachable") : restriction?.rowLabel ?? "",
                        systemImage: unreachable ? "wifi.slash" : restriction?.rowSystemImage ?? "lock"
                    )
                        .font(.system(size: 10.5))
                        .foregroundStyle(PMColor.textFaint)
                        .lineLimit(1)
                } else {
                    Text(library.artistDisplayName(for: song) ?? "")
                        .font(.system(size: 10.5))
                        .foregroundStyle(PMColor.textFaint)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            Text(song.duration.formattedDuration)
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(PMColor.textFaint)
        }
        .contentShape(Rectangle())
        .onTapGesture { playEntry(entry) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: accessibilityLabel))
        .accessibilityValue(Text(verbatim: song.duration.formattedDuration))
        .accessibilityAddTraits(isPlaying ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { playEntry(entry) }

        let row = HStack(spacing: 2) {
            playbackTarget
            if isPlaying {
                QueueBookmarkButton(player: player)
            } else if let reorderID, allowsRemoval {
                Button {
                    pmWithAnimation(.list) {
                        _ = player.removeUpcomingQueueEntry(reorderID)
                    }
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(PMColor.textFaint)
                        .frame(width: 22, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Text("remove_from_queue"))
                .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(
            isPlaying || isDropTarget ? PMColor.rowHover : Color.clear,
            in: .rect(cornerRadius: 6)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .stroke(PMColor.brand.opacity(isDropTarget ? 0.9 : 0), lineWidth: 1.5)
        }
        .scaleEffect(isDropTarget ? 1.012 : 1)
        .shadow(
            color: PMColor.brand.opacity(isDropTarget ? 0.16 : 0),
            radius: isDropTarget ? 7 : 0,
            y: isDropTarget ? 2 : 0
        )
        .pmAnimation(.list, value: isDropTarget)
        .opacity(dimmed || unreachable || restriction != nil ? 0.52 : 1)
        .contentShape(Rectangle())
        // 拖起这一行时渲染进独立的拖拽预览宿主, 那里不继承按类型注入的可观察
        // 对象。行内的艺术家名与封面都要读 MusicLibrary / SourceManager, 取不到
        // 就会触发运行时陷阱。显式带上。
        .environment(library)
        .environment(sourceManager)

        if let reorderID {
            let accessibleRow = row
                // 整行按住拖动即可排序, 不再显示拖动把手。不传自定义预览并不能让
                // 渲染留在当前宿主, 系统仍会搬进独立的预览宿主, 所以环境对象在
                // row 上显式带好(见上)。整行仍是放置目标, 并保留键盘 / VoiceOver
                // 的移动操作。
                .draggable(reorderID.dragPayload)
                .dropDestination(for: String.self) { payloads, _ in
                    defer { dropTarget = nil }
                    guard let payload = payloads.first,
                          let dragged = QueueReorderOccurrenceID(dragPayload: payload) else {
                        return false
                    }
                    return player.moveUpcomingQueueEntry(dragged, over: reorderID)
                } isTargeted: { isTargeted in
                    if isTargeted {
                        dropTarget = reorderID
                    } else if dropTarget == reorderID {
                        dropTarget = nil
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: accessibilityLabel))
                .accessibilityValue(Text(verbatim: song.duration.formattedDuration))
                .accessibilityHint(Text("reorder"))
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { playEntry(entry) }
                .accessibilityAdjustableAction { direction in
                    moveEntry(reorderID, direction: direction)
                }
            if allowsRemoval {
                accessibleRow
                    .focusable()
                    .focused($focusedUpcomingID, equals: reorderID)
                    .focusEffectDisabled()
                    .overlay {
                        if focusedUpcomingID == reorderID {
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(PMColor.brand.opacity(0.65), lineWidth: 1)
                        }
                    }
                    .onDeleteCommand {
                        pmWithAnimation(.list) {
                            _ = player.removeUpcomingQueueEntry(reorderID)
                        }
                    }
                    .accessibilityAction(named: Text("remove_from_queue")) {
                        pmWithAnimation(.list) {
                            _ = player.removeUpcomingQueueEntry(reorderID)
                        }
                    }
            } else {
                accessibleRow
            }
        } else {
            row
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            // 只删「已播放」那一段, 当前和接下来的歌都留着; 原来写「清除全部」名不副实。
            Button("queue_clear_played") { player.clearPlayedQueueEntries() }
                // Prefix removal only matches the visible Played partition in
                // non-shuffle order. Never delete unrelated raw slots in shuffle.
                .disabled(!player.canClearPlayedQueueEntries)
            Button("save_as_playlist") { saveQueueAsPlaylist() }
                .disabled(player.queueEntries.isEmpty)
            Spacer(minLength: 0)
        }
        .buttonStyle(.plain)
        .font(.system(size: 11))
        .foregroundStyle(PMColor.textMuted)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .overlay(alignment: .top) {
            Rectangle().fill(PMColor.divider).frame(height: 0.5)
        }
    }

    private var queueSummaryText: String {
        let count = player.queueEntries.count
        let songCount = count == 1
            ? String(localized: "song_count_singular")
            : "\(count) \(String(localized: "songs_count"))"
        return "\(songCount) · \(queueDuration.formattedDuration)"
    }

    private var queueDuration: TimeInterval {
        player.queueEntries.reduce(0) { $0 + max(0, $1.song.duration) }
    }

    // MARK: - Actions

    /// Read here, in the list body, and handed to the row as a value: a row
    /// lifted into a drag preview has no environment to read it from.
    private func isUnreachable(_ song: Song) -> Bool {
        sourceManager.isSourceOfflineOrUnreachable(song.sourceID)
            && player.isSongBlockedByUnreachableSource(song)
    }

    private func playEntry(_ entry: QueueEntry) {
        guard let index = player.queueEntries.firstIndex(where: { $0.id == entry.id }) else { return }
        // Resolve the stable queue occurrence back to its current raw offset.
        // The queue may be reordered between rendering and tapping, and the
        // same Song may legitimately appear in more than one slot.
        Task { await player.playFromQueue(at: index) }
    }

    private func moveEntry(
        _ entryID: QueueReorderOccurrenceID,
        direction: AccessibilityAdjustmentDirection
    ) {
        let sameRound = player.upcomingQueueEntries.compactMap { entry -> QueueReorderOccurrenceID? in
            guard entry.id.roundOffset == entryID.roundOffset else { return nil }
            return QueueReorderOccurrenceID(
                queueEntryID: entry.id.queueEntryID,
                roundOffset: entry.id.roundOffset
            )
        }
        guard let index = sameRound.firstIndex(of: entryID) else { return }

        let targetIndex: Int
        switch direction {
        case .decrement:
            guard index > sameRound.startIndex else { return }
            targetIndex = sameRound.index(before: index)
        case .increment:
            guard sameRound.index(after: index) < sameRound.endIndex else { return }
            targetIndex = sameRound.index(after: index)
        @unknown default:
            return
        }
        player.moveUpcomingQueueEntry(entryID, over: sameRound[targetIndex])
    }

    private func shuffleLibrary() {
        let request = CatalogLibraryQueueRequest(order: .shuffled, kinds: [.music], excludedIDs: library.dislikedSongIDs)
        Task {
            _ = await player.playLibraryFromCatalog(request) { player.shuffleEnabled = false }
        }
    }

    private func saveQueueAsPlaylist() {
        guard !player.queue.isEmpty else { return }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let playlist = library.createPlaylist(name: "\(String(localized: "queue_title")) \(formatter.string(from: Date()))")
        library.replacePlaylistSongs(playlistID: playlist.id, songIDs: player.queue.map(\.id))
    }
}

private struct QueueEmptyShuffleButton: View {
    let action: () -> Void

    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "shuffle")
                    .font(.system(size: 11, weight: .semibold))
                Text("shuffle_all")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .frame(height: 28)
            .background(PMColor.brand.opacity(hover ? 0.86 : 1), in: .capsule)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .pmAnimation(.hover, value: hover)
    }
}

private struct PMRoundBtnIcon: View {
    let symbol: String

    @State private var hover = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(PMColor.textMuted)
            .frame(width: 24, height: 24)
            .background(hover ? PMColor.glassBtnHover : PMColor.glassBtn, in: .circle)
            .contentShape(Circle())
            .onHover { hover = $0 }
            .pmAnimation(.hover, value: hover)
    }
}
#endif
