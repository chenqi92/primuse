import Foundation

// Shared App Group snapshots powering the secondary home-screen widgets
// (lyrics / listening stats / music sources / year-in-review). The main app
// computes these and writes them; the WidgetKit extension only reads.
//
// All four mirror the PlaybackState.load()/save() pattern but go through a
// shared codable helper to cut boilerplate.

enum WidgetSharedStore {
    static var defaults: UserDefaults? {
        UserDefaults(suiteName: PrimuseConstants.appGroupIdentifier)
    }

    static func save<T: Encodable>(_ value: T, key: String) {
        guard let defaults, let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }

    static func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let defaults, let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// App Group container URL holding the widget cover JPEGs/PNGs.
    static var containerURL: URL? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: PrimuseConstants.appGroupIdentifier
        )
    }

    /// Removes every widget cover file the main app drops in the shared
    /// container (`widget_cover.png`, `widget_album_*.jpg`, `widget_book_*.jpg`). Call this when
    /// widget sync is turned off or the shared data scope is narrowed below
    /// `cover`, so the WidgetKit extension can't keep rendering album art the
    /// user no longer wants disclosed. Returns silently if the container is
    /// unavailable or already empty.
    static func clearSharedCoverFiles() {
        guard let containerURL else { return }
        let fm = FileManager.default
        let cover = containerURL.appendingPathComponent("widget_cover.png")
        try? fm.removeItem(at: cover)
        guard let entries = try? fm.contentsOfDirectory(
            at: containerURL,
            includingPropertiesForKeys: nil
        ) else { return }
        for url in entries where url.lastPathComponent.hasPrefix("widget_album_")
            || url.lastPathComponent.hasPrefix(SpokenWordWidgetPolicy.coverFilePrefix)
            || url.lastPathComponent.hasPrefix(PinnedWidgetPolicy.coverFilePrefix)
            || url.lastPathComponent.hasPrefix(ListeningWidgetPolicy.coverPrefix) {
            try? fm.removeItem(at: url)
        }
    }
}

// MARK: - Widget settings (sync gate + refresh cadence)

/// How much of the now-playing payload the user permits Primuse to publish
/// into the App Group container (and therefore expose to the WidgetKit
/// extension). Narrowing the scope is a privacy control: `minimal` keeps only
/// title + artist out of the container, omitting the cover file, playback
/// progress, and full lyrics.
///
/// Raw values must stay byte-identical to the strings the macOS settings UI
/// writes via `@AppStorage` (`MacSettingsView`), so both ends agree.
public enum WidgetSharedDataScope: String, Codable, Sendable, CaseIterable {
    /// Title + Artist + Cover + Progress + Lyrics — the default, full payload.
    case titleArtistCoverProgressLyrics
    /// Title + Artist + Cover + Progress — drops full lyrics.
    case titleArtistCoverProgress
    /// Title + Artist only — drops cover, progress, and lyrics.
    case minimal

    /// Whether the album cover file may be written to / read from the container.
    public var includesCover: Bool { self != .minimal }

    /// Whether playback progress (currentTime / duration) may be published.
    public var includesProgress: Bool { self != .minimal }

    /// Whether the lyrics snapshot may be published.
    public var includesLyrics: Bool { self == .titleArtistCoverProgressLyrics }
}

public enum WidgetRefreshMode: String, Codable, Sendable, CaseIterable {
    case adaptive
    case minute
    case fiveMinutes
    case manual

    /// Timeline reload interval. `nil` = no scheduled refresh (manual only —
    /// the widget still updates whenever the app pushes + reloads timelines).
    public var interval: TimeInterval? {
        switch self {
        case .adaptive:    return 15 * 60
        case .minute:      return 60
        case .fiveMinutes: return 5 * 60
        case .manual:      return nil
        }
    }
}

public enum WidgetSettings {
    /// Defaults to `true` when never set, so widgets get data out of the box.
    public static func syncEnabled() -> Bool {
        guard let defaults = WidgetSharedStore.defaults,
              defaults.object(forKey: PrimuseConstants.widgetSyncEnabledKey) != nil
        else { return true }
        return defaults.bool(forKey: PrimuseConstants.widgetSyncEnabledKey)
    }

    public static func widgetEnabled(_ key: String) -> Bool {
        guard let defaults = WidgetSharedStore.defaults,
              defaults.object(forKey: key) != nil else {
            return true
        }
        return defaults.bool(forKey: key)
    }

    /// The user-selected scope for the now-playing payload. Defaults to the
    /// full payload when never set, matching the settings UI default.
    ///
    /// Consumers must gate what they write into the App Group on this:
    /// `updatePlaybackState` should skip the cover file / progress when
    /// `includesCover` / `includesProgress` are false, and the lyrics publisher
    /// should skip the snapshot when `includesLyrics` is false.
    public static func sharedDataScope() -> WidgetSharedDataScope {
        guard let raw = WidgetSharedStore.defaults?.string(forKey: PrimuseConstants.widgetSharedDataScopeKey),
              let scope = WidgetSharedDataScope(rawValue: raw)
        else { return .titleArtistCoverProgressLyrics }
        return scope
    }

    public static func clickableInteractionEnabled() -> Bool {
        guard let defaults = WidgetSharedStore.defaults,
              defaults.object(forKey: PrimuseConstants.widgetClickableInteractionKey) != nil else {
            return true
        }
        return defaults.bool(forKey: PrimuseConstants.widgetClickableInteractionKey)
    }

    public static func refreshMode() -> WidgetRefreshMode {
        guard let raw = WidgetSharedStore.defaults?.string(forKey: PrimuseConstants.widgetRefreshModeKey),
              let mode = WidgetRefreshMode(rawValue: raw)
        else { return .adaptive }
        return mode
    }

    /// Convenience for TimelineProvider.getTimeline — the next scheduled reload
    /// date for the current refresh mode, or `nil` for manual.
    public static func nextRefreshDate(from now: Date = Date()) -> Date? {
        guard let interval = refreshMode().interval else { return nil }
        return now.addingTimeInterval(interval)
    }
}

/// 播放页「封面样式」在小组件这边的副本。App 每次发布播放状态时写一遍,「封面播放」按它摆封面:
/// 卡片时是圆角方图压在模糊封面上, 铺满时封面贴着小组件的边、渐隐进模糊底。
public enum WidgetPlayerArtworkStyleStore {
    private static let fullBleedKey = "primuse.widget.playerArtworkFullBleed"

    public static func prefersFullBleed() -> Bool {
        WidgetSharedStore.defaults?.bool(forKey: fullBleedKey) ?? false
    }

    /// 值变了才写, 返回 true 时调用方要刷新小组件。
    @discardableResult
    public static func publish(fullBleed: Bool) -> Bool {
        guard let defaults = WidgetSharedStore.defaults,
              defaults.object(forKey: fullBleedKey) == nil || defaults.bool(forKey: fullBleedKey) != fullBleed
        else { return false }
        defaults.set(fullBleed, forKey: fullBleedKey)
        return true
    }
}

/// 屏幕小组件的配色(「颜色和图标 › 屏幕小组件」, #320)。取自封面时进度条、底色、轮廓环和各类的颜色
/// 照主题色与各类自己的颜色画; 单色时这些点缀一律换成中性色, 只有封面带颜色。播放键两种都是中性的
/// 毛玻璃样子, 不跟这个设置。
public enum WidgetColorStyle: String, CaseIterable, Sendable {
    case artwork
    case monochrome

    /// 用户的选择存在 App 自己的 `UserDefaults.standard` 里(随 iCloud 走); 小组件读
    /// `WidgetColorStyleStore` 抄进 App Group 的那一份。
    public static let storageKey = "primuse.widget.colorStyle"
    public static let defaultValue = WidgetColorStyle.artwork

    /// 没设过、或是认不出的值(更新的版本写的)都按默认。
    public init(storedValue: String?) {
        self = storedValue.flatMap(Self.init(rawValue:)) ?? .defaultValue
    }
}

/// `WidgetColorStyle` 在 App Group 里的副本, 照 `WidgetPlayerArtworkStyleStore` 的样子: App 改设置、
/// 启动时、别的设备改了它传过来时各抄一遍。
public enum WidgetColorStyleStore {
    static let key = "primuse.widget.colorStyle"

    public static func load() -> WidgetColorStyle {
        load(from: WidgetSharedStore.defaults)
    }

    /// 值变了才写, 返回 true 时调用方要刷新小组件。
    @discardableResult
    public static func publish(_ style: WidgetColorStyle) -> Bool {
        publish(style, to: WidgetSharedStore.defaults)
    }

    static func load(from defaults: UserDefaults?) -> WidgetColorStyle {
        WidgetColorStyle(storedValue: defaults?.string(forKey: key))
    }

    /// 没写过时小组件按默认画, 默认值就不必写, 也不必为它刷新一次。
    static func publish(_ style: WidgetColorStyle, to defaults: UserDefaults?) -> Bool {
        guard let defaults, load(from: defaults) != style else { return false }
        defaults.set(style.rawValue, forKey: key)
        return true
    }
}

// MARK: - Lyrics

/// Trimmed lyric line for the widget — drops syllable/voice detail (the widget
/// only renders plain lines) to keep the App Group payload small.
public struct WidgetLyricLine: Codable, Sendable, Hashable {
    public var time: TimeInterval
    public var text: String

    public init(time: TimeInterval, text: String) {
        self.time = time
        self.text = text
    }
}

public struct LyricsSnapshot: Codable, Sendable {
    public var songID: String
    public var title: String
    public var artist: String
    public var coverImageName: String?
    public var lines: [WidgetLyricLine]
    /// Index of the line that was current when this snapshot was written.
    public var anchorIndex: Int
    /// Exact playback position represented by `updatedAt`. Older snapshots
    /// omit this value and fall back to the anchor line's start time.
    public var playbackPosition: TimeInterval?
    /// Media seconds per wall-clock second. Older snapshots use normal speed.
    public var playbackRate: Double?
    public var isPlaying: Bool
    /// Presentation direction resolved from the source document's language
    /// metadata or text. `nil` identifies snapshots written by older builds.
    public var writingDirection: LyricWritingDirection?
    public var updatedAt: Date

    public init(songID: String, title: String, artist: String, coverImageName: String?,
                lines: [WidgetLyricLine], anchorIndex: Int,
                playbackPosition: TimeInterval? = nil, playbackRate: Double? = nil, isPlaying: Bool,
                writingDirection: LyricWritingDirection? = nil, updatedAt: Date = Date()) {
        self.songID = songID
        self.title = title
        self.artist = artist
        self.coverImageName = coverImageName
        self.lines = lines
        self.anchorIndex = anchorIndex
        self.playbackPosition = playbackPosition
        self.playbackRate = playbackRate
        self.isPlaying = isPlaying
        self.writingDirection = writingDirection
        self.updatedAt = updatedAt
    }

    public static func load() -> LyricsSnapshot? {
        WidgetSharedStore.load(LyricsSnapshot.self, key: PrimuseConstants.lyricsSnapshotKey)
    }

    public func save() {
        WidgetSharedStore.save(self, key: PrimuseConstants.lyricsSnapshotKey)
    }

    public static func clear() {
        WidgetSharedStore.defaults?.removeObject(forKey: PrimuseConstants.lyricsSnapshotKey)
    }
}

// MARK: - Listening stats

public struct ListeningStatsSnapshot: Codable, Sendable {
    public var totalPlays: Int
    public var totalSeconds: TimeInterval
    /// Per-day play counts for the current month, oldest → newest.
    public var dailyCounts: [Int]
    public var topSongTitle: String?
    public var topSongArtist: String?
    public var updatedAt: Date

    public init(totalPlays: Int, totalSeconds: TimeInterval, dailyCounts: [Int],
                topSongTitle: String?, topSongArtist: String?, updatedAt: Date = Date()) {
        self.totalPlays = totalPlays
        self.totalSeconds = totalSeconds
        self.dailyCounts = dailyCounts
        self.topSongTitle = topSongTitle
        self.topSongArtist = topSongArtist
        self.updatedAt = updatedAt
    }

    public var totalHours: Int { (totalSeconds / 3600).rounded().finiteInt() }

    public static func load() -> ListeningStatsSnapshot? {
        WidgetSharedStore.load(ListeningStatsSnapshot.self, key: PrimuseConstants.listeningStatsKey)
    }

    public func save() {
        WidgetSharedStore.save(self, key: PrimuseConstants.listeningStatsKey)
    }

    public static func clear() {
        WidgetSharedStore.defaults?.removeObject(forKey: PrimuseConstants.listeningStatsKey)
    }
}

// MARK: - Music sources

public enum WidgetSourceStatus: String, Codable, Sendable {
    case online
    case scanning
    case attention
    case disabled
}

public struct WidgetSourceEntry: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var iconName: String
    public var songCount: Int
    public var status: WidgetSourceStatus

    public init(id: String, name: String, iconName: String, songCount: Int, status: WidgetSourceStatus) {
        self.id = id
        self.name = name
        self.iconName = iconName
        self.songCount = songCount
        self.status = status
    }
}

public struct SourcesSnapshot: Codable, Sendable {
    public var totalIndexed: Int
    public var sources: [WidgetSourceEntry]
    public var updatedAt: Date

    public init(totalIndexed: Int, sources: [WidgetSourceEntry], updatedAt: Date = Date()) {
        self.totalIndexed = totalIndexed
        self.sources = sources
        self.updatedAt = updatedAt
    }

    public var sourceCount: Int { sources.count }

    public static func load() -> SourcesSnapshot? {
        WidgetSharedStore.load(SourcesSnapshot.self, key: PrimuseConstants.sourcesSnapshotKey)
    }

    public func save() {
        WidgetSharedStore.save(self, key: PrimuseConstants.sourcesSnapshotKey)
    }

    public static func clear() {
        WidgetSharedStore.defaults?.removeObject(forKey: PrimuseConstants.sourcesSnapshotKey)
    }
}

// MARK: - All-time listening statistics

public struct WrappedSnapshot: Codable, Sendable {
    public var totalPlays: Int
    public var totalSeconds: TimeInterval
    public var topArtist: String?
    public var topSong: String?
    public var updatedAt: Date

    public init(totalPlays: Int, totalSeconds: TimeInterval, topArtist: String?, topSong: String?, updatedAt: Date = Date()) {
        self.totalPlays = totalPlays
        self.totalSeconds = totalSeconds
        self.topArtist = topArtist
        self.topSong = topSong
        self.updatedAt = updatedAt
    }

    public var headline: String {
        guard totalSeconds.isFinite, totalSeconds > 0 else {
            return totalPlays.formatted() + " " + PMString("ext.widget.stats.plays")
        }
        let duration = totalSeconds < 60
            ? Duration.seconds(totalSeconds).formatted(.units(allowed: [.seconds], width: .abbreviated))
            : Duration.seconds(totalSeconds).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
        return PMString("ext.widget.wrapped.headline", duration, totalPlays)
    }

    public static func load() -> WrappedSnapshot? {
        WidgetSharedStore.load(WrappedSnapshot.self, key: PrimuseConstants.wrappedSnapshotKey)
    }

    public func save() {
        WidgetSharedStore.save(self, key: PrimuseConstants.wrappedSnapshotKey)
    }

    public static func clear() {
        WidgetSharedStore.defaults?.removeObject(forKey: PrimuseConstants.wrappedSnapshotKey)
    }
}
