import Foundation
import Observation
import PrimuseKit

/// 只在当前设备保存自动下载偏好、入库游标和有界重试队列。
@MainActor
@Observable
final class SourceNewSongAutoDownloadCoordinator {
    let library: MusicLibrary
    let sourcesStore: SourcesStore
    let sourceManager: SourceManager
    @ObservationIgnored let defaults: UserDefaults
    let network: any CatalogRefreshNetwork
    @ObservationIgnored let isAutomaticRefreshEnabled: @MainActor (String) -> Bool
    @ObservationIgnored let localDownloader: @MainActor (Song, SourceManager) async -> LocalDownloadOutcome
    @ObservationIgnored let remoteExporter: @MainActor (Song, MusicSource, String, SourceManager) async throws -> Void
    @ObservationIgnored let workEligibilityProvider: @MainActor () -> Bool
    @ObservationIgnored let now: @MainActor () -> Date
    @ObservationIgnored let retryBaseDelaySeconds: TimeInterval

    var states: [String: SourceState]
    var applicationIsActive = false
    @ObservationIgnored var drainTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var scanTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var retryTask: Task<Void, Never>?
    @ObservationIgnored var pendingScans: Set<String> = []
    @ObservationIgnored var watchingNetwork = false

    init(
        library: MusicLibrary,
        sourcesStore: SourcesStore,
        sourceManager: SourceManager,
        player: AudioPlayerService? = nil,
        defaults: UserDefaults = .standard,
        network: any CatalogRefreshNetwork = NetworkMonitor.shared,
        isAutomaticRefreshEnabled: @escaping @MainActor (String) -> Bool,
        localDownloader: @escaping @MainActor (Song, SourceManager) async -> LocalDownloadOutcome = { song, manager in
            let path = manager.audioCacheRelativePath(for: song)
            // 自动任务不能把用户从「文件」中主动移除的副本重新建回来。
            if AudioCacheManager.shared.downloadStore.wasExternallyRemoved(path) { return .skipped }
            let result = await manager.downloadOfflineBatchSong(
                song,
                pinIntent: .manual,
                compactsAfterPin: true
            )
            if Task.isCancelled { return .cancelled }
            if result.failureCategory == nil, result.snapshot.state == .pinned {
                return .succeeded
            }
            return .failed(category: result.failureCategory ?? .other)
        },
        remoteExporter: @escaping @MainActor (Song, MusicSource, String, SourceManager) async throws -> Void = { song, target, directory, manager in
            try await SourceDownloadExport.export(song, to: target, directory: directory, manager: manager)
        },
        workEligibilityProvider: (@MainActor () -> Bool)? = nil,
        now: @escaping @MainActor () -> Date = Date.init,
        retryBaseDelaySeconds: TimeInterval = 30
    ) {
        self.library = library
        self.sourcesStore = sourcesStore
        self.sourceManager = sourceManager
        self.defaults = defaults
        self.network = network
        self.isAutomaticRefreshEnabled = isAutomaticRefreshEnabled
        self.localDownloader = localDownloader
        self.remoteExporter = remoteExporter
        self.workEligibilityProvider = workEligibilityProvider ?? { [weak player] in
            // 导出到 NAS 时也要暂存一份原始音频。
            let availableDiskBytes = ServerCatalogAutoRefreshCoordinator.availableDiskBytes()
            return ServerCatalogRefreshWorkPolicy.eligibility(
                trigger: .retry,
                applicationIsActive: true,
                hasDeterminedNetwork: network.hasDeterminedPath,
                isReachable: network.isReachable,
                isOnUnmeteredNetwork: network.isOnUnmeteredNetwork,
                isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
                hasSeriousThermalPressure: ServerCatalogAutoRefreshCoordinator.hasSeriousThermalPressure,
                availableDiskBytes: availableDiskBytes,
                isPlaybackBusy: player?.isLoading == true,
                requiresNetwork: true
            ) == .allowed
        }
        self.now = now
        self.retryBaseDelaySeconds = max(0.05, retryBaseDelaySeconds)
        self.states = Self.loadState(from: defaults).sources
    }

    deinit {
        retryTask?.cancel()
        for task in scanTasks.values { task.cancel() }
        for task in drainTasks.values { task.cancel() }
    }
}

extension SourceNewSongAutoDownloadCoordinator {
    enum Constants {
        static let defaultsKey = "primuse.source-new-song-auto-download.v1"
        static let catalogReadBatchSize = 20
        static let drainBatchSize = 8
        static let maximumPendingItemsPerSource = 200
        static let maximumRetryBackoffSeconds: TimeInterval = 15 * 60
        static let authenticationRetrySeconds: TimeInterval = 15 * 60
    }

    enum LocalDownloadOutcome: Sendable, Equatable {
        case succeeded
        case skipped
        case cancelled
        case failed(category: OfflineBatchFailureCategory)
    }

    enum DestinationSelection: Hashable, Sendable {
        case thisDevice
        case remote(String, directory: String)
        case unavailable(String)
    }

    enum DestinationResolution: Equatable, Sendable {
        case localDevice
        case remote(MusicSource)
        case staleTarget(sourceID: String)
        case chainedTarget(sourceID: String)
    }

    struct PendingItem: Codable, Sendable, Equatable {
        var songID: String
        var failureCount: Int = 0
        var nextRetryAt: Date?
    }

    struct SourceState: Codable, Sendable, Equatable {
        var enabled: Bool = false
        var destinationSourceID: String?
        var destinationDirectory: String?
        var destinationIdentityFingerprint: String?
        var identityFingerprint: String?
        var watermark: LibraryCatalogSourceInsertWatermark?
        var hasMoreInCatalog: Bool = false
        var pendingItems: [PendingItem] = []
    }

    struct PersistedState: Codable, Sendable {
        var sources: [String: SourceState] = [:]
    }

    // MARK: - Capabilities & Settings

    nonisolated func supportsAutoDownload(_ source: MusicSource) -> Bool {
        SourceAutomaticRefreshPolicy.supportsAutomaticRefresh(source.type)
            && OfflineModeState.supportsOfflineMode(for: source.type)
    }

    func isEnabled(for sourceID: String) -> Bool {
        states[sourceID]?.enabled == true
    }

    func watermark(for sourceID: String) -> LibraryCatalogSourceInsertWatermark? {
        states[sourceID]?.watermark
    }

    func pendingSongIDs(for sourceID: String) -> [String] {
        states[sourceID]?.pendingItems.map(\.songID) ?? []
    }

    func availableDestinations(for source: MusicSource) -> [MusicSource] {
        SourceDownloadExport.destinations(for: source, in: sourcesStore.sources).filter {
            !wouldFormChain(from: source.id, to: $0.id)
        }
    }

    func destinationSelection(for source: MusicSource) -> DestinationSelection {
        guard let targetID = states[source.id]?.destinationSourceID else {
            return .thisDevice
        }
        if case .remote(let target) = resolveDestination(for: source), let folder = states[source.id]?.destinationDirectory {
            return .remote(target.id, directory: folder)
        }
        return .unavailable(targetID)
    }

    func resolveDestination(for source: MusicSource) -> DestinationResolution {
        if isRemoteTargetOfEnabledSource(source.id) {
            return .chainedTarget(sourceID: source.id)
        }
        guard let state = states[source.id], let targetID = state.destinationSourceID else {
            return .localDevice
        }
        if wouldFormChain(from: source.id, to: targetID) {
            return .chainedTarget(sourceID: targetID)
        }
        guard let target = sourcesStore.source(id: targetID),
              !SourceDownloadExport.destinations(for: source, in: [target]).isEmpty,
              let folder = state.destinationDirectory,
              SourceDownloadExport.directories(for: target).contains(folder),
              Self.identityFingerprint(for: target) == state.destinationIdentityFingerprint else {
            return .staleTarget(sourceID: targetID)
        }
        return .remote(target)
    }

    func setEnabled(_ enabled: Bool, for sourceID: String) {
        guard enabled != isEnabled(for: sourceID) else { return }
        guard let source = sourcesStore.source(id: sourceID), supportsAutoDownload(source) else { return }
        // 防止 NAS 的下一次扫描把刚收到的副本再次转发。
        guard !enabled || !isRemoteTargetOfEnabledSource(sourceID) else { return }
        cancelWork(for: sourceID)
        let existing = states[sourceID]
        states[sourceID] = SourceState(
            enabled: enabled,
            destinationSourceID: existing?.destinationSourceID,
            destinationDirectory: existing?.destinationDirectory,
            destinationIdentityFingerprint: existing?.destinationIdentityFingerprint,
            identityFingerprint: Self.identityFingerprint(for: source)
        )
        persistState()
        if enabled, source.lastScannedAt != nil {
            scheduleCatalogRead(sourceID: sourceID, committed: false)
        }
        scheduleAllEligibleDrains()
    }

    func setDestination(_ selection: DestinationSelection, for sourceID: String) {
        guard let source = sourcesStore.source(id: sourceID) else { return }
        var state = states[sourceID] ?? SourceState()
        switch selection {
        case .thisDevice:
            guard state.destinationSourceID != nil else { return }
            cancelDrain(for: sourceID)
            state.destinationDirectory = nil
            state.destinationSourceID = nil
            state.destinationIdentityFingerprint = nil
        case .remote(let targetID, let folder):
            guard let target = availableDestinations(for: source).first(where: { $0.id == targetID }),
                  SourceDownloadExport.directories(for: target).contains(folder) else {
                return
            }
            let fingerprint = Self.identityFingerprint(for: target)
            guard state.destinationSourceID != target.id
                    || state.destinationDirectory != folder
                    || state.destinationIdentityFingerprint != fingerprint else { return }
            cancelDrain(for: sourceID)
            state.destinationSourceID = target.id
            state.destinationDirectory = folder
            state.destinationIdentityFingerprint = fingerprint
        case .unavailable:
            return
        }
        states[sourceID] = state
        persistState()
        if state.enabled {
            scheduleDrainIfEligible(for: sourceID)
        }
    }

    // MARK: - Lifecycle Hooks

    func start() {
        reconcileAllSources()
        scheduleAllEligibleDrains()
    }

    func setApplicationActive(_ active: Bool) {
        guard applicationIsActive != active else { return }
        applicationIsActive = active
        if active {
            reconcileAllSources()
            scheduleAllEligibleDrains()
        } else {
            retryTask?.cancel()
            retryTask = nil
            for sourceID in Array(drainTasks.keys) {
                cancelDrain(for: sourceID)
            }
        }
    }

    func automaticRefreshPreferenceChanged(enabled: Bool, for sourceID: String) {
        if !enabled {
            cancelWork(for: sourceID)
            scheduleRetryTimer()
            return
        }
        guard states[sourceID]?.enabled == true,
              let source = sourcesStore.source(id: sourceID),
              supportsAutoDownload(source) else { return }
        if states[sourceID]?.watermark == nil, source.lastScannedAt != nil {
            scheduleCatalogRead(sourceID: sourceID, committed: false)
        } else {
            scheduleDrainIfEligible(for: sourceID)
        }
    }

    func sourceWasDeleted(_ sourceID: String) {
        cancelWork(for: sourceID)
        let removed = states.removeValue(forKey: sourceID) != nil
        // Stop any source targeting the deleted destination, but preserve its target ID
        // so it enters `.staleTarget` rather than silently redirecting to local downloads.
        cancelSourcesTargeting(sourceID)
        if removed { persistState() }
        scheduleRetryTimer()
    }

    func sourcesDidChange() {
        reconcileAllSources()
        scheduleAllEligibleDrains()
    }

    func sourceScanSucceeded(sourceID: String, completion: SourceScanLifecycleCompletion) {
        guard completion == .committedSnapshot || completion == .committedNoChanges else { return }
        guard states[sourceID]?.enabled == true else { return }
        scheduleCatalogRead(sourceID: sourceID, committed: true)
    }

    // 扫描提交和开关初始化可能紧挨着发生。先完成基线读取，再合并处理后来的通知。
    private func scheduleCatalogRead(sourceID: String, committed: Bool) {
        if committed { pendingScans.insert(sourceID) }
        guard scanTasks[sourceID] == nil else { return }
        scanTasks[sourceID] = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            if !committed {
                await establishBaselineIfScanned(sourceID: sourceID)
            }
            while !Task.isCancelled, pendingScans.remove(sourceID) != nil {
                await handleCommittedScan(sourceID: sourceID)
            }
            guard !Task.isCancelled else { return }
            scanTasks[sourceID] = nil
            scheduleDrainIfEligible(for: sourceID)
            scheduleRetryTimer()
        }
    }

    /// Awaits all in-flight scan-ingest and drain tasks for deterministic testing.
    func waitUntilIdle() async {
        while !scanTasks.isEmpty || !drainTasks.isEmpty {
            let tasks = Array(scanTasks.values) + Array(drainTasks.values)
            for task in tasks {
                await task.value
            }
        }
    }
}
