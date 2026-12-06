import Foundation
import PrimuseKit

/// 文稿显示偏移(#320):全局一层(输出设备的延迟),加上这一集 / 这本书自己的一层(插播广告)。
/// 音乐歌词另有按首记的一层(播放页「歌词时间」刻度尺),不叠文稿的全局那一层。
/// 只在本机记:车载、蓝牙这类延迟跟着设备走,换一台设备不一样。
@MainActor
@Observable
final class SpokenWordTranscriptOffsetStore {
    static let shared = SpokenWordTranscriptOffsetStore()

    private static let globalKey = "primuse.transcriptOffset.global"
    private static let itemsKey = "primuse.transcriptOffset.items.v1"
    /// 单集 / 书 / 歌各自的偏移最多记这么多条,超了丢最早改的。
    private static let itemLimit = 1500
    /// 拖刻度尺时一秒能改十几次:存盘和通知锁屏、小组件、桌面歌词重新取歌词等停手这么久再做,
    /// 播放页自己的歌词每一格都马上跟着挪。
    private static let settleDelay: Duration = .milliseconds(400)

    private struct ItemRecord: Codable {
        var delay: TimeInterval
        var updatedAt: Date
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let publishesUserLyricsSync: Bool
    @ObservationIgnored private var settleTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSyncedKeys: Set<String> = []

    /// 所有文稿统一挪的秒数,正数是往后挪。
    private(set) var globalDelay: TimeInterval
    private var items: [String: ItemRecord]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.publishesUserLyricsSync = defaults === UserDefaults.standard
        globalDelay = SpokenWordTranscriptOffsetPolicy.normalized(defaults.double(forKey: Self.globalKey))
        if let data = defaults.data(forKey: Self.itemsKey),
           let decoded = try? JSONDecoder().decode([String: ItemRecord].self, from: data) {
            items = decoded
        } else {
            items = [:]
        }
    }

    func itemDelay(forKey key: String) -> TimeInterval? {
        items[key]?.delay
    }

    func effectiveDelay(forKey key: String) -> TimeInterval {
        SpokenWordTranscriptOffsetPolicy.effectiveDelay(global: globalDelay, item: items[key]?.delay)
    }

    func setGlobalDelay(_ delay: TimeInterval) {
        let normalized = SpokenWordTranscriptOffsetPolicy.normalized(delay)
        guard normalized != globalDelay else { return }
        globalDelay = normalized
        defaults.set(normalized, forKey: Self.globalKey)
        Self.notifyChanged()
    }

    func setItemDelay(_ delay: TimeInterval, forKey key: String) {
        let normalized = SpokenWordTranscriptOffsetPolicy.normalized(delay)
        guard normalized != (items[key]?.delay ?? 0) else { return }
        if normalized == 0 {
            items[key] = nil
        } else {
            items[key] = ItemRecord(delay: normalized, updatedAt: Date())
            if items.count > Self.itemLimit {
                let overflow = items.sorted { $0.value.updatedAt < $1.value.updatedAt }
                    .prefix(items.count - Self.itemLimit)
                for (staleKey, _) in overflow { items[staleKey] = nil }
            }
        }
        if publishesUserLyricsSync, key.hasPrefix("lyrics:") {
            pendingSyncedKeys.insert(key)
        }
        Self.notifyPlayer()
        scheduleSettle()
    }

    /// 停手之后再存盘、再让锁屏这些地方重新取歌词。
    private func scheduleSettle() {
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.settleDelay)
            guard let self, !Task.isCancelled else { return }
            if let data = try? JSONEncoder().encode(self.items) {
                self.defaults.set(data, forKey: Self.itemsKey)
            }
            if self.publishesUserLyricsSync, !self.pendingSyncedKeys.isEmpty {
                let keys = self.pendingSyncedKeys
                self.pendingSyncedKeys.removeAll()
                for key in keys {
                    UserLyricsSyncStore.shared.recordLocalMusicOffset(
                        delay: self.items[key]?.delay ?? 0,
                        forLyricsItemKey: key
                    )
                }
            }
            Self.notifySystemSurfaces()
        }
    }

    // MARK: - Songs

    /// 这首歌在播放器里按哪一层记(有声书、播客)。音乐见 `lyricsItemKey(for:)`。
    func itemKey(for song: Song) -> String? {
        let isPodcast = PodcastPlaybackSong.isEpisode(song) || SpokenWordStore.shared.isPodcast(song)
        guard isPodcast || SpokenWordStore.shared.isSpokenWord(song) else { return nil }
        return SpokenWordTranscriptOffsetPolicy.itemKey(
            songID: song.id,
            bookID: isPodcast ? nil : AppServices.shared.playerService.spokenWordBookID(for: song),
            isPodcastEpisode: isPodcast
        )
    }

    /// 音乐歌词按首记的那一层;有声书、播客返回 nil(它们走 `itemKey(for:)`)。
    func lyricsItemKey(for song: Song) -> String? {
        guard itemKey(for: song) == nil else { return nil }
        if publishesUserLyricsSync {
            UserLyricsSyncStore.shared.noteSongAndMaterializeOffsetIfNeeded(song)
        }
        return LyricsTimingPolicy.itemKey(songID: song.id)
    }

    func effectiveDelay(for song: Song) -> TimeInterval {
        if let key = itemKey(for: song) { return effectiveDelay(forKey: key) }
        guard let key = lyricsItemKey(for: song) else { return 0 }
        return items[key]?.delay ?? 0
    }

    /// 显示用的文稿与歌词:先换到这一段自己的时间轴,再按这首的偏移平移。
    func presenting(_ lines: [LyricLine], for song: Song?) -> [LyricLine] {
        guard let song, !lines.isEmpty else { return lines }
        return SpokenWordTranscriptOffsetPolicy.applying(
            delay: effectiveDelay(for: song),
            to: Self.segmentTimeline(lines, for: song)
        )
    }

    /// 整轨 CUE 分轨读到的是整个文件那份歌词 / 文稿、串烧的一段读到的是整首的歌词时,只留
    /// 这一段时间窗里的行并平移到这一段的起点(#426):播放器给这两种的时间都从这一段的起点算。
    private static func segmentTimeline(_ lines: [LyricLine], for song: Song) -> [LyricLine] {
        if let segment = CueTrackLyricsTimelinePolicy.segment(for: song) {
            return CueTrackLyricsTimelinePolicy.presenting(lines, in: segment)
        }
        if let slice = CueTrackLyricsTimelinePolicy.medleySliceSegment(for: song),
           AppServices.shared.playerService.medleySongIDs.contains(song.id) {
            return CueTrackLyricsTimelinePolicy.presenting(lines, in: slice, assumingWholeFile: true)
        }
        return lines
    }

    /// 偏移变了:播放页马上重排一遍。
    private static func notifyChanged() {
        notifyPlayer()
        notifySystemSurfaces()
    }

    private static func notifyPlayer() {
        NotificationCenter.default.post(name: .primuseTranscriptOffsetDidChange, object: nil)
    }

    /// 锁屏、小组件、Mac 桌面歌词这些按「歌词变了」重新取一遍。
    private static func notifySystemSurfaces() {
        if let songID = AppServices.shared.playerService.currentSong?.id {
            NotificationCenter.default.post(name: .primuseLyricsDidChange, object: songID)
        }
    }
}

extension SpokenWordTranscriptOffsetStore {
    /// 没按偏移挪过、但已换到这一段自己时间轴上的歌词(CUE 分轨、串烧里的一段):播放页「歌词时间」
    /// 面板的跟拍校准、自动对齐拿它和播放时间、这一段的声音比。
    func unshiftedTimeline(_ lines: [LyricLine], for song: Song) -> [LyricLine] {
        Self.segmentTimeline(lines, for: song)
    }

    /// 将 iCloud 同步收到的单曲歌词时间偏移直接落盘（不反向触发同步上报）。
    func applySyncedMusicDelay(_ delay: TimeInterval, forSongID songID: String) {
        let key = LyricsTimingPolicy.itemKey(songID: songID)
        let normalized = SpokenWordTranscriptOffsetPolicy.normalized(delay)
        guard normalized != (items[key]?.delay ?? 0) else { return }
        if normalized == 0 {
            items[key] = nil
        } else {
            items[key] = ItemRecord(delay: normalized, updatedAt: Date())
            if items.count > Self.itemLimit {
                let overflow = items.sorted { $0.value.updatedAt < $1.value.updatedAt }
                    .prefix(items.count - Self.itemLimit)
                for (staleKey, _) in overflow { items[staleKey] = nil }
            }
        }
        if let data = try? JSONEncoder().encode(items) {
            defaults.set(data, forKey: Self.itemsKey)
        }
        Self.notifyChanged()
    }

    func allMusicOffsetSongIDs() -> Set<String> {
        let prefix = "lyrics:"
        var result: Set<String> = []
        for (key, record) in items where key.hasPrefix(prefix) && record.delay != 0 {
            let songID = String(key.dropFirst(prefix.count))
            if !songID.isEmpty { result.insert(songID) }
        }
        return result
    }
}

extension Notification.Name {
    static let primuseTranscriptOffsetDidChange = Notification.Name("primuse.transcriptOffsetDidChange")
}
