import SwiftUI
import PrimuseKit

// MARK: - Sheets

/// 播放页上打开的播客页面:这一集的详情,或者这档节目。
/// 单集不在曲库里,「转到这本书」对它是空页,iPhone、iPad、Mac 都换成这两页。
enum PodcastPlayerSheetTarget: Identifiable, Hashable {
    case episode(String)
    case show(String)
    case localShow(String)

    @MainActor
    static func show(for player: AudioPlayerService) -> Self? {
        guard player.currentListeningSpace == .podcast, let song = player.currentSong else { return nil }
        if PodcastPlaybackSong.isEpisode(song) {
            return PodcastPlayerEpisodeActions.showID(player).map(Self.show)
        }
        return LocalPodcastCatalogLookup.show(of: song, in: player.library).map { Self.localShow($0.id) }
    }

    @MainActor
    static func details(for player: AudioPlayerService) -> Self? {
        if PodcastPlaybackSong.isEpisode(player.currentSong) {
            return SpokenWordPlayerText.openablePodcastEpisodeID(player).map(Self.episode)
        }
        return show(for: player)
    }

    var id: String {
        switch self {
        case .episode(let id): "episode:\(id)"
        case .show(let id): "show:\(id)"
        case .localShow(let id): "localShow:\(id)"
        }
    }
}

struct NowPlayingPodcastSheet: View {
    let target: PodcastPlayerSheetTarget
    /// 弹出它的那一页清掉自己记的目标(`podcastSheet = nil`)。没给时用弹框自己的 `dismiss`。
    var onClose: (() -> Void)? = nil
    /// 弹框这一层的,不是栈里某一页的。
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        // Mac 上每页自己画返回键:推进来的页退一层,最底下那页的返回关掉弹框。最底下那页不靠它自己环境里的
        // `dismiss`(弹框里推进一页再退回来后按了没反应),直接拿关弹框的办法。
        let close: () -> Void = onClose ?? { dismiss() }
        NavigationStack {
            switch target {
            case .episode(let id):
                PodcastEpisodeDetailView(episodeID: id, onMacInlineBack: close)
            case .show(let id):
                PodcastShowDetailView(source: .show(id), onMacInlineBack: close)
            case .localShow(let id):
                SpokenWordBookDetailView(bookID: id, collection: .localPodcasts, onMacInlineBack: close)
            }
        }
        #if os(macOS)
        .environment(\.macSheetDismiss, dismiss)
        .frame(minWidth: 460, minHeight: 560)
        .onExitCommand(perform: close)
        .background {
            Button("") { close() }
                .keyboardShortcut(.cancelAction)
                .labelsHidden()
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        #endif
    }
}

// MARK: - Episode actions

/// 播放页菜单里对正在播的这一集能做的事。iPhone 的更多菜单和 Mac 的菜单共用。
@MainActor
enum PodcastPlayerEpisodeActions {
    enum Download: Equatable {
        /// 已经下好了。正在播它,不给删除:删掉解码器正在读的文件只会卡住。
        case downloaded
        case available
        case inProgress
    }

    static func episode(_ player: AudioPlayerService) -> (episode: PodcastEpisode, show: PodcastShow)? {
        guard let song = player.currentSong, PodcastPlaybackSong.isEpisode(song) else { return nil }
        return PodcastStore.shared.episode(id: song.id)
    }

    /// 节目还订着(或开着预览)才有节目页可去。
    static func showID(_ player: AudioPlayerService) -> String? {
        episode(player)?.show.id
    }

    static func download(_ player: AudioPlayerService) -> Download? {
        guard let found = episode(player) else { return nil }
        let downloads = PodcastDownloadStore.shared
        if downloads.isDownloaded(found.episode.id) { return .downloaded }
        switch downloads.states[found.episode.id] {
        case .queued, .downloading: return .inProgress
        case .failed, nil: return .available
        }
    }

    static func toggleDownload(_ player: AudioPlayerService) {
        guard let found = episode(player) else { return }
        switch download(player) {
        case .available: PodcastDownloadStore.shared.download(found.episode)
        case .inProgress: PodcastDownloadStore.shared.cancel(found.episode.id)
        case .downloaded, nil: break
        }
    }
}

// MARK: - Up next

/// 播客播放页的「接下来」:队列里这一集之后的单集,和音乐的「接下来播放」是同一份队列。
/// 点一行放那一集(后面的不动),左滑或长按删掉一行,右上角清空。
/// iPhone 上在目录面板的 sheet 里,iPad、折叠屏与 Mac 在播放页右栏里。
struct PodcastUpNextList: View {
    /// 嵌在播放页里时按播放页的颜色画;sheet 里用系统颜色。
    var palette: SpokenWordPlayerPalette?
    /// 点了一行之后(sheet 借此关掉)。
    var onOpen: (() -> Void)?

    @Environment(AudioPlayerService.self) private var player
    @AppStorage(PodcastPlaybackSettings.continuousPlaybackKey) private var continuousPlayback = true

    /// 队列里插进整张专辑也只列前面这些:这里是给听播客的人看后面几集的。
    private static let visibleLimit = 100

    private var primary: Color { palette?.primary ?? .primary }
    private var secondary: Color { palette?.secondary ?? .secondary }
    private var accent: Color { palette?.accent ?? .accentColor }

    var body: some View {
        // 读这两样让列表跟着收听进度与听完标记刷新。
        let _ = SpokenWordStore.shared.positions.count
        let _ = SpokenWordStore.shared.finishedAt.count
        let upcoming = player.firstCurrentRoundUpcomingEntries(limit: Self.visibleLimit)
        List {
            if upcoming.isEmpty {
                emptyState
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else {
                Section {
                    ForEach(upcoming) { item in
                        row(item)
                    }
                    .onMove { source, destination in
                        move(upcoming, fromOffsets: source, toOffset: destination)
                    }
                } header: {
                    header(upcoming)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(palette == nil ? .automatic : .hidden)
    }

    private func header(_ upcoming: [QueuePresentationEntry]) -> some View {
        let stopAfterCurrent = player.currentSong != nil
            && player.sleepStopAfterSongID == player.currentSong?.id
            && player.selectedChapterSleep == nil
        let totalDuration = totalAdjustedDuration(for: upcoming)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(headerTitle(count: upcoming.count, totalDuration: totalDuration))
                    .font(.footnote.weight(.semibold).monospacedDigit())
                    .foregroundStyle(secondary)
                    .lineLimit(1)
                Spacer()
                if player.currentSong != nil {
                    Button {
                        pmWithAnimation(.control) {
                            if stopAfterCurrent {
                                player.cancelSleep()
                            } else {
                                player.scheduleSleepAtTrackEnd()
                            }
                        }
                    } label: {
                        Label(
                            String(localized: "sleep_at_item_end"),
                            systemImage: stopAfterCurrent ? "stop.circle.fill" : "stop.circle"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(stopAfterCurrent ? accent : secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            (stopAfterCurrent ? accent.opacity(0.16) : secondary.opacity(0.12)),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                }
                if player.canRemoveUpcomingQueueEntries {
                    Button("clear") {
                        pmWithAnimation(.list) {
                            // 从后往前删,每删一项队列里前面的位置都不变。
                            for item in upcoming.reversed() {
                                _ = player.removeUpcomingQueueEntry(occurrence(item))
                            }
                        }
                    }
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(accent)
                }
            }
        }
        .textCase(nil)
    }

    private func headerTitle(count: Int, totalDuration: TimeInterval) -> String {
        var parts = [String(localized: "up_next"), "\(count)"]
        if totalDuration >= 60, let formatted = PodcastFormat.duration(totalDuration) {
            parts.append(formatted)
        }
        return parts.joined(separator: " · ")
    }

    private func totalAdjustedDuration(for upcoming: [QueuePresentationEntry]) -> TimeInterval {
        let store = SpokenWordStore.shared
        return upcoming.reduce(0) { total, item in
            let song = item.entry.song
            guard !store.isFinished(songID: song.id) else { return total }
            let rawRemaining: TimeInterval
            if let stored = store.position(forSongID: song.id), stored.duration > stored.position {
                rawRemaining = stored.duration - stored.position
            } else {
                rawRemaining = max(0, song.duration)
            }
            let rate = player.requestedPlaybackRate(for: song)
            return total + SpokenWordNowPlayingPolicy.listeningTime(forContent: rawRemaining, rate: rate)
        }
    }

    private func move(
        _ upcoming: [QueuePresentationEntry],
        fromOffsets source: IndexSet,
        toOffset destination: Int
    ) {
        guard player.canRemoveUpcomingQueueEntries else { return }
        let occurrences = upcoming.map(occurrence)
        let steps = QueueUpcomingReorderPolicy.moveSteps(
            fromOffsets: source,
            toOffset: destination,
            in: occurrences
        )
        guard !steps.isEmpty else { return }
        pmWithAnimation(.list) {
            for step in steps {
                _ = player.moveUpcomingQueueEntry(step.dragged, over: step.over)
            }
        }
    }

    private func row(_ item: QueuePresentationEntry) -> some View {
        Button {
            guard let index = player.queueEntries.firstIndex(where: { $0.id == item.entry.id }) else { return }
            Task { await player.playFromQueue(at: index) }
            onOpen?()
        } label: {
            PodcastUpNextRow(
                song: item.entry.song,
                playbackRate: player.requestedPlaybackRate(for: item.entry.song),
                palette: palette
            )
        }
        .buttonStyle(.plain)
        .listRowBackground(Color.clear)
        .contextMenu {
            if player.canRemoveUpcomingQueueEntries {
                Button(role: .destructive) {
                    remove(item)
                } label: {
                    Label("podcast_player_remove_from_up_next", systemImage: "minus.circle")
                }
            }
        }
        #if os(iOS)
        .swipeActions {
            if player.canRemoveUpcomingQueueEntries {
                Button { // 不带 role(#475):移除可能被拒(队列刚变过),destructive 会先动画删掉这一行,列表与数据对不上就闪退
                    remove(item)
                } label: {
                    Label("podcast_player_remove_from_up_next", systemImage: "minus.circle")
                }.tint(.red)
            }
        }
        #endif
    }

    private func remove(_ item: QueuePresentationEntry) {
        pmWithAnimation(.list) {
            _ = player.removeUpcomingQueueEntry(occurrence(item))
        }
    }

    private func occurrence(_ item: QueuePresentationEntry) -> QueueReorderOccurrenceID {
        QueueReorderOccurrenceID(queueEntryID: item.id.queueEntryID, roundOffset: item.id.roundOffset)
    }

    /// 后面没排东西:这一集放完就停。「连续播放」关着时顺手给出开关,开了以后
    /// 从节目页或单集列表起播,后面的单集会一起排进来。
    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("podcast_player_up_next_empty")
                .font(.body)
                .foregroundStyle(primary)
            if !continuousPlayback {
                Toggle("podcast_continuous_playback", isOn: $continuousPlayback)
                    .tint(accent)
                    .foregroundStyle(primary)
                Text("podcast_continuous_playback_footer")
                    .font(.footnote)
                    .foregroundStyle(secondary)
            }
        }
        .padding(.vertical, 8)
    }
}

/// 「接下来」里的一行:方形封面、单集名、节目名与还剩多少。
private struct PodcastUpNextRow: View {
    let song: Song
    var playbackRate: Float = 1
    var palette: SpokenWordPlayerPalette?

    private var primary: Color { palette?.primary ?? .primary }
    private var secondary: Color { palette?.secondary ?? .secondary }

    var body: some View {
        let isEpisode = PodcastPlaybackSong.isEpisode(song) || SpokenWordStore.shared.isPodcast(song)
        HStack(spacing: 12) {
            CachedArtworkView(
                coverRef: song.coverArtFileName,
                songID: song.id,
                size: 48,
                cornerRadius: 8,
                sourceID: song.sourceID,
                filePath: song.filePath,
                fileFormat: song.fileFormat,
                placeholderIcon: isEpisode ? "antenna.radiowaves.left.and.right" : "music.note"
            )
            .frame(width: 48, height: 48)

            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: song.title)
                    .font(.body)
                    .foregroundStyle(primary)
                    .lineLimit(2)
                if let subtitle {
                    Text(verbatim: subtitle)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String? {
        let owner = (song.albumTitle?.isEmpty == false ? song.albumTitle : nil) ?? song.artistName
        // 时长在前:节目名常常很长,放后面会把时长截掉。
        let parts = [progress, owner].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 听完的说「已播放」,听到一半的说还剩多久,没听过的说多长（按该节目有效倍速折算）。
    private var progress: String? {
        let store = SpokenWordStore.shared
        if store.isFinished(songID: song.id) { return String(localized: "podcast_played") }
        if let stored = store.position(forSongID: song.id), stored.duration > stored.position {
            let adjusted = SpokenWordNowPlayingPolicy.listeningTime(
                forContent: stored.duration - stored.position,
                rate: playbackRate
            )
            return PodcastFormat.remaining(adjusted)
        }
        let adjusted = SpokenWordNowPlayingPolicy.listeningTime(
            forContent: song.duration,
            rate: playbackRate
        )
        return PodcastFormat.duration(adjusted)
    }
}

// MARK: - Menu items

/// 播客页「上次的队列」区块（受「调整区块」控制，没有可恢复的播客队列时不绘制任何内容）。
struct PodcastRememberedQueueSection: View {
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        let _ = PodcastQueueMemoryStore.shared.memory
        let _ = SpokenWordStore.shared.finishedAt.count
        if let summary = player.rememberedPodcastQueueSummary {
            PodcastRememberedQueueBannerContent(summary: summary)
                .padding(.horizontal, 16)
        }
    }
}

private struct PodcastRememberedQueueBannerContent: View {
    let summary: (lead: PodcastQueueMemoryStore.Item, remainingCount: Int)
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "text.line.first.and.arrowtriangle.forward")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(ListeningSpace.podcast.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "\(String(localized: "up_next")) · \(summary.remainingCount)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(ListeningSpace.podcast.tint)
                Text(verbatim: summary.lead.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button("podcast_continue") {
                Task { _ = await player.resumeRememberedPodcastQueue() }
            }
            .buttonStyle(.borderedProminent)
            .tint(ListeningSpace.podcast.tint)
            .controlSize(.small)
            Button {
                pmWithAnimation(.list) {
                    PodcastQueueMemoryStore.shared.clear()
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("clear"))
        }
        .padding(12)
        .background(
            ListeningSpace.podcast.tint.opacity(0.10),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }
}

/// 更多菜单里「下载 / 取消下载」这一项。单独一个视图:下载进度一变只重算它,不惊动整个播放页;
/// 进度不写在这一项上,所以它也不带着展开的菜单重建。
/// 已经下好的不给「删除下载」:正在播的就是这个文件。
struct PodcastPlayerDownloadMenuItem: View {
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        StableMenuContent(PodcastPlayerEpisodeActions.download(player)) { download in
            switch download {
            case .available:
                Button {
                    PodcastPlayerEpisodeActions.toggleDownload(player)
                } label: {
                    Label("podcast_download", systemImage: "arrow.down.circle")
                }
            case .inProgress:
                Button {
                    PodcastPlayerEpisodeActions.toggleDownload(player)
                } label: {
                    Label("podcast_cancel_download", systemImage: "xmark.circle")
                }
            case .downloaded, nil:
                EmptyView()
            }
        }
    }
}
