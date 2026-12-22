import SwiftUI
import PrimuseKit

extension SongRadioBuilder {
    static func queueForPlayback(from seed: Song, in library: MusicLibrary) async -> SongRadioQueue? {
        let radio = await queue(from: seed, in: library)
        if radio == nil, !Task.isCancelled {
            PMToastPresenter.shared.show(.init(
                key: "songRadio", message: String(localized: "song_radio_no_matches"),
                systemImage: "dot.radiowaves.left.and.right"
            ))
        }
        return radio
    }
}

extension SongRadioOrigin {
    var queueLabel: String {
        switch self {
        case .server: String(localized: "song_radio_origin_server")
        case .local: String(localized: "song_radio_origin_local")
        case .lastFm: String(localized: "song_radio_origin_lastfm")
        }
    }
}

struct QueueView: View {
    let player: AudioPlayerService
    /// 分栏和转轮有自己的工具栏，不嵌套导航栈。
    var isEmbedded = false
    var hasExternalStyleButton = false
    @AppStorage(QueueView.recordRackKey) var prefersRack = false
    @Environment(MusicLibrary.self) private var library
    // 拖拽预览宿主要用: 行里的 CachedArtworkView 同时读 MusicLibrary 与
    // SourceManager, 两个都得显式带过去。见 queueRow 里的说明。
    @Environment(SourceManager.self) private var sourceManager
    /// 队列以半屏 sheet 呈现, 手机横屏下可视高度只够两行出头, 行距与底部留白收一档。
    @Environment(\.pmHeightClass) private var heightClass
    /// 系统工具栏竖排到侧边时(iPhone Duo)非 nil:随机键带上标题、优先留在竖栏里。
    @Environment(\.pmVerticalBarEdge) private var verticalBarEdge
    @Environment(\.dismiss) private var dismiss
    /// 嵌在播放页「接下来」那一面里时:横滑从行或按钮上起手,松手那一下不算点。别处为 nil。
    @Environment(\.nowPlayingCarouselTapGuard) private var carouselTapGuard
    @State private var dropTarget: QueueReorderOccurrenceID?
    /// 已播放最多画几首(从最近的往前数),点「显示更早的」往上加一页。
    @State private var historyLimit = QueueHistoryLayout.pageSize

    var body: some View {
        if isEmbedded {
            presentation { content }
        } else {
            // 在这里取值再传给工具栏:导航栏条目由独立宿主渲染,不在那里读环境。
            let close = dismiss
            NavigationStack {
                presentation { content }
                    .navigationTitle(showsRack && verticalBarEdge != nil ? Text("") : Text("queue_title"))
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar {
                        closeToolbarItem(close)
                        #if os(iOS)
                        if supportsRack { ToolbarItem(placement: .primaryAction) { QueueStyleButton() } }
                        #endif
                        playbackModeToolbarContent(titled: verticalBarEdge != nil)
                        queueMoreToolbarItem(titled: verticalBarEdge != nil)
                    }
            }
            .queueSheetChrome(showsRack)
        }
    }

    /// 左上角的关闭键:拉到全屏后不必再把手伸到顶上往下拉(#348)。
    @ToolbarContentBuilder
    private func closeToolbarItem(_ close: DismissAction) -> some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button {
                close()
            } label: {
                Image(systemName: "xmark")
            }
            .accessibilityLabel(Text("close"))
        }
    }

    /// 队列页右上角的「播放方式」键(#338),左上角是关闭键。
    ///
    /// 随机、列表循环、单曲循环与顺序播放合成一颗:点一下换下一种,长按直接选,随机抽歌偏好(#332)也收在菜单里。
    /// 状态就是播放器上那两个开关,和播放页、锁屏、车机是同一份。
    /// 有声书章节、播客单集与电台没有随机和循环这回事,这一颗不出现(播放页上同样不给)。
    /// 只读 `player` 这个存储属性, 不碰 @Environment: 导航栏条目会在转场期间
    /// 由独立的宿主渲染, 在那里读必需的环境值会直接崩。
    @ToolbarContentBuilder
    private func playbackModeToolbarContent(titled: Bool) -> some ToolbarContent {
        if !player.currentItemIsSpokenWord, !player.isLiveRadio {
            if titled {
                // 系统竖栏(iPhone Duo):带上标题(收进系统溢出菜单时要用),空间不够时最后才收。
                playbackModeToolbarItem(titled: true)
                    .pmHighVisibilityPriority()
            } else {
                playbackModeToolbarItem(titled: false)
            }
        }
    }

    static let moreToolbarSymbolName = "ellipsis"

    /// 右上角最右边的「⋯」:「播放列表保持」(和设置 › 播放里是同一个开关),能清时再给「清除已播放」——
    /// 保持时列表不分段,已播放那一段标题旁的「清除」也就没了。同样只读 `player`,不碰环境。
    @ToolbarContentBuilder
    private func queueMoreToolbarItem(titled: Bool) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Toggle(isOn: Binding(
                    get: { player.playbackSettings.queueKeepsOrder },
                    set: { player.playbackSettings.queueKeepsOrder = $0 }
                )) {
                    Label("queue_keep_order", systemImage: "list.number")
                }
                if player.canClearPlayedQueueEntries {
                    Button(role: .destructive) {
                        pmWithAnimation(.list) { player.clearPlayedQueueEntries() }
                    } label: {
                        Label("queue_clear_played", systemImage: "trash")
                    }
                }
            } label: {
                if titled {
                    Label("more", systemImage: Self.moreToolbarSymbolName)
                } else {
                    Image(systemName: Self.moreToolbarSymbolName)
                }
            }
            .accessibilityLabel(Text("more"))
        }
    }

    private var playbackMode: PlaybackOrderMode {
        PlaybackOrderMode(shuffleEnabled: player.shuffleEnabled, repeatMode: player.repeatMode)
    }

    /// 队列不到两首时随机打不开(原来的随机键也是这时置灰),轮换和菜单里都跳过它。
    private var allowsShuffle: Bool { player.queueCount >= 2 }

    private func applyPlaybackMode(_ mode: PlaybackOrderMode) {
        player.applyPlaybackOrderMode(mode)
    }

    static func activateShuffleForPreference(on player: AudioPlayerService) {
        guard player.queueCount >= 2 else { return }
        if player.repeatMode == .one {
            player.applyPlaybackOrderMode(.shuffle)
        } else if !player.shuffleEnabled {
            player.shuffleEnabled = true
        }
    }

    static func selectShufflePreference(
        _ preference: ShufflePreference,
        on player: AudioPlayerService
    ) {
        player.playbackSettings.shufflePreference = preference
        let mode = PlaybackOrderMode(shuffleEnabled: player.shuffleEnabled, repeatMode: player.repeatMode)
        if mode != .shuffle {
            activateShuffleForPreference(on: player)
        }
    }

    private static func titleKey(for mode: PlaybackOrderMode) -> LocalizedStringKey {
        switch mode {
        case .sequential: "play_mode_sequential"
        case .repeatAll: "play_mode_repeat_all"
        case .repeatOne: "play_mode_repeat_one"
        case .shuffle: "play_mode_shuffle"
        }
    }

    private static func playbackModeIconStyle(isActive: Bool) -> AnyShapeStyle {
        if isActive {
            return AnyShapeStyle(Color.accentColor)
        }
        if #available(iOS 26.0, macOS 26.0, tvOS 26.0, watchOS 26.0, visionOS 26.0, *) {
            return AnyShapeStyle(Color.primary)
        }
        return AnyShapeStyle(Color.secondary)
    }

    @ToolbarContentBuilder
    private func playbackModeToolbarItem(titled: Bool) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            let mode = playbackMode
            let allowsShuffle = allowsShuffle
            let behavior = player.repeatBehavior
            let isActive = mode != .sequential || behavior.isActive
            // 停止行为优先显示，随机排列的逐首播放也要能看出会暂停。
            let showsEachTrackStop = behavior.eachTrackStop != nil
            let symbol = showsEachTrackStop ? behavior.symbolName : mode.symbolName
            let title = showsEachTrackStop ? behavior.titleKey : Self.titleKey(for: mode)
            Menu {
                // 顺序还是随机,和下面的「播完之后」各选各的,可以随意搭配。
                Picker(selection: Binding(
                    get: { player.shuffleEnabled },
                    set: { player.shuffleEnabled = $0 }
                )) {
                    Label {
                        Text("play_mode_sequential")
                    } icon: {
                        Image(systemName: "list.number")
                    }
                    .tag(false)
                    if allowsShuffle || player.shuffleEnabled {
                        Label {
                            Text("play_mode_shuffle")
                        } icon: {
                            Image(systemName: "shuffle")
                        }
                        .tag(true)
                    }
                } label: {
                    Text("queue_play_mode")
                }
                Picker(selection: Binding(
                    get: { player.repeatBehavior },
                    set: { player.repeatBehavior = $0 }
                )) {
                    ForEach(RepeatBehavior.choices(
                        includingEachTrackStops: player.supportsEachTrackStop || behavior.eachTrackStop != nil
                    )) { option in
                        Label {
                            Text(option.titleKey)
                        } icon: {
                            Image(systemName: option.symbolName)
                        }
                        .tag(option)
                    }
                } label: {
                    Text("repeat")
                }
                if allowsShuffle || player.shuffleEnabled {
                    Section {
                        shufflePreferenceMenu(mode: mode, allowsShuffle: allowsShuffle)
                    }
                }
            } label: {
                let icon = Image(systemName: symbol)
                    .foregroundStyle(Self.playbackModeIconStyle(isActive: isActive))
                    // 导航栏条目里只用系统修饰符, 不碰任何会读环境的封装。
                    .contentTransition(.symbolEffect(.replace))
                    // 换档时和播放页的播放方式键一样动一下:随机弹、循环转。
                    .symbolEffect(.bounce, options: .nonRepeating, value: player.shuffleEnabled)
                    .symbolEffect(.rotate, options: .nonRepeating, value: behavior)
                if titled {
                    Label {
                        Text(title)
                    } icon: {
                        icon
                    }
                } else {
                    icon
                }
            } primaryAction: {
                applyPlaybackMode(mode.next(allowsShuffle: allowsShuffle))
            }
            .accessibilityLabel(Text("queue_play_mode"))
            .accessibilityValue(Text(title))
            .accessibilityHint(Text("queue_play_mode_hint"))
        }
    }

    @ViewBuilder
    private func shufflePreferenceMenu(mode: PlaybackOrderMode, allowsShuffle: Bool) -> some View {
        // 单曲循环时随机开着也只放这一首,偏好同样不起作用;偏好经 `player.playbackSettings` 读写,不碰环境。
        let isEffective = mode == .shuffle
        Menu {
            if !isEffective {
                Section {
                    Text("shuffle_preference_needs_shuffle")
                    if allowsShuffle {
                        Button {
                            Self.activateShuffleForPreference(on: player)
                        } label: {
                            Label("shuffle_preference_turn_on_shuffle", systemImage: "shuffle")
                        }
                    }
                }
            }
            Picker(selection: Binding(
                get: { player.playbackSettings.shufflePreference },
                set: { Self.selectShufflePreference($0, on: player) }
            )) {
                ForEach(ShufflePreference.allCases) { preference in
                    Text(verbatim: preference.displayName).tag(preference)
                }
            } label: {
                Text("shuffle_preference_title")
            }
            if player.isAppleMusicMode, !player.isPrimuseManagingAppleMusicQueue {
                Section {
                    Text("shuffle_preference_apple_music_note")
                }
            }
        } label: {
            Label("shuffle_preference_title", systemImage: "dice")
            Text(verbatim: player.playbackSettings.shufflePreference.displayName)
        }
    }

    @ViewBuilder
    private var content: some View {
        let entries = player.queueEntries
        if entries.isEmpty {
            EmptyStateView(
                titleKey: "queue_empty",
                descriptionKey: "queue_empty_desc",
                systemImage: "music.note.list"
            )
            .pmAppearFade(.contentAppear)
        } else {
            let currentIndex = min(max(player.currentIndex, 0), entries.count - 1)
            let currentEntry = entries[currentIndex]
            // 分段(默认)或「播放列表保持」时的一整列,见 `QueueListOrder`。
            let list = player.queueList(historyLimit: historyLimit)
            let layout = list.layout
            let order = list.order
            // 播完后自动续上的相似歌曲单独一段,和自己排的歌分开。
            let upcoming = QueueContinuationPolicy.splitUpcoming(list.upcoming) {
                player.isAutoContinuationEntry($0.entry)
            }
            let revealsCurrent = layout.revealsCurrentOnAppear
            let revealAnchor: UnitPoint = order.centersCurrentOnReveal ? .center : .top
            let edgePadding = heightClass.value(12, compact: 8)
            let headerSpacing = heightClass.value(18, compact: 10)
            // 保持时整张一列不分段,行接着行。
            let sectionSpacing = order.showsSectionHeaders ? headerSpacing : 0
            ScrollViewReader { proxy in
                ScrollView {
                    // Match the large song list's virtualization strategy. List's
                    // edit/reorder bridge registers every queue row up front; lazy
                    // stacks create only the visible lightweight rows.
                    // 几段用普通的 VStack 上下叠,各段的行仍在各自的惰性列表里(只建露出来的几行)。
                    // 整张表若是一个惰性列表、每段又是一个惰性列表,没露出来的段只能按估计的高度排:
                    // 定位到正在播放时差上几点(标题压到导航栏底下),再往上翻到已播放,一行行建出来、
                    // 估计的高度一路在改,整列跟着上下跳。现在段与段之间的高度当场就是准的;
                    // 段标题和按钮放在惰性列表外面,惰性列表里只剩一样高的行,没建的行按建好的估,估得准。
                    VStack(alignment: .leading, spacing: 0) {
                        // 从上往下:已播放 → 正在播放 → 接下来(见 `QueueHistoryLayout`)。
                        if layout.playedCount > 0 {
                            historySection(list.rowsBeforeCurrent, layout: layout, order: order)
                                .padding(.top, edgePadding)
                        }
                        nowPlayingSection(currentEntry, layout: layout, showsHeader: order.showsSectionHeaders)
                            // 上沿的间距算在这一段里:定位时连它一起停在顶上,标题不贴着导航栏;
                            // 上面没有已播放时就是列表本来的顶。
                            .padding(.top, layout.playedCount > 0 ? sectionSpacing : edgePadding)
                            .id(Self.nowPlayingAnchor)
                        if !upcoming.queued.isEmpty {
                            QueueSectionStack {
                                if order.showsSectionHeaders { sectionHeader("up_next") }
                            } rows: {
                                ForEach(EnumeratedRows(upcoming.queued), id: \.element.id) { @Sendable index, presentation in
                                    LazyItemCell {
                                        upcomingRow(presentation, currentEntry: currentEntry, ordinal: layout.upcomingOrdinal(offset: index), totalCount: layout.totalCount)
                                    }
                                }
                            }
                            .padding(.top, sectionSpacing)
                        }
                        if !upcoming.autoplay.isEmpty {
                            QueueSectionStack {
                                sectionHeader("queue_autoplay_section")
                            } rows: {
                                ForEach(EnumeratedRows(upcoming.autoplay), id: \.element.id) { @Sendable index, presentation in
                                    LazyItemCell {
                                        upcomingRow(presentation, currentEntry: currentEntry, ordinal: layout.upcomingOrdinal(offset: upcoming.queued.count + index), totalCount: layout.totalCount)
                                    }
                                }
                            }
                            .padding(.top, headerSpacing)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, edgePadding + heightClass.value(28, compact: 12))
                }
                // 打开时停在正在播放这一段,已播放留在上面、往上翻才看到;保持时正在播放那一行停在中间。
                // 只在打开时(停稳之前)和换排法时定位,开着时切歌不去抢正在看的位置。播放页「接下来」那一面另见 `QueueParkingReposition`。
                .revealsCurrentQueueEntryOnAppear(revealsCurrent) {
                    scrollToCurrent(proxy, anchor: revealAnchor)
                }
                // 半屏队列(iPhone Duo 竖栏)里的行和拖动把手停在竖栏左侧;嵌在播放页右栏时竖栏那一条归播放页自己用。
                .modifier(QueueVerticalBarFill(isEnabled: !isEmbedded))
                .onChange(of: order) { _, newOrder in
                    scrollToCurrent(proxy, anchor: newOrder.centersCurrentOnReveal ? .center : .top)
                }
                .background {
                    QueueParkingReposition(currentEntryID: currentEntry.id) {
                        scrollToCurrent(proxy, anchor: revealAnchor)
                    }
                }
            }
            // 空态与列表只让新的那块淡入: 两者不重叠, 交叉过渡期间会前后叠排。
            // 行级增删仍然走各自的动画。
            .pmAppearFade(.contentAppear)
        }
    }

    private static let nowPlayingAnchor = "queue.nowPlaying"

    /// 定位用的是整段「正在播放」(列表的直接子项),不是某一行:不用到惰性列表里去找,
    /// 上面的已播放又只画最近一段,不会从顶上一格一格建过来。
    private func scrollToCurrent(_ proxy: ScrollViewProxy, anchor: UnitPoint) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            proxy.scrollTo(Self.nowPlayingAnchor, anchor: anchor)
        }
    }

    /// 已播放:最早的在上,刚放完的紧挨正在播放。更早的收在顶上的「显示更早的」里。
    /// 保持时这一段只是列表里排在正在播放前面的那些:不带标题、不压暗。
    private func historySection(_ played: [QueuePresentationEntry], layout: QueueHistoryLayout, order: QueueListOrder) -> some View {
        QueueSectionStack {
            if order.showsSectionHeaders { historyHeader }
            if layout.nextRevealCount > 0 {
                showEarlierButton(layout)
            }
        } rows: {
            ForEach(EnumeratedRows(played), id: \.element.id) { @Sendable index, presentation in
                LazyItemCell {
                    queueRow(
                        entry: presentation.entry,
                        ordinal: layout.historyOrdinal(visibleOffset: index),
                        totalCount: layout.totalCount,
                        dimmed: order.dimsRowsBeforeCurrent
                    )
                }
            }
        }
    }

    /// 「已播放」小标题,右边一颗「清除」(和 Apple Music 的历史记录一样),删的是排在正在播放前面的整段。
    /// 随机时已播放不是队列开头那一段,删不了,不给。
    private var historyHeader: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            sectionTitle("played")
            Spacer(minLength: 8)
            if player.canClearPlayedQueueEntries {
                Button {
                    carouselTapGuard.perform {
                        pmWithAnimation(.list) {
                            player.clearPlayedQueueEntries()
                        }
                    }
                } label: {
                    Text("clear")
                        .font(.footnote.weight(.semibold))
                        .padding(.vertical, 4)
                        .padding(.leading, 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .accessibilityLabel(Text("queue_clear_played"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
    }

    /// 往上再展开一页更早的已播放。不带动画:一下插进上百行,逐行动画只会晃。
    private func showEarlierButton(_ layout: QueueHistoryLayout) -> some View {
        Button {
            carouselTapGuard.perform { historyLimit = layout.expandedHistoryLimit }
        } label: {
            Label("queue_show_earlier \(layout.nextRevealCount)", systemImage: "chevron.up")
                .font(.subheadline)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.accentColor)
        .padding(.horizontal, 8)
    }

    private func nowPlayingSection(_ currentEntry: QueueEntry, layout: QueueHistoryLayout, showsHeader: Bool) -> some View {
        QueueSectionStack {
            if showsHeader { sectionHeader("now_playing") }
        } rows: {
            queueRow(
                entry: currentEntry,
                ordinal: layout.currentOrdinal,
                totalCount: layout.totalCount,
                displayedSong: player.currentSong ?? currentEntry.song,
                isPlaying: true,
                offersStopPoint: true
            )
        }
    }

    private func upcomingRow(_ presentation: QueuePresentationEntry, currentEntry: QueueEntry, ordinal: Int, totalCount: Int) -> some View {
        queueRow(
            entry: presentation.entry,
            ordinal: ordinal,
            totalCount: totalCount,
            reorderID: QueueReorderOccurrenceID(
                queueEntryID: presentation.id.queueEntryID,
                roundOffset: presentation.id.roundOffset
            ),
            allowsRemoval: player.canRemoveUpcomingQueueEntries
                && presentation.id.queueEntryID != currentEntry.id,
            unreachable: isUnreachable(presentation.entry.song),
            restriction: player.appleMusicPlaybackRestriction(for: presentation.entry.song),
            offersStopPoint: true
        )
        .onAppear {
            if presentation.id.roundOffset == 0 {
                player.noteUpNextEntryShown(presentation.entry.id)
            }
        }
    }

    private func sectionHeader(_ title: LocalizedStringKey) -> some View {
        sectionTitle(title)
            .padding(.horizontal, 8)
            .padding(.bottom, 6)
    }

    private func sectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .textCase(.uppercase)
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func queueRow(
        entry: QueueEntry,
        ordinal: Int,
        totalCount: Int,
        displayedSong: Song? = nil,
        isPlaying: Bool = false,
        dimmed: Bool = false,
        reorderID: QueueReorderOccurrenceID? = nil,
        allowsRemoval: Bool = false,
        unreachable: Bool = false,
        restriction: AppleMusicPlaybackRestriction? = nil,
        offersStopPoint: Bool = false
    ) -> some View {
        let song = displayedSong ?? entry.song
        // 停止点只给正在放和接下来的歌;Apple Music 自己排着队列时看不到曲终,不提供。
        let showsStopPoint = offersStopPoint && player.supportsEachTrackStop
        let stopsHere = player.stopsAfterQueueEntry(entry.id)
        let isDropTarget = dropTarget == reorderID && reorderID != nil
        let origin = player.songRadioOrigin(for: entry)?.queueLabel
        let accessibilityLabel = [ordinal.formatted(), song.title, library.artistDisplayName(for: song), origin]
            .compactMap { value in
                guard let value, !value.isEmpty else { return nil }
                return value
            }
            .joined(separator: ", ")

        let songDetails = HStack(alignment: .center, spacing: 10) {
            ZStack {
                CachedArtworkView(
                    coverRef: song.coverArtFileName,
                    songID: song.id,
                    size: 44,
                    cornerRadius: 6,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat
                )
                if isPlaying {
                    Color.black.opacity(0.32)
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    Image(systemName: player.showsLoadingIndicator ? "ellipsis" : "waveform")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .contentTransition(.symbolEffect(.replace))
                        // 换图要有事务驱动才动得起来, 只挂在当前曲这一行上。
                        .pmAnimation(.control, value: player.showsLoadingIndicator)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    SongRowTrackNumber(number: ordinal, largestNumber: totalCount, respectsLibraryPreference: false)
                    Text(song.title)
                        .font(.subheadline.weight(isPlaying ? .semibold : .regular))
                        .foregroundStyle(isPlaying ? Color.accentColor : Color.primary)
                        .lineLimit(1)
                    if let origin {
                        Text(verbatim: origin)
                            .font(.caption2).foregroundStyle(.secondary)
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
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(library.artistDisplayName(for: song) ?? song.albumTitle ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 2) {
                if stopsHere {
                    // 播完这首就停在这里。
                    Image(systemName: "stop.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(Color.accentColor)
                        .padding(.trailing, 4)
                        .accessibilityHidden(true)
                }
                if song.duration > 0 {
                    Text(song.duration.formattedDuration)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { playEntry(entry) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: accessibilityLabel))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { playEntry(entry) }
        .modifier(QueueStopPointMenu(isOffered: showsStopPoint) {
            stopPointButton(for: entry, stopsHere: stopsHere)
        })
        .modifier(QueueStopPointAccessibility(
            isOffered: showsStopPoint && reorderID == nil,
            stopsHere: stopsHere,
            toggle: { player.toggleStopAfterQueueEntry(entry.id) }
        ))

        let row = HStack(spacing: 2) {
            songDetails
            if isPlaying {
                QueueBookmarkButton(player: player)
            } else if let reorderID, allowsRemoval {
                Button {
                    carouselTapGuard.perform {
                        pmWithAnimation(.list) {
                            _ = player.removeUpcomingQueueEntry(reorderID)
                        }
                    }
                } label: {
                    Image(systemName: "trash")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(minHeight: 56)
        .background(
            isPlaying || isDropTarget
                ? Color.accentColor.opacity(0.10)
                : Color.clear,
            in: RoundedRectangle(cornerRadius: 10)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.accentColor.opacity(isDropTarget ? 0.9 : 0), lineWidth: 2)
        }
        .scaleEffect(isDropTarget ? 1.015 : 1)
        .shadow(
            color: Color.accentColor.opacity(isDropTarget ? 0.18 : 0),
            radius: isDropTarget ? 8 : 0,
            y: isDropTarget ? 3 : 0
        )
        .pmAnimation(.list, value: isDropTarget)
        .opacity(dimmed || unreachable || restriction != nil ? 0.58 : 1)
        .contentShape(Rectangle())
        // 拖起这一行时, SwiftUI 会把它渲染进一个独立的预览宿主。那个宿主不继承
        // 按类型注入的可观察对象, 而这一行要读两个: 标题下方的艺术家名走
        // MusicLibrary, 封面 CachedArtworkView 同时读 MusicLibrary 与
        // SourceManager。取不到时 EnvironmentValues 的下标直接触发运行时陷阱,
        // 表现为一碰拖动就闪退。显式带上, 让预览宿主解析得到。
        .environment(library)
        .environment(sourceManager)

        if let reorderID {
            let accessibleRow = row
                // 整行长按即可拖动排序, 不再显示拖动把手。不给 .draggable 传自定义
                // 预览并不会让渲染留在当前宿主 —— 系统仍然把这一行搬进独立的拖拽
                // 预览宿主, 所以环境对象要在 row 上显式带好(见上)。
                .draggable(reorderID.dragPayload)
                .dropDestination(for: String.self) { payloads, _ in
                    defer { dropTarget = nil }
                    guard let payload = payloads.first,
                          let dragged = QueueReorderOccurrenceID(dragPayload: payload) else {
                        return false
                    }
                    return pmWithAnimation(.list) {
                        player.moveUpcomingQueueEntry(dragged, over: reorderID)
                    }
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
                    .accessibilityAction(named: Text("remove_from_queue")) {
                        pmWithAnimation(.list) {
                            _ = player.removeUpcomingQueueEntry(reorderID)
                        }
                    }
                    .modifier(QueueStopPointAccessibility(
                        isOffered: showsStopPoint,
                        stopsHere: stopsHere,
                        toggle: { player.toggleStopAfterQueueEntry(entry.id) }
                    ))
            } else {
                accessibleRow
                    .modifier(QueueStopPointAccessibility(
                        isOffered: showsStopPoint,
                        stopsHere: stopsHere,
                        toggle: { player.toggleStopAfterQueueEntry(entry.id) }
                    ))
            }
        } else {
            row
        }
    }

    /// 长按一首:「播完这首后停止」,已经标着时换成取消。整个队列只有一个停止点。
    private func stopPointButton(for entry: QueueEntry, stopsHere: Bool) -> some View {
        Button {
            player.toggleStopAfterQueueEntry(entry.id)
        } label: {
            if stopsHere {
                Label("queue_stop_after_cancel", systemImage: "stop.circle")
            } else {
                Label("queue_stop_after_this", systemImage: "stop.circle")
            }
        }
    }

    /// Read here, in the list body, and handed to the row as a value: a row
    /// lifted into a drag preview has no environment to read it from.
    private func isUnreachable(_ song: Song) -> Bool {
        sourceManager.isSourceOfflineOrUnreachable(song.sourceID)
            && player.isSongBlockedByUnreachableSource(song)
    }

    private func playEntry(_ entry: QueueEntry) {
        // 行上是点按手势,挪过就不认;这里再挡一道,和这一面别的按钮一样。
        if carouselTapGuard?.swallowsTap == true { return }
        guard let index = player.queueEntries.firstIndex(where: { $0.id == entry.id }) else { return }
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
        pmWithAnimation(.list) {
            _ = player.moveUpcomingQueueEntry(entryID, over: sameRound[targetIndex])
        }
    }
}

/// 播放队列的弹出页：半屏起手、上拉到全屏；全屏时一拉下来就关掉，不再先退回半屏、要再拉一次才收起
/// （#348）。认的是「从全屏落到半屏」这一步，不管是哪种手势让它落下来的。挂在弹出页的内容上，
/// `dismiss` 关的就是这一页。
struct QueueSheetPresentation: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    @State private var detent: PresentationDetent = .medium

    func body(content: Content) -> some View {
        content
            .presentationDetents([.medium, .large], selection: $detent)
            .presentationDragIndicator(.visible)
            .onChange(of: detent) { previous, current in
                guard previous == .large, current == .medium else { return }
                dismiss()
            }
    }
}

extension View {
    func queueSheetPresentation() -> some View {
        modifier(QueueSheetPresentation())
    }
}

/// 长按出「播完这首后停止」。已经播过的行不挂菜单,长按照旧只是拖动。
private struct QueueStopPointMenu<MenuContent: View>: ViewModifier {
    let isOffered: Bool
    @ViewBuilder let menuContent: () -> MenuContent

    func body(content: Content) -> some View {
        if isOffered {
            content.contextMenu { menuContent() }
        } else {
            content
        }
    }
}

/// 读屏用的「播完这首后停止」:标上或取消,和长按菜单里那一项一样。
private struct QueueStopPointAccessibility: ViewModifier {
    let isOffered: Bool
    let stopsHere: Bool
    let toggle: () -> Void

    func body(content: Content) -> some View {
        if isOffered {
            content
                .accessibilityAction(
                    named: Text(stopsHere
                        ? LocalizedStringKey("queue_stop_after_cancel")
                        : LocalizedStringKey("queue_stop_after_this")),
                    toggle
                )
        } else {
            content
        }
    }
}

/// 半屏队列在 iPhone Duo 竖栏下的滚动边缘；嵌在播放页右栏时不挂（见 `QueueView.isEmbedded`）。
private struct QueueVerticalBarFill: ViewModifier {
    let isEnabled: Bool

    func body(content: Content) -> some View {
        if isEnabled {
            content.pmExtendsUnderVerticalBar()
        } else {
            content
        }
    }
}

/// 队列里的一段:段标题(和标题旁的按钮)在上,行放在惰性列表里,只建露出来的几行。
/// 惰性列表按建好的行估没建的行有多高:里面只放一样高的行,标题这类高矮不一的东西放在外面,估出来才准,
/// 往上翻到还没建过的行时整列不会跳。iPhone / iPad 的队列和 Mac 的队列面板、迷你播放器共用。
struct QueueSectionStack<Header: View, Rows: View>: View {
    /// 行与行之间、标题与第一行之间的间距。
    var spacing: CGFloat = 0
    @ViewBuilder let header: Header
    @ViewBuilder let rows: Rows

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            header
            LazyVStack(alignment: .leading, spacing: spacing) {
                rows
            }
        }
        .accessibilityElement(children: .contain)
    }
}

extension View {
    /// 挂在队列的 ScrollView 上:出现时定位到正在播放(`reveal`),下一轮再定一次,之后到停稳为止
    /// (`QueueRevealSettling`:用户拖之前、打开后的一小段里)列表的几何每变一次就再定一次。
    /// `isActive` 为 false(上面没有已播放)时什么也不做,列表本来就停在顶上。
    func revealsCurrentQueueEntryOnAppear(_ isActive: Bool, reveal: @escaping () -> Void) -> some View {
        modifier(QueueRevealOnAppear(isActive: isActive, reveal: reveal))
    }
}

/// 状态放在这个修饰符自己身上:停稳期间几何变化只让它重算,整张队列不跟着重算。
private struct QueueRevealOnAppear: ViewModifier {
    let isActive: Bool
    let reveal: () -> Void

    @Environment(\.playerSurfaceIsAwake) private var surfaceIsAwake
    @Environment(\.scenePhase) private var scenePhase
    @State private var settling = QueueRevealSettling(revealsOnAppear: false)

    private var canReveal: Bool { isActive && surfaceIsAwake && scenePhase == .active }

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: QueueRevealSettling.Geometry.self) { geometry in
                QueueRevealSettling.Geometry(
                    containerHeight: Double(geometry.containerSize.height),
                    contentHeight: Double(geometry.contentSize.height),
                    topInset: Double(geometry.contentInsets.top),
                    offset: Double(geometry.contentOffset.y)
                )
            } action: { _, geometry in
                guard canReveal else {
                    if scenePhase != .active { settling.windowElapsed() }
                    return
                }
                if settling.geometryChanged(to: geometry) { reveal() }
            }
            .onScrollPhaseChange { _, phase in
                if phase == .tracking || phase == .interacting { settling.userBeganScrolling() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { settling.windowElapsed() }
            }
            .onAppear {
                settling = QueueRevealSettling(revealsOnAppear: canReveal)
                if canReveal { reveal() }
            }
            .task(id: canReveal) {
                guard canReveal else { return }
                settling = QueueRevealSettling(revealsOnAppear: true)
                // 弹出页刚出现时第一下可能还没排好,下一轮再定一次;已经在那儿就不会动。
                await Task.yield()
                guard !Task.isCancelled, canReveal else { return }
                reveal()
                try? await Task.sleep(for: QueueRevealSettling.window)
                settling.windowElapsed()
            }
    }
}

private struct QueueParksAtCurrentKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// 播放页「接下来」那一面没停在跟前(在屏幕外,或正被拖进来)时为 true:队列这时随时回到正在播放。
    /// 别处恒为 false。
    var queueParksAtCurrent: Bool {
        get { self[QueueParksAtCurrentKey.self] }
        set { self[QueueParksAtCurrentKey.self] = newValue }
    }
}

/// 播放页「接下来」那一面一直挂着。以前是翻到这一面、转到位以后才定位到正在播放,当着人跳一下;
/// 横滑时列表又被带着滚过,每次翻过来几乎都要跳。现在这一面一离开(转到别的页停稳)就放回正在播放,
/// 不在跟前时换了正在播放的歌也再放一次,翻进来时已经停在那儿。停在这一面时不动,不去抢正在看的位置。
/// 单独一个小视图读这个环境值,换页时只有它跟着变,整张列表不重算。
private struct QueueParkingReposition: View {
    let currentEntryID: UUID
    let reposition: () -> Void

    @Environment(\.queueParksAtCurrent) private var parks
    @Environment(\.playerSurfaceIsAwake) private var surfaceIsAwake
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Color.clear
            .onChange(of: parks) { _, parks in
                if parks, surfaceIsAwake, scenePhase == .active { reposition() }
            }
            .onChange(of: currentEntryID) { _, _ in
                if parks, surfaceIsAwake, scenePhase == .active { reposition() }
            }
    }
}
