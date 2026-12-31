import Foundation
import Testing
@testable import PrimuseKit

struct SourceAutomaticRefreshPolicyTests {
    @Test func intervalDefaultsAndInvalidStoredValuesAreConservative() {
        #expect(SourceAutomaticRefreshInterval.storedValue(nil) == .sixHours)
        #expect(SourceAutomaticRefreshInterval.storedValue(0) == .sixHours)
        #expect(SourceAutomaticRefreshInterval.storedValue(-1) == .onAppOpen)
        #expect(SourceAutomaticRefreshInterval.storedValue(-2) == .sixHours)
        #expect(SourceAutomaticRefreshInterval.storedValue(2) == .sixHours)
        #expect(SourceAutomaticRefreshInterval.allCases.map(\.rawValue) == [-1, 1, 6, 12, 24])
        #expect(SourceAutomaticRefreshInterval.periodicCases.map(\.rawValue) == [1, 6, 12, 24])
        #expect(SourceAutomaticRefreshInterval.onAppOpen.isOnAppOpen)
        #expect(!SourceAutomaticRefreshInterval.sixHours.isOnAppOpen)
    }

    @Test func selectedIntervalStartsAfterCompletionEvenIfTheScanTookLonger() throws {
        let started = Date(timeIntervalSince1970: 100_000)
        let completed = started.addingTimeInterval(30 * 60 * 60)
        for interval in SourceAutomaticRefreshInterval.allCases {
            let roundTrip = try JSONDecoder().decode(SourceAutomaticRefreshInterval.self, from: JSONEncoder().encode(interval))
            #expect(roundTrip == interval)
            #expect(SourceAutomaticRefreshInterval.storedValue(interval.rawValue) == interval)
            #expect(!SourceAutomaticRefreshPolicy.shouldRefreshFiles(
                lastScannedAt: completed, lastAttemptAt: started, interval: interval,
                now: completed.addingTimeInterval(interval.timeInterval - 1)
            ))
            #expect(SourceAutomaticRefreshPolicy.shouldRefreshFiles(
                lastScannedAt: completed, lastAttemptAt: started, interval: interval,
                now: completed.addingTimeInterval(interval.timeInterval)
            ))
        }
    }

    @Test func newAndExistingSourcesWithoutExplicitOptInDefaultToOff() {
        for type in MusicSourceType.allCases {
            #expect(!SourceAutomaticRefreshPolicy.isEnabled(
                for: type, sourceID: "source", disabledSourceIDs: [], optedInSourceIDs: []
            ))
        }
    }

    @Test func explicitOptInRemainsEnabledWithoutEnablingOtherSources() {
        for type in MusicSourceType.allCases {
            let supported = type != .appleMusic && type != .appleMusicLibrary && !type.isAwaitingPublicAPI
            #expect(SourceAutomaticRefreshPolicy.supportsAutomaticRefresh(type) == supported)
            #expect(SourceAutomaticRefreshPolicy.isEnabled(
                for: type, sourceID: "source", disabledSourceIDs: [], optedInSourceIDs: ["source"]
            ) == supported)
            #expect(!SourceAutomaticRefreshPolicy.isEnabled(
                for: type, sourceID: "other", disabledSourceIDs: [], optedInSourceIDs: ["source"]
            ))
        }
    }

    @Test func existingDisabledServerPreferencesRemainDisabled() {
        for type in MusicSourceType.allCases {
            #expect(!SourceAutomaticRefreshPolicy.isEnabled(
                for: type, sourceID: "source", disabledSourceIDs: ["source"], optedInSourceIDs: ["source"]
            ))
        }
    }

    @Test func fileRefreshRequiresAnInitialScanAndSixHoursSinceScanOrAttempt() {
        let now = Date(timeIntervalSince1970: 100_000)
        let due = now.addingTimeInterval(-6 * 60 * 60)
        #expect(!SourceAutomaticRefreshPolicy.shouldRefreshFiles(lastScannedAt: nil, lastAttemptAt: nil, now: now))
        #expect(SourceAutomaticRefreshPolicy.shouldRefreshFiles(lastScannedAt: due, lastAttemptAt: nil, now: now))
        #expect(!SourceAutomaticRefreshPolicy.shouldRefreshFiles(lastScannedAt: due.addingTimeInterval(1), lastAttemptAt: nil, now: now))
        #expect(!SourceAutomaticRefreshPolicy.shouldRefreshFiles(lastScannedAt: due, lastAttemptAt: now.addingTimeInterval(-60), now: now))
        #expect(SourceAutomaticRefreshPolicy.shouldRefreshFiles(lastScannedAt: due, lastAttemptAt: due, now: now))
    }

    @Test func manualPullToRefreshIncludesEnabledSourcesEvenWhenAutoRefreshIsOff() {
        let scannedAt = Date(timeIntervalSince1970: 100_000)
        // 服务器目录源即使未扫过、自动刷新关着，只要启用且未离线即可下拉检查。
        #expect(SourceAutomaticRefreshPolicy.supportsManualRefresh(
            for: .navidrome, isEnabled: true, isDeleted: false, isManuallyOffline: false, lastScannedAt: nil
        ))
        #expect(!SourceAutomaticRefreshPolicy.supportsManualRefresh(
            for: .navidrome, isEnabled: false, isDeleted: false, isManuallyOffline: false, lastScannedAt: scannedAt
        ))
        #expect(!SourceAutomaticRefreshPolicy.supportsManualRefresh(
            for: .navidrome, isEnabled: true, isDeleted: false, isManuallyOffline: true, lastScannedAt: scannedAt
        ))
        // 文件与网盘源在已完成首次建库后允许手动下拉增量对账。
        #expect(!SourceAutomaticRefreshPolicy.supportsManualRefresh(
            for: .webdav, isEnabled: true, isDeleted: false, isManuallyOffline: false, lastScannedAt: nil
        ))
        #expect(SourceAutomaticRefreshPolicy.supportsManualRefresh(
            for: .webdav, isEnabled: true, isDeleted: false, isManuallyOffline: false, lastScannedAt: scannedAt
        ))
        #expect(!SourceAutomaticRefreshPolicy.supportsManualRefresh(
            for: .appleMusic, isEnabled: true, isDeleted: false, isManuallyOffline: false, lastScannedAt: scannedAt
        ))
    }
}

struct ServerCatalogAutoRefreshPolicyTests {
    @Test func everySubsonicFamilyMemberGetsTheStatusProbe() {
        // All four are served by the same connector, which implements
        // getScanStatus, so the capability is family-wide.
        for type in [MusicSourceType.subsonic, .navidrome, .airsonic, .gonic] {
            #expect(ServerCatalogAutoRefreshPolicy.supportsStatusProbe(type))
            #expect(ServerCatalogAutoRefreshPolicy.supportsServerScanRequest(type))
        }
    }

    @Test func sourcesThatCanOnlyRelistStayBehindAnExplicitScan() {
        // A directory walk is a scan however incrementally it reconciles, and a
        // background wake must never turn into a NAS-wide traversal.
        for type in [
            MusicSourceType.webdav, .smb, .ftp, .sftp, .nfs, .s3, .upnp,
            .synology, .qnap, .ugreen, .fnos, .local, .baiduPan,
        ] {
            #expect(!ServerCatalogAutoRefreshPolicy.supportsStatusProbe(type))
        }
    }

    @Test func everyCatalogueServerGetsTheStatusProbe() {
        // Media servers answer with per-library totals and newest rows; the
        // other catalogue servers with the total of a one-row page.
        for type in [
            MusicSourceType.jellyfin, .emby, .plex, .fnMusic, .daoliyu, .songloft,
            .audiobookshelf, .synologyAudioStation, .tingReader,
        ] {
            #expect(ServerCatalogAutoRefreshPolicy.supportsStatusProbe(type))
        }
        for type in MusicSourceType.allCases {
            #expect(ServerCatalogAutoRefreshPolicy.supportsStatusProbe(type) == type.isServerLibrary)
        }
    }

    @Test func onlySubsonicServersAreAskedToScan() {
        // Jellyfin and Emby can only scan every library on the server, videos
        // included; the others have no scan request at all.
        for type in MusicSourceType.allCases where !type.isSubsonicFamily {
            #expect(!ServerCatalogAutoRefreshPolicy.supportsServerScanRequest(type))
        }
    }

    @Test func subsonicLibrariesWithOnlyReplayGainRefreshForReleaseTypes() {
        for type in MusicSourceType.allCases {
            let expected: Int = if type == .fnMusic {
                3
            } else if type.isSubsonicFamily {
                2
            } else if type == .audiobookshelf || type == .songloft {
                1
            } else {
                0
            }
            #expect(ServerCatalogAutoRefreshPolicy.catalogFieldRevision(for: type) == expected)
        }
    }

    /// 飞牛升到字段版本 3 后，之前按旧指纹记下的身份对不上，已有曲库刷新一次补上非 1 起始 CUE 分轨起点；
    /// 字段版本为 0 的源身份原样不变，不会被无故重扫。
    @Test func fieldRevisionChangesTheRecordedIdentityOnlyForBumpedConnectors() {
        let scope = "scope-digest"
        #expect(ServerCatalogAutoRefreshPolicy.identityFingerprint(scope: scope, type: .fnMusic) == "scope-digest|fields3")
        #expect(ServerCatalogAutoRefreshPolicy.identityFingerprint(scope: scope, type: .navidrome) == "scope-digest|fields2")
        for type in MusicSourceType.allCases where ServerCatalogAutoRefreshPolicy.catalogFieldRevision(for: type) == 0 {
            #expect(ServerCatalogAutoRefreshPolicy.identityFingerprint(scope: scope, type: type) == scope)
        }
        #expect(ServerCatalogAutoRefreshPolicy.identityFingerprint(scope: scope, type: .fnMusic) != scope)
        // Audiobookshelf 改按服务端音轨顺序记曲号后，已有曲库同样刷新一次，书里各章不再乱序。
        #expect(ServerCatalogAutoRefreshPolicy.identityFingerprint(scope: scope, type: .audiobookshelf) == "scope-digest|fields1")
    }

    /// 线路只是到同一份曲库的不同走法：手点线路（连同旧版投影字段）、改地址、加线路、绑隧道，
    /// 记下的身份都不变，电视因此不会整库重扫；换账号、字段版本升级照旧算身份变了。
    @Test func routeEditsKeepTheRecordedIdentity() {
        let source = MusicSource(
            id: "routes", name: "Navidrome", type: .navidrome,
            connectionConfiguration: SourceConnectionConfiguration(
                localEndpoint: SourceConnectionEndpoint(host: "192.168.1.20", port: 4_533, useSsl: false),
                publicEndpoint: SourceConnectionEndpoint(host: "music.example.com", port: 443, useSsl: true)
            ),
            username: "listener"
        ).projectingPreferredConnectionForLegacy()
        let identity = ServerCatalogAutoRefreshPolicy.routeIndependentIdentity(for: source)
        #expect(identity.hasSuffix("|fields2"))

        var pinned = source
        pinned.connectionConfiguration?.selectedRoute = .publicAddress
        pinned = pinned.projectingPreferredConnectionForLegacy()
        var moved = pinned
        moved.connectionConfiguration?.publicEndpoint = SourceConnectionEndpoint(host: "nas.example.net", port: 8_443, useSsl: true)
        moved.connectionConfiguration?.additionalEndpoints = [
            SourceConnectionAlternative(endpoint: SourceConnectionEndpoint(host: "100.64.0.10", port: 4_533, useSsl: false)),
        ]
        moved.palveniConnect = PalveniConnectBinding(
            controlURL: "https://connect.example.com", nodeID: "node-1", nodeName: "Home NAS",
            serviceID: "navidrome", serviceName: "Navidrome", scheme: "https", originalHost: "music.example.com"
        )
        moved = moved.projectingPreferredConnectionForLegacy()
        for edited in [pinned, moved] {
            #expect(MusicSourceScopeFingerprint.make(for: edited) != MusicSourceScopeFingerprint.make(for: source))
            #expect(ServerCatalogAutoRefreshPolicy.routeIndependentIdentity(for: edited) == identity)
            #expect(ServerCatalogAutoRefreshPolicy.recordedIdentityMatches(identity, source: edited))
        }

        var otherAccount = source
        otherAccount.username = "someone-else"
        #expect(!ServerCatalogAutoRefreshPolicy.recordedIdentityMatches(identity, source: otherAccount))
    }

    /// 旧版本按含线路的范围指纹记的标记：线路没动时照认，升级后不整库重扫；线路动过的最多再扫这一次。
    @Test func legacyRouteBoundIdentityIsAcceptedOnlyWhileTheRoutesAreUnchanged() {
        let source = MusicSource(
            id: "legacy", name: "Jellyfin", type: .jellyfin,
            connectionConfiguration: SourceConnectionConfiguration(
                localEndpoint: SourceConnectionEndpoint(host: "192.168.1.30", port: 8_096, useSsl: false),
                publicEndpoint: SourceConnectionEndpoint(host: "media.example.com", port: 443, useSsl: true)
            ),
            username: "listener"
        )
        let legacy = ServerCatalogAutoRefreshPolicy.identityFingerprint(
            scope: MusicSourceScopeFingerprint.make(for: source), type: source.type
        )
        #expect(legacy != ServerCatalogAutoRefreshPolicy.routeIndependentIdentity(for: source))
        #expect(ServerCatalogAutoRefreshPolicy.recordedIdentityMatches(legacy, source: source))

        var pinned = source
        pinned.connectionConfiguration?.selectedRoute = .publicAddress
        #expect(!ServerCatalogAutoRefreshPolicy.recordedIdentityMatches(legacy, source: pinned))
        #expect(ServerCatalogAutoRefreshPolicy.recordedIdentityMatches(
            ServerCatalogAutoRefreshPolicy.routeIndependentIdentity(for: source), source: pinned
        ))
    }

    @Test func nativeCursorSourcesKeepTheirOwnPeriodicPath() {
        // Cloud drives refresh from a durable changes cursor on a 6-hour
        // cadence; they must not also be pulled into the status-probe path.
        for type in [MusicSourceType.dropbox, .googleDrive, .oneDrive, .pcloud] {
            #expect(SourcePeriodicSyncPolicy.supportsAutomaticRefresh(type))
            #expect(!ServerCatalogAutoRefreshPolicy.supportsStatusProbe(type))
        }
    }

    @Test func theTwoAutomaticPathsNeverOverlap() {
        for type in MusicSourceType.allCases {
            #expect(!(
                ServerCatalogAutoRefreshPolicy.supportsStatusProbe(type)
                    && SourcePeriodicSyncPolicy.supportsAutomaticRefresh(type)
            ))
        }
    }

    @Test func selectedIntervalAppliesToLaunchForegroundAndRetries() {
        let checkedAt = Date(timeIntervalSince1970: 100_000)
        for interval in SourceAutomaticRefreshInterval.periodicCases {
            for trigger in [ServerCatalogRefreshTrigger.launch, .foreground, .retry] {
                #expect(ServerCatalogAutoRefreshPolicy.remainingCheckDelay(
                    trigger: trigger, lastScannedAt: nil, lastCheckedAt: checkedAt,
                    lastAttemptAt: nil, interval: interval,
                    now: checkedAt.addingTimeInterval(15 * 60)
                ) == interval.timeInterval - 15 * 60)
                #expect(ServerCatalogAutoRefreshPolicy.remainingCheckDelay(
                    trigger: trigger, lastScannedAt: nil, lastCheckedAt: checkedAt,
                    lastAttemptAt: nil, interval: interval,
                    now: checkedAt.addingTimeInterval(interval.timeInterval)
                ) == 0)
            }
        }
    }

    @Test func onAppOpenRunsImmediatelyOnLaunchAndHonorsCooldownOnForegroundAndRetries() {
        let checkedAt = Date(timeIntervalSince1970: 100_000)
        #expect(ServerCatalogAutoRefreshPolicy.remainingCheckDelay(
            trigger: .launch, lastScannedAt: checkedAt, lastCheckedAt: checkedAt,
            lastAttemptAt: checkedAt, interval: .onAppOpen,
            now: checkedAt.addingTimeInterval(5)
        ) == 0)
        for trigger in [ServerCatalogRefreshTrigger.foreground, .retry] {
            #expect(ServerCatalogAutoRefreshPolicy.remainingCheckDelay(
                trigger: trigger, lastScannedAt: nil, lastCheckedAt: checkedAt,
                lastAttemptAt: nil, interval: .onAppOpen,
                now: checkedAt.addingTimeInterval(60)
            ) == ServerCatalogAutoRefreshPolicy.checkCooldown - 60)
            #expect(ServerCatalogAutoRefreshPolicy.remainingCheckDelay(
                trigger: trigger, lastScannedAt: nil, lastCheckedAt: checkedAt,
                lastAttemptAt: nil, interval: .onAppOpen,
                now: checkedAt.addingTimeInterval(ServerCatalogAutoRefreshPolicy.checkCooldown)
            ) == 0)
        }
    }

    @Test func resumedLongScanStartsANewIntervalOnCompletion() {
        let startedAt = Date(timeIntervalSince1970: 100_000)
        let completedAt = startedAt.addingTimeInterval(30 * 60 * 60)
        for trigger in [ServerCatalogRefreshTrigger.launch, .foreground, .retry] {
            #expect(ServerCatalogAutoRefreshPolicy.remainingCheckDelay(
                trigger: trigger, lastScannedAt: completedAt, lastCheckedAt: startedAt,
                lastAttemptAt: startedAt, interval: .sixHours,
                now: completedAt.addingTimeInterval(30)
            ) == 6 * 60 * 60 - 30)
        }
    }

    @Test func failedProbeWaitsForSelectedIntervalWithoutAnAppliedMarker() {
        let attemptedAt = Date(timeIntervalSince1970: 100_000)
        for trigger in [ServerCatalogRefreshTrigger.launch, .foreground, .retry] {
            #expect(ServerCatalogAutoRefreshPolicy.remainingCheckDelay(
                trigger: trigger, lastScannedAt: attemptedAt.addingTimeInterval(-86_400),
                lastCheckedAt: nil, lastAttemptAt: attemptedAt, interval: .twelveHours,
                now: attemptedAt.addingTimeInterval(300)
            ) == 12 * 60 * 60 - 300)
        }
    }

    @Test func changingIntervalUsesTheExistingCheckTime() {
        let checkedAt = Date(timeIntervalSince1970: 100_000)
        let now = checkedAt.addingTimeInterval(2 * 60 * 60)
        #expect(ServerCatalogAutoRefreshPolicy.remainingCheckDelay(
            trigger: .retry, lastScannedAt: nil, lastCheckedAt: checkedAt,
            lastAttemptAt: nil, interval: .oneHour, now: now
        ) == 0)
        #expect(ServerCatalogAutoRefreshPolicy.remainingCheckDelay(
            trigger: .retry, lastScannedAt: nil, lastCheckedAt: checkedAt,
            lastAttemptAt: nil, interval: .twentyFourHours, now: now
        ) == 22 * 60 * 60)
    }

    @Test func manualAndFirstChecksCanRunImmediately() {
        let now = Date(timeIntervalSince1970: 100_000)
        #expect(ServerCatalogAutoRefreshPolicy.remainingCheckDelay(
            trigger: .userRequest, lastScannedAt: now, lastCheckedAt: now,
            lastAttemptAt: now, interval: .twentyFourHours, now: now
        ) == 0)
        #expect(ServerCatalogAutoRefreshPolicy.remainingCheckDelay(
            trigger: .launch, lastScannedAt: nil, lastCheckedAt: nil,
            lastAttemptAt: nil, interval: .sixHours, now: now
        ) == 0)
    }

    @Test func automaticTriggersSpaceThemselvesOutUnlessAsked() {
        #expect(ServerCatalogRefreshTrigger.launch.honorsCooldown)
        #expect(ServerCatalogRefreshTrigger.foreground.honorsCooldown)
        #expect(!ServerCatalogRefreshTrigger.userRequest.honorsCooldown)
        #expect(ServerCatalogRefreshTrigger.retry.honorsCooldown)
        #expect(ServerCatalogRefreshTrigger.userRequest.isUserInitiated)
        #expect(!ServerCatalogRefreshTrigger.foreground.isUserInitiated)
    }
}

@Suite struct ServerCatalogCheckRoundsTests {
    private let asked = Date(timeIntervalSince1970: 100_000)
    private let source = "navidrome"
    private let login = "listener@home"
    private let automatic: [ServerCatalogRefreshTrigger] = [.launch, .foreground, .retry]

    private func delay(
        _ rounds: ServerCatalogCheckRounds, _ trigger: ServerCatalogRefreshTrigger, after seconds: TimeInterval,
        interval: SourceAutomaticRefreshInterval = .sixHours, followsRequestedScan: Bool = false, lastCheckedAt: Date? = nil,
        identity: String? = nil
    ) -> TimeInterval {
        rounds.remainingDelay(
            for: source, identity: identity ?? login, trigger: trigger, followsRequestedScan: followsRequestedScan,
            lastScannedAt: asked.addingTimeInterval(-86_400 * 3), lastCheckedAt: lastCheckedAt,
            interval: interval, now: asked.addingTimeInterval(seconds)
        )
    }

    @Test func initialNetworkDeferralKeepsOpeningUntilFirstProbeOnly() {
        var rounds = ServerCatalogCheckRounds(concludedAt: [source: asked])
        rounds.requestOnOpen(source)
        #expect(delay(rounds, .retry, after: 5, interval: .onAppOpen, lastCheckedAt: asked) == 0)
        #expect(delay(rounds, .retry, after: 5, interval: .oneHour) == 3595)
        rounds.ask(source, identity: login, at: asked.addingTimeInterval(10))
        rounds.requestOnOpen(source)
        #expect(delay(rounds, .retry, after: 11, interval: .onAppOpen) == 59)
        rounds.conclude(source)
        #expect(delay(rounds, .retry, after: 12, interval: .onAppOpen) == 898)
        rounds.requestOnOpen(source)
        rounds.abandon(source)
        #expect(delay(rounds, .retry, after: 13, interval: .onAppOpen) == 897)
    }

    @Test func relaunchAndNetworkRecoveryCannotBypassAFailedCheck() {
        var previous = ServerCatalogCheckRounds()
        previous.ask(source, identity: login, at: asked)
        previous.fail(source)
        var reopened = ServerCatalogCheckRounds(concludedAt: previous.concludedAt)
        reopened.requestOnOpen(source)
        for trigger in automatic {
            #expect(delay(reopened, trigger, after: 30, interval: .onAppOpen) == 870)
            #expect(delay(reopened, trigger, after: 30, interval: .sixHours) == 21_570)
            #expect(delay(reopened, trigger, after: 900, interval: .onAppOpen) == 0)
        }
        #expect(delay(reopened, .userRequest, after: 1) == 0)
        #expect(delay(reopened, .launch, after: 30, interval: .onAppOpen, lastCheckedAt: asked) == 0)
    }

    /// 服务器还在扫描时，五分钟后的跟进曾被所选间隔盖过，最长要等 24 小时才再问。
    @Test func aScanningServerIsAskedAgainWithoutWaitingForTheInterval() {
        var rounds = ServerCatalogCheckRounds()
        rounds.ask(source, identity: login, at: asked)
        rounds.answer(source, serverIsScanning: true)
        for interval in SourceAutomaticRefreshInterval.allCases {
            #expect(delay(rounds, .retry, after: 5 * 60, interval: interval) == 0)
            #expect(delay(rounds, .foreground, after: 90, interval: interval) == 0)
        }
        #expect(rounds.concludedAt.isEmpty)
        rounds.ask(source, identity: login, at: asked.addingTimeInterval(300))
        rounds.answer(source, serverIsScanning: false)
        rounds.conclude(source)
        #expect(delay(rounds, .retry, after: 600) == 6 * 60 * 60 - 300)
    }

    /// 手动下拉时上一次检查才过去一小时：服务器在扫描，跟进属于这次下拉，不等剩下的五小时。
    @Test func aRequestedCheckKeepsItsFollowUpInsideTheInterval() {
        var rounds = ServerCatalogCheckRounds(concludedAt: [source: asked.addingTimeInterval(-3_600)])
        #expect(delay(rounds, .userRequest, after: 0) == 0)
        #expect(delay(rounds, .retry, after: 0) == 5 * 60 * 60)
        rounds.ask(source, identity: login, at: asked)
        rounds.answer(source, serverIsScanning: true)
        #expect(delay(rounds, .retry, after: 300, lastCheckedAt: asked.addingTimeInterval(-3_600)) == 0)
    }

    @Test func returningRepeatedlyDoesNotAskTwiceWithinAMinute() {
        var rounds = ServerCatalogCheckRounds()
        rounds.ask(source, identity: login, at: asked)
        rounds.answer(source, serverIsScanning: true)
        for trigger in automatic {
            #expect(delay(rounds, trigger, after: 0) == ServerCatalogCheckRounds.followUpSpacing)
            #expect(delay(rounds, trigger, after: 45) == 15)
            #expect(delay(rounds, trigger, after: 60) == 0)
        }
        #expect(delay(rounds, .userRequest, after: 1) == 0)
        // 调早了系统时间也不会等得更久。
        #expect(delay(rounds, .foreground, after: -7_200) == ServerCatalogCheckRounds.followUpSpacing)
    }

    /// 问到一半离开前台、设备一时没条件，都没有结论：不占用间隔，存盘的时间也不动，重启后照样马上能查。
    @Test func aCheckCutShortOnTheDeviceDoesNotUseUpTheInterval() {
        let earlier = asked.addingTimeInterval(-86_400)
        var rounds = ServerCatalogCheckRounds(concludedAt: [source: earlier])
        rounds.ask(source, identity: login, at: asked)
        #expect(rounds.isOpen(source))
        #expect(delay(rounds, .retry, after: 120) == 0)
        #expect(rounds.concludedAt == [source: earlier])
        let relaunched = ServerCatalogCheckRounds(concludedAt: rounds.concludedAt)
        #expect(!relaunched.isOpen(source))
        #expect(delay(relaunched, .launch, after: 5, interval: .twentyFourHours) == 0)
    }

    @Test func aConclusionStartsTheIntervalWhenTheServerWasAsked() {
        var rounds = ServerCatalogCheckRounds()
        rounds.ask(source, identity: login, at: asked)
        rounds.conclude(source)
        #expect(!rounds.isOpen(source))
        #expect(rounds.concludedAt == [source: asked])
        for trigger in automatic {
            #expect(delay(rounds, trigger, after: 300, interval: .twelveHours) == 12 * 60 * 60 - 300)
        }
        // 没有新的一轮时再收一次尾不改时间。
        rounds.conclude(source)
        #expect(rounds.concludedAt == [source: asked])
    }

    @Test func aFailedCheckWaitsForTheIntervalUnlessItFollowsAServerScan() {
        var plain = ServerCatalogCheckRounds()
        plain.ask(source, identity: login, at: asked)
        plain.fail(source)
        #expect(!plain.isOpen(source))
        #expect(delay(plain, .retry, after: 300) == 6 * 60 * 60 - 300)

        var following = ServerCatalogCheckRounds()
        following.ask(source, identity: login, at: asked)
        following.answer(source, serverIsScanning: true)
        for attempt in 1..<ServerCatalogCheckRounds.maximumFollowUpFailures {
            following.ask(source, identity: login, at: asked.addingTimeInterval(Double(attempt) * 300))
            following.fail(source)
            #expect(following.followsServerScan(source))
        }
        following.fail(source)
        #expect(!following.isOpen(source))
        #expect(!following.followsServerScan(source))
    }

    @Test func anAnswerResetsTheFailuresCountedWhileFollowing() {
        var rounds = ServerCatalogCheckRounds()
        rounds.ask(source, identity: login, at: asked)
        rounds.answer(source, serverIsScanning: true)
        for _ in 0..<3 {
            for _ in 1..<ServerCatalogCheckRounds.maximumFollowUpFailures { rounds.fail(source) }
            rounds.answer(source, serverIsScanning: true)
        }
        #expect(rounds.followsServerScan(source))
        rounds.answer(source, serverIsScanning: false)
        #expect(rounds.isOpen(source))
        #expect(!rounds.followsServerScan(source))
    }

    /// 「启动时让服务器扫描」请求过之后不等间隔；问不到收了尾也一样，只是隔开一分钟。
    @Test func aScanRequestedAtLaunchIsFollowedPastTheInterval() {
        var rounds = ServerCatalogCheckRounds()
        rounds.ask(source, identity: login, at: asked)
        #expect(delay(rounds, .retry, after: 60, followsRequestedScan: true) == 0)
        rounds.fail(source)
        #expect(delay(rounds, .retry, after: 20, followsRequestedScan: true) == 40)
        #expect(delay(rounds, .retry, after: 60, followsRequestedScan: true) == 0)
        #expect(delay(rounds, .retry, after: 60) == 6 * 60 * 60 - 60)
        #expect(delay(ServerCatalogCheckRounds(), .retry, after: 0, followsRequestedScan: true) == 0)
    }

    /// 密码被拒之后改对了密码：旧登录那次失败不再占着间隔，下一次回到前台就查。
    @Test func aNewLoginIsNotHeldBackByTheRejectedOne() {
        var rounds = ServerCatalogCheckRounds()
        rounds.ask(source, identity: login, at: asked)
        rounds.conclude(source)
        #expect(delay(rounds, .foreground, after: 600) == 6 * 60 * 60 - 600)
        #expect(delay(rounds, .foreground, after: 600, identity: "listener@home#2") == 0)
        // 重启后不知道是哪个登录问的，按时间算。
        let relaunched = ServerCatalogCheckRounds(concludedAt: rounds.concludedAt)
        #expect(delay(relaunched, .foreground, after: 600, identity: "listener@home#2") == 6 * 60 * 60 - 600)
    }

    @Test func turningAutomaticRefreshOffDropsOnlyTheUnfinishedRound() {
        var rounds = ServerCatalogCheckRounds(concludedAt: [source: asked, "other": asked])
        rounds.ask(source, identity: login, at: asked.addingTimeInterval(7_200))
        rounds.answer(source, serverIsScanning: true)
        rounds.abandon(source)
        #expect(!rounds.isOpen(source))
        #expect(rounds.concludedAt[source] == asked)
        rounds.ask(source, identity: login, at: asked.addingTimeInterval(9_000))
        rounds.forget(source)
        #expect(!rounds.isOpen(source))
        #expect(rounds.concludedAt == ["other": asked])
    }
}

struct ServerCatalogRefreshWorkPolicyTests {
    private func eligibility(
        _ trigger: ServerCatalogRefreshTrigger,
        active: Bool = true,
        determined: Bool = true,
        reachable: Bool = true,
        unmetered: Bool = true,
        lowPower: Bool = false,
        hot: Bool = false,
        disk: Int64 = 10 * 1_024 * 1_024 * 1_024,
        playing: Bool = false,
        requiresNetwork: Bool = true,
        continuingScanInBackground: Bool = false
    ) -> ServerCatalogRefreshEligibility {
        ServerCatalogRefreshWorkPolicy.eligibility(
            trigger: trigger,
            applicationIsActive: active,
            hasDeterminedNetwork: determined,
            isReachable: reachable,
            isOnUnmeteredNetwork: unmetered,
            isLowPowerModeEnabled: lowPower,
            hasSeriousThermalPressure: hot,
            availableDiskBytes: disk,
            isPlaybackBusy: playing,
            requiresNetwork: requiresNetwork,
            continuingScanInBackground: continuingScanInBackground
        )
    }

    private func continuation(
        byUser: Bool = false, running: Bool = true, active: Bool = true, reachable: Bool = true,
        unmetered: Bool = true, lowPower: Bool = false, hot: Bool = false, disk: Int64 = 10 * 1_024 * 1_024 * 1_024
    ) -> ServerCatalogRefreshEligibility {
        ServerCatalogRefreshWorkPolicy.continuationEligibility(
            startedByUser: byUser, isRunning: running, applicationIsActive: active, hasDeterminedNetwork: true,
            isReachable: reachable, isOnUnmeteredNetwork: unmetered, isLowPowerModeEnabled: lowPower,
            hasSeriousThermalPressure: hot, availableDiskBytes: disk
        )
    }

    /// 放着歌切到后台时场景代码把扫描留着没取消，翻页时却因为「不在前台」自己停在 2000/2603。
    @Test func aRunningScanSurvivesLeavingTheForegroundButKeepsEveryResourceLimit() {
        #expect(continuation(active: false) == .allowed)
        #expect(continuation(running: false, active: false) == .deferred(.applicationInactive))
        #expect(continuation(running: false) == .allowed)
        for active in [true, false] {
            #expect(continuation(active: active, reachable: false) == .deferred(.networkUnavailable))
            #expect(continuation(active: active, unmetered: false) == .deferred(.meteredNetwork))
            #expect(continuation(active: active, lowPower: true) == .deferred(.lowPower))
            #expect(continuation(active: active, hot: true) == .deferred(.thermalPressure))
            #expect(continuation(active: active, disk: 1_024) == .deferred(.insufficientDiskSpace))
        }
    }

    @Test func aScanThePersonStartedContinuesOnCellularAndLowPower() {
        for running in [true, false] {
            #expect(continuation(byUser: true, running: running, unmetered: false, lowPower: true) == .allowed)
            #expect(continuation(byUser: true, running: running, hot: true) == .deferred(.thermalPressure))
            #expect(continuation(byUser: true, running: running, reachable: false) == .deferred(.networkUnavailable))
        }
        #expect(continuation(byUser: true, running: false, active: false) == .deferred(.applicationInactive))
    }

    @Test func automaticChecksStayOutOfTheWayDuringLoadingButAllowSteadyListening() {
        #expect(!ServerCatalogRefreshWorkPolicy.isPlaybackBusy(isLoading: false, isPlaybackActive: false))
        #expect(!ServerCatalogRefreshWorkPolicy.isPlaybackBusy(isLoading: false, isPlaybackActive: true))
        #expect(ServerCatalogRefreshWorkPolicy.isPlaybackBusy(isLoading: true, isPlaybackActive: false))
        #expect(ServerCatalogRefreshWorkPolicy.isPlaybackBusy(isLoading: true, isPlaybackActive: true))

        for trigger in [ServerCatalogRefreshTrigger.launch, .foreground, .retry] {
            #expect(eligibility(trigger) == .allowed)
            #expect(eligibility(trigger, unmetered: false) == .deferred(.meteredNetwork))
            #expect(eligibility(trigger, lowPower: true) == .deferred(.lowPower))
            #expect(eligibility(trigger, hot: true) == .deferred(.thermalPressure))
            #expect(eligibility(trigger, playing: true) == .deferred(.playbackActive))

            #expect(ServerCatalogRefreshWorkPolicy.eligibility(
                trigger: trigger,
                applicationIsActive: true,
                hasDeterminedNetwork: true,
                isReachable: true,
                isOnUnmeteredNetwork: true,
                isLowPowerModeEnabled: false,
                hasSeriousThermalPressure: false,
                availableDiskBytes: 10 * 1_024 * 1_024 * 1_024,
                isLoading: false,
                isPlaybackActive: true
            ) == .allowed)
            #expect(ServerCatalogRefreshWorkPolicy.eligibility(
                trigger: trigger,
                applicationIsActive: true,
                hasDeterminedNetwork: true,
                isReachable: true,
                isOnUnmeteredNetwork: true,
                isLowPowerModeEnabled: false,
                hasSeriousThermalPressure: false,
                availableDiskBytes: 10 * 1_024 * 1_024 * 1_024,
                isLoading: true,
                isPlaybackActive: true
            ) == .deferred(.playbackActive))
        }
    }

    @Test func aRequestedRefreshOnlyNeedsANetworkAndRoom() {
        #expect(eligibility(.userRequest, unmetered: false, lowPower: true, hot: true, playing: true) == .allowed)
        #expect(eligibility(.userRequest, reachable: false) == .deferred(.networkUnavailable))
        #expect(eligibility(.userRequest, determined: false) == .deferred(.networkUndetermined))
        #expect(eligibility(.userRequest, disk: 1_024) == .deferred(.insufficientDiskSpace))
        #expect(eligibility(.userRequest, active: false) == .deferred(.applicationInactive))
    }

    @Test func localFoldersCanRefreshOfflineButStillRespectResourcePressure() {
        #expect(eligibility(.foreground, determined: false, reachable: false, unmetered: false, requiresNetwork: false) == .allowed)
        #expect(eligibility(.foreground, lowPower: true, requiresNetwork: false) == .deferred(.lowPower))
        #expect(eligibility(.foreground, hot: true, requiresNetwork: false) == .deferred(.thermalPressure))
        #expect(eligibility(.foreground, playing: true, requiresNetwork: false) == .deferred(.playbackActive))
        #expect(eligibility(.foreground, active: false, requiresNetwork: false) == .deferred(.applicationInactive))
    }

    @Test func unfinishedScansCanUseBackgroundPlaybackTime() {
        #expect(eligibility(.retry, active: false, unmetered: false, lowPower: true, playing: true,
                            continuingScanInBackground: true) == .allowed)
        #expect(eligibility(.retry, active: false, playing: true) == .deferred(.applicationInactive))
        #expect(eligibility(.retry, playing: true) == .deferred(.playbackActive))
    }

    @Test func backgroundContinuationStillNeedsNetworkDiskAndSafeTemperature() {
        #expect(eligibility(.retry, active: false, determined: false,
                            continuingScanInBackground: true) == .deferred(.networkUndetermined))
        #expect(eligibility(.retry, active: false, reachable: false,
                            continuingScanInBackground: true) == .deferred(.networkUnavailable))
        #expect(eligibility(.retry, active: false, disk: 1_024,
                            continuingScanInBackground: true) == .deferred(.insufficientDiskSpace))
        #expect(eligibility(.retry, active: false, hot: true,
                            continuingScanInBackground: true) == .deferred(.thermalPressure))
    }
}

struct ServerCatalogChangeWindowPolicyTests {
    @Test func windowStartsJustBeforeTheCheckOnTheServerClock() {
        let server = Date(timeIntervalSince1970: 10_000)
        let device = Date(timeIntervalSince1970: 50_000)
        #expect(ServerCatalogChangeWindowPolicy.nextWindowStart(
            serverObservedAt: server,
            deviceCheckedAt: device
        ) == Date(timeIntervalSince1970: 9_880))
    }

    @Test func deviceClockFallbackAllowsForSkew() {
        let device = Date(timeIntervalSince1970: 50_000)
        #expect(ServerCatalogChangeWindowPolicy.nextWindowStart(
            serverObservedAt: nil,
            deviceCheckedAt: device
        ) == Date(timeIntervalSince1970: 49_100))
    }

    @Test func aCountCoveringTheWholeCatalogueIsAnIgnoredFilter() {
        #expect(ServerCatalogChangeWindowPolicy.usableChangedItemCount(3, totalItemCount: 1_000) == 3)
        #expect(ServerCatalogChangeWindowPolicy.usableChangedItemCount(0, totalItemCount: 1_000) == 0)
        #expect(ServerCatalogChangeWindowPolicy.usableChangedItemCount(1_000, totalItemCount: 1_000) == nil)
        #expect(ServerCatalogChangeWindowPolicy.usableChangedItemCount(1_200, totalItemCount: 1_000) == nil)
        #expect(ServerCatalogChangeWindowPolicy.usableChangedItemCount(nil, totalItemCount: 1_000) == nil)
        #expect(ServerCatalogChangeWindowPolicy.usableChangedItemCount(-1, totalItemCount: 1_000) == nil)
        // An empty catalogue has no whole to compare against.
        #expect(ServerCatalogChangeWindowPolicy.usableChangedItemCount(0, totalItemCount: 0) == 0)
    }
}

struct ServerClockPolicyTests {
    @Test func readsTheThreeHTTPDateForms() {
        let expected = Date(timeIntervalSince1970: 784_111_777)
        #expect(ServerClockPolicy.date(fromHTTPDateHeader: "Sun, 06 Nov 1994 08:49:37 GMT") == expected)
        #expect(ServerClockPolicy.date(fromHTTPDateHeader: "Sunday, 06-Nov-94 08:49:37 GMT") == expected)
        #expect(ServerClockPolicy.date(fromHTTPDateHeader: "Sun Nov  6 08:49:37 1994") == expected)
        #expect(ServerClockPolicy.date(fromHTTPDateHeader: "  Sun, 06 Nov 1994 08:49:37 GMT ") == expected)
    }

    @Test func rejectsWhatIsNotADate() {
        #expect(ServerClockPolicy.date(fromHTTPDateHeader: "") == nil)
        #expect(ServerClockPolicy.date(fromHTTPDateHeader: "yesterday") == nil)
    }
}

struct ServerCatalogRefreshSummaryTests {
    @Test func changesOutrankEverythingElse() {
        let summary = ServerCatalogRefreshSummary(
            refreshingSourceNames: ["Emby"],
            alreadyScanningCount: 1,
            upToDateCount: 2,
            failedSourceNames: ["Plex"],
            postponedCount: 1,
            stillCheckingCount: 1
        )
        #expect(summary.headline == .refreshing(["Emby"]))
    }

    @Test func upToDateIsOnlySaidWhenNothingIsOutstanding() {
        #expect(ServerCatalogRefreshSummary(upToDateCount: 2).headline == .upToDate)
        #expect(ServerCatalogRefreshSummary(upToDateCount: 2, stillCheckingCount: 1).headline == .stillChecking)
        #expect(ServerCatalogRefreshSummary(upToDateCount: 1, postponedCount: 1).headline == .postponed)
        #expect(ServerCatalogRefreshSummary(alreadyScanningCount: 1, upToDateCount: 1).headline == .alreadyScanning)
    }

    @Test func unreachableSourcesAreNamed() {
        #expect(ServerCatalogRefreshSummary(upToDateCount: 1, failedSourceNames: ["Plex"]).headline
            == .partlyUnreachable(["Plex"]))
        #expect(ServerCatalogRefreshSummary(failedSourceNames: ["Plex", "Emby"]).headline
            == .unreachable(["Plex", "Emby"]))
    }

    @Test func nothingCheckedSaysNothing() {
        #expect(ServerCatalogRefreshSummary().headline == .nothingToCheck)
    }
}
