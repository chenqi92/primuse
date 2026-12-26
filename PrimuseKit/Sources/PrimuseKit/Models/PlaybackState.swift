import Foundation

public enum RepeatMode: String, Codable, Sendable {
    case off
    case all
    case one
}

/// 队列页那颗「播放方式」键(#338):随机与循环两个开关合成一颗,点一下换下一种。
/// 状态仍是播放器上那两个开关,这里只管怎么读成一种、怎么换到下一种。
public enum PlaybackOrderMode: String, CaseIterable, Sendable {
    case sequential
    case repeatAll
    case repeatOne
    case shuffle

    /// 两个开关现在落在哪一种上。单曲循环决定实际播什么,随机同时开着也算单曲循环。
    public init(shuffleEnabled: Bool, repeatMode: RepeatMode) {
        if repeatMode == .one {
            self = .repeatOne
        } else if shuffleEnabled {
            self = .shuffle
        } else if repeatMode == .all {
            self = .repeatAll
        } else {
            self = .sequential
        }
    }

    /// 点一下换到的下一种:顺序 → 列表循环 → 单曲循环 → 随机 → 顺序。队列不到两首、随机打不开时跳过随机。
    public func next(allowsShuffle: Bool) -> PlaybackOrderMode {
        let order = Self.allCases
        var index = order.firstIndex(of: self) ?? 0
        repeat {
            index = (index + 1) % order.count
        } while order[index] == .shuffle && !allowsShuffle
        return order[index]
    }

    /// 换到这一种后两个开关的值。进随机时原来是单曲循环就改成列表循环(随机播完一轮接着来),
    /// 原来是顺序或列表循环的照旧。
    public func settings(from currentRepeat: RepeatMode) -> (shuffleEnabled: Bool, repeatMode: RepeatMode) {
        switch self {
        case .sequential: (false, .off)
        case .repeatAll: (false, .all)
        case .repeatOne: (false, .one)
        case .shuffle: (true, currentRepeat == .one ? .all : currentRepeat)
        }
    }

    public var symbolName: String {
        switch self {
        case .sequential: "list.number"
        case .repeatAll: "repeat"
        case .repeatOne: "repeat.1"
        case .shuffle: "shuffle"
        }
    }
}

/// 播放页合并键的常用方式。独立保存，替换按钮布局或临时选用其他方式时都保留。
public struct PlaybackModeCycle: RawRepresentable, Equatable, Sendable {
    public static let storageKey = "primuse.player.controls.playModeCycle.v1"
    public private(set) var modes = PlaybackOrderMode.allCases

    public init() {}

    public init?(rawValue: String) {
        let names = rawValue.components(separatedBy: ",")
        let selected = PlaybackOrderMode.allCases.filter { names.contains($0.rawValue) }
        guard selected.count >= 2, selected.count == names.count else { return nil }
        modes = selected
    }

    public var rawValue: String { modes.map(\.rawValue).joined(separator: ",") }

    public func canToggle(_ mode: PlaybackOrderMode) -> Bool {
        modes.count > 2 || !modes.contains(mode)
    }

    public mutating func setEnabled(_ enabled: Bool, for mode: PlaybackOrderMode) {
        guard canToggle(mode) else { return }
        modes = PlaybackOrderMode.allCases.filter { $0 == mode ? enabled : modes.contains($0) }
    }

    /// 队列或系统控制可能已切到常用方式以外，仍从当前档位向后找。
    public func next(after current: PlaybackOrderMode, allowsShuffle: Bool) -> PlaybackOrderMode {
        var candidate = current
        for _ in PlaybackOrderMode.allCases {
            candidate = candidate.next(allowsShuffle: allowsShuffle)
            if modes.contains(candidate) { return candidate }
        }
        return current
    }

    public enum Menu: Sendable {
        case allModes, selectedModes, shufflePreferences
    }

    public func menu(shuffleEnabled: Bool, behavior: RepeatBehavior, abRepeatTakesOver: Bool) -> Menu {
        guard !abRepeatTakesOver, behavior.eachTrackStop == nil else { return .allModes }
        let mode = PlaybackOrderMode(shuffleEnabled: shuffleEnabled, repeatMode: behavior.repeatMode)
        if mode == .shuffle { return .shufflePreferences }
        guard modes != PlaybackOrderMode.allCases, modes.contains(mode) else { return .allModes }
        return .selectedModes
    }
}

/// 随机键（顺序 / 随机）这一刻的样子。像循环键一样每种状态一个图标，不只靠亮不亮区分：
/// 沉浸模式这类封面色场上，亮色和暗色常常分不开。队列只有一首时随机打不开，换成「只有一首」，
/// 和单曲循环的图标分开。
public enum ShuffleKeyState: Sendable, Equatable {
    case sequential
    case shuffled
    case singleItem

    public init(shuffleEnabled: Bool, queueCount: Int) {
        if shuffleEnabled {
            self = .shuffled
        } else if queueCount == 1 {
            self = .singleItem
        } else {
            self = .sequential
        }
    }

    public var symbolName: String {
        switch self {
        case .sequential: PlaybackOrderMode.sequential.symbolName
        case .shuffled: PlaybackOrderMode.shuffle.symbolName
        case .singleItem: "1.circle"
        }
    }

    /// 只有随机开着时提亮；顺序是默认，只有一首时只是说明。
    public var isActive: Bool { self == .shuffled }
}

/// 循环关着时每首播完都停。锁屏、CarPlay、Siri、Apple Music、小组件和手表只认 `RepeatMode`
/// 那三种,这两种在它们那里都是「循环关」;从那些地方打开列表循环或单曲循环就换掉它。
public enum EachTrackStop: String, Codable, Sendable {
    /// 停在播完的这首上,再按播放从头放它(「单曲播一遍」)。
    case stay
    /// 停下时下一首已经就位,再按播放接着放下一首(「逐首播放」)。
    case cueNext
}

/// 循环键、「播放方式」键菜单里的「播完之后」:`RepeatMode` 的三种,加上每首播完都停的两种。
public enum RepeatBehavior: String, CaseIterable, Sendable, Identifiable {
    case off
    case all
    case one
    case playOnce
    case trackByTrack

    public var id: String { rawValue }

    public init(repeatMode: RepeatMode, eachTrackStop: EachTrackStop?) {
        switch repeatMode {
        case .all: self = .all
        case .one: self = .one
        case .off:
            switch eachTrackStop {
            case .stay?: self = .playOnce
            case .cueNext?: self = .trackByTrack
            case nil: self = .off
            }
        }
    }

    public var repeatMode: RepeatMode {
        switch self {
        case .all: .all
        case .one: .one
        case .off, .playOnce, .trackByTrack: .off
        }
    }

    public var eachTrackStop: EachTrackStop? {
        switch self {
        case .playOnce: .stay
        case .trackByTrack: .cueNext
        case .off, .all, .one: nil
        }
    }

    /// 点一下循环键换到的下一种:关 → 列表循环 → 单曲循环 → 关。每首播完都停的两种只在长按菜单里,
    /// 点一下回到关。
    public var next: RepeatBehavior {
        switch self {
        case .off: .all
        case .all: .one
        case .one, .playOnce, .trackByTrack: .off
        }
    }

    /// 菜单里列出来的几种。每首播完都停要靠本机判断曲终,Apple Music 自己排队列时做不到。
    public static func choices(includingEachTrackStops: Bool) -> [RepeatBehavior] {
        includingEachTrackStops ? allCases : [.off, .all, .one]
    }

    /// 按钮上的图标，各种播放行为直接通过形状区分。
    public var symbolName: String {
        switch self {
        case .off: "arrow.right"
        case .all: "repeat"
        case .one: "repeat.1"
        case .playOnce: "arrow.right.to.line"
        case .trackByTrack: "forward.frame"
        }
    }

    public var isActive: Bool { self != .off }
}

public struct PlaybackState: Codable, Sendable {
    public var currentSongID: String?
    public var songTitle: String?
    public var artistName: String?
    public var albumTitle: String?
    public var fileFormat: String?
    public var coverArtData: Data? // small thumbnail < 100KB
    /// Filename of cover image stored in the App Group shared container (for Widget rendering)
    public var coverImageName: String?
    public var isPlaying: Bool
    public var currentTime: TimeInterval
    public var duration: TimeInterval
    // crash-pattern: allow song-id-collection-property active playback queue window IDs bounded by QueueWindowPolicy.windowLimit
    public var queueSongIDs: [String]
    /// Optional for backward-compatible decoding of snapshots written by
    /// versions before Internet radio support.
    public var playbackKind: PlaybackKind?
    public var radioStationID: String?
    /// Optional for backward-compatible decoding of snapshots written before
    /// the interactive desktop controls exposed repeat state.
    public var repeatMode: RepeatMode?
    /// Whether the current song is in the "Liked" system playlist. Optional so
    /// snapshots written before the lock-screen like button still decode.
    /// The widget can only render the heart, never resolve it — the library
    /// lives in the app sandbox, so the app has to publish it here.
    public var isLiked: Bool?
    /// Time at which `currentTime` was sampled. Optional so snapshots from
    /// older app versions continue to decode.
    public var updatedAt: Date?
    /// Set while a spoken-word item plays: the widget draws skips instead of
    /// track buttons and the book instead of the album. Optional, so older
    /// snapshots decode as music.
    public var spokenWord: SpokenWordPlaybackInfo?
    /// Media seconds per wall-clock second. Optional so snapshots written by
    /// older app versions continue to decode and default to 1.0× speed.
    public var playbackRate: Double?

    public init(
        currentSongID: String? = nil,
        songTitle: String? = nil,
        artistName: String? = nil,
        albumTitle: String? = nil,
        fileFormat: String? = nil,
        coverArtData: Data? = nil,
        coverImageName: String? = nil,
        isPlaying: Bool = false,
        currentTime: TimeInterval = 0,
        duration: TimeInterval = 0,
        queueSongIDs: [String] = [],
        playbackKind: PlaybackKind? = nil,
        radioStationID: String? = nil,
        repeatMode: RepeatMode? = nil,
        isLiked: Bool? = nil,
        updatedAt: Date? = nil,
        spokenWord: SpokenWordPlaybackInfo? = nil,
        playbackRate: Double? = nil
    ) {
        self.currentSongID = currentSongID
        self.songTitle = songTitle
        self.artistName = artistName
        self.albumTitle = albumTitle
        self.fileFormat = fileFormat
        self.coverArtData = coverArtData
        self.coverImageName = coverImageName
        self.isPlaying = isPlaying
        self.currentTime = currentTime
        self.duration = duration
        self.queueSongIDs = queueSongIDs
        self.playbackKind = playbackKind
        self.radioStationID = radioStationID
        self.repeatMode = repeatMode
        self.isLiked = isLiked
        self.updatedAt = updatedAt
        self.spokenWord = spokenWord
        self.playbackRate = playbackRate
    }

    /// Valid positive playback rate for timeline projection, defaulting to 1.0×.
    public var effectivePlaybackRate: Double {
        WidgetPlaybackTimingPolicy.normalizedRate(playbackRate)
    }

    /// Projected content playback position at `date`, advancing at `effectivePlaybackRate` while playing.
    public func effectiveElapsed(at date: Date, referenceDate: Date? = nil) -> TimeInterval {
        let base = currentTime.isFinite ? max(0, currentTime) : 0
        guard isPlaying, !isLiveStream, duration.isFinite, duration > 0 else {
            return duration.isFinite && duration > 0 ? min(duration, base) : base
        }
        let anchor = referenceDate ?? updatedAt ?? date
        let wallDelta = max(0, date.timeIntervalSince(anchor))
        return min(duration, base + wallDelta * effectivePlaybackRate)
    }

    public var isLiveStream: Bool { playbackKind == .liveRadio }

    public var isSpokenWord: Bool { spokenWord != nil && !isLiveStream }

    /// The station actually playing — not one selected but stopped, nor one
    /// still connecting. Widgets mark it the way the app's radio page does.
    public var playingRadioStationID: String? {
        isLiveStream && isPlaying ? radioStationID : nil
    }

    /// The item actually playing when it is not a station — a podcast
    /// episode, a chapter of a book. Widgets turn its play key into pause.
    public var playingItemID: String? {
        !isLiveStream && isPlaying ? currentSongID : nil
    }

    /// The way of listening the current item belongs to, for the symbol a
    /// widget names it with. A podcast file kept in a music source reads as
    /// spoken word: only subscribed episodes carry the podcast id.
    public var listeningSpace: ListeningSpace {
        if isLiveStream { return .radio }
        if let id = currentSongID, PodcastIdentity.isEpisodeID(id) { return .podcast }
        return isSpokenWord ? .spokenWord : .music
    }

    /// The book whose chapter is actually playing.
    public var playingSpokenWordBookID: String? {
        isSpokenWord && isPlaying ? spokenWord?.bookID : nil
    }

    public static func load() -> PlaybackState? {
        guard let defaults = UserDefaults(suiteName: PrimuseConstants.appGroupIdentifier),
              let data = defaults.data(forKey: PrimuseConstants.playbackStateKey) else {
            return nil
        }
        return try? JSONDecoder().decode(PlaybackState.self, from: data)
    }

    @discardableResult
    public func save() -> Bool {
        var snapshot = self
        if snapshot.updatedAt == nil {
            snapshot.updatedAt = Date()
        }
        guard let defaults = UserDefaults(suiteName: PrimuseConstants.appGroupIdentifier),
              let data = try? JSONEncoder().encode(snapshot) else {
            return false
        }
        defaults.set(data, forKey: PrimuseConstants.playbackStateKey)
        return true
    }

    public static func clear() {
        UserDefaults(suiteName: PrimuseConstants.appGroupIdentifier)?.removeObject(forKey: PrimuseConstants.playbackStateKey)
    }
}
