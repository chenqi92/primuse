import Foundation

public enum WidgetLyricPresentationRole: String, Hashable, Sendable {
    case previous
    case current
    case next
}

public struct WidgetLyricPresentationRow: Identifiable, Hashable, Sendable {
    public let index: Int
    public let text: String
    public let role: WidgetLyricPresentationRole

    public var id: Int { index }

    public init(index: Int, text: String, role: WidgetLyricPresentationRole) {
        self.index = index
        self.text = text
        self.role = role
    }
}

/// Chooses a stable lyric window for fixed-height widgets. Reducing the row
/// budget always preserves the current line before dropping surrounding lines.
public enum WidgetLyricsPresentationPolicy {
    public static let compactMaximumRowCount = 3
    public static let largeMaximumRowCount = 8

    public static let timelineCapacity = 96

    /// Wall-clock lead compensating for WidgetKit's host commit latency and
    /// entry-transition animation so the highlighted row settles on the vocal cue.
    public static let timelineDeliveryLead: TimeInterval = 0.35

    /// Maximum tolerated drift (scaled by speed above 1×) before the player
    /// republishes a realigned lyric snapshot after startup or buffering stalls.
    public static let playbackDriftTolerance: TimeInterval = 0.45

    public static func handoffLookahead(for lines: [LyricLine]) -> TimeInterval {
        lines.contains(where: \.containsWordLevelContent) ? 0.10 : 0.25
    }

    public static func displayTime(of line: LyricLine, lookahead: TimeInterval) -> TimeInterval {
        line.isSynchronized ? line.timestamp - lookahead : line.timestamp
    }

    /// Apply the same handoff as Now Playing to the cues, never to the playback
    /// clock shared with the progress bar. A seek can then reuse these cues.
    public static func displayLines(_ lines: [LyricLine]) -> [WidgetLyricLine] {
        let lookahead = handoffLookahead(for: lines)
        return lines.map {
            WidgetLyricLine(time: displayTime(of: $0, lookahead: lookahead), text: $0.text)
        }
    }

    /// Retain just the published clock in the player. A first sample can be
    /// paused while the decoder starts, or a seek may arrive without a state event.
    public struct Clock: Sendable {
        private let origin: Date
        private let position: TimeInterval
        let rate: Double

        public init(_ snapshot: LyricsSnapshot) {
            origin = snapshot.updatedAt
            position = WidgetLyricsPresentationPolicy.playbackPosition(in: snapshot)
            rate = snapshot.isPlaying ? WidgetPlaybackTimingPolicy.normalizedRate(snapshot.playbackRate) : 0
        }

        func projectedPosition(at date: Date, lead: TimeInterval = 0) -> TimeInterval {
            let safeLead = lead.isFinite ? max(0, lead) : 0
            let elapsed = max(0, date.timeIntervalSinceReferenceDate - origin.timeIntervalSinceReferenceDate) + safeLead
            let projected = position + elapsed * rate
            return projected.isFinite ? projected : position
        }

        public func needsRealignment(at date: Date, actualPosition: TimeInterval) -> Bool {
            // Allow one half-second engine tick of sampling jitter scaled by speed,
            // while catching sub-second startup or buffering drift.
            let tolerance = rate == 0 ? 0.25 : WidgetLyricsPresentationPolicy.playbackDriftTolerance * max(1, rate)
            return abs(actualPosition - projectedPosition(at: date)) > tolerance
        }
    }

    /// Identifies the active playback trajectory rather than a static position
    /// bucket so seeking back to an earlier timestamp or recovering from a
    /// startup buffer stall is never dropped as a duplicate snapshot.
    public static func clockSignature(
        position: TimeInterval,
        sampledAt: Date?,
        rate: Double,
        isPlaying: Bool
    ) -> String {
        let safePosition = position.isFinite ? max(0, position) : 0
        guard isPlaying, let sampledAt else {
            return "p:\((safePosition * 2).rounded().finiteInt())"
        }
        let safeRate = WidgetPlaybackTimingPolicy.normalizedRate(rate)
        let origin = sampledAt.timeIntervalSinceReferenceDate - safePosition / safeRate
        guard origin.isFinite else {
            return "p:\((safePosition * 2).rounded().finiteInt())"
        }
        return "o:\((origin * 2).rounded().finiteInt())"
    }

    /// The text window may span several timelines. The app refreshes before the
    /// prepared entries run out even if WidgetKit deferred the continuation.
    public static func publicationWindow(
        lineCount: Int, currentIndex: Int?
    ) -> (text: Range<Int>, coverage: Range<Int>) {
        let count = max(0, lineCount)
        let anchor = min(max(currentIndex ?? -1, -1), count - 1)
        let lower = count > 600 ? max(0, anchor - 40) : 0
        let text = lower..<(count > 600 ? lower + min(count - lower, 240) : count)
        let needsContinuation = count - (anchor + 1) > timelineCapacity
        let refill = needsContinuation ? anchor + timelineCapacity * 3 / 4 : count
        let first = count > timelineCapacity ? max(-1, anchor - 1) : -1
        return (text, first..<refill)
    }

    /// Simultaneous translated or backing lines must not displace the main voice.
    public static func anchorIndex(
        for playbackPosition: TimeInterval,
        in lines: [WidgetLyricLine]
    ) -> Int {
        LyricPlaybackPositionPolicy.activeLineIndex(in: lines, at: playbackPosition, timestamp: \.time) ?? 0
    }

    /// New snapshots preserve the exact playback position. Legacy snapshots
    /// use the start time of their clamped anchor line.
    public static func playbackPosition(in snapshot: LyricsSnapshot) -> TimeInterval {
        if let position = snapshot.playbackPosition,
           position.isFinite,
           position >= 0 {
            return position
        }
        guard !snapshot.lines.isEmpty else { return 0 }
        let index = min(max(snapshot.anchorIndex, 0), snapshot.lines.count - 1)
        let time = snapshot.lines[index].time
        return time.isFinite ? time : 0
    }

    /// Dates at which the displayed lyric changes. An index of -1 means the
    /// first line has not started. Long timelines overlap at the next reload.
    public static func timeline(
        for snapshot: LyricsSnapshot,
        from now: Date,
        maximumFutureEntries: Int = timelineCapacity,
        deliveryLead: TimeInterval = timelineDeliveryLead
    ) -> (entries: [(date: Date, index: Int)], nextReloadDate: Date?) {
        let lines = snapshot.lines
        let clock = Clock(snapshot)
        let lead = snapshot.isPlaying ? deliveryLead : 0
        let position = clock.projectedPosition(at: now, lead: lead)
        let current = lines.first.map { $0.time <= position ? anchorIndex(for: position, in: lines) : -1 } ?? -1
        var entries = [(date: now, index: current)]
        guard snapshot.isPlaying, maximumFutureEntries > 0 else { return (entries, nil) }

        var lastStart = current >= 0 ? lines[current].time : -TimeInterval.infinity
        let nowSeconds = now.timeIntervalSinceReferenceDate
        for index in (current + 1)..<lines.count {
            let start = lines[index].time
            if start.isFinite, start > position,
               start - lastStart > LyricPlaybackPositionPolicy.sameRowTolerance {
                let date = now.addingTimeInterval((start - position) / clock.rate)
                let dateSeconds = date.timeIntervalSinceReferenceDate
                let previousSeconds = (entries.last?.date ?? now).timeIntervalSinceReferenceDate
                guard dateSeconds.isFinite, dateSeconds > previousSeconds, dateSeconds > nowSeconds else { continue }
                if entries.count > maximumFutureEntries {
                    // Keep planned entries available while WidgetKit requests the next batch.
                    return (entries, entries[max(1, (entries.count - 1) * 3 / 4)].date)
                }
                entries.append((date, index))
                lastStart = start
            }
        }
        return (entries, nil)
    }

    /// Applies a newer persisted playback sample to lyric timing without
    /// reloading or rewriting the lyric text. A different current song makes
    /// the snapshot invalid immediately; a missing playback payload keeps the
    /// lyric snapshot usable when the standalone lyrics widget is enabled on
    /// its own.
    public static func snapshotAlignedWithPlayback(
        _ snapshot: LyricsSnapshot?,
        playback: PlaybackState?
    ) -> LyricsSnapshot? {
        guard var snapshot else { return nil }
        guard let playback else { return snapshot }
        guard let currentSongID = playback.currentSongID,
              currentSongID == snapshot.songID else {
            return nil
        }
        // 封面以播放状态那一份为准：歌词快照在歌词读完那一刻抄的封面名，那时封面可能还没写好
        // （Mac 上播放状态在后台写，晚一步；Apple Music 等后到的封面更晚），之后不会再抄一次，
        // 歌词小组件就一直没有封面或停在上一首的封面。
        snapshot.coverImageName = playback.coverImageName
        if snapshot.playbackRate == nil,
           let playbackRate = playback.playbackRate,
           playbackRate.isFinite, playbackRate > 0 {
            snapshot.playbackRate = playbackRate
        }
        guard let playbackUpdatedAt = playback.updatedAt,
              playbackUpdatedAt.timeIntervalSinceReferenceDate > snapshot.updatedAt.timeIntervalSinceReferenceDate,
              playback.currentTime.isFinite else {
            return snapshot
        }

        let position = max(0, playback.currentTime)
        snapshot.playbackPosition = position
        snapshot.anchorIndex = anchorIndex(for: position, in: snapshot.lines)
        if let playbackRate = playback.playbackRate,
           playbackRate.isFinite, playbackRate > 0 {
            snapshot.playbackRate = playbackRate
        }
        snapshot.isPlaying = playback.isPlaying
        snapshot.updatedAt = playbackUpdatedAt
        return snapshot
    }

    /// Mirrors a newer lyric-side playback sample into the Now Playing state.
    /// Lyrics may finish loading after a pause/seek while the macOS state
    /// publisher is still doing App Group I/O, so whichever sample is newer
    /// must also supply the authoritative play/pause bit.
    public static func playbackStateAlignedWithLyrics(
        _ playback: PlaybackState?,
        lyrics: LyricsSnapshot?
    ) -> PlaybackState? {
        guard var playback,
              let lyrics,
              playback.currentSongID == lyrics.songID,
              let position = lyrics.playbackPosition,
              position.isFinite,
              lyrics.updatedAt.timeIntervalSinceReferenceDate > (playback.updatedAt ?? .distantPast).timeIntervalSinceReferenceDate else {
            return playback
        }
        playback.currentTime = max(0, position)
        if let lyricRate = lyrics.playbackRate,
           lyricRate.isFinite, lyricRate > 0 {
            playback.playbackRate = lyricRate
        }
        playback.isPlaying = lyrics.isPlaying
        playback.updatedAt = lyrics.updatedAt
        return playback
    }

    public static func rows(
        in lines: [WidgetLyricLine],
        anchorIndex: Int,
        maximumRowCount: Int
    ) -> [WidgetLyricPresentationRow] {
        guard !lines.isEmpty, maximumRowCount > 0 else { return [] }

        let currentIndex = min(max(anchorIndex, 0), lines.count - 1)
        let rowCount = min(lines.count, min(maximumRowCount, largeMaximumRowCount))
        let preferredPreviousCount = (rowCount - 1) / 2
        let startIndex = min(max(0, currentIndex - preferredPreviousCount), lines.count - rowCount)

        return (startIndex..<(startIndex + rowCount)).map { index in
            let role: WidgetLyricPresentationRole
            if index < currentIndex {
                role = .previous
            } else if index == currentIndex {
                role = .current
            } else {
                role = .next
            }
            return WidgetLyricPresentationRow(index: index, text: lines[index].text, role: role)
        }
    }

    /// New snapshots carry the direction resolved from the complete LRC/ELRC
    /// document, including `[la:]` metadata. Legacy snapshots fall back to
    /// dominant-script inference without changing mixed-direction text order.
    public static func writingDirection(
        for lines: [WidgetLyricLine],
        preferredDirection: LyricWritingDirection?
    ) -> LyricWritingDirection {
        if let preferredDirection { return preferredDirection }

        let lyricLines = lines.enumerated().map { index, line in
            LyricLine(
                id: "widget-\(index)",
                timestamp: line.time,
                text: line.text,
                isSynchronized: false
            )
        }
        return LyricWritingDirectionPolicy.resolve(in: lyricLines)
    }
}

/// 小组件拿不到正在放的这首的歌词时叫一声 App(达尔文通知,跨进程,不带数据)。
/// App 只在切歌、回到前台时才查桌面上放没放带歌词的小组件;后台播放时新放上去的,
/// 不叫这一声就要等到下一首才有歌词。
public enum WidgetLyricsDemandSignal {
    public static let name = PrimuseConstants.appGroupIdentifier + ".widget.lyricsDemand"

    /// 正在放一首歌(不是电台),却没有这首的歌词快照。
    public static func shouldRequest(playback: PlaybackState?, snapshot: LyricsSnapshot?) -> Bool {
        guard let playback, let songID = playback.currentSongID,
              playback.playbackKind != .liveRadio else { return false }
        guard let snapshot, snapshot.songID == songID, !snapshot.lines.isEmpty else { return true }
        return false
    }

    public static func post() {
        #if canImport(Darwin)
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(name as CFString),
            nil,
            nil,
            true
        )
        #endif
    }
}

/// Bounds repeated ListenBrainz `submit-listens` HTTP 401 retries when `/1/validate-token`
/// disagrees (e.g. reverse-proxy auth mismatch or read-only token scope).
public enum ListenBrainzUnauthorizedPolicy {
    public static let circuitBreakerThreshold = 3
    public static let firstRetryDelay: TimeInterval = 300
    public static let secondRetryDelay: TimeInterval = 900
    public static let circuitBreakerCooldown: TimeInterval = 86_400

    public enum Resolution: Equatable, Sendable {
        case rejectImmediately
        case deferRetry(attempt: Int, delay: TimeInterval)
        case tripCredentialCircuitBreaker(attempt: Int, cooldownDelay: TimeInterval)
        case longBackoff(attempt: Int, delay: TimeInterval)
    }

    public struct State: Sendable {
        private var countsByFingerprint: [String: Int] = [:]

        public init() {}

        public mutating func recordSuccess(fingerprint: String) {
            countsByFingerprint.removeValue(forKey: fingerprint)
        }

        public mutating func recordUnauthorized(
            fingerprint: String,
            validated: Bool?
        ) -> Resolution {
            if validated == false {
                countsByFingerprint.removeValue(forKey: fingerprint)
                return .rejectImmediately
            }
            let attempt = (countsByFingerprint[fingerprint] ?? 0) + 1
            countsByFingerprint[fingerprint] = attempt
            if attempt >= ListenBrainzUnauthorizedPolicy.circuitBreakerThreshold {
                if validated == true {
                    return .tripCredentialCircuitBreaker(
                        attempt: attempt,
                        cooldownDelay: ListenBrainzUnauthorizedPolicy.circuitBreakerCooldown
                    )
                }
                return .longBackoff(
                    attempt: attempt,
                    delay: ListenBrainzUnauthorizedPolicy.circuitBreakerCooldown
                )
            }
            let delay = attempt == 1
                ? ListenBrainzUnauthorizedPolicy.firstRetryDelay
                : ListenBrainzUnauthorizedPolicy.secondRetryDelay
            return .deferRetry(attempt: attempt, delay: delay)
        }

        public func consecutiveCount(for fingerprint: String) -> Int {
            countsByFingerprint[fingerprint] ?? 0
        }
    }
}

/// Pure state-delivery, negative-cover-cache, and queue-digest coalescing rules for `WatchSessionBridge`.
public enum WatchBridgeDeliveryPolicy {
    public static func coverLookupKey(songID: String?, coverArtFileName: String?) -> String? {
        guard let songID, !songID.isEmpty else { return nil }
        return "\(songID)|\(coverArtFileName ?? "")"
    }

    public static func shouldFetchCover(
        currentKey: String?,
        lastDeliveredCoverKey: String?,
        missingCoverKey: String?,
        inFlightCoverSongID: String?,
        currentSongID: String?
    ) -> Bool {
        guard let currentKey, let currentSongID, !currentSongID.isEmpty else { return false }
        if inFlightCoverSongID == currentSongID { return false }
        if lastDeliveredCoverKey == currentKey { return false }
        if missingCoverKey == currentKey { return false }
        return true
    }

    /// Suppresses high-frequency lyric/progress `updateApplicationContext` writes while Watch is unreachable,
    /// while still delivering song, play/pause, route, mode, like, and accent updates immediately.
    public static func shouldDeliverStateUpdate(
        force: Bool,
        isReachable: Bool,
        coreStateChanged: Bool,
        lyricOrTransientChanged: Bool
    ) -> Bool {
        if force || coreStateChanged { return true }
        return isReachable && lyricOrTransientChanged
    }

    public static func queueDigestCoalesceDelay(isReachable: Bool) -> Duration {
        isReachable ? .milliseconds(350) : .milliseconds(1_200)
    }
}

/// 表盘优先传输和智能叠放的普通传输共用去重，封面补发不重启倒计时。
public struct WatchComplicationDelivery: Sendable {
    public struct State: Equatable, Sendable {
        let songID: String
        let isPlaying: Bool

        public init(songID: String, isPlaying: Bool) {
            self.songID = songID
            self.isPlaying = isPlaying
        }
    }

    public enum Action: Equatable, Sendable {
        case keep
        case cancel
        case schedule(Duration)
    }

    public enum Channel: Sendable {
        case priority, smartStack

        fileprivate init?(enabled: Bool, remaining: Int, hasWidget: Bool) {
            if enabled {
                guard remaining > 0 else { return nil }
                self = .priority
            } else {
                guard hasWidget else { return nil }
                self = .smartStack
            }
        }
    }

    private var delivered = State(songID: "", isPlaying: false)
    private var pending: (state: State, channel: Channel)?
    private var realtimeMessage: (anchor: TimeInterval, previous: State)?
    private var queuedStackPause = false
    private var hasPlayed = false
    private var lastTransfer: TimeInterval?

    public init() {}

    /// 普通传输可能仍在排队。手表短暂可达时，可以随这次唤醒交付暂停，不必等下一次后台调度。
    public var needsPauseOnContact: Bool {
        if let pending { return pending.channel == .smartStack && !pending.state.isPlaying }
        return queuedStackPause
    }

    public mutating func update(
        _ state: State, isLoading: Bool, realtime: Bool, enabled: Bool,
        remaining: Int, hasWidget: Bool = false, uptime: TimeInterval, messageAnchor: TimeInterval? = nil
    ) -> Action {
        if realtime || isLoading || state != delivered || !hasWidget || enabled { queuedStackPause = false }
        if realtime && !isLoading {
            realtimeMessage = (messageAnchor ?? uptime, delivered)
            delivered = state
        } else if isLoading || state != delivered {
            realtimeMessage = nil
        }
        // 手机冷启动时恢复的暂停曲目只写 applicationContext。
        if !isLoading && state.isPlaying { hasPlayed = true }
        guard !realtime, !isLoading, hasPlayed, state != delivered,
              let channel = Channel(enabled: enabled, remaining: remaining, hasWidget: hasWidget) else {
            pending = nil
            return .cancel
        }
        guard pending?.state != state || pending?.channel != channel else { return .keep }
        pending = (state, channel)
        // 普通传输会逐条排队，等连续切歌结束再发送。暂停优先，避免手机挂起。
        let interval: TimeInterval = channel == .smartStack || remaining <= 5 ? 15 : 4
        let cooldown = lastTransfer.map { interval - (uptime - $0) } ?? 0
        let pause = !state.isPlaying && (delivered.isPlaying || lastTransfer == nil)
        let delay = pause ? 0.25 : max(channel == .smartStack ? 4 : 1, cooldown)
        return .schedule(.seconds(delay))
    }

    /// 同状态的后台封面补发保留回退机会。连续暂停、播放、再暂停时只认最后一次即时消息。
    public mutating func messageFailed(anchor: TimeInterval) -> Bool {
        guard let sent = realtimeMessage, sent.anchor == anchor else { return false }
        realtimeMessage = nil
        delivered = sent.previous
        return true
    }

    /// 只有实际发出即时消息才取消待发状态，不能仅凭此刻可达就丢掉它。
    public mutating func take(
        _ current: State, isLoading: Bool, enabled: Bool,
        remaining: Int, hasWidget: Bool = false, uptime: TimeInterval
    ) -> Channel? {
        defer { pending = nil }
        guard let pending, pending.state == current, !isLoading,
              let channel = Channel(enabled: enabled, remaining: remaining, hasWidget: hasWidget),
              pending.channel == channel || channel == .priority else { return nil }
        delivered = current
        realtimeMessage = nil
        queuedStackPause = channel == .smartStack && !current.isPlaying
        lastTransfer = uptime
        return channel
    }
}
