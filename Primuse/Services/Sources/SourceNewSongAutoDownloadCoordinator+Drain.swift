import Foundation
import Observation
import PrimuseKit

extension SourceNewSongAutoDownloadCoordinator {
    func establishBaselineIfScanned(sourceID: String) async {
        guard let source = sourcesStore.source(id: sourceID), source.lastScannedAt != nil,
              states[sourceID]?.watermark == nil else { return }
        await catchUpCatalog()
        await establishBaseline(sourceID: sourceID, identity: Self.identityFingerprint(for: source))
    }

    private func establishBaseline(sourceID: String, identity: String) async {
        guard !Task.isCancelled, let watermark = await readWatermark(), !Task.isCancelled,
              var state = states[sourceID], state.enabled,
              let source = sourcesStore.source(id: sourceID),
              Self.identityFingerprint(for: source) == identity else { return }
        state.identityFingerprint = identity
        state.watermark = watermark
        state.hasMoreInCatalog = false
        state.pendingItems = []
        states[sourceID] = state
        persistState()
    }

    func handleCommittedScan(sourceID: String) async {
        await catchUpCatalog()
        guard !Task.isCancelled, isAutomaticRefreshEnabled(sourceID),
              var state = states[sourceID], state.enabled,
              let source = sourcesStore.source(id: sourceID),
              supportsAutoDownload(source), source.isEnabled, !source.isDeleted else { return }
        let identity = Self.identityFingerprint(for: source)
        if state.watermark == nil || state.identityFingerprint != identity {
            cancelDrain(for: sourceID)
            await establishBaseline(sourceID: sourceID, identity: identity)
            return
        }

        // 队列满时仍要记住本次扫描，待旧批次腾出位置后继续从上次入库位置读。
        state.hasMoreInCatalog = true
        states[sourceID] = state
        persistState()
        _ = await enqueuePage(for: sourceID)
    }

    /// 每次只读一页。读取期间发生的目标切换、取消和队列推进都以最新状态为准。
    private func enqueuePage(for sourceID: String) async -> Bool {
        guard let state = states[sourceID], state.enabled, state.hasMoreInCatalog,
              let watermark = state.watermark, let identity = state.identityFingerprint else { return false }
        let capacity = Constants.maximumPendingItemsPerSource - state.pendingItems.count
        guard capacity > 0 else { return false }
        let result = await readNewlyInsertedMusic(
            sourceID: sourceID, after: watermark, limit: min(Constants.catalogReadBatchSize, capacity)
        )
        guard !Task.isCancelled, var current = states[sourceID], current.enabled,
              current.watermark == watermark, current.identityFingerprint == identity else { return false }
        switch result {
        case .unavailable:
            return false
        case .resetNeeded:
            await establishBaseline(sourceID: sourceID, identity: identity)
            return false
        case .page(let page):
            var existing = Set(current.pendingItems.map(\.songID))
            for id in page.songIDs where existing.insert(id).inserted {
                current.pendingItems.append(PendingItem(songID: id))
            }
            current.watermark = page.nextWatermark
            current.hasMoreInCatalog = page.hasMore
            states[sourceID] = current
            persistState()
            return true
        }
    }

    func reconcileAllSources() {
        for (id, var state) in states where state.enabled {
            guard let source = sourcesStore.source(id: id) else {
                // 启动时源列表可能还未载入。只有明确删除时才丢弃设置。
                cancelWork(for: id)
                continue
            }
            if source.isDeleted {
                sourceWasDeleted(id)
                continue
            }
            let identity = Self.identityFingerprint(for: source)
            if state.identityFingerprint != identity {
                cancelWork(for: id)
                state.identityFingerprint = identity
                state.pendingItems = []
                state.watermark = nil
                state.hasMoreInCatalog = false
                states[id] = state
                persistState()
            } else if destinationIfAvailable(for: id) == nil {
                cancelDrain(for: id)
            }
        }
    }

    private func destinationIfAvailable(for id: String) -> DestinationResolution? {
        guard let source = actionableSource(for: id),
              Self.identityFingerprint(for: source) == states[id]?.identityFingerprint else { return nil }
        let destination = resolveDestination(for: source)
        switch destination {
        case .localDevice: return destination
        case .remote(let target): return sourceManager.isSourceManuallyOffline(target) ? nil : destination
        case .chainedTarget, .staleTarget: return nil
        }
    }

    func scheduleAllEligibleDrains() {
        guard applicationIsActive else { return }
        for sourceID in states.keys.sorted() {
            scheduleDrainIfEligible(for: sourceID)
        }
        scheduleRetryTimer()
    }

    private func canReadMore(_ state: SourceState) -> Bool {
        state.hasMoreInCatalog && state.pendingItems.count < Constants.maximumPendingItemsPerSource
    }

    func scheduleDrainIfEligible(for sourceID: String) {
        guard applicationIsActive, scanTasks[sourceID] == nil, drainTasks[sourceID] == nil,
              let state = states[sourceID], state.enabled,
              canReadMore(state) || nextDueItem(in: state.pendingItems, at: now()) != nil,
              destinationIfAvailable(for: sourceID) != nil else { return }
        guard workEligibilityProvider() else {
            waitForNetworkIfNeeded()
            return
        }
        drainTasks[sourceID] = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            let more = await drainOneBoundedBatch(for: sourceID)
            guard !Task.isCancelled else { return }
            drainTasks[sourceID] = nil
            if more { scheduleDrainIfEligible(for: sourceID) }
            scheduleRetryTimer()
        }
    }

    private func drainOneBoundedBatch(for sourceID: String) async -> Bool {
        for _ in 0..<Constants.drainBatchSize {
            guard !Task.isCancelled, applicationIsActive, scanTasks[sourceID] == nil,
                  let state = states[sourceID], state.enabled,
                  let destination = destinationIfAvailable(for: sourceID) else { return false }
            guard workEligibilityProvider() else {
                waitForNetworkIfNeeded()
                return false
            }
            guard let item = nextDueItem(in: state.pendingItems, at: now()) else {
                guard canReadMore(state) else { return false }
                return await enqueuePage(for: sourceID)
            }
            let lookup = await loadSong(id: item.songID)
            guard !Task.isCancelled, destination == destinationIfAvailable(for: sourceID) else { return false }
            switch lookup {
            case .unavailable:
                recordFailure(songID: item.songID, for: sourceID, delaySeconds: retryBaseDelaySeconds)
                return false
            case .missing:
                removePendingItem(songID: item.songID, for: sourceID)
            case .found(let song):
                guard song.sourceID == sourceID, song.isPlayable,
                      destination == .localDevice || SourceDownloadExport.supportsRemoteCopy(song) else {
                    removePendingItem(songID: item.songID, for: sourceID)
                    continue
                }
                if await dispatchSong(song, item: item, sourceID: sourceID, destination: destination) {
                    return false
                }
            }
            await Task.yield()
        }
        return true
    }

    /// Dispatches one song to local offline pin or remote NAS export.
    /// Returns `true` when the current pass should pause and retry later.
    private func dispatchSong(
        _ song: Song,
        item: PendingItem,
        sourceID: String,
        destination: DestinationResolution
    ) async -> Bool {
        switch destination {
        case .localDevice:
            let outcome = await localDownloader(song, sourceManager)
            guard !Task.isCancelled else { return true }
            guard states[sourceID]?.enabled == true else { return true }
            switch outcome {
            case .succeeded, .skipped:
                removePendingItem(songID: song.id, for: sourceID)
                return false
            case .cancelled:
                return true
            case .failed(let category):
                let isAuth = category == .authentication
                let delay = retryDelay(failureCount: item.failureCount + 1, authentication: isAuth)
                recordFailure(songID: song.id, for: sourceID, delaySeconds: delay)
                if category == .connectivity || category == .storage || isAuth {
                    if category == .connectivity { waitForNetworkIfNeeded() }
                    return true
                }
                return false
            }
        case .remote(let target):
            do {
                guard let folder = states[sourceID]?.destinationDirectory else { return true }
                try await remoteExporter(song, target, folder, sourceManager)
                guard !Task.isCancelled else { return true }
                guard states[sourceID]?.enabled == true else { return true }
                removePendingItem(songID: song.id, for: sourceID)
                return false
            } catch {
                if Task.isCancelled { return true }
                guard states[sourceID]?.enabled == true else { return true }
                let isAuth = ServerCatalogAutoRefreshCoordinator.requiresReauthentication(error)
                let delay = retryDelay(failureCount: item.failureCount + 1, authentication: isAuth)
                recordFailure(songID: song.id, for: sourceID, delaySeconds: delay)
                waitForNetworkIfNeeded()
                return true
            }
        case .staleTarget, .chainedTarget:
            return true
        }
    }

    // MARK: - Queue, Chain & Retry Helpers

    func actionableSource(for sourceID: String) -> MusicSource? {
        guard isAutomaticRefreshEnabled(sourceID),
              let source = sourcesStore.source(id: sourceID),
              supportsAutoDownload(source),
              source.isEnabled,
              !source.isDeleted,
              !sourceManager.isGlobalOfflineMode,
              !sourceManager.isSourceManuallyOffline(source) else {
            return nil
        }
        return source
    }

    func wouldFormChain(from sourceID: String, to destinationID: String) -> Bool {
        if destinationID == sourceID { return true }
        if isEnabled(for: destinationID) { return true }
        if isRemoteTargetOfEnabledSource(sourceID, excluding: destinationID) { return true }
        return false
    }

    func isRemoteTargetOfEnabledSource(_ sourceID: String, excluding ignoredSourceID: String? = nil) -> Bool {
        states.contains { otherID, state in
            otherID != sourceID
                && otherID != ignoredSourceID
                && state.enabled
                && state.destinationSourceID == sourceID
        }
    }

    func cancelSourcesTargeting(_ targetSourceID: String) {
        for (sourceID, state) in states where state.destinationSourceID == targetSourceID {
            cancelDrain(for: sourceID)
        }
    }

    func cancelWork(for sourceID: String) {
        pendingScans.remove(sourceID)
        scanTasks.removeValue(forKey: sourceID)?.cancel()
        cancelDrain(for: sourceID)
    }

    func cancelDrain(for sourceID: String) {
        drainTasks.removeValue(forKey: sourceID)?.cancel()
    }

    private func nextDueItem(in items: [PendingItem], at referenceDate: Date) -> PendingItem? {
        let nowSeconds = referenceDate.timeIntervalSinceReferenceDate
        return items.first { item in
            guard let retryAt = item.nextRetryAt else { return true }
            return retryAt.timeIntervalSinceReferenceDate <= nowSeconds
        }
    }

    private func removePendingItem(songID: String, for sourceID: String) {
        guard var state = states[sourceID] else { return }
        let before = state.pendingItems.count
        state.pendingItems.removeAll { $0.songID == songID }
        guard state.pendingItems.count != before else { return }
        states[sourceID] = state
        persistState()
    }

    private func recordFailure(songID: String, for sourceID: String, delaySeconds: TimeInterval) {
        guard var state = states[sourceID],
              let index = state.pendingItems.firstIndex(where: { $0.songID == songID }) else { return }
        state.pendingItems[index].failureCount += 1
        state.pendingItems[index].nextRetryAt = now().addingTimeInterval(delaySeconds)
        states[sourceID] = state
        persistState()
    }

    private func retryDelay(failureCount: Int, authentication: Bool) -> TimeInterval {
        if authentication {
            return Constants.authenticationRetrySeconds
        }
        let exponent = min(max(0, failureCount - 1), 5)
        let scaled = retryBaseDelaySeconds * Double(1 << exponent)
        return min(Constants.maximumRetryBackoffSeconds, scaled)
    }

    func scheduleRetryTimer() {
        retryTask?.cancel()
        retryTask = nil
        guard applicationIsActive else { return }
        let current = now()
        var delay: TimeInterval?
        for (id, state) in states where state.enabled && drainTasks[id] == nil && scanTasks[id] == nil {
            guard !state.pendingItems.isEmpty || canReadMore(state),
                  destinationIfAvailable(for: id) != nil else { continue }
            // 无网络时由网络观察唤醒。低电量、播放器正忙或目录暂不可读时延后检查。
            guard network.hasDeterminedPath, network.isReachable, network.isOnUnmeteredNetwork else {
                waitForNetworkIfNeeded()
                continue
            }
            let retry = state.pendingItems.compactMap(\.nextRetryAt).min()?.timeIntervalSince(current)
            var candidate = retry.flatMap { $0 > 0 ? $0 : nil } ?? retryBaseDelaySeconds
            if nextDueItem(in: state.pendingItems, at: current) != nil || canReadMore(state) {
                candidate = min(candidate, retryBaseDelaySeconds)
            }
            delay = min(delay ?? candidate, candidate)
        }
        guard let delay else { return }
        let waitSeconds = max(0.05, delay)
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(waitSeconds))
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            self.scheduleAllEligibleDrains()
        }
    }

    private func waitForNetworkIfNeeded() {
        guard !watchingNetwork else { return }
        guard !network.hasDeterminedPath || !network.isReachable || !network.isOnUnmeteredNetwork else { return }
        watchingNetwork = true
        withObservationTracking {
            _ = network.hasDeterminedPath
            _ = network.isReachable
            _ = network.isOnUnmeteredNetwork
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.watchingNetwork = false
                guard self.hasAnyPendingWork else { return }
                if self.network.hasDeterminedPath && self.network.isReachable && self.network.isOnUnmeteredNetwork {
                    self.scheduleAllEligibleDrains()
                } else {
                    self.waitForNetworkIfNeeded()
                }
            }
        }
    }

    private var hasAnyPendingWork: Bool {
        states.values.contains { $0.enabled && (!$0.pendingItems.isEmpty || $0.hasMoreInCatalog) }
    }

    // MARK: - Catalog Access

    private enum CatalogPageRead {
        case page(LibraryCatalogInsertedMusicPage)
        case resetNeeded
        case unavailable
    }

    private enum CatalogSongLookup {
        case found(Song)
        case missing
        case unavailable
    }

    private func catchUpCatalog() async {
        _ = await library.catalogHost?.catchUpWithQueuedWrites()
    }

    private func readWatermark() async -> LibraryCatalogSourceInsertWatermark? {
        guard let reader = library.readableCatalogReader else { return nil }
        return try? await reader.sourceInsertWatermark()
    }

    private func readNewlyInsertedMusic(
        sourceID: String,
        after watermark: LibraryCatalogSourceInsertWatermark,
        limit: Int
    ) async -> CatalogPageRead {
        guard let reader = library.readableCatalogReader else { return .unavailable }
        do {
            guard let page = try await reader.newlyInsertedMusicIDs(
                sourceID: sourceID,
                after: watermark,
                limit: limit
            ) else {
                return .resetNeeded
            }
            return .page(page)
        } catch {
            return .unavailable
        }
    }

    private func loadSong(id: String) async -> CatalogSongLookup {
        guard let reader = library.readableCatalogReader else { return .unavailable }
        do {
            if let song = try await reader.song(id: id, visibility: .includingDisabledSources) {
                return .found(song)
            }
            return .missing
        } catch {
            return .unavailable
        }
    }

    // MARK: - Persistence & Identity

    func persistState() {
        let state = PersistedState(sources: states)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(state) {
            defaults.set(data, forKey: Constants.defaultsKey)
        }
    }

    static func loadState(from defaults: UserDefaults) -> PersistedState {
        guard let data = defaults.data(forKey: Constants.defaultsKey) else {
            return PersistedState()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(PersistedState.self, from: data)) ?? PersistedState()
    }

    static func identityFingerprint(for source: MusicSource) -> String {
        MusicSourceSecurityRevision.scopedFingerprint(for: source)
    }
}
