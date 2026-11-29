import CryptoKit
import Foundation
import Observation
import PrimuseKit
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

#if os(iOS) || os(macOS)
/// 本机文件源的"这个路径此刻在不在磁盘上"判定, 供资料库在删除墓碑命中时
/// 反查。只 stat, 不打开文件, 也不写任何东西。
///
/// 路径解析刻意与 `LocalFileSource` 同形: 有安全域书签就按虚拟路径分量落到
/// 对应的根, 没有书签就用源记录里的 basePath(iOS 上重装会换掉数据容器 UUID,
/// 所以再走一次沙箱重定位)。这里不能直接借用连接器 —— 它是 actor, 而准入
/// 判定跑在主 actor 的同步路径上。两边一旦走岔, 结果只会是"探针答 false、
/// 墓碑继续拦着", 不会放错歌进来。
private enum DeviceLocalSongFilePresence {
    struct Root {
        let virtualPathComponent: String?
        let url: URL
    }

    /// nil = 这个源解析不出可用的磁盘根, 整批都不放行。
    static func roots(for source: MusicSource) -> [Root]? {
        if let references = LocalBookmarkStore.resolveReferences(sourceID: source.id) {
            // 空数组 = 有书签记录但至少一份解析不出来(权限被收回)。此时磁盘上
            // 有没有文件无从判断, 宁可继续拦着。
            guard !references.isEmpty else { return nil }
            return references.map {
                Root(virtualPathComponent: $0.virtualPathComponent, url: $0.url)
            }
        }
        guard let basePath = source.basePath, !basePath.isEmpty else { return nil }
        #if os(iOS)
        // 「Wi-Fi 传输 / 拷进 App 文件夹」这类托管导入源固定在当前沙箱的
        // Documents/LocalMusic 下, 存下来的绝对路径可能还指向旧容器。
        let isManagedLocalImport = source.id == LocalImportService.existingSourceID
            && (URL(fileURLWithPath: basePath).lastPathComponent == "LocalMusic"
                || basePath.contains("/Documents/LocalMusic"))
        if isManagedLocalImport {
            return [Root(virtualPathComponent: nil, url: LocalImportService.musicDirectory)]
        }
        let base = PrimuseSandboxPathResolver.existingURL(forStoredAbsolutePath: basePath)
            ?? URL(fileURLWithPath: basePath)
        #else
        let base = URL(fileURLWithPath: basePath)
        #endif
        return [Root(virtualPathComponent: nil, url: base)]
    }

    static func fileExists(_ filePath: String, in roots: [Root]) -> Bool {
        let relativePath = filePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !relativePath.isEmpty else { return false }
        for root in roots {
            let candidate: URL
            if let component = root.virtualPathComponent {
                if relativePath == component {
                    // 单独选中的一个文件: 虚拟路径分量本身就是它。
                    candidate = root.url
                } else {
                    let prefix = component + "/"
                    guard relativePath.hasPrefix(prefix) else { continue }
                    candidate = root.url.appendingPathComponent(
                        String(relativePath.dropFirst(prefix.count))
                    )
                }
            } else {
                candidate = root.url.appendingPathComponent(relativePath)
            }
            if isExistingRegularFile(candidate, inside: root.url) { return true }
        }
        return false
    }

    private static func isExistingRegularFile(_ candidate: URL, inside root: URL) -> Bool {
        let rootPath = root.standardizedFileURL.path
        let candidatePath = candidate.standardizedFileURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        // `..` 一路拼出去的路径不算这个源的文件。相等是允许的 —— 用户单独
        // 选中一个文件时, 那个文件本身就是根。
        guard candidatePath == rootPath || candidatePath.hasPrefix(rootPrefix) else { return false }
        // 连接器活着的时候安全域已经开着, 但复活判定也可能在它之前跑到;
        // 自己开一次并配对关掉, 不会动到连接器持有的那一份。
        let accessed = root.startAccessingSecurityScopedResource()
        defer { if accessed { root.stopAccessingSecurityScopedResource() } }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidatePath, isDirectory: &isDirectory) else {
            return false
        }
        return !isDirectory.boolValue
    }
}
#endif

/// Automatic refresh requires opt-in and uses a per-source interval. Server
/// catalogues probe for changes before scanning; file sources walk directories.
@MainActor
@Observable
final class ServerCatalogAutoRefreshCoordinator {

    private let sourceManager: SourceManager
    private let scanService: ScanService
    private let library: MusicLibrary
    private let sourcesStore: SourcesStore
    private let scraperService: MusicScraperService
    private let player: AudioPlayerService
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var markers: [String: SourceMarker]
    @ObservationIgnored private var pendingMarkers: [String: PendingMarker] = [:]
    @ObservationIgnored private var retryTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var deferredSourceIDs: Set<String> = []
    @ObservationIgnored private var checkInFlightSourceIDs: Set<String> = []
    /// When each source was last asked, whatever the answer. Automatic
    /// triggers space themselves out from this, so a failed or deferred check
    /// does not turn every foreground return into another round trip.
    @ObservationIgnored private var lastProbeStartedAt: [String: Date]
    @ObservationIgnored private var lastFileRefreshAttemptAt: [String: Date]
    @ObservationIgnored private var serverScanRequestFingerprints: [String: String] = [:]
    @ObservationIgnored private var serverScanRequestInFlightSourceIDs: Set<String> = []
    /// An explicitly requested server scan may finish before the next automatic
    /// interval. Its status follow-up belongs to that request, not a new refresh.
    @ObservationIgnored private var serverScanFollowUpSourceIDs: Set<String> = []
    @ObservationIgnored private var userRequestedRefreshes: [String: UserRequestedRefresh] = [:]
    @ObservationIgnored private var feedbackDismissTask: Task<Void, Never>?
    @ObservationIgnored private var didScheduleColdLaunch = false
    @ObservationIgnored private var didRunColdLaunch = false
    @ObservationIgnored private var applicationIsActive = false
    private var disabledSourceIDs: Set<String>
    private var optedInSourceIDs: Set<String>
    private var fileRefreshIntervalHours: [String: Int]
    @ObservationIgnored var automaticRefreshPreferencesDidChangeHandler: (() -> Void)?
    private var serverScanOnLaunchSourceIDs: Set<String>
    /// 和上面两个开关一样按源、只存在本机：它们在来源卡片的同一块里，删源时一起清掉。
    /// 删除证词（`SourceSyncState`）本来就是每台设备各记各的。
    private var immediateCatalogRemovalSourceIDs: Set<String>
    /// Shown by `serverCatalogRefreshFeedback()` at the app root.
    private(set) var feedback: Feedback?

    init(
        sourceManager: SourceManager,
        scanService: ScanService,
        library: MusicLibrary,
        sourcesStore: SourcesStore,
        scraperService: MusicScraperService,
        player: AudioPlayerService,
        defaults: UserDefaults = .standard
    ) {
        self.sourceManager = sourceManager
        self.scanService = scanService
        self.library = library
        self.sourcesStore = sourcesStore
        self.scraperService = scraperService
        self.player = player
        self.defaults = defaults
        let state = Self.loadState(from: defaults)
        disabledSourceIDs = state.disabledSourceIDs
        optedInSourceIDs = state.optedInSourceIDs ?? []
        fileRefreshIntervalHours = state.fileRefreshIntervalHours ?? [:]
        lastFileRefreshAttemptAt = state.lastFileRefreshAttemptAt ?? [:]
        lastProbeStartedAt = state.lastProbeStartedAt ?? [:]
        serverScanOnLaunchSourceIDs = state.serverScanOnLaunchSourceIDs ?? []
        immediateCatalogRemovalSourceIDs = state.immediateCatalogRemovalSourceIDs ?? []
        markers = state.markers
    }
}

extension ServerCatalogAutoRefreshCoordinator {
    private struct SourceMarker: Codable, Sendable {
        var identityFingerprint: String
        var lastAppliedServerScanAt: Date?
        var itemCount: Int64?
        var lastCheckedAt: Date
        /// Content fingerprint for servers that keep no scan clock.
        var contentRevision: String?
        /// Where the next "saved since" count starts, on the server's clock
        /// when the server told us its time.
        var changeWindowStart: Date?
    }

    private struct PersistedState: Codable, Sendable {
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

    private struct PendingMarker: Sendable {
        let identityFingerprint: String
        let serverScanAt: Date?
        let itemCount: Int64?
        let contentRevision: String?
        let changeWindowStart: Date?
    }

    /// What one check concluded.
    enum CheckOutcome: Sendable, Equatable {
        case upToDate
        case refreshing
        case alreadyScanning
        case postponed
        case failed
        /// Another check of this source was already on its way.
        case checking
        case notChecked
    }

    /// One line of feedback for a refresh the person asked for.
    struct Feedback: Identifiable, Equatable, Sendable {
        enum Tone: Sendable { case success, info, warning }
        let id = UUID()
        let message: String
        let tone: Tone
    }

    /// A refresh the person asked for, remembered until its scan commits so
    /// the outcome can be reported. Automatic refreshes stay silent.
    private struct UserRequestedRefresh {
        let identityFingerprint: String
        let songCountBefore: Int
        let requestedAt: Date
    }

    /// Unchanged across the rename: it holds the per-source switches and the
    /// applied-scan markers that users already have on disk.
    private static let defaultsKey = "primuse.navidrome-auto-refresh.v1"
    private static let launchDelay: Duration = .seconds(4)
    private static let maximumRetryCount = 8
    /// How long a pull to refresh keeps its spinner waiting for answers.
    /// Checks still running afterwards finish, and refresh, on their own.
    private static let userRequestWait: Duration = .seconds(10)
    private static let feedbackDuration: Duration = .seconds(3.5)
    private static let userRequestReportWindow: TimeInterval = 30 * 60

    func isEnabled(for sourceID: String) -> Bool {
        guard let source = sourcesStore.source(id: sourceID) else { return false }
        return SourceAutomaticRefreshPolicy.isEnabled(
            for: source.type,
            sourceID: sourceID,
            disabledSourceIDs: disabledSourceIDs,
            optedInSourceIDs: optedInSourceIDs
        )
    }

    func setEnabled(_ enabled: Bool, for sourceID: String) {
        if enabled {
            disabledSourceIDs.remove(sourceID)
            optedInSourceIDs.insert(sourceID)
        } else {
            disabledSourceIDs.insert(sourceID)
            optedInSourceIDs.remove(sourceID)
            retryTasks.removeValue(forKey: sourceID)?.cancel()
            deferredSourceIDs.remove(sourceID)
            pendingMarkers.removeValue(forKey: sourceID)
            serverScanFollowUpSourceIDs.remove(sourceID)
            scanService.cancelQueuedAutomaticRefresh(for: sourceID)
        }
        persistState()
        automaticRefreshPreferencesDidChangeHandler?()
        guard enabled, let source = sourcesStore.source(id: sourceID) else { return }
        Task { @MainActor [weak self] in
            await self?.checkSource(source, trigger: .retry, retryCount: 0)
        }
    }

    func isServerScanOnLaunchEnabled(for sourceID: String) -> Bool {
        serverScanOnLaunchSourceIDs.contains(sourceID)
    }

    func refreshInterval(for sourceID: String) -> SourceAutomaticRefreshInterval {
        .storedValue(fileRefreshIntervalHours[sourceID])
    }

    func setRefreshInterval(_ interval: SourceAutomaticRefreshInterval, for sourceID: String) {
        fileRefreshIntervalHours[sourceID] = interval.rawValue
        persistState()
        guard isEnabled(for: sourceID), let source = sourcesStore.source(id: sourceID) else { return }
        Task { @MainActor [weak self] in
            await self?.checkSource(source, trigger: .retry, retryCount: 0)
        }
    }

    func automaticRefreshDidStart(sourceID: String) {
        guard let source = sourcesStore.source(id: sourceID), !source.type.isServerLibrary else { return }
        lastFileRefreshAttemptAt[sourceID] = Date()
        persistState()
    }

    nonisolated func supportsAutomaticRefresh(_ source: MusicSource) -> Bool {
        SourceAutomaticRefreshPolicy.supportsAutomaticRefresh(source.type)
    }

    nonisolated func supportsServerScanRequest(_ source: MusicSource) -> Bool {
        ServerCatalogAutoRefreshPolicy.supportsServerScanRequest(source.type)
    }

    /// Sources a pull to refresh would check. Pages only offer the gesture
    /// when this is non-empty — a spinner that can never find anything is
    /// worse than no gesture.
    var hasCheckableSources: Bool {
        sourcesStore.sources.contains { isCheckable($0) }
    }

    func setServerScanOnLaunchEnabled(_ enabled: Bool, for sourceID: String) {
        if enabled {
            serverScanOnLaunchSourceIDs.insert(sourceID)
            serverScanRequestFingerprints.removeValue(forKey: sourceID)
        } else {
            serverScanOnLaunchSourceIDs.remove(sourceID)
            serverScanFollowUpSourceIDs.remove(sourceID)
        }
        persistState()
    }

    /// 来源卡片上要不要给「服务端删掉的歌」这个选项：只有删歌走证词模型的源才会先留着。
    nonisolated func supportsCatalogRemovalModeChoice(_ source: MusicSource) -> Bool {
        source.type.holdsServerDeletionsForConfirmation
    }

    func catalogRemovalMode(for sourceID: String) -> ServerCatalogRemovalMode {
        immediateCatalogRemovalSourceIDs.contains(sourceID) ? .immediate : .confirmFirst
    }

    /// 改成「立即移除」时，如果卡片上正挂着「先保留」的说明，马上扫一次把那些歌清掉，
    /// 不用等用户再手动扫描（#155：用户找不到「确认」的地方）。
    func setCatalogRemovalMode(_ mode: ServerCatalogRemovalMode, for sourceID: String) {
        switch mode {
        case .immediate: immediateCatalogRemovalSourceIDs.insert(sourceID)
        case .confirmFirst: immediateCatalogRemovalSourceIDs.remove(sourceID)
        }
        persistState()
        guard mode == .immediate,
              scanService.scanStates[sourceID]?.reconciliationMessage != nil,
              let source = sourcesStore.source(id: sourceID) else { return }
        _ = scanService.scanSource(
            source,
            mode: .automatic,
            snapshotExecutionContext: .userInitiatedForeground,
            sourceManager: sourceManager,
            library: library,
            sourceStore: sourcesStore,
            scraperService: scraperService
        )
    }

    func setApplicationActive(_ active: Bool) {
        let becameActive = active && !applicationIsActive
        applicationIsActive = active
        guard active else { return }
        if !deferredSourceIDs.isEmpty {
            let sourceIDs = deferredSourceIDs
            deferredSourceIDs.removeAll()
            for sourceID in sourceIDs {
                guard let source = sourcesStore.source(id: sourceID) else { continue }
                Task { @MainActor [weak self] in
                    await self?.checkSource(source, trigger: .retry, retryCount: 0)
                }
            }
        }
        // The launch pass owns the first check; after that every return to the
        // foreground asks again, spaced by the per-source cooldown.
        guard becameActive, didRunColdLaunch else { return }
        checkAllSources(trigger: .foreground)
    }

    func startColdLaunchRefresh() {
        guard !didScheduleColdLaunch else { return }
        didScheduleColdLaunch = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.launchDelay)
            guard !Task.isCancelled, let self else { return }
            self.didRunColdLaunch = true
            for source in self.sourcesStore.sources where self.isCheckable(source) {
                await self.checkSource(source, trigger: .launch, retryCount: 0)
            }
        }
    }

    /// Checks every source with automatic refresh on, now, and waits for the
    /// answers for at most `userRequestWait`. Used by pull to refresh and the
    /// Mac menu command; the outcome is shown as a toast at the app root.
    /// A pull is only offered when something can be checked, so only the menu
    /// command, which is always there, says when nothing can.
    @discardableResult
    func refreshNow(reportsNothingToCheck: Bool = false) async -> ServerCatalogRefreshSummary {
        let sources = sourcesStore.sources.filter { isCheckable($0) }
        guard !sources.isEmpty else {
            if reportsNothingToCheck {
                present(Feedback(
                    message: String(localized: "server_refresh_nothing_to_check"),
                    tone: .info
                ))
            }
            return ServerCatalogRefreshSummary()
        }
        let collector = CheckCollector(expected: sources.count)
        for source in sources {
            Task { @MainActor [weak self] in
                let outcome = await self?.checkSource(
                    source,
                    trigger: .userRequest,
                    retryCount: 0
                ) ?? .notChecked
                collector.record(outcome, for: source.id)
            }
        }
        let timeout = Task { @MainActor in
            try? await Task.sleep(for: Self.userRequestWait)
            collector.finish()
        }
        let outcomes = await collector.wait()
        timeout.cancel()

        var summary = ServerCatalogRefreshSummary()
        for source in sources {
            switch outcomes[source.id] {
            case .refreshing?: summary.refreshingSourceNames.append(source.name)
            case .alreadyScanning?: summary.alreadyScanningCount += 1
            case .upToDate?: summary.upToDateCount += 1
            case .failed?: summary.failedSourceNames.append(source.name)
            case .postponed?, .notChecked?: summary.postponedCount += 1
            case .checking?, nil: summary.stillCheckingCount += 1
            }
        }
        plog("🔄 Server catalogue refresh requested: refreshing \(summary.refreshingSourceNames.count), scanning \(summary.alreadyScanningCount), current \(summary.upToDateCount), failed \(summary.failedSourceNames.count), postponed \(summary.postponedCount), pending \(summary.stillCheckingCount)")
        present(Self.feedback(for: summary))
        return summary
    }

    func sourceScanSucceeded(
        sourceID: String,
        completion: SourceScanLifecycleCompletion
    ) {
        guard completion == .committedSnapshot || completion == .committedNoChanges else { return }
        reportUserRequestedRefresh(sourceID: sourceID)
        guard let pending = pendingMarkers.removeValue(forKey: sourceID) else { return }
        guard let currentSource = sourcesStore.source(id: sourceID) else { return }
        guard Self.identityFingerprint(for: currentSource) == pending.identityFingerprint else {
            scheduleRetry(sourceID: sourceID, retryCount: 0)
            return
        }
        markers[sourceID] = SourceMarker(
            identityFingerprint: pending.identityFingerprint,
            lastAppliedServerScanAt: pending.serverScanAt,
            itemCount: pending.itemCount,
            lastCheckedAt: Date(),
            contentRevision: pending.contentRevision,
            changeWindowStart: pending.changeWindowStart
        )
        retryTasks.removeValue(forKey: sourceID)?.cancel()
        deferredSourceIDs.remove(sourceID)
        persistState()
    }

    func sourceWasDeleted(_ sourceID: String) {
        disabledSourceIDs.remove(sourceID)
        optedInSourceIDs.remove(sourceID)
        fileRefreshIntervalHours.removeValue(forKey: sourceID)
        serverScanOnLaunchSourceIDs.remove(sourceID)
        immediateCatalogRemovalSourceIDs.remove(sourceID)
        serverScanRequestFingerprints.removeValue(forKey: sourceID)
        serverScanRequestInFlightSourceIDs.remove(sourceID)
        serverScanFollowUpSourceIDs.remove(sourceID)
        markers.removeValue(forKey: sourceID)
        pendingMarkers.removeValue(forKey: sourceID)
        deferredSourceIDs.remove(sourceID)
        lastProbeStartedAt.removeValue(forKey: sourceID)
        lastFileRefreshAttemptAt.removeValue(forKey: sourceID)
        userRequestedRefreshes.removeValue(forKey: sourceID)
        retryTasks.removeValue(forKey: sourceID)?.cancel()
        persistState()
    }

    private func isCheckable(_ source: MusicSource) -> Bool {
        supportsAutomaticRefresh(source)
            && source.isEnabled
            && !source.isDeleted
            && !sourceManager.isSourceManuallyOffline(source)
            && isEnabled(for: source.id)
    }

    private func checkAllSources(trigger: ServerCatalogRefreshTrigger) {
        let sources = sourcesStore.sources.filter { isCheckable($0) }
        guard !sources.isEmpty else { return }
        Task { @MainActor [weak self] in
            for source in sources {
                guard let self else { return }
                await self.checkSource(source, trigger: trigger, retryCount: 0)
            }
        }
    }

    @discardableResult
    private func checkSource(
        _ capturedSource: MusicSource,
        trigger: ServerCatalogRefreshTrigger,
        retryCount: Int
    ) async -> CheckOutcome {
        guard applicationIsActive,
              let source = sourcesStore.source(id: capturedSource.id),
              isCheckable(source) else {
            if !applicationIsActive {
                deferredSourceIDs.insert(capturedSource.id)
                return .postponed
            }
            return .notChecked
        }
        if scanService.scanStates[source.id]?.isScanning == true {
            // A scan already running will read whatever changed. The marker it
            // may commit is whatever an earlier check left pending.
            return .alreadyScanning
        }
        guard checkInFlightSourceIDs.insert(source.id).inserted else {
            return .checking
        }
        defer { checkInFlightSourceIDs.remove(source.id) }

        if !ServerCatalogAutoRefreshPolicy.supportsStatusProbe(source.type) {
            return refreshFileSource(source, trigger: trigger, retryCount: retryCount)
        }

        let identityFingerprint = Self.identityFingerprint(for: source)
        let identityChanged = markers[source.id].map {
            $0.identityFingerprint != identityFingerprint
        } ?? false
        let existingMarker = markers[source.id].flatMap {
            $0.identityFingerprint == identityFingerprint ? $0 : nil
        }
        let hasPendingLaunchScanRequest = isServerScanOnLaunchEnabled(for: source.id)
            && ServerCatalogAutoRefreshPolicy.supportsServerScanRequest(source.type)
            && serverScanRequestFingerprints[source.id] != identityFingerprint
        if !hasPendingLaunchScanRequest, !serverScanFollowUpSourceIDs.contains(source.id) {
            let remainingDelay = ServerCatalogAutoRefreshPolicy.remainingCheckDelay(
                trigger: trigger,
                lastScannedAt: source.lastScannedAt,
                lastCheckedAt: existingMarker?.lastCheckedAt,
                lastAttemptAt: lastProbeStartedAt[source.id],
                interval: refreshInterval(for: source.id)
            )
            if remainingDelay > 0 {
                if trigger == .retry {
                    scheduleRetry(
                        sourceID: source.id,
                        retryCount: retryCount,
                        minimumDelay: Int(ceil(remainingDelay))
                    )
                }
                return .postponed
            }
        }
        guard workEligibility(for: trigger) == .allowed else {
            scheduleRetry(sourceID: source.id, retryCount: retryCount)
            return .postponed
        }
        lastProbeStartedAt[source.id] = Date()
        persistState()

        do {
            let status = try await sourceManager.serverCatalogScanStatus(
                for: source,
                changedSince: existingMarker?.changeWindowStart
            )
            let checkedAt = Date()
            guard applicationIsActive else {
                deferredSourceIDs.insert(source.id)
                return .postponed
            }
            guard let currentSource = sourcesStore.source(id: source.id),
                  isCheckable(currentSource) else { return .notChecked }
            guard Self.identityFingerprint(for: currentSource) == identityFingerprint else {
                scheduleRetry(sourceID: source.id, retryCount: retryCount)
                return .postponed
            }
            guard workEligibility(for: trigger) == .allowed else {
                scheduleRetry(sourceID: source.id, retryCount: retryCount)
                return .postponed
            }
            if isServerScanOnLaunchEnabled(for: source.id),
               ServerCatalogAutoRefreshPolicy.supportsServerScanRequest(source.type),
               serverScanRequestFingerprints[source.id] != identityFingerprint {
                guard !serverScanRequestInFlightSourceIDs.contains(source.id) else {
                    scheduleRetry(sourceID: source.id, retryCount: retryCount)
                    return .postponed
                }
                if status.isScanning {
                    // Scan status does not reveal whether the running job is a
                    // full scan. Wait for it to settle, then issue this launch's
                    // explicit fullScan request.
                    scheduleRetry(
                        sourceID: source.id,
                        retryCount: 0,
                        minimumDelay: 5 * 60
                    )
                    return .postponed
                } else {
                    // Claim before suspension: MainActor methods are reentrant,
                    // and foreground/resource callbacks may otherwise send the
                    // same server mutation twice while this request is in flight.
                    serverScanRequestFingerprints[source.id] = identityFingerprint
                    serverScanRequestInFlightSourceIDs.insert(source.id)
                    serverScanFollowUpSourceIDs.insert(source.id)
                    let result: ServerCatalogScanRequestResult?
                    do {
                        result = try await sourceManager.requestServerCatalogScan(
                            for: currentSource
                        )
                    } catch {
                        // The request may have reached the server even when its
                        // response was lost. Re-read scan status before any
                        // catalogue transfer instead of consuming a stale,
                        // pre-mutation snapshot.
                        serverScanRequestInFlightSourceIDs.remove(source.id)
                        if let sourceError = error as? SourceError,
                           case .authenticationFailed = sourceError {
                            // Authentication failures are known not to have
                            // started the scan, so a later credential recovery
                            // may safely retry during this launch.
                            serverScanRequestFingerprints.removeValue(forKey: source.id)
                            serverScanFollowUpSourceIDs.remove(source.id)
                            SourceAuthAlert.report(
                                sourceID: source.id,
                                message: error.localizedDescription
                            )
                            scheduleRetry(
                                sourceID: source.id,
                                retryCount: retryCount,
                                minimumDelay: 15 * 60
                            )
                            return .failed
                        }
                        // A transport failure after sending startScan is
                        // ambiguous. Keep the per-launch claim so a lost
                        // response cannot trigger another full scan as soon as
                        // the first one finishes. The read-only status retry
                        // below will still refresh the local catalogue when a
                        // server scan was actually accepted.
                        plog("⚠️ Navidrome startScan unavailable for \(source.name): \(error.localizedDescription)")
                        scheduleRetry(
                            sourceID: source.id,
                            retryCount: retryCount,
                            minimumDelay: 60
                        )
                        return .postponed
                    }
                    serverScanRequestInFlightSourceIDs.remove(source.id)
                    guard applicationIsActive else {
                        deferredSourceIDs.insert(source.id)
                        return .postponed
                    }
                    guard let latestSource = sourcesStore.source(id: source.id),
                          isCheckable(latestSource) else {
                        return .notChecked
                    }
                    guard Self.identityFingerprint(for: latestSource) == identityFingerprint else {
                        serverScanRequestFingerprints.removeValue(forKey: source.id)
                        scheduleRetry(sourceID: source.id, retryCount: 0)
                        return .postponed
                    }
                    guard workEligibility(for: trigger) == .allowed else {
                        scheduleRetry(sourceID: source.id, retryCount: retryCount)
                        return .postponed
                    }
                    if case .accepted? = result {
                        scheduleRetry(
                            sourceID: source.id,
                            retryCount: 0,
                            minimumDelay: 60
                        )
                        return .postponed
                    }
                    // nil / unsupported / permissionDenied all fall through to
                    // the read-only status path below.
                    serverScanFollowUpSourceIDs.remove(source.id)
                }
            }
            let lastAppliedContentRevision = existingMarker?.contentRevision
                ?? scanService.committedCatalogRevision(for: source.id)
            let decision = ServerCatalogRefreshPolicy.decision(
                serverIsScanning: status.isScanning,
                lastAppliedServerScanAt: existingMarker?.lastAppliedServerScanAt,
                lastAppliedItemCount: existingMarker?.itemCount,
                serverLastScanAt: status.lastCompletedScanAt,
                serverItemCount: status.itemCount,
                localLastScannedAt: currentSource.lastScannedAt,
                localSongCount: currentSource.songCount,
                lastAppliedContentRevision: lastAppliedContentRevision,
                serverContentRevision: status.contentRevision,
                serverChangedItemCount: status.changedItemCount
            )
            guard decision != .deferWhileScanning else {
                scheduleRetry(
                    sourceID: source.id,
                    retryCount: 0,
                    minimumDelay: 5 * 60
                )
                return .postponed
            }
            serverScanFollowUpSourceIDs.remove(source.id)
            let changeWindowStart = ServerCatalogChangeWindowPolicy.nextWindowStart(
                serverObservedAt: status.serverObservedAt,
                deviceCheckedAt: checkedAt
            )

            let needsRefresh = identityChanged || decision == .refresh
            guard needsRefresh else {
                markers[source.id] = SourceMarker(
                    identityFingerprint: identityFingerprint,
                    lastAppliedServerScanAt: status.lastCompletedScanAt,
                    itemCount: status.itemCount,
                    lastCheckedAt: checkedAt,
                    contentRevision: status.contentRevision,
                    changeWindowStart: changeWindowStart
                )
                retryTasks.removeValue(forKey: source.id)?.cancel()
                deferredSourceIDs.remove(source.id)
                persistState()
                return .upToDate
            }

            plog("🔄 \(source.name): server catalogue changed (\(trigger.rawValue)); refreshing")
            pendingMarkers[source.id] = PendingMarker(
                identityFingerprint: identityFingerprint,
                serverScanAt: status.lastCompletedScanAt,
                itemCount: status.itemCount,
                contentRevision: status.contentRevision,
                changeWindowStart: changeWindowStart
            )
            if trigger.isUserInitiated {
                userRequestedRefreshes[source.id] = UserRequestedRefresh(
                    identityFingerprint: identityFingerprint,
                    songCountBefore: currentSource.songCount,
                    requestedAt: checkedAt
                )
            }
            let didStart = scanService.scanSource(
                currentSource,
                mode: .automatic,
                // A refresh the person asked for may run while music plays;
                // an automatic one waits for the resource gate like any other
                // background catalogue work.
                snapshotExecutionContext: trigger.isUserInitiated
                    ? .userInitiatedForeground
                    : .foregroundResume,
                sourceManager: sourceManager,
                library: library,
                sourceStore: sourcesStore,
                scraperService: scraperService,
                automaticRefreshIsAllowed: trigger.isUserInitiated ? nil
                    : automaticRefreshEligibility(for: source.id, checksInterval: false)
            )
            if didStart {
                // A catalogue transfer can fail after the read-only status
                // check. Keep one bounded follow-up pending until the scan's
                // successful lifecycle callback commits this marker.
                scheduleRetry(
                    sourceID: source.id,
                    retryCount: retryCount,
                    minimumDelay: 300
                )
                return .refreshing
            } else {
                // A user-initiated scan may already own this source. Its
                // successful lifecycle is equally authoritative for the
                // status marker, so keep the pending marker and only retain a
                // bounded follow-up in case that scan fails.
                scheduleRetry(sourceID: source.id, retryCount: retryCount)
                return scanService.scanStates[source.id]?.isScanning == true
                    ? .alreadyScanning
                    : .postponed
            }
        } catch {
            // 密码错、要验证码、账号被停这类都得用户去重新登录, 每分钟再试只会
            // 刷一屏同样的错误; 报一次, 一刻钟后再看。
            if Self.requiresReauthentication(error) {
                SourceAuthAlert.report(
                    sourceID: source.id,
                    message: error.localizedDescription
                )
                scheduleRetry(
                    sourceID: source.id,
                    retryCount: retryCount,
                    minimumDelay: 15 * 60
                )
                return .failed
            }
            plog("⚠️ Server catalogue check failed for \(source.name): \(error.localizedDescription)")
            scheduleRetry(sourceID: source.id, retryCount: retryCount)
            return .failed
        }
    }

    private func refreshFileSource(
        _ source: MusicSource,
        trigger: ServerCatalogRefreshTrigger,
        retryCount: Int
    ) -> CheckOutcome {
        guard source.lastScannedAt != nil else { return .notChecked }
        if !trigger.isUserInitiated,
           !SourceAutomaticRefreshPolicy.shouldRefreshFiles(
               lastScannedAt: source.lastScannedAt,
               lastAttemptAt: lastFileRefreshAttemptAt[source.id],
               interval: refreshInterval(for: source.id)
           ) {
            return .upToDate
        }
        guard workEligibility(for: trigger, requiresNetwork: source.type != .local) == .allowed else {
            scheduleRetry(sourceID: source.id, retryCount: retryCount)
            return .postponed
        }
        let didStart = scanService.scanSource(
            source,
            mode: .automatic,
            snapshotExecutionContext: trigger.isUserInitiated ? .userInitiatedForeground : .foregroundResume,
            sourceManager: sourceManager,
            library: library,
            sourceStore: sourcesStore,
            scraperService: scraperService,
            automaticRefreshIsAllowed: trigger.isUserInitiated ? nil
                : automaticRefreshEligibility(for: source.id, checksInterval: true)
        )
        guard didStart else { return .notChecked }
        if trigger.isUserInitiated {
            lastFileRefreshAttemptAt[source.id] = Date()
            persistState()
            userRequestedRefreshes[source.id] = UserRequestedRefresh(
                identityFingerprint: Self.identityFingerprint(for: source),
                songCountBefore: source.songCount,
                requestedAt: Date()
            )
        }
        return .refreshing
    }

    private func automaticRefreshEligibility(for sourceID: String, checksInterval: Bool) -> () -> Bool {
        { [weak self] in
            guard let self, let source = self.sourcesStore.source(id: sourceID), self.isCheckable(source) else {
                return false
            }
            if checksInterval, !SourceAutomaticRefreshPolicy.shouldRefreshFiles(
                lastScannedAt: source.lastScannedAt,
                lastAttemptAt: self.lastFileRefreshAttemptAt[sourceID],
                interval: self.refreshInterval(for: sourceID)
            ) { return false }
            guard self.workEligibility(for: .retry, requiresNetwork: source.type != .local) == .allowed else {
                self.scheduleRetry(sourceID: sourceID, retryCount: 0)
                return false
            }
            return true
        }
    }

    /// 只有用户重新登录才能解决的失败: `SourceError.authenticationFailed`, 以及各家
    /// 服务端自己的认证类错误(群晖的两步验证、密码过期、账号停用等)。
    static func requiresReauthentication(_ error: Error) -> Bool {
        if let sourceError = error as? SourceError, case .authenticationFailed = sourceError { return true }
        return AutomaticOfflineFailureClassifier.classify(error) == .authentication
    }

    func automaticWorkIsAllowed(
        requiresNetwork: Bool = true,
        continuingScanInBackground: Bool = false,
        allowsSteadyPlayback: Bool = false
    ) -> Bool {
        workEligibility(
            for: .retry, requiresNetwork: requiresNetwork,
            continuingScanInBackground: continuingScanInBackground, allowsSteadyPlayback: allowsSteadyPlayback
        ) == .allowed
    }

    private func workEligibility(
        for trigger: ServerCatalogRefreshTrigger,
        requiresNetwork: Bool = true,
        continuingScanInBackground: Bool = false,
        allowsSteadyPlayback: Bool = false
    ) -> ServerCatalogRefreshEligibility {
        let network = NetworkMonitor.shared
        return ServerCatalogRefreshWorkPolicy.eligibility(
            trigger: trigger,
            applicationIsActive: applicationIsActive,
            hasDeterminedNetwork: network.hasDeterminedPath,
            isReachable: network.isReachable,
            isOnUnmeteredNetwork: network.isOnUnmeteredNetwork,
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
            hasSeriousThermalPressure: Self.hasSeriousThermalPressure,
            availableDiskBytes: Self.availableDiskBytes(),
            isPlaybackBusy: player.isLoading || (player.isPlaybackActive && !allowsSteadyPlayback),
            requiresNetwork: requiresNetwork,
            continuingScanInBackground: continuingScanInBackground
        )
    }

    private static var hasSeriousThermalPressure: Bool {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal, .fair:
            false
        case .serious, .critical:
            true
        @unknown default:
            true
        }
    }

    private func scheduleRetry(
        sourceID: String,
        retryCount: Int,
        minimumDelay: Int = 0
    ) {
        guard isEnabled(for: sourceID) else { return }
        deferredSourceIDs.insert(sourceID)
        retryTasks.removeValue(forKey: sourceID)?.cancel()
        let boundedRetryCount = min(retryCount, Self.maximumRetryCount)
        let exponent = min(boundedRetryCount, 3)
        let backoff = retryCount >= Self.maximumRetryCount
            ? 300
            : min(30 * (1 << exponent), 300)
        let intervalDelay: TimeInterval
        if let source = sourcesStore.source(id: sourceID), source.type.isServerLibrary,
           !(isServerScanOnLaunchEnabled(for: sourceID)
                && serverScanRequestFingerprints[sourceID] != Self.identityFingerprint(for: source)),
           !serverScanFollowUpSourceIDs.contains(sourceID) {
            intervalDelay = ServerCatalogAutoRefreshPolicy.remainingCheckDelay(
                trigger: .retry,
                lastScannedAt: source.lastScannedAt,
                lastCheckedAt: markers[sourceID]?.lastCheckedAt,
                lastAttemptAt: lastProbeStartedAt[sourceID],
                interval: refreshInterval(for: sourceID)
            )
        } else {
            intervalDelay = 0
        }
        let seconds = max(minimumDelay, backoff, Int(ceil(intervalDelay)))
        retryTasks[sourceID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self,
                  let source = self.sourcesStore.source(id: sourceID) else { return }
            self.deferredSourceIDs.remove(sourceID)
            await self.checkSource(
                source,
                trigger: .retry,
                retryCount: min(retryCount + 1, Self.maximumRetryCount)
            )
        }
    }

    // MARK: - Feedback

    private func reportUserRequestedRefresh(sourceID: String) {
        // A request whose scan failed is not reported by some later, unrelated
        // scan of the same source.
        guard let request = userRequestedRefreshes.removeValue(forKey: sourceID),
              Date().timeIntervalSince(request.requestedAt) < Self.userRequestReportWindow,
              let source = sourcesStore.source(id: sourceID),
              Self.identityFingerprint(for: source) == request.identityFingerprint else { return }
        let delta = source.songCount - request.songCountBefore
        let message: String
        if delta > 0 {
            message = String(
                format: String(localized: "server_refresh_done_added_format"),
                source.name,
                delta
            )
        } else if delta < 0 {
            message = String(
                format: String(localized: "server_refresh_done_removed_format"),
                source.name,
                -delta
            )
        } else {
            message = String(
                format: String(localized: "server_refresh_done_synced_format"),
                source.name
            )
        }
        present(Feedback(message: message, tone: .success))
    }

    private static func feedback(for summary: ServerCatalogRefreshSummary) -> Feedback? {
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

    private func present(_ newFeedback: Feedback?) {
        guard let newFeedback else { return }
        feedback = newFeedback
        feedbackDismissTask?.cancel()
        let id = newFeedback.id
        feedbackDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.feedbackDuration)
            guard !Task.isCancelled, let self, self.feedback?.id == id else { return }
            self.feedback = nil
        }
    }

    // MARK: - Persistence

    private func persistState() {
        let state = PersistedState(
            disabledSourceIDs: disabledSourceIDs,
            optedInSourceIDs: optedInSourceIDs,
            lastFileRefreshAttemptAt: lastFileRefreshAttemptAt,
            fileRefreshIntervalHours: fileRefreshIntervalHours,
            lastProbeStartedAt: lastProbeStartedAt,
            serverScanOnLaunchSourceIDs: serverScanOnLaunchSourceIDs,
            markers: markers,
            immediateCatalogRemovalSourceIDs: immediateCatalogRemovalSourceIDs
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(state) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    private static func loadState(from defaults: UserDefaults) -> PersistedState {
        guard let data = defaults.data(forKey: defaultsKey) else {
            return PersistedState()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(PersistedState.self, from: data)) ?? PersistedState()
    }

    /// Includes the connector's catalogue field revision, so a source last
    /// checked before its connector kept a new field reads as changed once.
    private static func identityFingerprint(for source: MusicSource) -> String {
        let fingerprint = MusicSourceSecurityRevision.scopedFingerprint(for: source)
        let fieldRevision = ServerCatalogAutoRefreshPolicy.catalogFieldRevision(for: source.type)
        return fieldRevision > 0 ? "\(fingerprint)|fields\(fieldRevision)" : fingerprint
    }

    private static func availableDiskBytes() -> Int64 {
        let path = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory).path
        guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: path),
              let value = attributes[.systemFreeSize] as? NSNumber else { return 0 }
        return value.int64Value
    }
}

/// Gathers the answers of a pull to refresh's parallel checks, and lets the
/// caller stop waiting at a deadline while the checks themselves carry on.
@MainActor
private final class CheckCollector {
    private let expected: Int
    private var outcomes: [String: ServerCatalogAutoRefreshCoordinator.CheckOutcome] = [:]
    private var isFinished = false
    private var continuation: CheckedContinuation<
        [String: ServerCatalogAutoRefreshCoordinator.CheckOutcome],
        Never
    >?

    init(expected: Int) {
        self.expected = expected
    }

    func record(
        _ outcome: ServerCatalogAutoRefreshCoordinator.CheckOutcome,
        for sourceID: String
    ) {
        guard !isFinished else { return }
        outcomes[sourceID] = outcome
        if outcomes.count >= expected { finish() }
    }

    func finish() {
        guard !isFinished else { return }
        isFinished = true
        continuation?.resume(returning: outcomes)
        continuation = nil
    }

    func wait() async -> [String: ServerCatalogAutoRefreshCoordinator.CheckOutcome] {
        if isFinished { return outcomes }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }
}

private struct SiriCatalogBookInputs: Equatable {
    let libraryRevision: UInt64
    let storeRevision: Int
}

@MainActor
final class AppServices {
    static let shared = AppServices()

    let sourcesStore: SourcesStore
    let radioStationsStore: RadioStationsStore
    let sourceManager: SourceManager
    let playerService: AudioPlayerService
    let scraperSettingsStore: ScraperSettingsStore
    let scraperService: MusicScraperService
    private var wordLyricsDiscovery: PlaybackWordLyricsDiscovery?
    let musicLibrary: MusicLibrary
    let playbackSettingsStore: PlaybackSettingsStore
    let cloudSync: CloudKitSyncService
    let themeService: ThemeService
    let scanService: ScanService
    let serverCatalogAutoRefresh: ServerCatalogAutoRefreshCoordinator
    let plexServerLinks: PlexServerLinkRefresher
    let serverMirrorRefresh: ServerMirrorRefreshCoordinator
    let tingReaderProgressSync: TingReaderProgressSyncCoordinator
    let alwaysDownload: AlwaysDownloadCoordinator
    #if os(iOS) || os(macOS)
    let localReferenceRefresh: LocalReferenceRefreshService
    let audioCacheSync: AudioCacheSyncService
    #endif
    let metadataBackfill: MetadataBackfillService
    /// 同账号别的 iPhone / iPad / Mac 读好的标签,扫描与补读拿来省掉重复读文件。
    let peerScanSeeds: PeerScanSeedCoordinator
    let lyricsTextBackfill: LyricsTextBackfillService
    let similarTracks: SimilarTracksService
    let updateChecker: AppUpdateChecker
    let coverTintProvider: CoverTintProvider
    let spotlightIndex: SpotlightIndexService
    let appleMusic: AppleMusicService
    let appleMusicLibrary: AppleMusicLibraryService
    let dlnaRenderer: DLNARendererService
    let visualizer: AudioVisualizerService
    let crashDiagnostics: CrashDiagnosticsService
    let duplicateCleanup: DuplicateCleanupService
    let batchRemoval: SongBatchRemovalService
    let serverFavoriteSync: ServerFavoriteSyncService
    /// 专辑 / 艺人的「喜欢」与服务端收藏对账。
    let serverCollectionFavoriteSync: ServerCollectionFavoriteSyncService
    let serverBookFavoriteSync: ServerBookFavoriteSyncService
    let serverRatingSync: ServerRatingSyncService
    /// 评分、评论与红心写进专辑文件夹的 album.nfo,扫描后从那里读回。
    let folderMarks: LibraryFolderMarksService
    let serverListeningStats: ServerListeningStatsService
    let musicIntelligence: MusicIntelligenceService

    private var sourceLifecycleObserverTokens: [NSObjectProtocol] = []
    /// 上一次交给分书的网盘扫描根名字(见 `republishSpokenWordScanRootsIfChanged`)。
    private var publishedSpokenWordScanRootNames: [String: [String: String]]?
    private var appearanceColorSyncObserver: NSObjectProtocol?
    private var appearanceColorSyncPending = false
    private var siriRadioCatalogSignature: [String]?
    /// 正在后台交给曲库的停用集合(见 `reconcileDisabledSourceIDs`)。落地之前曲库的
    /// `disabledSourceIDs` 还是旧值,按它比会把同一次停用再处理一遍。
    private var pendingDisabledSourceIDs: Set<String>?
    /// 交给 Siri 的书单(按「接着听」排好的前 50 本)和分它时的输入:曲库里有声内容与
    /// 有声内容那份账都没变就沿用,不再整库分组。
    private var siriCatalogBooks: (inputs: SiriCatalogBookInputs, books: [SpokenWordBook])?
    /// 歌曲模型在内存里时算出的 Siri 播客清单(前 50 档)和本机播客节目数:这两样读的是整库数组与分节目的表,
    /// 模型不在内存里时沿用,不拿空数组重算。
    private var siriCatalogPodcastShowsWhileLoaded: [SiriPodcastShow]?
    private var siriLibraryPodcastShowCountWhileLoaded: Int?
    private var siriCatalogRefreshTask: Task<Void, Never>?
    private var siriCatalogRefreshSchedule = SiriCatalogRefreshSchedule()
    #if os(iOS)
    private let siriSongSuggestions = SiriSongSuggestionCache()
    private(set) var siriShortcutSongs: [Song] = []
    #endif
    private var listeningWidgetPublisher: ListeningWidgetPublisher?
    /// Feeds the "continue listening" widget.
    private var spokenWordWidgetPublisher: SpokenWordWidgetPublisher?
    /// Stage 2: 把离线准备结果送进主线程发布的那一步。生产环境不取消它 ——
    /// 库不发布就永远停在 `.preparing`; 句柄保留下来只为让测试可以 await。
    private var startupPublication: Task<Void, Never>?
    #if os(iOS)
    private var firstWindowHomeModel: HomeView.Model?

    func takeInitialHomeModel() -> HomeView.Model {
        defer { firstWindowHomeModel = nil }
        return firstWindowHomeModel ?? HomeView.Model()
    }
    #endif
    private struct SourceCleanupRequest {
        var purgePersistentCaches = false
        var removeImportedFiles = false
        var uploadSourcesSnapshot = false
    }
    private var pendingSourceCleanup: [String: SourceCleanupRequest] = [:]
    private var sourceCleanupTask: Task<Void, Never>?
    private var pendingSourceCloudCleanups: [String: SourceCloudCleanupIntent] = [:]
    private var sourceCloudCleanupPropagationTask: Task<Void, Never>?
    private var sourceCloudCleanupFailureStreak = 0
    private var didCompleteDeferredStartup = false
    private var didFinishDeferredStartup = false
    private var sourceCountReconciliationTask: Task<Void, Never>?

    struct StartupLibraryReconciliation: Sendable, Equatable {
        let sourceSongCounts: [String: Int]
        let staleSourceIDsWithSongs: Set<String>
    }

    private var sourceCloudCleanupJournalURL: URL {
        #if os(tvOS)
        let base = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        #else
        let base = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
        #endif
        return base
            .appendingPathComponent("Primuse", isDirectory: true)
            .appendingPathComponent("pending-source-cloud-cleanups.json")
    }

    private init() {
        let startupStartedAt = ProcessInfo.processInfo.systemUptime
        // Class is @MainActor so this initializer is too — but the static
        // `shared` instantiation is lazy-on-first-access. If anything
        // ever touches `AppServices.shared` from a non-main thread, Swift
        // will hop here implicitly and we'd silently break invariants in
        // the services we own. Crash loudly instead.
        dispatchPrecondition(condition: .onQueue(.main))
        FullscreenPlayerEffectSync.shared.install()

        let store = SourcesStore()
        let radioStore = RadioStationsStore()
        let sourcesFinishedAt = ProcessInfo.processInfo.systemUptime
        if CloudSyncChannel.usesSynchronizableKeychain() {
            #if os(macOS)
            MacCredentialKeychain.$modernMigration.withValue(true) {
                KeychainService.migrateLegacyEntriesToICloud()
                CloudTokenManager.migrateLegacyEntriesToICloud()
            }
            #else
            KeychainService.migrateLegacyEntriesToICloud()
            CloudTokenManager.migrateLegacyEntriesToICloud()
            #endif
        }
        let keychainFinishedAt = ProcessInfo.processInfo.systemUptime
        let initiallyDisabledSourceIDs = Set(
            store.sources.filter { !$0.isEnabled }.map(\.id)
        )
        SpokenWordStore.shared.updateFolderTagSources(store.allSources)
        let initialClassification = SpokenWordStore.shared.classificationSnapshot
        // `sourceIdentityResolver` 直到库构造之后才安装, 但快照装载期间的
        // 墓碑比较已经需要账号身份键。SourcesStore 先于库解码完成, 所以直接
        // 把 sourceID → cloudAccountID 的映射作为装载输入传进去。
        let sourceIdentityPrefixes = store.allSources.reduce(into: [String: String]()) { result, source in
            if let accountID = source.cloudAccountID { result[source.id] = accountID }
        }
        // 整库准备在主线程外运行。iOS 前台的大库先让首页读取少量可见行，
        // 小库和后台启动则直接与服务初始化并行。
        #if DEBUG
        let usesSynchronousLibraryStartup =
            ProcessInfo.processInfo.environment["PRIMUSE_SYNC_LIBRARY_STARTUP"] == "1"
        #else
        let usesSynchronousLibraryStartup = false
        #endif
        let preparation: Task<MusicLibrary.PreparedStartup, Never>?
        let library: MusicLibrary
        #if os(iOS)
        let presentationFirst = !usesSynchronousLibraryStartup
            && UIApplication.shared.applicationState != .background && MusicLibrary.hasLargeStartupStore()
        #else
        let presentationFirst = false
        #endif
        if usesSynchronousLibraryStartup {
            preparation = nil
            library = MusicLibrary(
                disabledSourceIDs: initiallyDisabledSourceIDs,
                sourceIdentityPrefixes: sourceIdentityPrefixes
            )
        } else {
            library = MusicLibrary.makePreparing(disabledSourceIDs: initiallyDisabledSourceIDs)
            // 歌曲模型不常驻的开关在发布之前装上:不装歌曲模型的启动(P3 6e)从准备这一步就分路。
            let residency = MusicLibrary.SongModelResidencySettings.current()
            library.applySongModelResidencySettings(residency)
            // 曲库目录不等发布:现在就打开、按旧库的变更流水追上。列表读者与整库的活照旧等发布。
            library.startCatalogBeforePublish(spokenWordClassification: initialClassification)
            let presentation = presentationFirst ? library.deferStartupReadUntilPresentation() : nil
            preparation = Task.detached(priority: .userInitiated) {
                if let presentation {
                    var signal = presentation.makeAsyncIterator()
                    _ = await signal.next()
                }
                return await MusicLibrary.prepareStartup(
                    disabledSourceIDs: initiallyDisabledSourceIDs,
                    sourceIdentityPrefixes: sourceIdentityPrefixes,
                    spokenWordClassification: initialClassification,
                    withoutTheSongModel: residency.launchesUnloaded
                )
            }
        }
        // 异步路径下这一项只测 `makePreparing` (不读盘), 同步路径下含义不变。
        let libraryFinishedAt = ProcessInfo.processInfo.systemUptime
        let manager = SourceManager(sourcesProvider: {
            await MainActor.run { store.sources }
        }, songsProvider: {
            library.songs
        })
        // 目录可读时,按源、按路径的查询改读曲库目录(P2d);不可读时照旧用上面的整库数组。
        manager.catalogReaderProvider = { [weak library] in
            guard let host = library?.catalogHost, host.revisions.isReadable else { return nil }
            return host.reader
        }
        manager.librarySongsAreLoaded = { [weak library] in library?.isReady ?? false }
        // 离线表(`songOffline`)跟着目录:变得可读、整份重建(导入会清空它)时对一次账,歌刚进目录时补写。
        library.catalogHost?.revisions.addListener { [weak manager] change in
            guard let manager else { return false }
            manager.offlineCatalogDidChange(invalidatesEverything: change.invalidatesEverything)
            return true
        }
        let scraperSettings = ScraperSettingsStore()
        // 歌词 API 服务器的地址列表经 iCloud 键值同步；CloudKVSSync 只给已登记的键
        // 应用外部变更，所以启动时就把 store 建出来完成登记，别等用户打开设置页。
        _ = LyricsAPIServerStore.shared
        _ = CommentAPIServerStore.shared
        let scanService = ScanService(defersSyncStateLoading: true)
        manager.prepareFileRenameHandler = { [weak scanService] sourceID in
            guard let scanService else { throw CancellationError() }
            try await scanService.prepareForFileRename(sourceID: sourceID)
        }
        manager.metadataFileReplacementHandler = { [weak scanService, weak library] original, updated, keys in
            guard let scanService, let library else { throw CancellationError() }
            try await scanService.recordMetadataFileReplacement(original: original, updated: updated, in: library, providerKeys: keys)
        }
        let scraper = MusicScraperService(
            sourceManager: manager,
            sourceFileName: { [weak scanService] song in scanService?.sourceFileName(for: song) }
        )
        let playbackSettings = PlaybackSettingsStore()
        manager.setAutomaticAudioCachingEnabled(playbackSettings.audioCacheEnabled)
        playbackSettings.audioCacheEnabledDidChange = { [weak manager] enabled in
            manager?.setAutomaticAudioCachingEnabled(enabled)
        }
        let player = AudioPlayerService(sourceManager: manager, library: library, playbackSettings: playbackSettings)
        manager.prepareFileRenamePlayback = { [weak player] song in
            guard let player else { throw CancellationError() }
            return try player.prepareForSourceFileRename(song)
        }
        manager.syncOfflineModeSources(store.sources)
        manager.onPlaybackSourceAvailabilityChange = { [weak player] in
            player?.playbackSourceAvailabilityDidChange()
        }
        manager.startMonitoringPlaybackSourceAvailability()
        // 伴唱(#377)跟着播放走,不跟着哪个界面:上次开着,启动后就接着开。
        KaraokeSingAlong.shared.attach(player)
        let favoriteSync = ServerFavoriteSyncService(
            sourceManager: manager,
            sourcesStore: store,
            library: library,
            player: player
        )
        let ratingSync = ServerRatingSyncService(sourceManager: manager, sourcesStore: store, library: library)
        let folderMarks = LibraryFolderMarksService(library: library, sourceManager: manager, sourcesStore: store)
        let collectionFavoriteSync = ServerCollectionFavoriteSyncService(
            sourcesProvider: { [weak store] in store?.sources ?? [] },
            connectorProvider: { [weak manager] source in manager?.serverCollectionFavoriteConnector(for: source) },
            songProvider: { [weak library] entry, sourceID in
                guard let library else { return nil }
                return ServerCollectionFavoriteSyncService.librarySong(
                    for: entry,
                    sourceID: sourceID,
                    library: library,
                    favorites: .shared
                )
            },
            // 按名字找专辑 / 艺人读的是整库的专辑、艺人表:歌曲模型在内存里才答得出。不在时问曲库目录(DL3)。
            libraryCanAnswer: { [weak library] in library?.isReady ?? false },
            catalogSongProvider: ServerCollectionFavoriteSyncService.catalogSongProvider(library: library)
        )
        let bookFavoriteSync = ServerBookFavoriteSyncService(
            sourcesProvider: { [weak store] in store?.sources ?? [] },
            connectorProvider: { [weak manager] source in manager?.serverBookFavoriteConnector(for: source) },
            library: library
        )
        let sync = CloudKitSyncService(
            library: library,
            sourcesStore: store,
            radioStationsStore: radioStore,
            scraperConfigStore: .shared,
            scraperSettingsStore: scraperSettings
        )
        let coreServicesFinishedAt = ProcessInfo.processInfo.systemUptime

        self.sourcesStore = store
        self.radioStationsStore = radioStore
        self.sourceManager = manager
        self.playerService = player
        self.scraperSettingsStore = scraperSettings
        self.scraperService = scraper
        self.musicLibrary = library
        self.playbackSettingsStore = playbackSettings
        self.cloudSync = sync
        self.serverFavoriteSync = favoriteSync
        self.serverCollectionFavoriteSync = collectionFavoriteSync
        self.serverBookFavoriteSync = bookFavoriteSync
        self.serverRatingSync = ratingSync
        self.folderMarks = folderMarks
        self.serverListeningStats = ServerListeningStatsService(sourceManager: manager)
        let theme = ThemeService()
        ListeningSpaceTintSettings.shared.themeService = theme
        ListeningSpaceTintSettings.shared.currentSpace = { [weak player] in player?.currentListeningSpace }
        // 启动时同时恢复固定回退色、主题色来源与封面氛围偏好。
        #if os(iOS)
        theme.setBaseAccent(ThemeColorSettings.shared.baseAccent)
        theme.setColorMode(ThemeColorSettings.shared.mode, animated: false)
        theme.setCoverDrivenAmbient(ThemeColorSettings.shared.coverDrivenAmbient, animated: false)
        #else
        theme.setBaseAccent(MacUIPreferences.shared.fixedBrandColor)
        theme.setColorMode(MacUIPreferences.shared.themeColorMode, animated: false)
        theme.setCoverDrivenAmbient(MacUIPreferences.shared.coverDrivenAmbient, animated: false)
        #endif
        // 播放页背景选了自定义颜色时,背景那一族颜色换成它(两端同一份偏好)。
        theme.reloadCustomBackdrop(animated: false)
        self.themeService = theme
        let metadataBackfill = MetadataBackfillService(
            library: library,
            sourceManager: manager,
            backfillableSourceIDs: {
                Set(store.sources.filter {
                    $0.isEnabled
                        && ($0.type.supportsEmbeddedMetadataBackfill
                            || $0.type.readsContainerCodecFromFileHeader
                            || $0.type == .local)
                }.map(\.id))
            },
            bareOnlySourceIDs: {
                Set(store.sources.filter {
                    $0.isEnabled && ($0.type == .local || $0.type == .synology)
                }.map(\.id))
            },
            containerCodecOnlySourceIDs: {
                Set(store.sources.filter {
                    $0.isEnabled && $0.type.readsContainerCodecFromFileHeader
                }.map(\.id))
            },
            offlineReadableSourceIDs: {
                #if os(iOS)
                Set(store.sources.filter {
                    $0.isEnabled && LocalImportService.isManagedSource($0)
                }.map(\.id))
                #else
                []
                #endif
            },
            localFileSourceIDs: {
                #if os(macOS)
                Set(store.sources.filter { $0.isEnabled && $0.type == .local }.map(\.id))
                #else
                []
                #endif
            },
            // 打开原始文件不产生下载的源。上面两个集合各自按平台裁剪过, iOS
            // 上「读取文件夹」这类非托管的本地源两边都不在, 用它们判断能不能
            // 白读一次完整文件会漏掉一整类源。
            directFileSourceIDs: {
                Set(store.sources.filter {
                    guard $0.isEnabled else { return false }
                    if $0.type == .local { return true }
                    #if os(iOS)
                    return LocalImportService.isManagedSource($0)
                    #else
                    return false
                    #endif
                }.map(\.id))
            },
            manuallyReadableSourceIDs: {
                Set(store.sources.filter {
                    $0.isEnabled
                        && ($0.type.supportsEmbeddedMetadataBackfill || $0.type == .local)
                }.map(\.id))
            },
            pooledHTTPRangeSourceIDs: {
                Set(store.sources.filter {
                    $0.isEnabled && $0.type.supportsParallelMetadataRangeReads
                }.map(\.id))
            },
            sourceFileName: { [weak scanService] song in
                scanService?.sourceFileName(for: song)
            },
            playbackIsActive: { player.isPlaybackActive },
            playbackIsLoadingFromSource: { sourceID in
                player.isLoading && player.currentSong?.sourceID == sourceID
            }
        )
        metadataBackfill.catalogProvidesOriginalMedia = { [weak store] sourceID in
            guard let source = store?.source(id: sourceID), source.isEnabled, !source.isDeleted else { return false }
            return EmbeddedMediaTrackInventory.supportsCatalogOriginal(source.type)
        }
        player.configurePlaybackMetadataBackfill(metadataBackfill) { sourceID in
            store.source(id: sourceID)?.type
        }
        let serverCatalogAutoRefresh = ServerCatalogAutoRefreshCoordinator(
            sourceManager: manager,
            scanService: scanService,
            library: library,
            sourcesStore: store,
            scraperService: scraper,
            player: player
        )
        self.tingReaderProgressSync = TingReaderProgressSyncCoordinator(
            sources: { [weak store] in store?.sources ?? [] },
            // 歌曲模型不在内存里时那份数组是空的:答「答不了」,不答「这个源没有章节」。
            songs: { [weak library] in
                guard let library, library.isReady else { return nil }
                return library.visibleSongs(forSourceID: $0)
            },
            fetch: { [weak manager] source in
                guard let manager else { throw CancellationError() }
                return try await manager.fetchRecentTingReaderProgress(for: source)
            },
            protectedSongID: { [weak player] in
                guard let player, player.isPlaying || player.isLoading else { return nil }
                return player.currentSong?.id
            },
            didAdopt: { [weak player] song in player?.applySyncedSpokenWordPosition(for: song) },
            didFinishAdopting: { [weak player] in player?.followSpokenWordBookIfPaused() }
        )
        let alwaysDownload = AlwaysDownloadCoordinator(
            library: library,
            sourcesStore: store,
            sourceManager: manager,
            player: player
        )
        scanService.automaticServerCatalogWorkAllowedHandler = {
            [weak serverCatalogAutoRefresh] context in
            serverCatalogAutoRefresh?.automaticWorkIsAllowed(
                continuingScanInBackground: context == .background
            ) ?? false
        }
        scanService.automaticRefreshEnabledHandler = { [weak serverCatalogAutoRefresh] sourceID in
            serverCatalogAutoRefresh?.isEnabled(for: sourceID) ?? false
        }
        scanService.automaticRefreshIntervalHandler = { [weak serverCatalogAutoRefresh] sourceID in
            serverCatalogAutoRefresh?.refreshInterval(for: sourceID) ?? .sixHours
        }
        scanService.automaticRefreshDidStartHandler = { [weak serverCatalogAutoRefresh] sourceID in
            serverCatalogAutoRefresh?.automaticRefreshDidStart(sourceID: sourceID)
        }
        scanService.serverCatalogRemovalModeHandler = {
            [weak serverCatalogAutoRefresh] sourceID in
            serverCatalogAutoRefresh?.catalogRemovalMode(for: sourceID) ?? .confirmFirst
        }
        manager.automaticOfflineDownloadRemovedHandler = { [weak alwaysDownload] songID in
            alwaysDownload?.downloadedFileWasRemoved(songID: songID)
        }
        scanService.folderTagRereadHandler = metadataBackfill.rereadTags(songIDs:expectedSourceID:progress:)
        scanService.metadataInspectionHandler = { [weak metadataBackfill] songIDs in
            metadataBackfill?.acknowledgeScannerMetadataInspection(songIDs: songIDs)
        }
        let peerScanSeeds = PeerScanSeedCoordinator(
            sourcesStore: store,
            library: library,
            backfill: metadataBackfill
        )
        scanService.peerScanSeedProvider = { [weak peerScanSeeds] source in
            await peerScanSeeds?.lookup(for: source)
        }
        scanService.peerSeedAdoptionHandler = { [weak metadataBackfill] adoptions in
            metadataBackfill?.acknowledgePeerSeedAdoptions(adoptions)
        }
        metadataBackfill.readingProgressHandler = { [weak peerScanSeeds] _ in
            peerScanSeeds?.readingProgressDidAdvance()
            SongTagEditStore.shared.libraryRowsMayHaveChanged()
        }
        // 手改的标签与别的 iPhone / iPad / Mac 互相同步;别处改的要等本机读完这首歌再套。
        let tagEdits = SongTagEditStore.shared
        tagEdits.attach(library: library)
        // 没写进文件的标签修改:留着清单,音乐源能连上时自动再写一次。
        PendingTagWritebackStore.shared.attach(library: library, sourceManager: manager, player: player)
        // 没送到服务器的「已播放」:回到前台、网络变了、同一个源又送得到时补报。
        PendingServerPlaybackReportStore.shared.attach(sourceManager: manager)
        tagEdits.readinessProvider = { [weak metadataBackfill, weak store] song, includesCover in
            // 读标签的源(停用的也算):这类源上还没读的行要等;服务端曲库的标签来自目录,照套。
            let readsTags = store?.source(id: song.sourceID).map {
                $0.type.supportsEmbeddedMetadataBackfill || $0.type == .local
            } ?? false
            return metadataBackfill?.isReadyForSyncedTagEdit(
                song, includesCover: includesCover, sourceReadsTags: readsTags
            ) ?? true
        }
        tagEdits.restoreHandler = { [weak metadataBackfill] songIDs in
            await metadataBackfill?.rereadForRemoteRestore(songIDs: songIDs) ?? Set(songIDs)
        }
        metadataBackfill.tagReadsPublishedHandler = { songIDs in
            SongTagEditStore.shared.libraryRowsMayHaveChanged(songIDs: songIDs)
        }
        // 后台在线补全等扫描时只有文件名的歌读完标签再搜,读完(或读不出)再交回去。
        scraper.awaitsTagRead = { [weak metadataBackfill] song in
            metadataBackfill?.willReadTags(of: song) ?? false
        }
        metadataBackfill.tagReadsConcludedHandler = { [weak player, weak scraper, weak library] songIDs in
            guard let scraper, let library else { return }
            if let current = player?.currentSong, songIDs.contains(current.id), let live = library.storedSong(id: current.id),
               EmbeddedMediaTrackInventory.sameMediaFile(current, live), live.embeddedMediaTracks != current.embeddedMediaTracks {
                player?.syncSongMetadata(live)
            }
            scraper.tagReadsConcluded(songIDs: songIDs, in: library)
        }
        let automaticEnrichmentAllowed: () -> Bool = { [weak scanService] in
            guard scanService?.hasActiveScans != true else { return false }
            let activity = UserScrollActivityMonitor.shared.activity()
            return !activity.isScrolling && (activity.lastActivityAt.map { Date().timeIntervalSince($0) >= 0.5 } ?? true)
        }
        metadataBackfill.automaticWorkIsAllowed = automaticEnrichmentAllowed
        scraper.automaticWorkIsAllowed = automaticEnrichmentAllowed
        scanService.successfulSourceScanHandler = {
            [weak metadataBackfill, weak library, weak serverCatalogAutoRefresh, weak alwaysDownload, weak peerScanSeeds,
             weak folderMarks]
            sourceID,
            completion in
            metadataBackfill?.sourceScanSucceeded(forSourceID: sourceID)
            folderMarks?.sourceScanSucceeded(sourceID: sourceID)
            peerScanSeeds?.sourceScanSucceeded(sourceID: sourceID)
            SongTagEditStore.shared.libraryRowsMayHaveChanged()
            PendingTagWritebackStore.shared.scheduleAutomaticRetry(after: .seconds(3), reachableSourceID: sourceID)
            if completion == .committedSnapshot {
                library?.sourceSyncDidComplete()
            }
            serverCatalogAutoRefresh?.sourceScanSucceeded(
                sourceID: sourceID,
                completion: completion
            )
            alwaysDownload?.sourceScanDidComplete()
        }
        scanService.serverRadioSyncHandler = { [weak manager, weak radioStore] source, applyFence in
            guard let manager, let radioStore else { return }
            await ServerRadioSyncService.sync(
                source: source,
                sourceManager: manager,
                store: radioStore,
                applyFence: applyFence
            )
        }
        scanService.serverFavoriteSyncHandler = { [weak favoriteSync, weak ratingSync, weak manager, weak collectionFavoriteSync, weak bookFavoriteSync, weak library, weak player] source, applyFence in
            let songModel = ServerMirrorSongModelAccess(library: library)
            defer { songModel.end() }
            await favoriteSync?.refresh(source: source, applyFence: applyFence, songModel: songModel)
            guard applyFence() else { return }
            await collectionFavoriteSync?.refresh(source: source, applyFence: applyFence) { await songModel.acquire(step: "collection-favorites", sourceID: source.id, reason: $0) }
            guard applyFence() else { return }
            await bookFavoriteSync?.refresh(source: source, applyFence: applyFence) { await songModel.acquire(step: "book-favorites", sourceID: source.id, reason: $0) }
            guard applyFence() else { return }
            // 走查顺带读到的服务端评分:别的客户端改过的写回本机(#172)。S7c:直接从曲库目录读。
            if let ratings = await manager?.takeObservedServerRatings(for: source), applyFence() {
                await ratingSync?.serverRatingsObserved(source: source, ratings: ratings)
            }
            // 专辑评分:走查记下每首歌属于服务端哪张专辑,再取一次打过分的专辑对号。
            let songAlbumIDs = await manager?.takeObservedSongAlbumIDs(for: source) ?? [:]
            if !songAlbumIDs.isEmpty, ServerRatingWritebackPolicy.supportsAlbumRatings(source.type),
               applyFence(),
               let ratedAlbums = try? await manager?.fetchRatedServerAlbums(for: source),
               applyFence() {
                await ratingSync?.serverAlbumRatingsObserved(source: source, ratedAlbums: ratedAlbums, songAlbumIDs: songAlbumIDs)
            }
            if applyFence() {
                await ratingSync?.resumeInMirrorRound(sourceID: source.id) { await songModel.acquire(step: "ratings", sourceID: source.id, reason: $0) }
            }
            // 走查读过的库:服务端标成有声书的那些第一次见到就归到有声,用户改过的不动。
            if let libraries = await manager?.takeObservedServerLibraries(for: source), applyFence() {
                let defaults = libraries.filter(\.defaultsToSpokenWord).map(\.id)
                await MainActor.run { SpokenWordStore.shared.registerDefaultSpokenWordLibraries(sourceID: source.id, libraryIDs: defaults) }
            }
            // 服务端自己记进度的源(Audiobookshelf):把别的客户端听到的位置带回本机。
            if let manager, let library, await manager.supportsServerListeningProgress(for: source), applyFence() {
                let songIDsByPath = await Self.visibleSongIDsByPath(sourceID: source.id, library: library, songModel: songModel)
                let progress = await manager.fetchServerListeningProgress(for: source, songPaths: Array(songIDsByPath.keys))
                guard applyFence(), !progress.isEmpty else { return }
                let follower = player
                await MainActor.run {
                    var adopted = 0
                    for entry in progress {
                        guard let songID = songIDsByPath[entry.songPath] else { continue }
                        if SpokenWordStore.shared.adoptServerProgress(
                            songID: songID, position: entry.position, duration: entry.duration, isFinished: entry.isFinished, updatedAt: entry.updatedAt
                        ) { adopted += 1 }
                    }
                    if adopted > 0 {
                        plog("🎧 Adopted \(adopted) server listening position(s) from source \(source.id.prefix(8))…")
                        follower?.followSpokenWordBookIfPaused()
                    }
                }
            }
        }
        // 按文件 ID 寻址的网盘, 歌曲路径里没有目录; 专辑艺术家推断和目录上的「有声」
        // 标签改用扫描同步索引里记下的父目录。索引一变 (扫描提交、同步状态作废) 就重送一份。
        let publishAlbumArtistFolders = { [weak scanService, weak library, weak store] in
            guard let scanService, let library, let store else { return }
            let sourceIDs = Set(
                store.allSources.lazy
                    .filter { $0.type.usesOpaqueDirectoryIdentifiers }
                    .map(\.id)
            )
            let folders = scanService.albumArtistFolderIndex(for: sourceIDs)
            library.updateAlbumArtistFolders(folders)
            // 分书另外还要 UPnP 的:它的路径是资源地址,扫描时走过的容器记在同一份索引里。
            let bookSourceIDs = Set(
                store.allSources.lazy
                    .filter { $0.type.groupsBooksByScannedFolders }
                    .map(\.id)
            )
            SpokenWordStore.shared.updateFolderTopologies(
                scanService.spokenWordFolderTopologies(
                    for: bookSourceIDs,
                    fileParents: folders,
                    rootNames: AppServices.spokenWordScanRootNames(store.allSources)
                )
            )
            #if os(macOS)
            // 曲库目录的文件名排序:路径里不带文件名的源按扫描索引给的显示名,
            // 与 Mac 歌曲列表的内存排序同一规则(iOS 的内存排序不看索引,也就不给)。
            var fileNameIndexes: [String: SourceSyncIndex?] = [:]
            for source in store.allSources where !source.type.itemPathsCarryFileNames {
                fileNameIndexes[source.id] = source.type.usesOpaqueDirectoryIdentifiers || source.type == .fnMusic
                    ? scanService.libraryFolderSyncIndex(for: source.id) : SourceSyncIndex()
            }
            library.updateCatalogFileNameIndexes(fileNameIndexes)
            #endif
        }
        scanService.folderHierarchyChangeHandler = publishAlbumArtistFolders
        publishAlbumArtistFolders()
        // 扫描收尾之外的那一轮镜像刷新。顺序与收尾一致: 歌单 →「喜欢」/ 评分 →
        // 电台, 每一步之前重新过闸, 源在半路被停用或被扫描接手就停下。
        let serverMirrorRefresh = ServerMirrorRefreshCoordinator(
            sourcesStore: store,
            sourceManager: manager,
            library: library,
            scanService: scanService,
            refreshMirrors: {
                [weak manager, weak library, weak favoriteSync, weak ratingSync, weak radioStore, weak collectionFavoriteSync,
                 weak bookFavoriteSync]
                source,
                applyFence,
                songModel in
                guard let manager, let library else { return }
                // AM-a: 歌曲模型不在内存里时各步先读网络;落地真要整库数组时才经 `songModel` 占用(一轮最多一次)。
                await ServerPlaylistSyncService.sync(
                    source: source,
                    sourceManager: manager,
                    library: library,
                    applyFence: applyFence,
                    songModel: songModel
                )
                guard applyFence() else { return }
                await favoriteSync?.refresh(source: source, applyFence: applyFence, songModel: songModel)
                guard applyFence() else { return }
                // 专辑 / 艺人收藏与有声书收藏:对账本身不读整库数组(书架上的书从曲库目录读);真有要落地、又要整库
                // 那一层的改动时,各自在那一步才经 `songModel` 占用。没变的一轮不占用。
                await collectionFavoriteSync?.refresh(source: source, applyFence: applyFence) { await songModel.acquire(step: "collection-favorites", sourceID: source.id, reason: $0) }
                guard applyFence() else { return }
                await bookFavoriteSync?.refresh(source: source, applyFence: applyFence) { await songModel.acquire(step: "book-favorites", sourceID: source.id, reason: $0) }
                guard applyFence() else { return }
                // 评分的续传要发布后的曲库;有要续的才占用。DL3:模型不在内存里时先从小状态判有没有要补回、要上传的,
                // 确认过的条目都已在曲库里(常态)时不占用;真要整库那一层时才占用(见 `resumeInMirrorRound`)。
                await ratingSync?.resumeInMirrorRound(sourceID: source.id) { await songModel.acquire(step: "ratings", sourceID: source.id, reason: $0) }
                guard let radioStore, applyFence() else { return }
                await ServerRadioSyncService.sync(
                    source: source,
                    sourceManager: manager,
                    store: radioStore,
                    applyFence: applyFence
                )
            }
        )
        library.serverRatingTargetProvider = { [weak ratingSync] song in ratingSync?.target(for: song) }
        // 写盘的快照不带歌; iCloud 整库上传、Apple TV 直传时由它现场导出带歌的那份。
        LibrarySnapshotSync.shared.setFullLibrarySnapshotExporter { [weak library] byteLimit in
            await library?.portableSnapshotIncludingSongs(byteLimit: byteLimit) ?? .unavailable
        }
        library.ratingStateMutationHandler = { [weak ratingSync] review in ratingSync?.localRatingDidChange(review) }
        library.collectionRenameHandler = { renames in
            LibraryFavoritesStore.shared.applyCollectionRenames(renames)
        }
        library.likedStateMutationHandler = { [weak favoriteSync] song, previous, desired in
            favoriteSync?.localLikedStateDidChange(
                song: song,
                previous: previous,
                desired: desired
            )
        }
        self.scanService = scanService
        self.serverCatalogAutoRefresh = serverCatalogAutoRefresh
        self.plexServerLinks = PlexServerLinkRefresher(sourcesStore: store, sourceManager: manager)
        self.serverMirrorRefresh = serverMirrorRefresh
        self.alwaysDownload = alwaysDownload
        #if os(iOS) || os(macOS)
        let localReferenceRefresh = LocalReferenceRefreshService(
            sourcesStore: store,
            sourceManager: manager,
            library: library,
            scanService: scanService,
            scraperService: scraper,
            currentSong: { [weak player] in player?.currentSong },
            fileWorkAllowed: { [weak serverCatalogAutoRefresh] in
                serverCatalogAutoRefresh?.automaticWorkIsAllowed(requiresNetwork: false, allowsSteadyPlayback: true) ?? false
            },
            automaticRefreshEnabled: { [weak serverCatalogAutoRefresh] sourceID in
                serverCatalogAutoRefresh?.isEnabled(for: sourceID) ?? false
            },
            automaticWorkAllowed: { [weak serverCatalogAutoRefresh] in
                serverCatalogAutoRefresh?.automaticWorkIsAllowed(requiresNetwork: false) ?? false
            }
        )
        self.localReferenceRefresh = localReferenceRefresh
        metadataBackfill.verifyVisibleLocalFile = { [weak localReferenceRefresh] song in
            localReferenceRefresh?.verifyWhenVisible(song)
        }
        serverCatalogAutoRefresh.automaticRefreshPreferencesDidChangeHandler = { [weak localReferenceRefresh] in
            localReferenceRefresh?.refreshPreferences()
        }
        let audioCacheSync = AudioCacheSyncService()
        audioCacheSync.attach(
            sourceManager: manager,
            sourcesStore: store,
            library: library
        )
        self.audioCacheSync = audioCacheSync
        #endif
        self.metadataBackfill = metadataBackfill
        self.peerScanSeeds = peerScanSeeds
        library.onReady { [weak peerScanSeeds] in
            peerScanSeeds?.sceneDidBecomeActive()
        }
        self.lyricsTextBackfill = LyricsTextBackfillService(library: library)
        self.similarTracks = SimilarTracksService()
        self.musicIntelligence = MusicIntelligenceService()
        self.updateChecker = AppUpdateChecker()
        self.coverTintProvider = CoverTintProvider()
        self.spotlightIndex = SpotlightIndexService()
        let amService = AppleMusicService(playbackSettings: playbackSettings, library: library)
        self.appleMusic = amService
        let amLibrary = AppleMusicLibraryService(library: library, appleMusic: amService)
        self.appleMusicLibrary = amLibrary
        player.appleMusicPlaybackRestrictionProvider = { [weak amLibrary] song in
            amLibrary?.activePlaybackRestriction(for: song)
        }
        amService.onPlaybackEnded = { [weak player] requestID in
            player?.handleAppleMusicPlaybackEnded(requestID: requestID)
        }
        amService.preparePlaybackHandoff = { [weak player] requestID in
            guard let player else { return false }
            return await player.prepareAppleMusicPlaybackHandoff(requestID: requestID)
        }

        // Apple Music 是用户自己添加的音乐源, 不再无条件补一个删不掉的虚拟源。
        // 这里只清理误加的重复记录:Apple Music 是系统单例, 只该有
        // systemSourceID 这一个, 早期"添加源"列表把 .appleMusic 也列了出来,
        // 用户可能加出 type=.appleMusic 但 id 非系统的重复源。
        let amSourceID = AppleMusicLibraryService.systemSourceID
        for dup in store.allSources where dup.type == .appleMusic && dup.id != amSourceID && !dup.isDeleted {
            store.remove(id: dup.id)
        }
        self.dlnaRenderer = DLNARendererService(player: player)
        self.visualizer = AudioVisualizerService()
        let crash = CrashDiagnosticsService()
        crash.register()
        self.crashDiagnostics = crash
        self.duplicateCleanup = DuplicateCleanupService(
            library: library,
            sourceManager: manager,
            sourcesStore: store,
            player: player
        )
        self.batchRemoval = SongBatchRemovalService(
            library: library,
            sourceManager: manager,
            sourcesStore: store,
            player: player
        )
        let auxiliaryServicesFinishedAt = ProcessInfo.processInfo.systemUptime

        library.updateDisabledSourceIDs(
            Set(store.sources.filter { !$0.isEnabled }.map(\.id))
        )
        // 曲库目录:源的显示名(排序「按来源」),以及扫描期间不做影子校验。
        library.updateCatalogSourceNames(Self.catalogSourceNames(store.sources))
        library.catalogBusyCheck = { [weak scanService] in
            !(scanService?.scanningSourceIDs.isEmpty ?? true)
        }
        library.updateAppleMusicSourceInstalled(
            AppleMusicSourcePolicy.isInstalled(activeSourceIDs: Set(store.sources.map(\.id)))
        )
        let playbackRestoreFinishedAt = ProcessInfo.processInfo.systemUptime

        // Wire the library's tombstone identity resolver. Maps a song's
        // mount UUID → its CloudAccount id (when available) so deletion
        // tombstones survive re-OAuth — the user re-adding the same
        // Baidu account mints a new mount UUID, which would otherwise
        // change song.id and silently bypass the tombstone set.
        library.searchSources = store
        library.sourceIdentityResolver = { [weak store] sourceID in
            store?.allSources.first(where: { $0.id == sourceID })?.cloudAccountID
        }
        // 本机文件源的 id 每台设备各不相同, 别的设备歌单、「我喜欢」里的这些歌按相对路径
        // 对回来(#341)。平台媒体库(.appleMusicLibrary)也归本机一类, 但它的 filePath 不是路径。
        library.deviceLocalSourceIDsProvider = { [weak store] in
            guard let store else { return [] }
            return Set(store.allSources.lazy.filter { $0.type == .local && !$0.isDeleted }.map(\.id))
        }
        library.playbackQueueSongIDsProvider = { [weak player] in
            Set(player?.queue.map(\.id) ?? [])
        }
        #if os(iOS) || os(macOS)
        // 只在准入判定命中删除墓碑时才被调用, 所以常态一次都不跑。回答的是
        // "这首歌属于本机文件源, 而且它的文件此刻确实在磁盘上" —— 本机源的
        // 文件就躺在沙箱/用户选中的目录里, 磁盘就是事实; 文件又在了就说明是
        // 用户自己把它放回来的, 墓碑该让路(见 MusicLibrary.addSongs)。
        // 按源分组后每个源只解析一次根目录, 一批候选共用。
        library.deviceLocalFilePresenceProbe = { [weak store] candidates in
            guard let store else { return [] }
            var present: Set<String> = []
            for (sourceID, songs) in Dictionary(grouping: candidates, by: \.sourceID) {
                guard let source = store.allSources.first(where: { $0.id == sourceID }),
                      // 平台媒体库(.appleMusicLibrary)也归 .local 这一类, 但它的
                      // filePath 解析不出磁盘位置, 所以只认 .local。
                      source.type == .local,
                      source.isEnabled,
                      !source.isDeleted,
                      let roots = DeviceLocalSongFilePresence.roots(for: source) else { continue }
                for song in songs where DeviceLocalSongFilePresence.fileExists(
                    song.filePath,
                    in: roots
                ) {
                    present.insert(song.id)
                }
            }
            return present
        }
        #endif

        loadPendingSourceCloudCleanups()
        observeSourceLifecycle()
        observeApplicationActivity()

        wireIntentBridge()
        // 书架给书换了 id(读出第一集的专辑后,按目录成书改按专辑成书):倍速、归档与本地节目的
        // 排法曲库自己带过去,这里带收藏、书架顺序、首页挑的书和保持离线。
        musicLibrary.spokenWordBooksRenamedHandler = { [weak self] books, shows in
            self?.carryRenamedSpokenWordBooks(books: books, shows: shows)
        }
        let spokenWordWidgets = SpokenWordWidgetPublisher(library: musicLibrary)
        spokenWordWidgets.start()
        spokenWordWidgetPublisher = spokenWordWidgets
        SpokenWordShelfStartupStore.shared.follow(library: musicLibrary)
        let listeningWidgets = ListeningWidgetPublisher(library: musicLibrary) { [weak self] in
            self?.siriRadioStations ?? []
        }
        listeningWidgets.start()
        listeningWidgetPublisher = listeningWidgets
        observeLocalPodcastFiles()
        observeAmbientSounds()
        observeSiriRadioCatalog()
        observeSpotlightSynchronization()
        musicIntelligence.start()
        let startupFinishedAt = ProcessInfo.processInfo.systemUptime
        plog(String(
            format: "🚀 launch services total=%.0fms keychain=%.0f sources=%.0f library=%.0f core=%.0f auxiliary=%.0f wiring=%.0f observers=%.0f",
            (startupFinishedAt - startupStartedAt) * 1_000,
            (keychainFinishedAt - sourcesFinishedAt) * 1_000,
            (sourcesFinishedAt - startupStartedAt) * 1_000,
            (libraryFinishedAt - keychainFinishedAt) * 1_000,
            (coreServicesFinishedAt - libraryFinishedAt) * 1_000,
            (auxiliaryServicesFinishedAt - coreServicesFinishedAt) * 1_000,
            (playbackRestoreFinishedAt - auxiliaryServicesFinishedAt) * 1_000,
            (startupFinishedAt - playbackRestoreFinishedAt) * 1_000
        ))

        Task { @MainActor [weak self, weak player, weak manager] in
            guard let self, let player, let manager else { return }
            self.wordLyricsDiscovery = PlaybackWordLyricsDiscovery(
                playback: { [weak player] in
                    .init(
                        song: player?.isLiveRadio == false ? player?.currentSong : nil,
                        isPlaying: player?.isPlaying ?? false,
                        isSpokenWord: player?.currentItemIsSpokenWord ?? true,
                        allowsNetwork: NetworkMonitor.shared.allowsAutomaticInternetRequests
                    )
                },
                load: { [weak manager] song in
                    guard let manager else { return [] }
                    return await LyricsLoader.load(
                        for: song, sourceManager: manager, allowsAutomaticOnlineLyrics: false
                    )
                }
            )
        }

        // 发布步骤。必须是 init 的最后一件事, 并且只依赖准备任务本身 ——
        // 任何会 await `persistNowAndWait()` / `whenReady()` 的调用都要等这里
        // 先跑完, 放进来就是死锁。
        #if os(iOS)
        if presentationFirst, UserDefaults.standard.integer(forKey: "primuse.navigation.selectedTab.v1") == 0 {
            let model = HomeView.Model()
            firstWindowHomeModel = model
            model.beginPrewarming(library: library, sources: store)
            library.onReady { [weak self] in self?.firstWindowHomeModel = nil }
        }
        #endif
        if let preparation {
            startupPublication = Task { @MainActor [library] in
                // 只装了小状态的那一份等不到目录时,照今天的装法再装一次(同样的输入)。
                await library.publishStartup(await preparation.value) {
                    await MusicLibrary.prepareStartup(
                        disabledSourceIDs: initiallyDisabledSourceIDs,
                        sourceIdentityPrefixes: sourceIdentityPrefixes,
                        spokenWordClassification: initialClassification
                    )
                }
                // Cloud corrections can arrive while the disk snapshot is loading.
                // 没装歌曲模型时只记下来(准备中的配置照常),装模型的那次发布再对账:后台的重分要等就绪,会把模型装回来。
                if library.isReady {
                    await library.refreshContentClassificationInBackground()
                } else {
                    library.refreshContentClassification()
                }
                plog(String(
                    format: "🚀 library published %.0fms after launch services",
                    (ProcessInfo.processInfo.systemUptime - startupFinishedAt) * 1_000
                ))
            }
        }

    }

    /// Runs after SwiftUI has had a chance to present the first frame. Queue
    /// decoding and whole-library reconciliation are intentionally absent from
    /// `init`, where even background-capable work would extend Time to First
    /// Draw on the main actor.
    /// 第一次有了本机的播客文件:收着的播客分类亮出来一次。这些文件原先在有声书架上,
    /// 归到播客以后分类还收着的话,看起来就是丢了。亮过一次就不再盯着。
    private func carryRenamedSpokenWordBooks(books: [String: String], shows: [String: String]) {
        #if os(iOS) || os(macOS)
        FavoriteCollectionStore.shared.carryCollectedBooks(renames: books.merging(shows) { book, _ in book })
        #endif
        alwaysDownload.carryBooks(renames: books)
        SpokenWordShelfOrder.carryStoredBookIDs(renames: books)
        // 正在放的书换了 id:倍速按新 id 上的那份再对一次(两边都设过时留下的是新近的那份)。
        if let current = playerService.currentBookID, books.values.contains(current) || shows.values.contains(current) {
            playerService.applyPlaybackRate()
        }
    }

    /// 一个源里可见歌曲的路径 → id(同一路径取库内第一首)。目录可读时在主线程外按库内顺序从目录取
    /// (只读 id 与路径),读不了时照旧从内存里的整库数组筛。
    private static func visibleSongIDsByPath(
        sourceID: String, library: MusicLibrary, songModel: ServerMirrorSongModelAccess? = nil
    ) async -> [String: String] {
        let reader: LibraryCatalogReader?
        if let caughtUp = await library.catalogReaderCaughtUp() {
            reader = caughtUp
        } else {
            reader = await MainActor.run(body: { PlaybackCatalogAccess.reader(for: library) })
        }
        if let reader {
            do {
                return try await reader.read { catalog in
                    var byPath: [String: String] = [:]
                    try catalog.forEachSongIdentity(.source(sourceID, includesDisabled: false)) { _, id, path in
                        if byPath[path] == nil { byPath[path] = id }
                        return true
                    }
                    return byPath
                }
            } catch {
                plog("📚 catalog song paths for \(sourceID) failed, using memory: \(error)")
            }
        }
        await songModel?.acquire(step: "listening-progress", sourceID: sourceID, reason: "the catalog cannot answer")
        return await MainActor.run {
            Dictionary(
                // crash-pattern: allow legacy-library-api 目录读不了时的后备,同原来从整库筛
                library.visibleSongs.lazy
                    .filter { $0.sourceID == sourceID }
                    .map { ($0.filePath, $0.id) },
                uniquingKeysWith: { first, _ in first }
            )
        }
    }

    private func observeLocalPodcastFiles() {
        guard !UserDefaults.standard.bool(forKey: LibraryDisplayConfiguration.podcastsRevealedForLocalFilesKey) else { return }
        // 6c: 歌曲模型放掉时这份数组是空的(读它也算一次整库读):只在模型在内存里时看,装回来时再看一次。
        let hasLocalPodcasts = withObservationTracking {
            musicLibrary.isReady && !musicLibrary.localPodcastSongs.isEmpty
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeLocalPodcastFiles() }
        }
        if hasLocalPodcasts { LibraryDisplayConfiguration.revealPodcastsForLocalFilesIfNeeded() }
    }

    /// 第一次识别到环境音:收着的「环境音」分类亮出来一次(首页那颗胶囊跟着出现)。亮过一次就不再盯着。
    private func observeAmbientSounds() {
        guard !UserDefaults.standard.bool(forKey: AmbientSoundLibrarySection.revealedKey) else { return }
        let hasAmbient = withObservationTracking {
            musicLibrary.hasAmbientContent
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeAmbientSounds() }
        }
        if hasAmbient { LibraryDisplayConfiguration.revealAmbientIfNeeded() }
    }

    func completeDeferredStartup() async {
        guard !didCompleteDeferredStartup else { return }
        didCompleteDeferredStartup = true
        #if DEBUG && os(macOS)
        // 原生音频测试使用独立偏好和静音缓冲，不恢复宿主的曲库播放任务。
        if ProcessInfo.processInfo.environment["PRIMUSE_TEST_ISOLATE_AUDIO"] == "1" { return }
        #endif
        #if os(iOS)
        // 安全模式：这条链里的每一件事(恢复播放、整库对账、剪枝、iCloud 同步、
        // 后台扫描登记、预热)都在资料库发布那一瞬间同时开工, 也都是启动期闪退
        // 的嫌疑人。连续启动失败两次之后先整条让开, 让人打得开、发得出报告。
        if LaunchDiagnostics.isSafeModeActive {
            plog("🛟 Safe mode: deferred startup skipped")
            return
        }
        #endif
        let startupSourceIDs = Set(sourcesStore.sources.filter(\.isEnabled).map(\.id))
        async let playbackRestore: Void = restoreLaunchPlayback(sourceIDs: startupSourceIDs)
        // 音频缓存的清单与目录清点放到后台先做,远端歌第一次起播不用再等它(#170)。
        Task.detached(priority: .utility) {
            await AudioCacheManager.shared.warmUp()
        }
        // Reconciliation and maintenance need the complete library. Restoring
        // the saved queue above only needs its own rows from the local store.
        // 6c: 只等「可用」:歌曲模型不在内存里时按源数歌从曲库目录数(`startupReconciliation`),不为它装模型。
        await musicLibrary.whenUsable()
        await scanService.whenStartupStateReady()
        #if os(iOS)
        LaunchDiagnostics.mark(.deferredStartup)
        #endif
        serverRatingSync.resume()
        folderMarks.start()
        PendingTagWritebackStore.shared.scheduleAutomaticRetry(after: .seconds(45))
        let startedAt = ProcessInfo.processInfo.systemUptime

        #if os(iOS)
        await Task.detached(priority: .utility) {
            LocalImportService.recoverIncompleteTransactions()
        }.value
        #endif

        let sourceSnapshot = sourcesStore.allSources
        let usesCatalogOfflineState = musicLibrary.catalogHost != nil
        // 不带曲库目录时(没有放掉歌曲模型这回事)才拿整库数组登记下载名。
        let songSnapshot = usesCatalogOfflineState ? [] : musicLibrary.songs
        let library = musicLibrary
        Task { [sourceManager] in
            await AudioCacheManager.shared.warmUp()
            let downloadedPaths = (try? AudioCacheManager.shared.downloadStore.paths()) ?? []
            guard !downloadedPaths.isEmpty else { return }
            // 带目录时显示名由离线表那边登记(只走已下载的那几行);目录一直没能读就照旧为整库逐首算路径
            // (到那时才取整库,等待期间不握着启动时那一份)。
            if usesCatalogOfflineState {
                if await sourceManager.waitForOfflineCatalogNames(timeout: .seconds(90)) { return }
                // 离线表一直没登记上:歌曲模型在内存里才按整库数组补登记,不为它装模型(下次启动由离线表登记)。
                guard library.isReady else {
                    plog("📚 download names: offline table not ready and the song model is not loaded; skipped")
                    return
                }
                await sourceManager.registerDownloadNamesFromLibrary(downloadedPaths: Set(downloadedPaths))
                return
            }
            let downloadedSongs = await Task.detached(priority: .utility) {
                songSnapshot.filter {
                    downloadedPaths.contains("\($0.sourceID)/" + CacheFileNamePolicy.make(
                        path: $0.filePath, preferredExtension: $0.fileFormat.rawValue
                    ))
                }
            }.value
            await sourceManager.registerDownloadNames(for: downloadedSongs)
        }
        let reconciliation = await Self.startupReconciliation(library: musicLibrary, sources: sourceSnapshot)
        await playbackRestore
        #if os(iOS)
        LaunchDiagnostics.mark(.playbackRestored)
        #endif
        let restoreFinishedAt = ProcessInfo.processInfo.systemUptime

        let pruneThreshold = RecoverableDeletionPolicy.pruneThreshold()
        musicLibrary.prunePlaylists(deletedBefore: pruneThreshold)
        musicLibrary.restoreRecordPlaylistsIfDeleted()
        musicLibrary.pruneSmartPlaylists(deletedBefore: pruneThreshold)
        radioStationsStore.pruneTombstones(deletedBefore: pruneThreshold)
        LibraryFavoritesStore.shared.pruneTombstones(before: pruneThreshold)
        let sourcePruneResults = await sourcesStore.pruneSources(deletedBefore: pruneThreshold)
        let sourcePruneFailures = sourcePruneResults.filter {
            $0.value != .deleted && $0.value != .sourceNotFound
        }
        if !sourcePruneFailures.isEmpty {
            plog("⏳ Source prune retained \(sourcePruneFailures.count) tombstone(s) for durable cleanup retry")
        }
        ScraperConfigStore.shared.pruneConfigs(deletedBefore: pruneThreshold)

        // 数不出来(目录读不了、歌曲模型也不在内存里):这一次不删歌、不写回源的歌数,下次启动再对。
        if reconciliation == nil {
            plog("📚 startup reconciliation skipped: neither the catalog nor the song model can count the sources")
        }
        let currentlyStaleSourceIDs = (reconciliation?.staleSourceIDsWithSongs ?? []).filter { sourceID in
            guard let currentSource = sourcesStore.source(id: sourceID) else { return true }
            return currentSource.isDeleted
        }
        if !currentlyStaleSourceIDs.isEmpty {
            let removedCount = currentlyStaleSourceIDs.reduce(0) {
                $0 + (reconciliation?.sourceSongCounts[$1] ?? 0)
            }
            plog("📚 removing \(removedCount) song(s) from deleted/missing source(s): \(currentlyStaleSourceIDs)")
            for id in currentlyStaleSourceIDs {
                removeSourceLibraryData(id: id, purgePersistentCaches: false)
            }
        }
        let activeSourceIDs = Set(sourcesStore.sources.map(\.id))
        let staleRadioSourceIDs = Set(
            radioStationsStore.allStations.lazy
                .filter { $0.isServerMirror && !$0.isDeleted }
                .compactMap(\.sourceID)
        ).subtracting(activeSourceIDs)
        radioStationsStore.removeServerMirrors(forSourceIDs: staleRadioSourceIDs)
        if let reconciliation {
            sourcesStore.reconcileLocalSongCounts(reconciliation.sourceSongCounts)
        }
        migrateSourceDirectoryDisplayNames()
        #if os(iOS) || os(macOS)
        localReferenceRefresh.start()
        #endif

        CloudKVSSync.shared.register(key: CloudKVSKey.lyricsFontScale) { }
        CloudKVSSync.shared.register(key: CloudKVSKey.lyricsTranslationFontScale) { }
        CloudKVSSync.shared.register(key: CloudKVSKey.recentSearches) { }
        CloudKVSSync.shared.register(key: CloudKVSKey.aiRecommendationIntents) { }
        CloudKVSSync.shared.register(key: CloudKVSKey.aiRecommendationHiddenPresets) { }
        CloudKVSSync.shared.register(key: CloudKVSKey.aiRecommendationSelectedIntent) { }
        CloudKVSSync.shared.register(key: CloudKVSKey.aiRecommendationPresetOverrides) { }
        CloudKVSSync.shared.register(key: CloudKVSKey.aiRecommendationScenes) { }
        // 手动的专辑分类在几台设备之间同步。
        ReleaseCategoryCloudSync.shared.start()
        // 旧版单个动态封面服务地址搬进动态封面源列表:赶在同步登记之前,只算本机的值,
        // 云端已有别的设备改过的列表时照样以云端为准。
        AnimatedArtworkPreferences.migrateLegacyMotionArtworkEndpoint()
        InterfaceLayoutSync.shared.start()
        startAppearanceColorSync()
        WidgetColorStyleMirror.start()
        _ = ArtistNameSettingsStore.shared
        // 删歌、删专辑、删音乐源时要跟着清掉视频动态封面的设置，监听得在第一次删除前就挂上。
        _ = MotionCoverStore.shared

        // Phase 3: Apple TV relay is opt-in. Starting its listeners after the
        // first frame preserves behavior without charging launch rendering.
        PhoneRelayServer.shared.startIfEnabled(
            sourceManager: sourceManager,
            sourcesStore: sourcesStore,
            library: musicLibrary
        )
        alwaysDownload.start()
        sourceManager.sweepInterruptedCacheDeletions()
        // 先让用账号绑定的 Plex 源跟上服务器的新地址，再去查服务器目录。
        plexServerLinks.startColdLaunchRefresh()
        serverCatalogAutoRefresh.startColdLaunchRefresh()
        // 服务器上新建的歌单不该等到用户想起来去手动扫一次曲库才出现(#142)。
        serverMirrorRefresh.startColdLaunchRefresh()
        Task {
            // 只等「可用」,不为它装歌曲模型;模型不在内存里时这一轮对不了,不进冷却(见 `refresh`)。
            await musicLibrary.whenUsable()
            await tingReaderProgressSync.refresh()
        }
        #if os(iOS) || os(macOS)
        // 收藏区跟着专辑 / 艺人的收藏调整顺序；改成「收藏」那一版的迁移也在这里做一次，再接上 iCloud。
        let collectionSources = sourcesStore
        FavoriteCollectionStore.shared.start(
            library: musicLibrary,
            sources: { [weak collectionSources] in collectionSources?.sources ?? [] }
        )
        // 电台清单订阅：等启动忙完再查哪些到期了，别和首屏抢网络。
        RadioSubscriptionService.shared.startAfterLaunch()
        scraperSettingsStore.refreshSubscriptionsAfterLaunch()
        // 播客：订阅读盘、按店面判定能用哪些入口，再刷新到期的节目。
        PodcastAvailabilityService.shared.start()
        PodcastStore.shared.nowPlayingEpisodeID = { [weak self] in self?.playerService.currentSong?.id }
        PodcastStore.shared.loadIfNeeded()
        #if DEBUG
        // 取证用:`PRIMUSE_DEBUG_PODCAST_AUTOPLAY=<节目名的一段,或 1>` 订阅读好后直接放这一档最新的一集,
        // 配合 `PRIMUSE_DEBUG_SHOW_PLAYER` 看播客的播放页。
        if let needle = ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_PODCAST_AUTOPLAY"] {
            Task { @MainActor [weak self] in
                let store = PodcastStore.shared
                for _ in 0..<50 where !store.isLoaded { try? await Task.sleep(for: .milliseconds(200)) }
                let show = store.shows.first { needle != "1" && $0.title.localizedCaseInsensitiveContains(needle) }
                let episodes = show.map { store.episodes(forShowID: $0.id) } ?? store.latestEpisodes(limit: 6, includeFinished: true)
                guard let first = episodes.first, let self else { return }
                await self.playerService.playPodcast(first, continuing: Array(episodes.dropFirst().prefix(5)))
            }
        }
        #endif
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(8))
            PodcastStore.shared.refreshAllIfDue()
        }
        #endif
        schedulePendingSourceCloudCleanupPropagation(delay: .seconds(1))
        Task { @MainActor [weak self] in
            guard let self else { return }
            // 只等「可用」:排上的收尾自己占用歌曲模型(见 `enqueuePostScanMaintenance`),没有排着的就不为它装模型。
            await self.musicLibrary.whenUsable()
            self.scanService.resumePostScanMaintenance(
                sourceManager: self.sourceManager, library: self.musicLibrary,
                sourceStore: self.sourcesStore, scraperService: self.scraperService
            )
        }
        didFinishDeferredStartup = true
        #if os(macOS)
        resumePendingLocalImportScanIfNeeded()
        refreshAppleMusicLocalLibrarySources()
        #endif
        let finishedAt = ProcessInfo.processInfo.systemUptime
        plog(String(
            format: "🚀 deferred startup total=%.0fms restore=%.0fms maintenance=%.0fms",
            (finishedAt - startedAt) * 1_000,
            (restoreFinishedAt - startedAt) * 1_000,
            (finishedAt - restoreFinishedAt) * 1_000
        ))
    }

    private func restoreLaunchPlayback(sourceIDs: Set<String>) async {
        await playerService.restorePlaybackSessionIfAvailable(
            startupSourceIDs: sourceIDs,
            radioStations: radioStationsStore.allStations
        )
        playerService.autoplayRestoredSessionIfEnabled()
    }

    /// 曲库目录要的源显示名(与 Mac 歌曲列表「按来源」排序用的同一份)。
    private static func catalogSourceNames(_ sources: [MusicSource]) -> [String: String] {
        Dictionary(sources.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    /// 网盘(按文件 ID 寻址)每个扫描根的名字:源 ID → 扫描目录 → 名字,不知道为空串。
    /// 扫描索引里没有扫描根这一行,用户直接勾了书的目录时,分书只能靠它认出这本书
    /// (`SpokenWordBookItemFolders.rootNames`)。和文件夹页一样,本机浏览时记下的名字优先,
    /// 其次是随源保存、经 iCloud 同步的名字。
    private static func spokenWordScanRootNames(_ sources: [MusicSource]) -> [String: [String: String]] {
        var result: [String: [String: String]] = [:]
        for source in sources where !source.isDeleted && source.type.usesOpaqueDirectoryIdentifiers {
            let directories = source.scannedDirectories
            guard !directories.isEmpty else { continue }
            let browsed = CloudDirectoryNameStore.displayNames(for: source.id)
            var names: [String: String] = [:]
            for directory in directories {
                let candidates = [browsed[directory], source.scannedDirectoryDisplayNames[directory]]
                if let name = candidates.lazy
                    .compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) })
                    .first(where: { !$0.isEmpty }) {
                    names[directory] = name
                }
            }
            let roots = SpokenWordFolderTopology.scanRootNames(scannedDirectories: directories, displayNames: names)
            if !roots.isEmpty { result[source.id] = roots }
        }
        return result
    }

    /// 扫描根的名字只在源和本机目录名里,不在扫描索引里:名字变了(选择目录页存下、
    /// iCloud 同步来)而索引没变时,重送一次网盘目录。没变就不动,不为每次源变更整份重建。
    private func republishSpokenWordScanRootsIfChanged() {
        let roots = Self.spokenWordScanRootNames(sourcesStore.allSources)
        guard roots != publishedSpokenWordScanRootNames else { return }
        publishedSpokenWordScanRootNames = roots
        scanService.folderHierarchyChangeHandler?()
    }

    private func migrateSourceDirectoryDisplayNames() {
        #if os(iOS) || os(macOS)
        for source in sourcesStore.sources where source.type.isCloudDrive {
            let selected = Set(source.scannedDirectories)
            guard !selected.isEmpty else { continue }
            var names = source.scannedDirectoryDisplayNames.filter { selected.contains($0.key) }
            for (path, name) in CloudDirectoryNameStore.displayNames(for: source.id)
                where selected.contains(path) && !name.isEmpty {
                names[path] = name
            }
            for item in scanService.libraryFolderSyncIndex(for: source.id).values
                where selected.contains(item.path) {
                if let name = item.displayName, !name.isEmpty {
                    names[item.path] = name
                }
            }
            sourcesStore.mergeDirectoryDisplayNames(names, sourceID: source.id)
        }
        #endif
    }

    #if os(macOS)
    /// Revalidate legacy imports after restoring playback so authoritative
    /// removals also reach the recovered queue. Unreadable files are retained
    /// by the connector; only a completed inventory can remove old rows.
    private func refreshAppleMusicLocalLibrarySources() {
        if let host = musicLibrary.catalogHost, host.revisions.isReadable {
            // 目录可读时「这个源有没有歌」按源查一次 EXISTS,不再整库过一遍。
            let reader = host.reader
            let sources = sourcesStore.allSources.filter {
                $0.type == .appleMusicLibrary && $0.isEnabled && !$0.isDeleted
            }
            Task { @MainActor [weak self] in
                for source in sources {
                    guard let self else { return }
                    let hasSongs: Bool
                    do {
                        hasSongs = try await reader.containsSongs(sourceID: source.id)
                    } catch {
                        plog("📚 catalog containsSongs failed, using memory: \(error)")
                        hasSongs = self.musicLibrary.songs.contains(where: { $0.sourceID == source.id })
                    }
                    guard hasSongs, self.scanService.scanStates[source.id]?.isScanning != true else { continue }
                    self.scanService.scanSource(
                        source,
                        sourceManager: self.sourceManager,
                        library: self.musicLibrary,
                        sourceStore: self.sourcesStore
                    )
                }
            }
            return
        }
        for source in sourcesStore.allSources where source.type == .appleMusicLibrary
            && source.isEnabled && !source.isDeleted {
            guard musicLibrary.songs.contains(where: { $0.sourceID == source.id }),
                  scanService.scanStates[source.id]?.isScanning != true else { continue }
            scanService.scanSource(
                source,
                sourceManager: sourceManager,
                library: musicLibrary,
                sourceStore: sourcesStore
            )
        }
    }
    #endif

    private var localImportResumeTask: Task<Void, Never>?

    /// iOS resumes in a background execution window to keep large unfinished
    /// imports out of the launch path. macOS can resume after startup settles.
    func resumePendingLocalImportScanIfNeeded() {
        guard localImportResumeTask == nil else { return }
        localImportResumeTask = Task { [weak self] in
            guard let self else { return }
            defer { self.localImportResumeTask = nil }
            await self.resumePendingLocalImportScan()
        }
    }

    private func resumePendingLocalImportScan() async {
        #if os(iOS) || os(macOS)
        // Stage 2b: 库还在准备时 `library.song(id:)` 对每一行检查点都返回 nil,
        // 续扫会把整份检查点重新播种一遍, 并把源的 songCount 写成 0。守卫放在
        // 入口, 后台 settle、非 iOS 的 .active 与 drain 三个调用方一起覆盖。
        // 6c: 歌曲模型放掉了(可用)时照样判有没有活(时长问曲库目录),有活才在起扫描前占用模型。
        // DL3: 还不可用时等「可用」(不装模型的启动里等就绪就是等到有人装模型),开关关着时与等就绪相同。
        guard musicLibrary.isUsable else {
            musicLibrary.onUsable { [weak self] in
                self?.resumePendingLocalImportScanIfNeeded()
            }
            return
        }
        #if os(macOS)
        guard didFinishDeferredStartup, LocalImportService.hasPendingScan else { return }
        #endif
        guard let sourceID = LocalImportService.existingSourceID else { return }
        guard scanService.scanStates[sourceID]?.isScanning != true else { return }
        let hasPendingCheckpoint = scanService.scanStates[sourceID]?.hasPendingWork == true
        let hasPendingScan = LocalImportService.hasPendingScan

        let source: MusicSource
        if let existing = sourcesStore.source(id: sourceID) {
            guard existing.isEnabled, !existing.isDeleted, LocalImportService.isManagedSource(existing) else { return }
            if !hasPendingScan && !hasPendingCheckpoint {
                guard let incomplete = await Self.sourceHasIncompleteDurations(sourceID, library: musicLibrary) else {
                    // 模型不在、目录也答不了:等装好再来(与以前相同)。
                    musicLibrary.onReady { [weak self] in self?.resumePendingLocalImportScanIfNeeded() }
                    return
                }
                guard incomplete else { return }
            }
            guard !Task.isCancelled,
                  let current = sourcesStore.source(id: sourceID), current.isEnabled, !current.isDeleted,
                  LocalImportService.isManagedSource(current),
                  scanService.scanStates[sourceID]?.isScanning != true else { return }
            do {
                if current.basePath != LocalImportService.musicDirectory.path {
                    try sourcesStore.updateDurably(sourceID) { $0.basePath = LocalImportService.musicDirectory.path }
                }
                source = sourcesStore.source(id: sourceID) ?? current
            } catch { return }
        } else if LocalImportService.hasRecoverableCompleteFiles || hasPendingCheckpoint {
            let recovered = LocalImportService.makeSource(
                name: String(localized: "local_import_source_name")
            )
            do {
                try sourcesStore.addDurably(recovered)
                source = recovered
            } catch {
                plog("⛔ LocalImport: cold-start source recovery failed — \(error.localizedDescription)")
                return
            }
        } else {
            return
        }
        // 6c: 模型放掉了而有活:先占用把模型装回来(扫描自己的占用要模型在内存里才拿),到扫描排上为止。
        let modelHold: MusicLibrary.SongModelHold? = musicLibrary.isReady ? nil : await musicLibrary.holdSongModel(.scan)
        defer { modelHold?.end() }
        guard musicLibrary.isReady, !Task.isCancelled,
              scanService.scanStates[source.id]?.isScanning != true else { return }
        plog("📥 LocalImport: scheduling pending/interrupted local import scan")
        scanService.scanSource(
            source,
            snapshotExecutionContext: .background,
            sourceManager: sourceManager,
            library: musicLibrary,
            sourceStore: sourcesStore,
            scraperService: scraperService
        )
        #endif
    }

    private func observeSourceLifecycle() {
        let nc = NotificationCenter.default

        sourceLifecycleObserverTokens.append(
            nc.addObserver(forName: .primuseSourcesDidChange, object: nil, queue: .main) { [weak self] note in
                guard let self else { return }
                let changedSources = note.userInfo?["sources"] as? [String: MusicSource] ?? [:]
                let previousSources = note.userInfo?["previousSources"] as? [String: MusicSource] ?? [:]
                MainActor.assumeIsolated {
                    self.reconcileDisabledSourceIDs()
                    // 先把只换了线路的源的评分改绑到新指纹，再恢复发送；顺序反了，
                    // 待发送的评分会被当成换了账号丢掉。
                    for (sourceID, previous) in previousSources {
                        guard let current = changedSources[sourceID] else { continue }
                        self.serverRatingSync.sourceRouteDidChange(previous: previous, current: current)
                    }
                    self.serverRatingSync.resume()
                    SpokenWordStore.shared.updateFolderTagSources(self.sourcesStore.allSources)
                    self.republishSpokenWordScanRootsIfChanged()
                }
            }
        )
        // 选择目录页浏览时本机记下的网盘目录名,也是扫描根名字的来源之一。
        publishedSpokenWordScanRootNames = Self.spokenWordScanRootNames(sourcesStore.allSources)
        sourceLifecycleObserverTokens.append(
            nc.addObserver(forName: CloudDirectoryNameStore.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                MainActor.assumeIsolated {
                    self.republishSpokenWordScanRootsIfChanged()
                }
            }
        )

        sourceLifecycleObserverTokens.append(
            nc.addObserver(forName: .primuseSourceDidSoftDelete, object: nil, queue: .main) { [weak self] note in
                guard let self, let id = note.userInfo?["id"] as? String else { return }
                let capturedTombstone = note.userInfo?["source"] as? MusicSource
                // 这条墓碑是从 CloudKit 拉回来应用到本地的:云端已经有一模一样
                // 的记录,再走一次清理日志只会把它原样存回去,抬高 changeTag,
                // 逼所有其他设备再拉一遍。origin 必须在 Task 跳转之前同步读,
                // 跟 CloudKitSyncService 的观察者用同一份约定。
                let cameFromRemote = (note.userInfo?["origin"] as? String) == "remote"
                Task { @MainActor in
                    self.serverCatalogAutoRefresh.sourceWasDeleted(id)
                    let tombstone = capturedTombstone ?? self.sourcesStore.source(id: id)
                    if let tombstone, tombstone.isDeleted {
                        if cameFromRemote {
                            // 本地那一半照做:删除账本要留下这条墓碑,源列表也
                            // 要跟着对齐,只是不再往云端回写。
                            self.sourcesStore.registerDeletionTombstone(tombstone)
                        } else {
                            self.enqueueSourceCloudCleanup(tombstone)
                        }
                    }
                    // 只有“复制到 Primuse”的托管来源拥有沙箱副本；文件夹引用、
                    // File Provider 和远端来源都只移除资料库记录，不碰源文件。
                    self.removeSourceLibraryData(
                        id: id,
                        purgePersistentCaches: true,
                        removeImportedFiles: tombstone.map {
                            LocalImportService.isManagedSource($0)
                        } ?? false,
                        uploadSourcesSnapshot: true
                    )
                }
            }
        )

        sourceLifecycleObserverTokens.append(
            nc.addObserver(forName: .primuseSourceDidDelete, object: nil, queue: .main) { [weak self] note in
                guard let self, let id = note.userInfo?["id"] as? String else { return }
                let capturedTombstone = note.userInfo?["source"] as? MusicSource
                Task { @MainActor in
                    self.serverCatalogAutoRefresh.sourceWasDeleted(id)
                    // The row may already be gone from SourcesStore. The
                    // notification carries its last tombstone so the delayed
                    // soft-delete propagation cannot be lost.
                    if let tombstone = capturedTombstone, tombstone.isDeleted {
                        self.enqueueSourceCloudCleanup(tombstone)
                    }
                    // 永久删除(回收站清空 / 30 天清理 / CloudKit 远端永久删 echo)。
                    // 托管副本通常已在软删时回收, 这里幂等兜底；引用来源始终
                    // 保留其原始文件。
                    self.removeSourceLibraryData(
                        id: id,
                        purgePersistentCaches: true,
                        removeImportedFiles: capturedTombstone.map {
                            LocalImportService.isManagedSource($0)
                        } ?? false,
                        uploadSourcesSnapshot: capturedTombstone?.isDeleted == true
                    )
                }
            }
        )

        sourceLifecycleObserverTokens.append(
            nc.addObserver(forName: .primuseSourceTombstoneDidSync, object: nil, queue: .main) { [weak self] note in
                guard let self, let id = note.userInfo?["id"] as? String else { return }
                Task { @MainActor in
                    self.acknowledgeSourceTombstoneUpload(sourceID: id)
                }
            }
        )
    }

    /// Source enablement is synced independently from the library snapshot.
    /// Keep the in-memory visibility projection current on every device while
    /// leaving the canonical playback queue intact. The player only discards
    /// prepared successors whose source availability changed; audible current
    /// playback is deliberately preserved.
    private func reconcileDisabledSourceIDs() {
        // Apple Music 的"已添加"状态跟停用状态走同一条源变更通知:移除之后
        // 它的镜像歌单必须当场从资料库里消失, 而不是等清理线程跑完。
        let appleMusicInstalled = AppleMusicSourcePolicy.isInstalled(
            activeSourceIDs: Set(sourcesStore.sources.map(\.id))
        )
        let appleMusicWasInstalled = musicLibrary.appleMusicSourceInstalled
        musicLibrary.updateAppleMusicSourceInstalled(appleMusicInstalled)
        musicLibrary.updateCatalogSourceNames(Self.catalogSourceNames(sourcesStore.sources))
        // 从回收站恢复、或者别的设备把这个源同步过来, 跟手动添加是同一件事:
        // 源一回来就重新拉一次资料库, 否则用户看到一个空的 Apple Music 源。
        if appleMusicInstalled, !appleMusicWasInstalled {
            appleMusicLibrary.sync()
        }
        let previous = pendingDisabledSourceIDs ?? musicLibrary.disabledSourceIDs
        let current = Set(
            sourcesStore.sources.lazy.filter { !$0.isEnabled }.map(\.id)
        )
        guard previous != current else { return }

        // 整库可见缓存在后台重算:几万首时同步算要几百毫秒,开关一次源界面就停一下。
        // 落地之前资料库仍按旧的停用集合显示;更新的一次请求会让这一次作废。
        pendingDisabledSourceIDs = current
        let appliedBefore = musicLibrary.disabledSourceIDs
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.musicLibrary.updateDisabledSourceIDsInBackground(current)
            if self.pendingDisabledSourceIDs == current { self.pendingDisabledSourceIDs = nil }
            // 播放器、回填、Apple Music 同步都按曲库里的停用集合判断,等它落地再通知。
            let applied = self.musicLibrary.disabledSourceIDs
            let changed = appliedBefore.symmetricDifference(applied)
            guard !changed.isEmpty else { return }
            self.playerService.sourceAvailabilityDidChange(for: changed)
            for sourceID in changed {
                self.metadataBackfill.sourceAvailabilityChanged(forSourceID: sourceID)
            }
            if changed.contains(AppleMusicLibraryService.systemSourceID) {
                if applied.contains(AppleMusicLibraryService.systemSourceID) {
                    self.appleMusicLibrary.cancel()
                } else {
                    self.appleMusicLibrary.sync()
                }
            }
        }
        // 停用(只作用于这台设备,别的设备的启用状态不会经 iCloud 改到这里)
        // 名下的离线批量 / 单曲下载 / 后台音频与 MV 缓存都要停掉。启用方向
        // 不做任何事, 与手动路径一致。
        for sourceID in current.subtracting(previous) {
            sourceManager.sourceAvailabilityDidChange(sourceID: sourceID, isEnabled: false)
        }
    }

    /// Apple Music 音乐源的记录。ID 固定, 所以之前移除过再加回来时, 旧的墓碑
    /// 会被这一次写入直接顶掉, 同步过的歌也还能按 sourceID 对上。
    /// 「颜色和图标」里的颜色跟着 iCloud 走(#320)。`InterfaceLayoutSync` 只管存取,拉下来的值
    /// 要在这里交给内存里的设置和正在用的主题色。登记时就拉下来的值不发通知,所以先对一遍;
    /// 几个键一起变时会连着来几条通知,合成一次。
    private func startAppearanceColorSync() {
        applySyncedAppearanceColors()
        guard appearanceColorSyncObserver == nil else { return }
        appearanceColorSyncObserver = NotificationCenter.default.addObserver(
            forName: CloudKVSSync.externalChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, let key = note.userInfo?["key"] as? String,
                  InterfaceLayoutSync.appearanceColorKeys.contains(key) else { return }
            MainActor.assumeIsolated { self.scheduleSyncedAppearanceColors() }
        }
    }

    private func scheduleSyncedAppearanceColors() {
        guard !appearanceColorSyncPending else { return }
        appearanceColorSyncPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.appearanceColorSyncPending = false
            self.applySyncedAppearanceColors()
        }
    }

    private func applySyncedAppearanceColors() {
        let theme = themeService
        #if os(iOS)
        let settings = ThemeColorSettings.shared
        let themeChanged = settings.reloadFromDefaults()
        if themeChanged {
            theme.setBaseAccent(settings.baseAccent)
            theme.setColorMode(settings.mode)
            theme.setCoverDrivenAmbient(settings.coverDrivenAmbient)
            ThemeColorSettings.publishBaseAccentToWidget(settings.fixedColor)
        }
        let themeFollowsCover = settings.mode == .automatic || settings.coverDrivenAmbient
        #else
        let preferences = MacUIPreferences.shared
        let themeChanged = preferences.reloadThemeFromDefaults()
        if themeChanged {
            theme.setBaseAccent(preferences.fixedBrandColor)
            theme.setColorMode(preferences.themeColorMode)
            theme.setCoverDrivenAmbient(preferences.coverDrivenAmbient)
        }
        let themeFollowsCover = preferences.themeColorMode == .automatic || preferences.coverDrivenAmbient
        #endif
        // 自定义背景色只换背景那一族颜色,不用重新取封面色。
        theme.reloadCustomBackdrop()
        let spaceTints = ListeningSpaceTintSettings.shared
        let tintsChanged = spaceTints.reloadFromDefaults()
        guard themeChanged || tintsChanged else { return }
        // 和在设置页里换色一样:要取封面色的对正在播的那首现取一次,不取的回到固定色。
        if let song = playerService.currentSong, themeFollowsCover || spaceTints.followsArtwork {
            theme.updateFromCoverArt(
                fileName: song.coverArtFileName,
                songID: song.id,
                appleMusicID: song.sourceID == AppleMusicLibraryService.systemSourceID ? song.filePath : nil
            )
        } else if themeChanged {
            theme.resetToDefault()
        }
    }

    var appleMusicSourceRecord: MusicSource {
        MusicSource(
            id: AppleMusicSourcePolicy.sourceID,
            name: "Apple Music",
            type: .appleMusic,
            authType: .none,
            isEnabled: true,
            songCount: 0
        )
    }

    /// 用户在"添加源"里选了 Apple Music:授权之后建源并立刻开始同步。这个源
    /// 没有主机、目录或凭据要填 —— 添加它本身就是"授权 + 开始同步"。
    func installAppleMusicSource() {
        sourcesStore.upsert(appleMusicSourceRecord)
        startAppleMusicSourceSync()
    }

    /// 源记录已经由调用方写进 SourcesStore, 这里只负责让同步立刻跑起来。
    func startAppleMusicSourceSync() {
        musicLibrary.updateAppleMusicSourceInstalled(true)
        appleMusicLibrary.sync()
    }

    /// Re-registers the station, book and podcast names Siri knows, both as
    /// App Shortcut values and as vocabulary. Source changes arrive many times
    /// a second during a scan, so only a different set is sent; `force`
    /// re-sends it once Siri permission has just been granted.
    ///
    /// 标签回填每隔数秒就发布一批结果。除去抖外还限制准备和注册的频率,
    /// 避免每批都触发系统重新查询所有快捷指令参数; 首次与授权后仍及时更新。
    func refreshSiriCatalog(force: Bool = false) {
        guard let delay = siriCatalogRefreshSchedule.request(
            at: ProcessInfo.processInfo.systemUptime,
            force: force
        ) else { return }
        scheduleSiriCatalogRefresh(after: delay)
    }

    private func scheduleSiriCatalogRefresh(after delay: TimeInterval) {
        siriCatalogRefreshTask?.cancel()
        siriCatalogRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            guard let force = self.siriCatalogRefreshSchedule.begin(
                at: ProcessInfo.processInfo.systemUptime
            ) else { return }
            var succeeded = false
            defer {
                let delay = self.siriCatalogRefreshSchedule.complete(
                    at: ProcessInfo.processInfo.systemUptime, succeeded: succeeded
                )
                self.siriCatalogRefreshTask = nil
                if let delay { self.scheduleSiriCatalogRefresh(after: delay) }
            }
            guard let books = await self.siriCatalogBookList(),
                  !Task.isCancelled else { return }
            let stations = self.siriShortcutRadioStations
            // 歌曲模型不在内存里、之前又一次都没算过节目清单:这一轮答不了,不登记(不把「没有本机播客」交给系统)。
            guard let shows = await self.siriCatalogPodcastShows() else { return }
            var signature = stations.map { "r\($0.id)\u{1F}\($0.name)" }
                + books.map { "b\($0.id)\u{1F}\($0.title)" }
                + shows.map { "p\($0.id)\u{1F}\($0.title)" }
            #if os(iOS)
            guard await self.refreshSiriSongs(), !Task.isCancelled else { return }
            let songInputs = self.siriShortcutSongs.map {
                ($0, self.musicLibrary.artistDisplayName(for: $0) ?? "")
            }
            let showsArtwork = SpotlightIndexService.showsArtwork
            signature += await Task.detached(priority: .utility) {
                songInputs.map { song, artist in
                    let cover = showsArtwork ? MetadataAssetStore.shared.readableDisplayCoverIdentity(
                        songID: song.id, reference: song.coverArtFileName
                    ) : nil
                    return "s\(song.id)\u{1F}\(song.title)\u{1F}\(artist)\u{1F}\(song.albumTitle ?? "")\u{1F}\(song.duration)\u{1F}\(cover ?? "")\u{1F}\(showsArtwork)"
                }
            }.value
            guard !Task.isCancelled else { return }
            #endif
            succeeded = true
            guard force || signature != self.siriRadioCatalogSignature else { return }
            self.siriRadioCatalogSignature = signature
            SiriMediaInteractionDonor.refreshCatalog(
                stationNames: stations.map(\.name),
                bookTitles: books.map(\.title),
                podcastTitles: shows.map(\.title)
            )
        }
    }

    #if os(iOS)
    func siriSongShortcutSuggestions() async -> [Song] {
        // 等的是「可用」:`refreshSiriSongs` 从曲库目录挑,不要歌曲模型在内存里。
        guard await musicLibrary.whenUsable(timeout: .seconds(8)),
              await refreshSiriSongs() else { return [] }
        return siriShortcutSongs
    }

    private func siriSongShortcutLimit(bookCount: Int) -> Int {
        let names = Bundle.main.object(forInfoDictionaryKey: "INAlternativeAppNames") as? [[String: Any]] ?? []
        return SiriSongCatalog.shortcutLimit(
            appNameCount: 1 + names.count,
            settingsCount: SettingsCatalog.available.filter(\.isPage).count,
            stationCount: siriShortcutRadioStations.count,
            bookCount: min(bookCount, SiriListeningCatalog.bookLimit),
            podcastCount: min(PodcastStore.shared.shows.count + siriLibraryPodcastShowCount, SiriListeningCatalog.podcastShowLimit)
        )
    }

    private func siriSongSuggestionInputs(limit: Int) -> SiriSongSuggestionCache.Inputs {
        SiriSongSuggestionCache.Inputs(
            libraryRevision: musicLibrary.musicSongsRevision,
            replacementToken: musicLibrary.songReplacementToken,
            visibleRevision: musicLibrary.visibleSongCollectionRevision,
            priorityIDs: musicLibrary.recentPlaybackSongIDsForSync
                + musicLibrary.songIDs(forPlaylist: MusicLibrary.likedSongsPlaylistID),
            limit: limit
        )
    }

    private func refreshSiriSongs() async -> Bool {
        // 等的是「可用」:歌从曲库目录上流式挑,不要歌曲模型在内存里。
        guard musicLibrary.isUsable else { return false }
        while !Task.isCancelled {
            guard let books = await siriCatalogBookList(), !Task.isCancelled else { return false }
            let inputs = siriSongSuggestionInputs(limit: siriSongShortcutLimit(bookCount: books.count))
            let selected: [Song]?
            if let reader = PlaybackCatalogAccess.reader(for: musicLibrary) {
                // 目录可读时在目录上流式挑(只留够格的优先歌与最新的那些),不交整库数组。挑法与先后无关
                // (优先歌按给的先后,其余按加入时间与 id),同交整库的结果;读失败时照旧挑内存里的整库 ——
                // 歌曲模型在内存里才有这份后备,不在时读失败就是这一轮答不了。
                // crash-pattern: allow legacy-library-api 只是读失败时的后备,共用存储不复制
                let fallback = musicLibrary.isReady ? musicLibrary.musicSongs : nil
                let unanswered = SiriSongSelectionFailure()
                selected = await siriSongSuggestions.songs(for: inputs) {
                    do {
                        return try await reader.read { catalog in
                            try SiriSongCatalog.shortcuts(priorityIDs: inputs.priorityIDs, limit: inputs.limit) { body in
                                try catalog.forEachSong(.visibleMusic) { _, song in body(song) }
                            }
                        }
                    } catch {
                        guard let fallback else {
                            plog("Siri song shortcuts: catalog read failed (\(error)); the song model is not loaded, skipping this round")
                            unanswered.mark()
                            return nil
                        }
                        plog("Siri song shortcuts: catalog read failed (\(error)); using the in-memory library")
                        return SiriSongCatalog.shortcuts(from: fallback, priorityIDs: inputs.priorityIDs, limit: inputs.limit)
                    }
                }
                // 查不到不是「一首都没有」:这一轮不换快捷指令里的歌,也不交给系统。
                if unanswered.isMarked { return false }
            } else if musicLibrary.isReady {
                // crash-pattern: allow legacy-library-api 目录读不了时照旧交整库
                selected = await siriSongSuggestions.songs(for: inputs, from: musicLibrary.musicSongs)
            } else {
                // 目录读不了、歌曲模型也不在内存里:这一轮答不了。
                return false
            }
            guard let currentBooks = await siriCatalogBookList(), !Task.isCancelled else { return false }
            // A source can disappear or metadata can land while selection runs.
            let current = siriSongSuggestionInputs(limit: siriSongShortcutLimit(bookCount: currentBooks.count))
            guard inputs == current, let selected else { continue }
            siriShortcutSongs = selected
            return true
        }
        return false
    }
    #endif

    /// 按「接着听」排好的前 50 本书;任务取消时返回 nil。
    private func siriCatalogBookList() async -> [SpokenWordBook]? {
        let store = SpokenWordStore.shared
        let inputs = SiriCatalogBookInputs(
            libraryRevision: musicLibrary.spokenWordContentRevision,
            storeRevision: store.revision
        )
        if let cached = siriCatalogBooks, cached.inputs == inputs { return cached.books }
        // 分书要整份有声条目。歌曲模型不在内存里时那份数组是空的:沿用上一次分好的书单(只是不跟着新的进度重排);
        // 一次都没分过就答不了(nil,调用方这一轮不登记),不为 Siri 的词表去装模型。
        // 6c: 一次都没分过(比如启动不装模型)时从曲库目录取章节来分,不为它装模型。
        guard musicLibrary.isReady || siriCatalogBooks == nil else { return siriCatalogBooks?.books }
        let chapters = musicLibrary.isReady
            ? musicLibrary.spokenWordSongs
            : await Self.songsOutsideTheModel(kind: .spokenWord, library: musicLibrary)
        guard let songs = chapters, !Task.isCancelled else { return nil }
        let positions = store.positions
        let finishedAt = store.finishedAt
        let worker = Task.detached(priority: .utility) { () throws -> [SpokenWordBook] in
            let items = try songs.map { song in
                try Task.checkCancellation()
                let stored = positions[song.id]
                return SpokenWordBookItem(
                    song: song,
                    knownDuration: stored?.duration,
                    position: stored?.position,
                    positionUpdatedAt: stored?.updatedAt,
                    finishedAt: finishedAt[song.id]
                )
            }
            return Array(SpokenWordBookGrouping.books(from: items).prefix(50))
        }
        let books = await withTaskCancellationHandler {
            try? await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard let books, !Task.isCancelled else { return nil }
        siriCatalogBooks = (inputs, books)
        return books
    }

    private func observeSiriRadioCatalog() {
        let center = NotificationCenter.default
        let refresh: @MainActor () -> Void = { [weak self] in
            self?.refreshSiriCatalog()
        }

        #if os(iOS)
        for name in [Notification.Name.primusePlaybackHistoryDidChange, .primusePlaylistsDidChange] {
            sourceLifecycleObserverTokens.append(
                center.addObserver(forName: name, object: nil, queue: .main) { _ in
                    Task { @MainActor in refresh() }
                }
            )
        }
        for name in [Notification.Name.primuseArtworkDidCache, .primuseArtworkDidInvalidate, .primuseArtworkContentEvicted] {
            sourceLifecycleObserverTokens.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                    let songID = note.object as? String
                    Task { @MainActor [weak self] in
                        guard let self, SpotlightIndexService.showsArtwork,
                              songID == nil || self.siriShortcutSongs.contains(where: { $0.id == songID }) else { return }
                        self.refreshSiriCatalog()
                    }
                }
            )
        }
        #endif

        sourceLifecycleObserverTokens.append(
            center.addObserver(
                forName: .primuseRadioStationsDidChange,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in refresh() }
            }
        )
        sourceLifecycleObserverTokens.append(
            center.addObserver(
                forName: .primuseSourcesDidChange,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in refresh() }
            }
        )
        refresh()
        // Books come with the library and podcasts from disk, both after launch.
        // 6c: 等「可用」就够(书单、节目单在模型不在内存里时从曲库目录取),不为 Siri 的词表把模型装回来。
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.musicLibrary.whenUsable()
            _ = await self.siriPodcastShowsWhenLoaded(timeout: .seconds(30))
            self.refreshSiriCatalog()
        }
    }

    private func observeApplicationActivity() {
        #if os(macOS)
        let becameActive = Notification.Name("NSApplicationDidBecomeActiveNotification")
        let resignedActive = Notification.Name("NSApplicationDidResignActiveNotification")
        let isCurrentlyActive = NSApplication.shared.isActive
        #elseif os(iOS)
        let becameActive = Notification.Name("UIApplicationDidBecomeActiveNotification")
        let resignedActive = Notification.Name("UIApplicationWillResignActiveNotification")
        let isCurrentlyActive = UIApplication.shared.applicationState == .active
        #else
        let becameActive = Notification.Name("UIApplicationDidBecomeActiveNotification")
        let resignedActive = Notification.Name("UIApplicationWillResignActiveNotification")
        let isCurrentlyActive = false
        #endif
        serverCatalogAutoRefresh.setApplicationActive(isCurrentlyActive)
        alwaysDownload.setApplicationActive(isCurrentlyActive)
        let nc = NotificationCenter.default
        sourceLifecycleObserverTokens.append(
            nc.addObserver(forName: becameActive, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.plexServerLinks.applicationDidBecomeActive()
                    self?.serverCatalogAutoRefresh.setApplicationActive(true)
                    await AudioCacheManager.shared.restoreOfflineEntriesIfCacheCleared()
                    self?.alwaysDownload.setApplicationActive(true)
                    self?.serverRatingSync.resume()
                    if self?.didCompleteDeferredStartup == true {
                        PendingTagWritebackStore.shared.scheduleAutomaticRetry(after: .seconds(8))
                    }
                    PendingServerPlaybackReportStore.shared.scheduleFlush(
                        reason: "became active",
                        after: .seconds(5),
                        minimumInterval: 60
                    )
                    #if os(iOS) || os(macOS)
                    // 每次回到前台查一次到期的清单订阅(启动后的等待结束前不算数)。
                    RadioSubscriptionService.shared.refreshDueSubscriptions()
                    self?.scraperSettingsStore.refreshSubscriptionsAfterLaunch()
                    PodcastStore.shared.refreshAllIfDue()
                    #endif
                    // New books and subscriptions reach Siri the next time the app is opened.
                    self?.refreshSiriCatalog()
                }
            }
        )
        sourceLifecycleObserverTokens.append(
            nc.addObserver(forName: resignedActive, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.serverCatalogAutoRefresh.setApplicationActive(false)
                    self?.alwaysDownload.setApplicationActive(false)
                    #if os(iOS)
                    RadioSubscriptionService.shared.suspendForBackground()
                    #endif
                    #if os(iOS) || os(macOS)
                    PodcastStore.shared.flush()
                    #endif
                }
            }
        )
    }

    private func enqueueSourceCloudCleanup(_ tombstone: MusicSource) {
        sourcesStore.registerDeletionTombstone(tombstone)
        // 这台设备单独关了同步的源只在本机删:不传墓碑、不改快照、不动云端凭据。
        guard sourcesStore.isCloudSyncEligible(tombstone) else {
            if pendingSourceCloudCleanups.removeValue(forKey: tombstone.id) != nil {
                persistPendingSourceCloudCleanups()
            }
            return
        }
        guard let intent = SourceCloudCleanupPolicy.coalescing(
            current: pendingSourceCloudCleanups[tombstone.id],
            tombstone: tombstone
        ) else { return }
        pendingSourceCloudCleanups[tombstone.id] = intent
        persistPendingSourceCloudCleanups()
        schedulePendingSourceCloudCleanupPropagation(delay: .milliseconds(400))
    }

    private func loadPendingSourceCloudCleanups() {
        guard let data = try? Data(contentsOf: sourceCloudCleanupJournalURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let intents = try? decoder.decode([SourceCloudCleanupIntent].self, from: data) else {
            plog("⛔ Source cloud cleanup journal is unreadable; preserving file for recovery")
            return
        }
        var removedDeviceLocalIntent = false
        for intent in intents where intent.tombstone.isDeleted {
            guard sourcesStore.isCloudSyncEligible(intent.tombstone) else {
                removedDeviceLocalIntent = true
                continue
            }
            sourcesStore.registerDeletionTombstone(intent.tombstone)
            if let current = pendingSourceCloudCleanups[intent.tombstone.id] {
                let currentClock = max(
                    current.tombstone.modifiedAt,
                    current.tombstone.deletedAt ?? .distantPast
                )
                let incomingClock = max(
                    intent.tombstone.modifiedAt,
                    intent.tombstone.deletedAt ?? .distantPast
                )
                var merged = incomingClock.timeIntervalSinceReferenceDate >= currentClock.timeIntervalSinceReferenceDate ? intent : current
                merged.needsMusicSourceTombstoneUpload = current.needsMusicSourceTombstoneUpload
                    || intent.needsMusicSourceTombstoneUpload
                merged.needsSourceSnapshotUpload = current.needsSourceSnapshotUpload
                    || intent.needsSourceSnapshotUpload
                merged.needsCredentialRemoval = current.needsCredentialRemoval
                    || intent.needsCredentialRemoval
                pendingSourceCloudCleanups[intent.tombstone.id] = merged
            } else {
                pendingSourceCloudCleanups[intent.tombstone.id] = intent
            }
        }
        if removedDeviceLocalIntent {
            persistPendingSourceCloudCleanups()
        }
        if !pendingSourceCloudCleanups.isEmpty {
            plog("⏳ Restored \(pendingSourceCloudCleanups.count) pending source cloud cleanup(s)")
            schedulePendingSourceCloudCleanupPropagation(delay: .seconds(1))
        }
    }

    private func persistPendingSourceCloudCleanups() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let intents = pendingSourceCloudCleanups.values.sorted {
            $0.tombstone.id < $1.tombstone.id
        }
        do {
            try FileManager.default.createDirectory(
                at: sourceCloudCleanupJournalURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try encoder.encode(intents)
            try data.write(to: sourceCloudCleanupJournalURL, options: .atomic)
        } catch {
            plog("⛔ Source cloud cleanup journal persist failed — \(error.localizedDescription)")
        }
    }

    private func schedulePendingSourceCloudCleanupPropagation(delay: Duration) {
        guard !pendingSourceCloudCleanups.isEmpty,
              sourceCloudCleanupPropagationTask == nil else { return }
        sourceCloudCleanupPropagationTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            let madeProgress = await self.propagatePendingSourceCloudCleanups()
            self.sourceCloudCleanupPropagationTask = nil
            if !self.pendingSourceCloudCleanups.isEmpty {
                if madeProgress {
                    self.sourceCloudCleanupFailureStreak = 0
                } else {
                    self.sourceCloudCleanupFailureStreak = min(
                        self.sourceCloudCleanupFailureStreak + 1,
                        6
                    )
                }
                let retrySeconds = min(
                    30 * 60,
                    30 * (1 << self.sourceCloudCleanupFailureStreak)
                )
                self.schedulePendingSourceCloudCleanupPropagation(
                    delay: .seconds(retrySeconds)
                )
            } else {
                self.sourceCloudCleanupFailureStreak = 0
            }
        }
    }

    private func acknowledgeSourceTombstoneUpload(sourceID: String) {
        guard let current = pendingSourceCloudCleanups[sourceID] else { return }
        pendingSourceCloudCleanups[sourceID] = SourceCloudCleanupPolicy.applying(
            musicSourceTombstoneUploaded: true,
            sourceSnapshotUploaded: false,
            credentialRemoved: false,
            to: current
        )
        persistPendingSourceCloudCleanups()
    }

    private func propagatePendingSourceCloudCleanups() async -> Bool {
        let original = pendingSourceCloudCleanups
        let snapshot = pendingSourceCloudCleanups.values.sorted {
            $0.tombstone.id < $1.tombstone.id
        }
        for intent in snapshot {
            let sourceID = intent.tombstone.id
            if !sourcesStore.syncsViaICloud(sourceID) || SourceCloudCleanupPolicy.isSuperseded(
                intent,
                by: sourcesStore.source(id: sourceID)
            ) {
                pendingSourceCloudCleanups.removeValue(forKey: sourceID)
                persistPendingSourceCloudCleanups()
                continue
            }

            if intent.needsMusicSourceTombstoneUpload {
                _ = cloudSync.enqueueSourceTombstoneForCleanup(id: sourceID)
            }

            let sourceSnapshotUploaded: Bool
            if intent.needsSourceSnapshotUpload, CloudSyncChannel.isEnabled(.sources) {
                sourceSnapshotUploaded = await LibrarySnapshotSync.shared.uploadSourcesOnly(
                    includingTombstones: [intent.tombstone]
                )
            } else {
                sourceSnapshotUploaded = !intent.needsSourceSnapshotUpload
            }

            // A restore can happen while the snapshot request is suspended.
            // Re-check before applying irreversible credential cleanup.
            if SourceCloudCleanupPolicy.isSuperseded(
                intent,
                by: sourcesStore.source(id: sourceID)
            ) {
                pendingSourceCloudCleanups.removeValue(forKey: sourceID)
                persistPendingSourceCloudCleanups()
                continue
            }

            let credentialRemoved: Bool
            if intent.needsCredentialRemoval {
                credentialRemoved = await LibrarySnapshotSync.shared
                    .removeCredentialFromCloud(forSourceID: sourceID)
            } else {
                credentialRemoved = true
            }
            guard let current = pendingSourceCloudCleanups[sourceID] else { continue }
            let sameTombstone = current.tombstone == intent.tombstone
            let updated = SourceCloudCleanupPolicy.applying(
                musicSourceTombstoneUploaded: false,
                sourceSnapshotUploaded: sameTombstone && sourceSnapshotUploaded,
                credentialRemoved: credentialRemoved,
                to: current
            )
            if updated != current {
                pendingSourceCloudCleanups[sourceID] = updated
                persistPendingSourceCloudCleanups()
            }
        }
        return pendingSourceCloudCleanups != original
    }

    private func removeSourceLibraryData(
        id: String,
        purgePersistentCaches: Bool,
        removeImportedFiles: Bool = false,
        uploadSourcesSnapshot: Bool = false
    ) {
        // Stop source-specific work immediately, but coalesce the expensive
        // library/cache cleanup. Rapidly removing many 10K-song sources used
        // to run the complete O(librarySize) pipeline once per source.
        scanService.cancelScan(for: id)
        scanService.removeCheckpoint(for: id)
        scanService.removeSynologyAPI(for: id)
        var request = pendingSourceCleanup[id] ?? SourceCleanupRequest()
        request.purgePersistentCaches = request.purgePersistentCaches || purgePersistentCaches
        request.removeImportedFiles = request.removeImportedFiles || removeImportedFiles
        request.uploadSourcesSnapshot = request.uploadSourcesSnapshot || uploadSourcesSnapshot
        pendingSourceCleanup[id] = request

        sourceCleanupTask?.cancel()
        sourceCleanupTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(400))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            await self.flushPendingSourceCleanup()
        }
    }

    private func flushPendingSourceCleanup() async {
        let requests = pendingSourceCleanup
        pendingSourceCleanup.removeAll(keepingCapacity: true)
        sourceCleanupTask = nil
        guard !requests.isEmpty else { return }

        let sourceIDs = Set(requests.keys)
        let removedSongIDs = await musicLibrary.removeSongsForSources(sourceIDs)
        // 有声书架的启动快照里可能有这个源的书名, 跟着删; 下次分好组再记。
        SpokenWordShelfStartupStore.shared.clear()
        await metadataBackfill.discardWorkNow(
            forSourceIDs: sourceIDs,
            knownSongIDs: removedSongIDs
        )
        musicLibrary.pruneServerPlaylistMirrors(forSourceIDs: sourceIDs)
        // 移除 Apple Music 源要连同步来的歌单一起清:「Apple Music 资料库」
        // 全集镜像和用户歌单镜像都不属于服务端歌单前缀, 不会被上面那一步带走。
        if sourceIDs.contains(AppleMusicSourcePolicy.sourceID) {
            appleMusicLibrary.sourceWasRemoved()
            musicLibrary.pruneAppleMusicMirrorPlaylists()
        }
        radioStationsStore.removeServerMirrors(forSourceIDs: sourceIDs)
        sourcesStore.resetLocalScanState(for: sourceIDs)

        let cachePurgeIDs = Set(requests.compactMap { id, request in
            request.purgePersistentCaches ? id : nil
        })
        sourceManager.deleteSourceCaches(sourceIDs: cachePurgeIDs)

        for (id, request) in requests {
            if request.removeImportedFiles {
                removeImportedLocalFilesIfNeeded(sourceID: id)
            }
        }

        // The durable intent was captured by the lifecycle notification before
        // this debounce. Do not query SourcesStore here: an immediate permanent
        // delete has legitimately removed the row by now.
        if requests.values.contains(where: \.uploadSourcesSnapshot) {
            schedulePendingSourceCloudCleanupPropagation(delay: .zero)
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            for id in sourceIDs {
                await self.sourceManager.removeConnector(for: id)
            }
        }
    }

    /// 回收 iOS「本地音乐」源在沙箱 Documents/LocalMusic 的原始拷贝。三道闸:
    /// ① id 必须等于本设备的 `LocalImportService.sourceID` —— macOS 用户文件夹源
    ///    的 id 是随机 UUID, 永不命中, 故对其 basePath(沙箱外用户目录)恒 no-op;
    ///    CloudKit 把他设备本地源记录 echo 过来时其 id 也 ≠ 本机 sourceID(每设备
    ///    独立), 同样不命中 —— 安全严格依赖「sourceID 每设备独立」这一前提。
    /// ② 当前不存在活跃(未软删)的同 id 记录 —— 防「软删 → 再次导入复用同 id →
    ///    对回收站旧记录彻底删除」时误删刚导入的活跃音频。
    /// ③ 目标用运行时常量 musicDirectory(不用可被 CloudKit 改写的 source.basePath),
    ///    且必须落在沙箱 Documents 子树内、目录名恰为 LocalMusic。
    /// 删大目录放后台, 避免卡主线程。
    private func removeImportedLocalFilesIfNeeded(sourceID: String) {
        guard sourceID == LocalImportService.existingSourceID else { return }
        guard !sourcesStore.allSources.contains(where: { $0.id == sourceID && !$0.isDeleted }) else { return }
        let fm = FileManager.default
        let importDir = LocalImportService.musicDirectory.standardizedFileURL
        let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)[0].standardizedFileURL
        guard importDir.path.hasPrefix(documents.path + "/"),
              importDir.lastPathComponent == "LocalMusic",
              fm.fileExists(atPath: importDir.path) else { return }
        // 原子 rename 到临时名后再后台删:删除可能耗时(几 GB), 而紧接着的「再次
        // 导入」复用同一个 LocalMusic 目录。先把旧目录搬走, 再导入就会
        // ensureMusicDirectory 新建干净目录, 不与后台删除竞争 / 被误删。
        let trash = documents.appendingPathComponent(".LocalMusic-deleting-\(UUID().uuidString)")
        guard (try? fm.moveItem(at: importDir, to: trash)) != nil else { return }
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: trash)
        }
    }

    private func reconcileDeletedSourceSongs() {
        let knownSourceIDs = Set(sourcesStore.allSources.map(\.id))
        let deletedSourceIDs = Set(sourcesStore.allSources.lazy.filter(\.isDeleted).map(\.id))
        let sourceSongCounts = musicLibrary.songCountsBySourceID()
        let missingSourceIDs = Set(sourceSongCounts.keys).subtracting(knownSourceIDs)
        let staleSourceIDs = deletedSourceIDs.union(missingSourceIDs)
        let staleSourceIDsWithSongs = staleSourceIDs.filter { (sourceSongCounts[$0] ?? 0) > 0 }

        guard !staleSourceIDsWithSongs.isEmpty else { return }
        let removedCount = staleSourceIDsWithSongs.reduce(0) { $0 + (sourceSongCounts[$1] ?? 0) }
        plog("📚 removing \(removedCount) song(s) from deleted/missing source(s): \(staleSourceIDsWithSongs)")
        for id in staleSourceIDsWithSongs {
            removeSourceLibraryData(id: id, purgePersistentCaches: false)
        }
    }

    /// Source-card counts are local derived state, not authoritative cloud
    /// data. Rebuild them from the library both at launch and whenever a
    /// library snapshot/replacement lands so an old scan count cannot masquerade
    /// as the number of songs currently available on this device.
    private func reconcileSourceSongCounts() {
        // 曲库没装好时每个源数出来都是 0:不拿它覆盖源卡片上存着的数。装好时歌曲表一变,这里会再来一次。
        guard musicLibrary.isReady else { return }
        sourcesStore.reconcileLocalSongCounts(musicLibrary.songCountsBySourceID())
    }

    private func scheduleSourceSongCountReconciliation() {
        sourceCountReconciliationTask?.cancel()
        sourceCountReconciliationTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.sourceCountReconciliationTask = nil
            self.reconcileSourceSongCounts()
        }
    }

    /// 启动时只恢复上次中断的 Spotlight 工作；已确认干净的 manifest 不再
    /// 全库核对。之后 library token 翻动只提交新增、修改和删除的条目。
    /// Observation 自动 re-arm,跟 MacMenuBarController 的 observePlayerState
    /// 是同一个模式。
    private func observeSpotlightSynchronization() {
        let library = self.musicLibrary
        let index = self.spotlightIndex
        // 等 CloudKit 先拉一拨远端歌单 / 设置，服务自身还会再做一次去抖。
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            // Stage 2: 这条定时器可能早于库发布。空模型会让恢复中的同步把整份
            // Spotlight 索引当成"全部已删除"提交掉, 发布后再全量重建一遍。
            library.onReady { index.synchronizeIfNeeded(library: library) }
        }

        // Stage 2b: token 观察者同样要等发布。同步启动时这次 revision bump
        // 发生在 `MusicLibrary.init` 内部(观察者还没装), 干净的 manifest 因此
        // 能跨启动保持干净; 异步路径下 bump 挪到了发布那一刻, 装在发布之前
        // 就等于每次冷启动都把索引标脏, 再在下一个后台窗口跑一次整库比对。
        library.onReady { [weak self] in
            self?.observeSpotlightLibraryToken(library: library, index: index)
        }

        // 「下载全部封面和歌词」存下了新封面:曲库没变,但搜索结果该换上封面了。
        sourceManager.onCompanionArtworkDownloaded = { [weak library, weak index] in
            guard let library, let index else { return }
            index.artworkAvailabilityChanged(library: library)
        }
    }

    private func observeSpotlightLibraryToken(
        library: MusicLibrary,
        index: SpotlightIndexService
    ) {
        withObservationTracking {
            _ = library.spotlightIndexRevision
            _ = library.playlistCollectionRevision
        // self 必须写进外层捕获列表:内层 Task 单独写 [weak self] 只管住了 Task,
        // 外层这个 onChange 闭包仍然隐式强引用 self,等于观察链把 AppServices 钉住。
        } onChange: { [weak self, weak library, weak index] in
            SpotlightIndexService.persistLibraryChangePending()
            Task { @MainActor in
                guard let self, let library, let index else { return }
                index.scheduleSynchronization(library: library)
                #if os(iOS)
                self.refreshSiriCatalog()
                #endif
                self.scheduleSourceSongCountReconciliation()
                self.observeSpotlightLibraryToken(library: library, index: index)
            }
        }
    }

    /// 把 `PrimuseIntentBridge` 的闭包指向真实的 player / library。Widget
    /// extension / Shortcuts / Control Center 触发 intent 时,系统会把
    /// `AudioPlaybackIntent.perform()` 路由到主 app 进程(必要时唤醒),
    /// 这里注入的闭包就跑起来了。
    private func wireIntentBridge() {
        let bridge = PrimuseIntentBridge.shared
        let player = self.playerService
        let library = self.musicLibrary

        bridge.togglePlayPause = { player.togglePlayPause() }
        bridge.setPlaying = { desired in
            // 状态对齐: 想播放且当前没播 → toggle 一下; 想暂停且当前在播 → toggle。
            // 已经对齐就别动 (避免来回开停)。
            if desired != player.isPlaybackActive { player.togglePlayPause() }
        }
        bridge.next = { source in await player.next(caller: "AppIntent.\(source)") }
        bridge.previous = { source in await player.previous(caller: "AppIntent.\(source)") }
        bridge.skipBackward = {
            player.skipSpokenWordBackward()
            player.updatePlaybackState()
        }
        bridge.skipForward = {
            player.skipSpokenWordForward()
            player.updatePlaybackState()
        }
        bridge.resumeSpokenWordBook = { [self] bookID in
            await awaitLibraryForIntent()
            guard let start = await spokenWordBookStartAnswering(bookID: bookID) else { return false }
            await player.play(queue: start.songs, startingAt: start.index)
            return true
        }
        // 小组件上点的正是播放器里这一集 / 这本书时, 它就是播放键: 在播就暂停, 停着就原地接着播,
        // 不重新装队列 (那样要重新加载)。还在连接、缓冲的不动, 免得一点又停了。
        func togglePlaybackOfCurrent(_ isCurrent: Bool) -> Bool {
            guard isCurrent, !player.isLiveRadio else { return false }
            if player.isPlaybackActive {
                player.pause()
            } else if !player.isPlaying, !player.isLoading {
                player.resume()
            }
            return true
        }
        bridge.togglePlaybackIfCurrentItem = { id in
            togglePlaybackOfCurrent(player.currentSong?.id == id)
        }
        // 停着的正是这本书时也先看别的设备是不是已经听到了另一章,有就从那章接着播。
        bridge.togglePlaybackIfCurrentBook = { bookID in
            // 小组件可能还拿着这本书读出标签之前的 id。
            guard player.currentBookID == library.currentSpokenWordBookID(for: bookID), !player.isLiveRadio else {
                return false
            }
            if !player.isPlaybackActive, !player.isPlaying, !player.isLoading {
                player.resumeCurrentSpokenWordBook()
                return true
            }
            return togglePlaybackOfCurrent(true)
        }
        bridge.restorePlaybackSession = { [self] in
            await awaitPlaybackSessionRestore()
        }
        bridge.hasLoadedPlayback = { player.currentSong != nil }
        bridge.playIfStopped = {
            guard player.currentSong != nil, !player.isPlaying, !player.isLoading else { return }
            player.resume()
        }
        bridge.resumePlayback = { [self] in
            guard await awaitPlaybackSessionRestore() else { return false }
            player.resume()
            return true
        }

        bridge.playSong = { [self] title, artist in
            // 空歌名不是"库里没有这首歌"。快捷指令把 Title 留空跑一次就会走到
            // 这里,原先照样回"No matching song in your library.",用户根本看不
            // 出是自己没给歌名。
            guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .missingTitle
            }
            let libraryIsUsable = await awaitLibraryForIntent()
            let query = SiriMediaSearchQuery(
                kind: .song,
                mediaName: title,
                artistName: artist
            )
            // 歌曲先挑;只有书里的章节叫这个名字时,才去书里从那一章接着听。点名要一段环境音
            // (「用 Primuse 放雨声」)时最后在环境音里找,找到了照样循环着放。
            // 目录可读时只取可能命中的歌(主线程外流式挑出),同交整库的结果。
            // 6c: 歌曲模型不在内存里时有声条目、环境音也从曲库目录取候选,不装模型。
            let musicCandidates = await SiriLibrarySongs.candidates(for: query, in: .music, library: library)
            let spokenWordCandidates = await Self.spokenWordSongsForIntent(query, library: library)
            var found = SiriMediaSearchResolver.resolvePreferringMusic(
                query: query,
                musicSongs: musicCandidates,
                spokenWordSongs: spokenWordCandidates
            )
            if found == nil {
                found = SiriMediaSearchResolver.resolvePreferringMusic(
                    query: query,
                    musicSongs: await Self.ambientSongsForIntent(query, library: library),
                    spokenWordSongs: []
                )
            }
            guard let match = found, let song = match.queue.first else {
                // 冷启动时被 Siri 唤起、资料库还没装完(或模型放掉而目录答不了),报"库里没有"是假话。
                guard libraryIsUsable else { return .libraryNotReady }
                guard await Self.libraryHasVisibleSongsForIntent(library) else { return .libraryEmpty }
                return .notFound
            }
            if let book = await siriSpokenWordStartAnswering(forFound: [song], namesItem: true) {
                guard await startSpokenWordBookForIntentAnswering(book.book, from: book.itemID) else { return .notFound }
                return .playing(description: AppServices.intentBookPlayingMessage(book.book))
            }
            // A named selection is an exact request. Keeping a one-item queue
            // prevents the player's failure auto-advance from silently playing
            // an unrelated library song when that source is temporarily down.
            guard startIntentQueue([song]) != nil else { return .notFound }
            if let artist = library.artistDisplayName(for: song), !artist.isEmpty {
                return .playing(description: String(
                    format: String(localized: "intent_playing_song_by_format"),
                    song.title,
                    artist
                ))
            }
            return .playing(description: String(
                format: String(localized: "intent_playing_song_format"),
                song.title
            ))
        }

        bridge.playAlbum = { [self] title, artist in
            await awaitLibraryForIntent()
            let query = SiriMediaSearchQuery(kind: .album, mediaName: title, artistName: artist)
            guard let result = SiriMediaSearchResolver.resolvePreferringMusic(
                query: query,
                musicSongs: await SiriLibrarySongs.candidates(for: query, in: .music, library: library),
                spokenWordSongs: await Self.spokenWordSongsForIntent(query, library: library)
            ) else {
                return nil
            }
            if let book = await siriSpokenWordStartAnswering(forFound: result.queue, namesItem: false) {
                return await startSpokenWordBookForIntentAnswering(book.book) ? AppServices.intentBookPlayingMessage(book.book) : nil
            }
            guard let first = startIntentQueue(result.queue) else {
                return nil
            }
            return String(
                format: String(localized: "intent_playing_album_format"),
                first.albumTitle ?? title
            )
        }

        bridge.playRecentAlbum = { [self] albumKey in
            guard let entry = RecentAlbumsStore.load().first(where: { $0.id == albumKey }) else { return false }
            // 播客单集不在资料库里,按单集播;节目名去资料库里按专辑找只会找错。
            if entry.listeningSpace == .podcast, let episodeID = entry.songID {
                return await bridge.playPodcastEpisode(episodeID)
            }
            await awaitLibraryForIntent()
            let songs = recentAlbumSongs(for: entry)
            guard !songs.isEmpty else { return false }
            if let book = await siriSpokenWordStartAnswering(forFound: songs, namesItem: false) {
                return await startSpokenWordBookForIntentAnswering(book.book)
            }
            return startIntentQueue(songs) != nil
        }

        bridge.playArtist = { [self] name in
            await awaitLibraryForIntent()
            let query = SiriMediaSearchQuery(kind: .artist, mediaName: name)
            guard let result = SiriMediaSearchResolver.resolvePreferringMusic(
                query: query,
                musicSongs: await SiriLibrarySongs.candidates(for: query, in: .music, library: library),
                spokenWordSongs: await Self.spokenWordSongsForIntent(query, library: library)
            ) else {
                return nil
            }
            if let book = await siriSpokenWordStartAnswering(forFound: result.queue, namesItem: false) {
                return await startSpokenWordBookForIntentAnswering(book.book) ? AppServices.intentBookPlayingMessage(book.book) : nil
            }
            guard let first = startIntentQueue(result.queue) else {
                return nil
            }
            return String(
                format: String(localized: "intent_playing_artist_format"),
                first.artistName ?? name
            )
        }

        bridge.playGenre = { [self] name in
            await awaitLibraryForIntent()
            let query = SiriMediaSearchQuery(kind: .genre, genreNames: [name])
            guard let result = SiriMediaSearchResolver.resolvePreferringMusic(
                query: query,
                musicSongs: await SiriLibrarySongs.candidates(for: query, in: .music, library: library),
                spokenWordSongs: await Self.spokenWordSongsForIntent(query, library: library)
            ) else {
                return nil
            }
            if let book = await siriSpokenWordStartAnswering(forFound: result.queue, namesItem: false) {
                return await startSpokenWordBookForIntentAnswering(book.book) ? AppServices.intentBookPlayingMessage(book.book) : nil
            }
            guard startIntentQueue(result.queue) != nil else {
                return nil
            }
            return String(
                format: String(localized: "intent_playing_genre_format"),
                name
            )
        }

        bridge.playPlaylist = { [self] name in
            await awaitLibraryForIntent()
            let items = library.playlists.map {
                SiriNamedMediaItem(id: $0.id, name: $0.name)
            } + library.smartPlaylists.map {
                SiriNamedMediaItem(id: $0.id, name: $0.name)
            }
            guard let resolved = SiriNamedMediaResolver.resolve(
                query: name,
                namespace: "playlist",
                items: items
            ) else {
                return nil
            }

            let songs: [Song]
            if let playlist = library.playlists.first(where: { $0.id == resolved.selected.id }) {
                songs = library.songs(forPlaylist: playlist.id)
            } else if let smart = library.smartPlaylists.first(where: { $0.id == resolved.selected.id }) {
                // 在曲库目录上匹配出 id(主线程外),再按 id 取歌。
                songs = await SmartPlaylistEngine.matchedSongIDs(smart, in: library, history: .shared)
                    .compactMap { library.visibleSong(id: $0) }
            } else {
                return nil
            }
            guard startIntentQueue(songs) != nil else { return nil }
            return String(
                format: String(localized: "intent_playing_playlist_format"),
                resolved.selected.name
            )
        }

        bridge.playRadio = { [self] name in
            let stations = siriRadioStations
            guard let resolved = SiriNamedMediaResolver.resolve(
                query: name,
                namespace: "radio",
                items: siriRadioItems
            ), !resolved.needsDisambiguation,
               !resolved.requiresConfirmation,
               let station = stations.first(where: { $0.id == resolved.selected.id }) else {
                return nil
            }
            switch await startRadioForIntent(station) {
            case .playing(let name), .connecting(let name):
                return String(
                    format: String(localized: "intent_playing_radio_format"),
                    name
                )
            case .needsApp, .notFound, .sourceDisabled, .unavailable:
                return nil
            }
        }

        bridge.playRadioStation = { [self] identifier in
            guard let stationID = SiriMediaIdentifier.value(
                from: identifier,
                expectedNamespace: "radio"
            ), SiriRadioStationCatalog.isSafeIdentifier(stationID),
               let station = radioStationsStore.station(id: stationID) else {
                return .notFound
            }
            let activeSources = sourcesStore.sources.filter { !$0.isDeleted }
            let activeSourceIDs = Set(activeSources.map(\.id))
            let enabledSourceIDs = Set(activeSources.lazy.filter(\.isEnabled).map(\.id))
            switch SiriRadioStationCatalog.playbackAvailability(
                for: station,
                activeSourceIDs: activeSourceIDs,
                enabledSourceIDs: enabledSourceIDs
            ) {
            case .notFound:
                return .notFound
            case .sourceDisabled:
                return .sourceDisabled
            case .unavailable:
                return .unavailable
            case .available:
                break
            }
            guard SiriRadioStationCatalog.safeDisplayName(station.name) != nil else {
                return .unavailable
            }
            return await startRadioForIntent(station)
        }

        // 小组件上标成「正在播放」的就是这个条件(快照里的 isPlaying 即 isPlaybackActive),
        // 还在连接的台照常重新起播, 不会被一下点停。
        bridge.stopRadioStationIfPlaying = { id in
            guard player.isLiveRadio, player.currentRadioStation?.id == id,
                  player.isPlaybackActive else { return false }
            player.pause()
            return true
        }

        bridge.playPodcastEpisode = { [self] id in
            if PodcastIdentity.isEpisodeID(id) {
                _ = await siriPodcastShowsWhenLoaded()
                guard let plan = podcastPlanForEpisodeIntent(id: id) else { return false }
                switch await startPodcastForIntent(plan) {
                case .started, .stillStarting: return true
                case .needsApp, .failed: return false
                }
            }
            _ = await awaitLibraryForIntent()
            // 6c: 歌曲模型不在内存里时按 id 取(本机的播客单集也在可见集里),不读整份播客数组。
            let episode = library.isReady
                ? library.localPodcastSongs.first(where: { $0.id == id })
                : library.visibleSong(id: id)
            guard let song = episode else { return false }
            return startIntentQueue([song]) != nil
        }

        bridge.playSongRadio = { [self] in
            // Stage 2b: 种子取自播放器。没有正在播的歌就直接返回, 不必为一个
            // 根本不会读的资料库占掉 Intents 的预算。听书、播客、电台时以离开
            // 音乐前的那首为种子,不拿章节或电台去找「相似歌曲」。
            guard let seed = siriMusicSeedSong else { return nil }
            await awaitLibraryForIntent()
            // 相似歌曲要比对整库:歌曲模型不在内存里时在曲库目录建的特征表上算(R1),不装模型(45 万首时 8 秒内装不完);
            // 目录答不了、或表在 Siri 的预算里建不完时此刻答不了(表在后台照样建完,下一次就快)。
            guard let radio = await MusicDiscoveryEngine.songRadioAnswer(from: seed, in: library, limit: 48, within: .seconds(6)) else {
                plog("🎙️ Siri song radio: the song model is released and the catalog cannot answer in time; cannot answer now")
                return nil
            }
            let queue = radio.map(\.song)
            guard startIntentQueue(queue) != nil else { return nil }
            return String(
                format: String(localized: "intent_playing_similar_format"),
                seed.title
            )
        }

        bridge.shuffleLibrary = { [self] in
            await awaitLibraryForIntent()
            // 歌曲模型不在内存里:整库的 id 在曲库目录里拼、在主线程外打乱(同首页「随机播放全部」),不装模型。
            // 目录也答不了时占用一次把模型装回来,照下面装着时那样排(P1:点了就要放);装不回来才不放。
            if !library.isReady {
                let request = CatalogLibraryQueueRequest(
                    order: .shuffled, kinds: [.music], excludedIDs: library.dislikedSongIDs
                )
                let outcome = await playerService.queueLibraryFromCatalog(request, caller: "AppIntent") {
                    playerService.shuffleEnabled = true
                }
                guard outcome == .unavailable else { return }
                plog("🎙️ Siri shuffle library: the song model is released and the catalog cannot answer; holding the song model")
            }
            // 整库随机是替人挑歌, 不挑不喜欢的歌(#193)。
            let read = await SongModelArrayRead.read(library, timeout: .seconds(20)) { library.musicSongIDsExcludingDisliked }
            guard let ids = read, !ids.isEmpty else { return }
            playerService.shuffleEnabled = true
            Task { @MainActor [playerService] in
                await playerService.play(queueIDs: ids, order: .shuffled, caller: "AppIntent")
            }
        }

        bridge.setRepeatMode = { player.repeatBehavior = RepeatBehavior(repeatMode: $0, eachTrackStop: nil) }
        bridge.setPlaybackSpeed = { [self] requested in
            guard playbackSettingsStore.outputMode == .effects else { return nil }
            if player.currentBookID != nil {
                // A book keeps its own speed; the music speed would not apply.
                player.setSpokenWordRateForCurrentBook(Float(requested))
                return Double(player.currentSpokenWordRate)
            }
            let effective = min(max(requested, 0.5), 2.0)
            playbackSettingsStore.playbackRate = Float(effective)
            player.applyPlaybackRate()
            return effective
        }

        bridge.scrapeCurrentSong = { [self] in
            await scrapeCurrentSongFromIntent()
        }

        bridge.setLiked = { desired in
            guard let song = player.currentSong else { return }
            guard let songID = NowPlayingLibraryActions.libraryRowID(for: song, library: library) else {
                // 搜索里点播、还不在曲库的 Apple Music 歌: 先加进资料库、同步进来再标。
                guard desired, song.sourceID == AppleMusicLibraryService.systemSourceID else { return }
                Task { @MainActor in
                    guard await NowPlayingLibraryActions().perform(.like(true), song: song, library: library) else { return }
                    player.republishNowPlayingSurfaces()
                }
                return
            }
            // 对齐到目标状态: 已经是想要的结果就不动。曲库还没装好时「我喜欢」是空的, 比不出来,
            // 直接按目标值交给曲库(它排队到装好再设), 不拿空表去取反、也不把「取消喜欢」吞掉。
            guard !library.isReady || library.isLiked(songID: songID) != desired else { return }
            library.setLiked(songID: songID, isLiked: desired, propagatesServerMutation: true)
            // 心的状态同时挂在两个 surface 上, 都要立刻跟上, 否则乐观 UI
            // 会在下一次刷新时被旧数据打回去。
            player.republishNowPlayingSurfaces()
        }
    }

    /// Stage 2: 冷启动时资料库可能还在主线程之外装载, 而 Widget / Shortcuts /
    /// 控制中心的 intent 随时会到。与 SiriKit 同样的有界等待(Intents 的预算
    /// 约 10 秒), 超时后按今天的路径继续 —— 空库自然返回"没找到"。
    /// 返回"等到可用了吗" —— 超时后按今天的路径继续,但调用方要能把
    /// "库还在装载"和"库里真的没有"分开回话。
    /// 6c: 等「可用」(有界,不引起装载)。45 万首时装一次歌曲模型赶不上 Siri 的 8 秒,
    /// 所以模型不在内存里时各请求从曲库目录答,答不了的如实说此刻答不了。
    @discardableResult
    private func awaitLibraryForIntent() async -> Bool {
        await musicLibrary.whenUsable(timeout: .seconds(8))
    }

    /// 上次的队列只在手机主界面出现后由 `completeDeferredStartup` 恢复。只连了
    /// CarPlay、或被 Siri / 快捷指令 / 小组件叫到后台时主界面根本不出现, 队列就
    /// 一直不恢复: CarPlay 正在播放是空的、播放键是灰的,「继续播放」无从续起。
    /// 这些入口先等资料库、把恢复跑完(已经在跑就等它跑完); `timeout` 为 nil 时
    /// 一直等资料库。返回此刻有没有可续的歌。
    @discardableResult
    func awaitPlaybackSessionRestore(timeout: Duration? = .seconds(8)) async -> Bool {
        let player = playerService
        if player.currentSong != nil { return true }
        #if os(iOS)
        // 安全模式下启动收尾整条让开, 恢复播放是嫌疑之一, 这里同样不碰。
        guard !LaunchDiagnostics.isSafeModeActive else { return false }
        #endif
        let deadline = timeout.map { ContinuousClock.now.advanced(by: $0) }
        if player.playbackSessionRestoreLifecycle.phase == .pending {
            let sources = Set(sourcesStore.sources.filter(\.isEnabled).map(\.id))
            let stations = radioStationsStore.allStations
            Task {
                await player.restorePlaybackSessionIfAvailable(startupSourceIDs: sources, radioStations: stations)
            }
        }
        while player.playbackSessionRestoreLifecycle.phase == .pending || player.playbackSessionRestoreLifecycle.phase == .restoring,
              !Task.isCancelled,
              deadline.map({ ContinuousClock.now < $0 }) ?? true {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return player.currentSong != nil
    }

    /// Queue acceptance is synchronous; remote URL resolution and first-buffer
    /// decoding continue independently so Siri/App Intents can respond before
    /// their interaction timeout.
    @discardableResult
    private func startIntentQueue(_ songs: [Song], shuffled: Bool = false) -> Song? {
        var queue = songs.filteredPlayable()
        guard !queue.isEmpty else { return nil }
        if shuffled { queue = playerService.shufflePlayOrder(queue) }
        let first = queue[0]
        playerService.shuffleEnabled = shuffled
        Task { @MainActor [playerService] in
            await playerService.play(queue: queue, startingAt: 0, caller: "AppIntent")
        }
        return first
    }

    /// Starts a station for Siri or an App Intent and answers inside their
    /// time budget. Resolving a `.pls` wrapper or a server-backed station can
    /// take longer than Siri waits, and a stream that was never approved for
    /// cleartext waits for a prompt only the app on screen can show — without
    /// a deadline Siri just goes silent. Playback keeps going either way.
    func startRadioForIntent(_ station: RadioStation) async -> PrimuseRadioIntentOutcome {
        let name = SiriRadioStationCatalog.safeDisplayName(station.name) ?? station.name
        let player = playerService
        let stations = siriRadioStations
        return await IntentResponseDeadline.race(within: Self.intentRadioStartBudget) {
            await player.play(station: station, within: stations)
                ? .playing(name: name)
                : .unavailable
        } onTimeout: {
            SSLTrustStore.shared.isAwaitingTransportDecision
                ? .needsApp(name: name)
                : .connecting(name: name)
        }
    }

    private static let intentRadioStartBudget: Duration = .seconds(4)

    private func scrapeCurrentSongFromIntent() async -> String? {
        if playerService.isLiveRadio {
            return String(localized: "intent_scrape_live_radio_unsupported")
        }
        guard let displayedSong = playerService.currentSong else { return nil }
        guard SingleSongScrapeGatePolicy.decision(
            for: .appIntent,
            enabledSourceCount: ScraperSettings.load().gateSourceCount(
                for: SingleSongScrapeEntryPoint.appIntent.requestedParts
            )
        ) == .proceed else {
            return String(localized: "intent_scrape_no_source")
        }

        if displayedSong.sourceID == AppleMusicLibraryIdentity.sourceID {
            let song = appleMusicLibrary.canonicalLibrarySong(for: displayedSong)
            if song.id != displayedSong.id {
                _ = await MetadataAssetStore.shared.preserveLyricsAlias(
                    fromSongID: displayedSong.id,
                    toSongID: song.id
                )
                if playerService.currentSong?.id == displayedSong.id {
                    playerService.adoptCanonicalAppleMusicSong(
                        song,
                        replacing: displayedSong.id
                    )
                }
            }
            let startResult = scraperService.startOnlineLyricsOnlyScrape(
                song: song,
                in: musicLibrary
            )
            let runID: UUID
            switch startResult {
            case .started(let id), .joined(let id):
                runID = id
            case .busy:
                return String(localized: "intent_scrape_busy")
            case .noScraperSource:
                return String(localized: "intent_scrape_no_source")
            }
            Task { @MainActor [scraperService, playerService] in
                do {
                    let updated = try await scraperService.awaitSingleScrape(runID: runID).song
                    if playerService.currentSong?.id == updated.id {
                        playerService.syncSongMetadata(updated)
                        playerService.forceRefreshNowPlayingArtwork()
                    }
                    plog("🎙️ AppIntent lyrics scrape completed song=\(updated.id.prefix(12))")
                } catch {
                    plog("⚠️ AppIntent lyrics scrape failed: \(error.localizedDescription)")
                }
            }
            return String(
                format: String(localized: "intent_scrape_started_lyrics_format"),
                song.title
            )
        }

        switch scraperService.scrapeMissingMetadata(
            songs: [displayedSong],
            in: musicLibrary,
            // Siri 发起时弹不了确认：没同意过批量刮削嵌歌词就只写缓存和歌词文件。
            askToEmbedLyrics: false
        ) {
        case .started:
            plog("🎙️ AppIntent scrape started song=\(displayedSong.id.prefix(12))")
            return String(
                format: String(localized: "intent_scrape_started_metadata_format"),
                displayedSong.title
            )
        case .busy:
            return String(localized: "intent_scrape_busy")
        case .deferred:
            return String(localized: "intent_scrape_deferred")
        case .empty:
            return String(
                format: String(localized: "intent_scrape_nothing_missing_format"),
                displayedSong.title
            )
        case .noScraperSource:
            return String(localized: "intent_scrape_no_source")
        case .awaitingConfirmation:
            // 不弹确认（askToEmbedLyrics: false），走不到这里。
            return String(localized: "intent_scrape_deferred")
        }
    }
}

// MARK: - Siri 词表里读歌曲模型的两样(P3 步骤 6c)

extension AppServices {
    /// 交给 Siri 的播客清单。本机播客那一部分读整库数组和分节目的表:歌曲模型在内存里时现算并记下,
    /// 不在时给上一次记下的那份(订阅的增减要等模型装回来才跟上);一次都没算过时 nil。
    fileprivate func siriCatalogPodcastShows() async -> [SiriPodcastShow]? {
        guard musicLibrary.isReady else {
            if let cached = siriCatalogPodcastShowsWhileLoaded { return cached }
            // 6c: 一次都没算过(比如启动不装模型):本机播客从曲库目录取,不为它装模型。
            guard let answer = await Self.siriPodcastCatalogOutsideTheModel(
                subscriptions: PodcastStore.shared.shows, limit: 50, library: musicLibrary
            ) else { return nil }
            siriCatalogPodcastShowsWhileLoaded = answer.shows
            siriLibraryPodcastShowCountWhileLoaded = answer.libraryShowCount
            return answer.shows
        }
        let shows = siriPodcastCatalog(subscriptions: PodcastStore.shared.shows, limit: 50)
        siriCatalogPodcastShowsWhileLoaded = shows
        return shows
    }

    /// 本机播客有几档节目(占 Siri 快捷指令的名额)。歌曲模型不在内存里时那张表是空的,沿用上一次数到的。
    fileprivate var siriLibraryPodcastShowCount: Int {
        if musicLibrary.isReady { siriLibraryPodcastShowCountWhileLoaded = musicLibrary.localPodcastShowCount }
        return siriLibraryPodcastShowCountWhileLoaded ?? 0
    }
}

// MARK: - 启动对账按源数歌(P3 步骤 6c 单元 3)

extension AppServices {
    /// 本机导入那个源里有没有时长还没读出来的歌。模型在内存里时逐首看整库(与以前相同,在后台执行器上);
    /// 不在时问跟上了的曲库目录(按源的索引,找到一首就停),不装回模型。nil:答不了。
    static func sourceHasIncompleteDurations(_ sourceID: String, library: MusicLibrary) async -> Bool? {
        if library.isReady { return await library.sourceHasIncompleteDurations(sourceID) }
        guard let reader = await library.catalogReaderCaughtUp() else { return nil }
        do {
            return try await reader.read { try $0.hasSongsWithoutDuration(sourceID: sourceID) }
        } catch {
            plog("📥 LocalImport: catalog duration check failed (\(error))")
            return nil
        }
    }

    /// 启动时按源数歌(停用的源也数),找出库里还有歌、源却已删除或不在了的那些。歌曲模型在内存里时照旧按整库的
    /// 按源计数(与以前相同);不在时从曲库目录数(`catalogStartupReconciliation`)。nil:两边都答不了 —— 调用方这一次不删歌、
    /// 不把 0 写回源的歌数。
    static func startupReconciliation(
        library: MusicLibrary,
        sources: [MusicSource]
    ) async -> StartupLibraryReconciliation? {
        guard library.isReady else {
            return await catalogStartupReconciliation(library: library, sources: sources)
        }
        // 与以前逐首数整库数组的结果相同(按源的聚合与整库同一代,对不上时它自己重数)。
        return reconciliation(counts: library.songCountsBySourceID(), sources: sources)
    }

    /// 同上,从曲库目录数(先等它跟上最近的提交),不要歌曲模型。目录读不了或读失败时 nil。
    static func catalogStartupReconciliation(
        library: MusicLibrary,
        sources: [MusicSource]
    ) async -> StartupLibraryReconciliation? {
        guard let reader = await library.catalogReaderCaughtUp() else { return nil }
        do {
            return reconciliation(counts: try await reader.songCountsBySource(.everything), sources: sources)
        } catch {
            plog("📚 startup reconciliation: catalog count failed (\(error))")
            return nil
        }
    }

    private static func reconciliation(counts: [String: Int], sources: [MusicSource]) -> StartupLibraryReconciliation {
        let knownSourceIDs = Set(sources.map(\.id))
        let deletedSourceIDs = Set(sources.lazy.filter(\.isDeleted).map(\.id))
        let staleSourceIDs = deletedSourceIDs.union(Set(counts.keys).subtracting(knownSourceIDs))
        return StartupLibraryReconciliation(
            sourceSongCounts: counts,
            staleSourceIDsWithSongs: Set(staleSourceIDs.filter { (counts[$0] ?? 0) > 0 })
        )
    }
}
