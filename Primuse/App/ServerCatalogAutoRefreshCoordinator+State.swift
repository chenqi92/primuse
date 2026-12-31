import Foundation
import PrimuseKit

@MainActor
protocol CatalogRefreshNetwork: AnyObject {
    var hasDeterminedPath: Bool { get }
    var isReachable: Bool { get }
    var isOnUnmeteredNetwork: Bool { get }
}

extension NetworkMonitor: CatalogRefreshNetwork {}

extension ServerCatalogAutoRefreshCoordinator {
    enum CheckOutcome: Sendable, Equatable {
        case upToDate, refreshing, alreadyScanning, postponed, failed, checking, notChecked
    }

    /// One line of feedback for a refresh the person asked for.
    struct Feedback: Identifiable, Equatable, Sendable {
        enum Tone: Sendable { case success, info, warning }
        let id = UUID()
        let message: String
        let tone: Tone
    }

    nonisolated func supportsAutomaticRefresh(_ source: MusicSource) -> Bool {
        SourceAutomaticRefreshPolicy.supportsAutomaticRefresh(source.type)
    }

    nonisolated func supportsServerScanRequest(_ source: MusicSource) -> Bool {
        ServerCatalogAutoRefreshPolicy.supportsServerScanRequest(source.type)
    }

    static func feedback(for summary: ServerCatalogRefreshSummary) -> Feedback? {
        func names(_ list: [String]) -> String {
            list.formatted(.list(type: .and))
        }
        switch summary.headline {
        case .nothingToCheck:
            return nil
        case .refreshing(let sourceNames):
            return Feedback(
                message: String(
                    format: String(localized: "server_refresh_found_changes_format"),
                    names(sourceNames)
                ),
                tone: .info
            )
        case .alreadyScanning:
            return Feedback(message: String(localized: "server_refresh_already_scanning"), tone: .info)
        case .partlyUnreachable(let sourceNames):
            return Feedback(
                message: String(
                    format: String(localized: "server_refresh_partly_unreachable_format"),
                    names(sourceNames)
                ),
                tone: .warning
            )
        case .upToDate:
            return Feedback(message: String(localized: "server_refresh_up_to_date"), tone: .success)
        case .unreachable(let sourceNames):
            return Feedback(
                message: String(
                    format: String(localized: "server_refresh_unreachable_format"),
                    names(sourceNames)
                ),
                tone: .warning
            )
        case .stillChecking:
            return Feedback(message: String(localized: "server_refresh_still_checking"), tone: .info)
        case .postponed:
            return Feedback(message: String(localized: "server_refresh_postponed"), tone: .info)
        }
    }

    /// 扫了一半的自动扫描能不能接着做，见 `ServerCatalogRefreshWorkPolicy.continuationEligibility`。
    func unfinishedScanMayContinue(startedByUser: Bool, isRunning: Bool) -> Bool {
        ServerCatalogRefreshWorkPolicy.continuationEligibility(
            startedByUser: startedByUser,
            isRunning: isRunning,
            applicationIsActive: applicationIsActive,
            hasDeterminedNetwork: network.hasDeterminedPath,
            isReachable: network.isReachable,
            isOnUnmeteredNetwork: network.isOnUnmeteredNetwork,
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
            hasSeriousThermalPressure: Self.hasSeriousThermalPressure,
            availableDiskBytes: Self.availableDiskBytes()
        ) == .allowed
    }

    /// 同一来源在一次启动中只需要一次扫描。接手服务器正在执行的扫描时也要记下身份，
    /// 否则下次轮询看到空闲就会再发一次 startScan。
    struct LaunchScans {
        enum Action { case request, followExisting, none }

        private struct Entry {
            let identity: String
            var awaitingCompletion = true
        }

        private var entries: [String: Entry] = [:]

        func isPending(_ sourceID: String, identity: String) -> Bool {
            entries[sourceID]?.identity != identity
        }

        func isFollowing(_ sourceID: String) -> Bool {
            entries[sourceID]?.awaitingCompletion == true
        }

        mutating func claim(_ sourceID: String, identity: String, isScanning: Bool) -> Action {
            guard isPending(sourceID, identity: identity) else { return .none }
            entries[sourceID] = Entry(identity: identity)
            return isScanning ? .followExisting : .request
        }

        mutating func finish(_ sourceID: String) {
            entries[sourceID]?.awaitingCompletion = false
        }

        mutating func reset(_ sourceID: String) {
            entries[sourceID] = nil
        }
    }

    struct SourceMarker: Codable, Sendable {
        var identityFingerprint: String
        var lastAppliedServerScanAt: Date?
        var itemCount: Int64?
        var lastCheckedAt: Date
        /// Content fingerprint for servers that keep no scan clock.
        var contentRevision: String?
        /// Where the next "saved since" count starts, on the server's clock
        /// when the server told us its time.
        var changeWindowStart: Date?
        /// Subsonic 系: 上次完整走查时整库专辑的指纹与走查完成的时间。服务器扫描过而专辑一张没变时,
        /// 这一轮不必把每首歌再拉一遍(见 `SubsonicAlbumDigestRefreshPolicy`)。旧版本存下的没有这两个键。
        var albumDigest: SubsonicAlbumCatalogDigest? = nil
        var albumDigestRecordedAt: Date? = nil
    }

    struct PersistedState: Codable, Sendable {
        var disabledSourceIDs: Set<String> = []
        var optedInSourceIDs: Set<String>?
        var lastFileRefreshAttemptAt: [String: Date]?
        var fileRefreshIntervalHours: [String: Int]?
        var lastProbeStartedAt: [String: Date]?
        var serverScanOnLaunchSourceIDs: Set<String>?
        var markers: [String: SourceMarker] = [:]
        /// 「服务端删掉的歌」选了「立即移除」的源。可选：旧版本存下的没有这个键。
        var immediateCatalogRemovalSourceIDs: Set<String>?
    }

    struct PendingMarker: Sendable {
        let identityFingerprint: String
        let checkedAt: Date
        let serverScanAt: Date?
        let itemCount: Int64?
        let contentRevision: String?
        let changeWindowStart: Date?
        /// 走查开始前取的专辑指纹; 走查成功提交后记进标记。
        var albumDigest: SubsonicAlbumCatalogDigest? = nil
    }

    /// 只有用户重新登录才能解决的失败: `SourceError.authenticationFailed`, 以及各家
    /// 服务端自己的认证类错误(群晖的两步验证、密码过期、账号停用等)。
    static func requiresReauthentication(_ error: Error) -> Bool {
        if let sourceError = error as? SourceError, case .authenticationFailed = sourceError { return true }
        return AutomaticOfflineFailureClassifier.classify(error) == .authentication
    }

    static var hasSeriousThermalPressure: Bool {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal, .fair:
            false
        case .serious, .critical:
            true
        @unknown default:
            true
        }
    }

    /// Includes the connector's catalogue field revision, so a source last
    /// checked before its connector kept a new field reads as changed once.
    /// 不含线路: 换一条线路(手点卡片上的线路、地址刷新)连的还是同一份曲库, 不该当成换了源整库重扫。
    static func identityFingerprint(for source: MusicSource, includingRoutes: Bool = false) -> String {
        ServerCatalogAutoRefreshPolicy.identityFingerprint(
            scope: includingRoutes ? MusicSourceSecurityRevision.scopedFingerprint(for: source)
                : MusicSourceSecurityRevision.credentialScopedFingerprint(for: source),
            type: source.type
        )
    }

    static func availableDiskBytes() -> Int64 {
        let path = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory).path
        guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: path),
              let value = attributes[.systemFreeSize] as? NSNumber else { return 0 }
        return value.int64Value
    }
}
