import Foundation

public enum ServerCatalogRefreshDecision: Sendable, Equatable {
    case deferWhileScanning
    case refresh
    case noChanges
}

public enum ServerCatalogRefreshPolicy {
    /// Decides whether a read-only server status warrants rebuilding the local
    /// catalogue. On first use, the source's persisted successful-scan time is
    /// the migration baseline, avoiding an unconditional upgrade-time scan.
    /// `itemCount` is only a stable total after Navidrome finishes scanning;
    /// while a scan is active the same field is a progress counter.
    ///
    /// Servers without a scan clock answer with what their catalogue holds
    /// instead: `serverContentRevision` changes when rows arrive or leave, and
    /// `serverChangedItemCount` counts rows saved since the previous check,
    /// which is the only one of the three that sees an edited tag.
    public static func decision(
        serverIsScanning: Bool,
        lastAppliedServerScanAt: Date?,
        lastAppliedItemCount: Int64?,
        serverLastScanAt: Date?,
        serverItemCount: Int64?,
        localLastScannedAt: Date?,
        localSongCount: Int,
        lastAppliedContentRevision: String? = nil,
        serverContentRevision: String? = nil,
        serverChangedItemCount: Int? = nil,
        serverItemCountMatchesLocalSongs: Bool = true
    ) -> ServerCatalogRefreshDecision {
        guard !serverIsScanning else { return .deferWhileScanning }

        if let serverChangedItemCount, serverChangedItemCount > 0 {
            return .refresh
        }
        if let lastAppliedContentRevision, let serverContentRevision,
           lastAppliedContentRevision != serverContentRevision {
            return .refresh
        }

        let baselineScanAt = lastAppliedServerScanAt ?? localLastScannedAt
        if let lastAppliedServerScanAt {
            guard let serverLastScanAt else { return .refresh }
            if abs(serverLastScanAt.timeIntervalSince(lastAppliedServerScanAt)) > 1 {
                return .refresh
            }
        } else if let serverLastScanAt {
            guard let localLastScannedAt else { return .refresh }
            if serverLastScanAt.timeIntervalSince(localLastScannedAt) > 1 {
                return .refresh
            }
        }

        if let serverItemCount {
            if let lastAppliedItemCount {
                return serverItemCount != lastAppliedItemCount ? .refresh : .noChanges
            }
            if serverItemCountMatchesLocalSongs {
                return serverItemCount != Int64(localSongCount) ? .refresh : .noChanges
            }
            return baselineScanAt == nil ? .refresh : .noChanges
        }
        return baselineScanAt == nil ? .refresh : .noChanges
    }
}

public enum SourceAutomaticRefreshInterval: Int, CaseIterable, Codable, Sendable {
    case onAppOpen = -1
    case oneHour = 1
    case sixHours = 6
    case twelveHours = 12
    case twentyFourHours = 24

    public var isOnAppOpen: Bool { self == .onAppOpen }

    public var timeInterval: TimeInterval {
        switch self {
        case .onAppOpen: 0
        case .oneHour, .sixHours, .twelveHours, .twentyFourHours:
            TimeInterval(rawValue * 60 * 60)
        }
    }

    public static var periodicCases: [Self] {
        [.oneHour, .sixHours, .twelveHours, .twentyFourHours]
    }

    public static func storedValue(_ hours: Int?) -> Self {
        hours.flatMap(Self.init(rawValue:)) ?? .sixHours
    }
}

/// Server and file sources share an opt-in default. Saved catalogue markers
/// do not count as enabling automatic refresh.
public enum SourceAutomaticRefreshPolicy {
    public static func supportsAutomaticRefresh(_ type: MusicSourceType) -> Bool {
        if type.isAwaitingPublicAPI { return false }
        switch type {
        case .appleMusic, .appleMusicLibrary: return false
        default: return true
        }
    }

    public static func isEnabled(
        for type: MusicSourceType,
        sourceID: String,
        disabledSourceIDs: Set<String>,
        optedInSourceIDs: Set<String>
    ) -> Bool {
        guard supportsAutomaticRefresh(type), !disabledSourceIDs.contains(sourceID) else { return false }
        return optedInSourceIDs.contains(sourceID)
    }

    /// Manual pull-to-refresh applies to every enabled source that supports
    /// incremental checking, even when periodic automatic refresh is off.
    public static func supportsManualRefresh(
        for type: MusicSourceType,
        isEnabled: Bool,
        isDeleted: Bool,
        isManuallyOffline: Bool,
        lastScannedAt: Date?
    ) -> Bool {
        guard supportsAutomaticRefresh(type), isEnabled, !isDeleted, !isManuallyOffline else {
            return false
        }
        return ServerCatalogAutoRefreshPolicy.supportsStatusProbe(type) || lastScannedAt != nil
    }

    public static func shouldRefreshFiles(
        lastScannedAt: Date?,
        lastAttemptAt: Date?,
        interval: SourceAutomaticRefreshInterval = .sixHours,
        now: Date = Date()
    ) -> Bool {
        // 首次建库仍由用户选择范围并扫描，自动刷新只维护已有目录。
        guard let lastScannedAt else { return false }
        let baseline = max(lastScannedAt, lastAttemptAt ?? .distantPast)
        return now.timeIntervalSince(baseline) >= interval.timeInterval
    }
}

/// Server catalogues can use a small status request before starting a scan.
public enum ServerCatalogAutoRefreshPolicy {
    /// Minimum spacing between two automatic checks of one source.
    public static let checkCooldown: TimeInterval = 15 * 60

    /// A completed scan also starts the interval, including one resumed after
    /// relaunch. Failed probes retain their attempt time without advancing the
    /// applied catalogue marker; a check still waiting for a usable answer does
    /// not (`ServerCatalogCheckRounds`). A cold launch can skip the cooldown only
    /// if the last attempt was followed by a successful check or scan.
    public static func remainingCheckDelay(
        trigger: ServerCatalogRefreshTrigger,
        lastScannedAt: Date?,
        lastCheckedAt: Date?,
        lastAttemptAt: Date?,
        interval: SourceAutomaticRefreshInterval,
        now: Date = Date()
    ) -> TimeInterval {
        guard trigger.honorsCooldown else { return 0 }
        if interval == .onAppOpen, trigger == .launch,
           !hasUnconfirmedAttempt(lastScannedAt: lastScannedAt, lastCheckedAt: lastCheckedAt, lastAttemptAt: lastAttemptAt) {
            return 0
        }
        guard let baseline = [lastScannedAt, lastCheckedAt, lastAttemptAt].compactMap({ $0 }).max()
        else { return 0 }
        let spacing = interval == .onAppOpen ? checkCooldown : interval.timeInterval
        return max(0, baseline.addingTimeInterval(spacing).timeIntervalSince(now))
    }

    public static func hasUnconfirmedAttempt(lastScannedAt: Date?, lastCheckedAt: Date?, lastAttemptAt: Date?) -> Bool {
        guard let lastAttemptAt else { return false }
        return lastAttemptAt > max(lastScannedAt ?? .distantPast, lastCheckedAt ?? .distantPast)
    }

    /// Subsonic-family servers expose `getScanStatus`: one request, a scan flag,
    /// an item count and a last-scan timestamp. Every member of the family is
    /// served by the same connector, so the capability is family-wide rather
    /// than Navidrome-only.
    ///
    /// Jellyfin, Emby and Plex answer with one total-plus-newest-item request
    /// per music library, and Jellyfin/Emby also count rows saved since the
    /// previous check. The other catalogue servers report their total on a
    /// one-row page.
    public static func supportsStatusProbe(_ type: MusicSourceType) -> Bool {
        type.isServerLibrary
    }

    /// Audiobookshelf reports book and podcast item totals rather than expanded chapter songs,
    /// so an unseeded marker must not compare `serverItemCount` against `localSongCount`.
    public static func statusItemCountMatchesLocalSongs(_ type: MusicSourceType) -> Bool {
        type != .audiobookshelf
    }

    /// `startScan` is a server mutation, so it stays opt-in per source. Servers
    /// that do not implement it, and non-admin accounts, answer with a
    /// capability result rather than an error, which the caller treats as
    /// "fall back to the read-only path". Jellyfin and Emby only offer a scan
    /// of every library on the server, videos included, so they are left out.
    public static func supportsServerScanRequest(_ type: MusicSourceType) -> Bool {
        type.isSubsonicFamily
    }

    /// Raised when a connector starts keeping a catalogue field it used to
    /// drop. A source last checked under a lower value is refreshed once, so
    /// rows already in the library pick the field up without waiting for the
    /// server's catalogue to change.
    ///
    /// 1: Subsonic `replayGain`. 2: OpenSubsonic album `releaseTypes`.
    /// 飞牛 1–3：CUE 分轨按整轨时间线补上起止时间（2：兼容 1.1.19 在 `audioSpec.duration` 回显分轨时长；
    /// 3：兼容多碟连号、首轨 DATA 跳过、刮削跳号及双编码 CUE 重复索引）。
    /// Audiobookshelf 1：曲号、碟号按服务端的音轨顺序记（之前照搬标签，标签重复或不对时书里各章乱序）。
    public static func catalogFieldRevision(for type: MusicSourceType) -> Int {
        if type.isSubsonicFamily { return 2 }
        if type == .fnMusic { return 3 }
        return type == .audiobookshelf || type == .songloft ? 1 : 0
    }

    /// 自动刷新记下的源身份：源的范围指纹加上连接器的字段版本，版本升了就当身份变了，刷新一次。
    /// 版本为 0 时原样返回范围指纹，已有的记录不受影响。
    public static func identityFingerprint(scope: String, type: MusicSourceType) -> String {
        let fieldRevision = catalogFieldRevision(for: type)
        return fieldRevision > 0 ? "\(scope)|fields\(fieldRevision)" : scope
    }

    /// 只认账号与内容根的源身份（`MusicSourceScopeFingerprint.credentialScope`）：换走哪条线路、改地址、
    /// 加外网地址或隧道、Plex 刷新服务器地址，都还是同一份曲库，不能因此整库重扫。服务器真变了由状态探针看出来。
    public static func routeIndependentIdentity(for source: MusicSource) -> String {
        identityFingerprint(scope: MusicSourceScopeFingerprint.credentialScope(for: source), type: source.type)
    }

    /// 记下的身份还算不算这个源的。旧版本按含全部线路的范围指纹记，线路没动时照认，下一次写入就换成新算法。
    public static func recordedIdentityMatches(_ recorded: String, source: MusicSource) -> Bool {
        recorded == routeIndependentIdentity(for: source)
            || recorded == identityFingerprint(scope: MusicSourceScopeFingerprint.make(for: source), type: source.type)
    }
}

/// 服务器目录的一轮自动检查：从问服务器开始，到拿到能用的答复或明确问不到为止。
///
/// 所选间隔只从有结论的那一次算起。服务器还在扫描、App 中途离开前台、设备一时没条件做完，这一轮都还没有结论：
/// 接着问仍是同一轮，只隔开 `followUpSpacing`，不再等满一个间隔。
public struct ServerCatalogCheckRounds: Sendable, Equatable {
    /// 同一轮里两次自动询问至少隔这么久，来回切换 App 不会连着问。
    public static let followUpSpacing: TimeInterval = 60
    /// 跟着服务器的扫描时，连续这么多次问不到就放下，等下一个间隔。
    public static let maximumFollowUpFailures = 8

    private struct OpenRound: Sendable, Equatable {
        var askedAt: Date
        var identity: String
        var followsServerScan = false
        var failureCount = 0
    }

    /// 每个源上一次有结论的检查是什么时候发起的。存盘，重启后间隔接着算。
    public private(set) var concludedAt: [String: Date]
    /// 那次检查用的是哪个登录。只在内存里：重新登录之后，旧密码那次失败不再占着间隔。
    private var concludedIdentities: [String: String] = [:]
    private var openRounds: [String: OpenRound] = [:]
    private var pendingOpenChecks: Set<String> = []

    /// 启动时还没拿到网络路径，重试仍属于这次打开。真正发出请求后才消耗这次机会。
    public mutating func requestOnOpen(_ sourceID: String) {
        if !isOpen(sourceID) { pendingOpenChecks.insert(sourceID) }
    }

    public init(concludedAt: [String: Date] = [:]) {
        self.concludedAt = concludedAt
    }

    /// 问过，但还没有结论。
    public func isOpen(_ sourceID: String) -> Bool { openRounds[sourceID] != nil }

    public mutating func ask(_ sourceID: String, identity: String, at now: Date = Date()) {
        pendingOpenChecks.remove(sourceID)
        var round = openRounds[sourceID] ?? OpenRound(askedAt: now, identity: identity)
        round.askedAt = now
        round.identity = identity
        openRounds[sourceID] = round
    }

    /// 服务器答复了。还在扫描的话，要等它扫完再比对。
    public mutating func answer(_ sourceID: String, serverIsScanning: Bool) {
        openRounds[sourceID]?.followsServerScan = serverIsScanning
        openRounds[sourceID]?.failureCount = 0
    }

    /// 正等服务器扫完。这时本机的扫描先提交了也不算数：它读到的可能还是旧内容。
    public func followsServerScan(_ sourceID: String) -> Bool {
        openRounds[sourceID]?.followsServerScan == true
    }

    /// 没问到。平常问不到就等下一个间隔；正跟着服务器的扫描时先接着问，次数有上限。
    public mutating func fail(_ sourceID: String) {
        guard var round = openRounds[sourceID] else { return }
        round.failureCount += 1
        guard round.followsServerScan, round.failureCount < Self.maximumFollowUpFailures else {
            return conclude(sourceID)
        }
        openRounds[sourceID] = round
    }

    /// 有结论了：间隔从这一轮最后一次询问算起。
    public mutating func conclude(_ sourceID: String) {
        guard let round = openRounds.removeValue(forKey: sourceID) else { return }
        concludedAt[sourceID] = round.askedAt
        concludedIdentities[sourceID] = round.identity
    }

    /// 用户关掉了自动刷新：没结论的这一轮不再跟，上次的结论照旧算数。
    public mutating func abandon(_ sourceID: String) {
        pendingOpenChecks.remove(sourceID)
        openRounds[sourceID] = nil
    }

    public mutating func forget(_ sourceID: String) {
        pendingOpenChecks.remove(sourceID)
        openRounds[sourceID] = nil
        concludedAt[sourceID] = nil
        concludedIdentities[sourceID] = nil
    }

    /// 离下一次自动询问还有多久。`followsRequestedScan`：这次启动请服务器扫描过，正等它扫完，同样不等间隔。
    public func remainingDelay(
        for sourceID: String,
        identity: String,
        trigger: ServerCatalogRefreshTrigger,
        followsRequestedScan: Bool = false,
        lastScannedAt: Date?,
        lastCheckedAt: Date?,
        interval: SourceAutomaticRefreshInterval,
        now: Date = Date()
    ) -> TimeInterval {
        guard trigger.honorsCooldown else { return 0 }
        guard followsRequestedScan || isOpen(sourceID) else {
            let sameLogin = (concludedIdentities[sourceID] ?? identity) == identity
            return ServerCatalogAutoRefreshPolicy.remainingCheckDelay(
                trigger: pendingOpenChecks.contains(sourceID) ? .launch : trigger,
                lastScannedAt: lastScannedAt, lastCheckedAt: lastCheckedAt,
                lastAttemptAt: sameLogin ? concludedAt[sourceID] : nil, interval: interval, now: now
            )
        }
        guard let askedAt = openRounds[sourceID]?.askedAt ?? concludedAt[sourceID] else { return 0 }
        return min(Self.followUpSpacing, max(0, Self.followUpSpacing - now.timeIntervalSince(askedAt)))
    }
}

/// What set off a server catalogue check.
public enum ServerCatalogRefreshTrigger: String, Sendable, Equatable, CaseIterable {
    /// A few seconds after a cold launch.
    case launch
    /// The app came back to the foreground.
    case foreground
    /// A pull to refresh or a menu command.
    case userRequest
    /// A deferred or failed check coming round again.
    case retry

    public var isUserInitiated: Bool { self == .userRequest }

    /// Automatic retries honor the same interval as launch and foreground
    /// checks. A check the person asked for runs now.
    public var honorsCooldown: Bool {
        switch self {
        case .launch, .foreground, .retry: true
        case .userRequest: false
        }
    }
}

public enum ServerCatalogRefreshDeferralReason: String, Sendable, Equatable {
    case applicationInactive
    case networkUndetermined
    case networkUnavailable
    case meteredNetwork
    case lowPower
    case thermalPressure
    case insufficientDiskSpace
    case playbackActive
}

public enum ServerCatalogRefreshEligibility: Sendable, Equatable {
    case allowed
    case deferred(ServerCatalogRefreshDeferralReason)
}

public enum ServerCatalogRefreshWorkPolicy {
    public static let minimumFreeDiskBytes: Int64 = 512 * 1_024 * 1_024

    /// Steady listening (`isPlaybackActive && !isLoading`) may run alongside a
    /// lightweight catalogue status probe; only initial track loading defers it.
    public static func isPlaybackBusy(
        isLoading: Bool,
        isPlaybackActive: Bool = false
    ) -> Bool {
        isLoading
    }

    /// Automatic checks stay out of the way: no cellular or Low Data Mode, no
    /// low-power or hot device, and nothing while initial playback loading is
    /// in flight (ordinary steady playback is allowed). A check the person
    /// asked for only needs a network and room to write the library.
    public static func eligibility(
        trigger: ServerCatalogRefreshTrigger,
        applicationIsActive: Bool,
        hasDeterminedNetwork: Bool,
        isReachable: Bool,
        isOnUnmeteredNetwork: Bool,
        isLowPowerModeEnabled: Bool,
        hasSeriousThermalPressure: Bool,
        availableDiskBytes: Int64,
        isPlaybackBusy: Bool,
        requiresNetwork: Bool = true,
        continuingScanInBackground: Bool = false
    ) -> ServerCatalogRefreshEligibility {
        guard applicationIsActive || continuingScanInBackground else { return .deferred(.applicationInactive) }
        guard !requiresNetwork || hasDeterminedNetwork else { return .deferred(.networkUndetermined) }
        guard !requiresNetwork || isReachable else { return .deferred(.networkUnavailable) }
        guard availableDiskBytes >= minimumFreeDiskBytes else {
            return .deferred(.insufficientDiskSpace)
        }
        // Lifecycle code only resumes unfinished scans while iOS permits work.
        // Playback can provide that time; it must not also veto the continuation.
        if continuingScanInBackground {
            return hasSeriousThermalPressure ? .deferred(.thermalPressure) : .allowed
        }
        if trigger.isUserInitiated { return .allowed }
        guard !requiresNetwork || isOnUnmeteredNetwork else { return .deferred(.meteredNetwork) }
        guard !isLowPowerModeEnabled else { return .deferred(.lowPower) }
        guard !hasSeriousThermalPressure else { return .deferred(.thermalPressure) }
        guard !isPlaybackBusy else { return .deferred(.playbackActive) }
        return .allowed
    }

    /// 扫了一半的扫描能不能接着做。离开前台和放歌都不算理由：系统收回时间时由场景与后台任务的代码取消，
    /// 能跑到这里就说明还有时间。重新开始（`isRunning == false`）只在前台。
    /// 网络、电量、温度、空间照旧管着；用户自己点的扫描不因为走流量或低电量停在半路。
    public static func continuationEligibility(
        startedByUser: Bool,
        isRunning: Bool,
        applicationIsActive: Bool,
        hasDeterminedNetwork: Bool,
        isReachable: Bool,
        isOnUnmeteredNetwork: Bool,
        isLowPowerModeEnabled: Bool,
        hasSeriousThermalPressure: Bool,
        availableDiskBytes: Int64
    ) -> ServerCatalogRefreshEligibility {
        eligibility(
            trigger: .retry,
            applicationIsActive: applicationIsActive || isRunning,
            hasDeterminedNetwork: hasDeterminedNetwork,
            isReachable: isReachable,
            isOnUnmeteredNetwork: isOnUnmeteredNetwork || startedByUser,
            isLowPowerModeEnabled: isLowPowerModeEnabled && !startedByUser,
            hasSeriousThermalPressure: hasSeriousThermalPressure,
            availableDiskBytes: availableDiskBytes,
            isPlaybackBusy: false
        )
    }

    public static func eligibility(
        trigger: ServerCatalogRefreshTrigger,
        applicationIsActive: Bool,
        hasDeterminedNetwork: Bool,
        isReachable: Bool,
        isOnUnmeteredNetwork: Bool,
        isLowPowerModeEnabled: Bool,
        hasSeriousThermalPressure: Bool,
        availableDiskBytes: Int64,
        isLoading: Bool,
        isPlaybackActive: Bool,
        requiresNetwork: Bool = true,
        continuingScanInBackground: Bool = false
    ) -> ServerCatalogRefreshEligibility {
        eligibility(
            trigger: trigger,
            applicationIsActive: applicationIsActive,
            hasDeterminedNetwork: hasDeterminedNetwork,
            isReachable: isReachable,
            isOnUnmeteredNetwork: isOnUnmeteredNetwork,
            isLowPowerModeEnabled: isLowPowerModeEnabled,
            hasSeriousThermalPressure: hasSeriousThermalPressure,
            availableDiskBytes: availableDiskBytes,
            isPlaybackBusy: isPlaybackBusy(isLoading: isLoading, isPlaybackActive: isPlaybackActive),
            requiresNetwork: requiresNetwork,
            continuingScanInBackground: continuingScanInBackground
        )
    }
}

/// The "saved since" window a content-derived check asks about.
///
/// Each committed check leaves the next one a starting point just before its
/// own moment, measured on the server's clock when the server reports one. The
/// overlap re-counts rows saved in the last moments before a check — at most
/// one extra, cheap refresh — rather than risk skipping an edit that landed
/// while the previous check was in flight.
public enum ServerCatalogChangeWindowPolicy {
    /// Overlap when the moment came from the server's own `Date` header.
    public static let serverClockOverlap: TimeInterval = 2 * 60
    /// Overlap when only this device's clock is known. It also has to absorb
    /// ordinary skew between the two clocks.
    public static let deviceClockOverlap: TimeInterval = 15 * 60

    public static func nextWindowStart(
        serverObservedAt: Date?,
        deviceCheckedAt: Date
    ) -> Date {
        if let serverObservedAt {
            return serverObservedAt.addingTimeInterval(-serverClockOverlap)
        }
        return deviceCheckedAt.addingTimeInterval(-deviceClockOverlap)
    }

    /// A "saved since" count that covers the whole catalogue is a server that
    /// ignored the filter, not proof that every row changed. Treating it as a
    /// change would refresh on every check forever, so the signal is dropped
    /// and the content revision decides alone.
    public static func usableChangedItemCount(
        _ changedItemCount: Int?,
        totalItemCount: Int?
    ) -> Int? {
        guard let changedItemCount, changedItemCount >= 0 else { return nil }
        if let totalItemCount, totalItemCount > 0, changedItemCount >= totalItemCount {
            return nil
        }
        return changedItemCount
    }
}

/// What a person who asked for a refresh is told once every check answered.
public struct ServerCatalogRefreshSummary: Sendable, Equatable {
    /// Sources whose catalogue changed and now have a refresh running.
    public var refreshingSourceNames: [String]
    /// Sources that were already scanning when the check came round.
    public var alreadyScanningCount: Int
    /// Sources that answered "nothing changed".
    public var upToDateCount: Int
    /// Sources that could not be reached or answered with an error.
    public var failedSourceNames: [String]
    /// Sources a server-side scan or this device's conditions postponed.
    public var postponedCount: Int
    /// Sources that had not answered when the wait ended. Their checks keep
    /// going and refresh on their own if something changed.
    public var stillCheckingCount: Int

    public init(
        refreshingSourceNames: [String] = [],
        alreadyScanningCount: Int = 0,
        upToDateCount: Int = 0,
        failedSourceNames: [String] = [],
        postponedCount: Int = 0,
        stillCheckingCount: Int = 0
    ) {
        self.refreshingSourceNames = refreshingSourceNames
        self.alreadyScanningCount = alreadyScanningCount
        self.upToDateCount = upToDateCount
        self.failedSourceNames = failedSourceNames
        self.postponedCount = postponedCount
        self.stillCheckingCount = stillCheckingCount
    }

    public var checkedSourceCount: Int {
        refreshingSourceNames.count + alreadyScanningCount + upToDateCount
            + failedSourceNames.count + postponedCount + stillCheckingCount
    }

    public enum Headline: Sendable, Equatable {
        /// No source can be checked this way.
        case nothingToCheck
        /// Something changed; these sources are refreshing.
        case refreshing([String])
        /// Scans that were already running will pick up the change.
        case alreadyScanning
        /// Every reachable source is current, but some could not be reached.
        case partlyUnreachable([String])
        /// Every source is current.
        case upToDate
        /// Nothing answered.
        case unreachable([String])
        /// Some checks are still running; they refresh on their own.
        case stillChecking
        /// The checks were postponed (a server is scanning, or the device
        /// cannot do the work right now).
        case postponed
    }

    /// The one line the toast shows. Changes outrank everything, because
    /// that is what the person pulled to find out; "up to date" is only said
    /// when no source is still out.
    public var headline: Headline {
        guard checkedSourceCount > 0 else { return .nothingToCheck }
        if !refreshingSourceNames.isEmpty { return .refreshing(refreshingSourceNames) }
        if alreadyScanningCount > 0 { return .alreadyScanning }
        if stillCheckingCount > 0 { return .stillChecking }
        if !failedSourceNames.isEmpty {
            return upToDateCount > 0
                ? .partlyUnreachable(failedSourceNames)
                : .unreachable(failedSourceNames)
        }
        if postponedCount > 0 { return .postponed }
        return .upToDate
    }
}

/// Reads the moment a server stamped on its response, so a "saved since"
/// window can be kept on the server's clock instead of this device's.
public enum ServerClockPolicy {
    /// RFC 9110 `Date` header: the preferred IMF-fixdate form, plus the two
    /// obsolete forms servers are still allowed to send.
    public static func date(fromHTTPDateHeader value: String) -> Date? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.isLenient = false
        for format in [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy",
        ] {
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                return date
            }
        }
        return nil
    }
}
