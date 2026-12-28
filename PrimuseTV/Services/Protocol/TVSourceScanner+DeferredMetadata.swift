#if os(tvOS)
import Foundation
import PrimuseKit

/// 扫描之后在后台补读标签的快慢与并发策略:
/// 空闲且机身温升正常时走有界并发(`MetadataReadScheduler`);
/// 放歌或机身偏热时降为单路并插入间隔,过热时先交出已读批次并暂停,凉了接着读。
enum TVDeferredMetadataPacing {
    enum Step: Equatable {
        case read(after: TimeInterval)
        case wait
    }

    static let hotPollInterval: Duration = .seconds(1)
    static let flushBatchSize = 16

    static func step(
        environment: MetadataReadingEnvironment,
        preference: MetadataReadingMode,
        recentProcessingDuration: TimeInterval? = nil
    ) -> Step {
        switch environment.thermalState {
        case .serious, .critical: return .wait
        case .nominal, .fair: break
        }
        guard environment.playbackActive || environment.thermalState == .fair else { return .read(after: 0) }
        return .read(after: MetadataBackfillExecutionPolicy.limits(
            for: environment.playbackActive ? .backgroundDuringPlayback : .standard,
            preference: preference.resolvedForExplicitWork,
            environment: environment,
            recentProcessingDuration: recentProcessingDuration
        ).interRequestDelay)
    }

    static func limits(
        environment: MetadataReadingEnvironment,
        preference: MetadataReadingMode,
        recentProcessingDuration: TimeInterval? = nil
    ) -> MetadataBackfillExecutionLimits {
        switch environment.thermalState {
        case .serious, .critical:
            return MetadataBackfillExecutionLimits(
                workerCount: 0,
                snapshotLimit: 1,
                interRequestDelay: 0,
                flushInterval: 30,
                flushBatchSize: flushBatchSize
            )
        case .nominal, .fair:
            break
        }
        let mode: MetadataBackfillExecutionMode
        if environment.playbackActive {
            mode = .backgroundDuringPlayback
        } else if environment.thermalState == .fair {
            mode = .standard
        } else {
            mode = .foregroundAfterSourceScan
        }
        let policy = MetadataBackfillExecutionPolicy.limits(
            for: mode,
            preference: preference.resolvedForExplicitWork,
            environment: environment,
            recentProcessingDuration: recentProcessingDuration
        )
        return MetadataBackfillExecutionLimits(
            workerCount: max(1, min(4, policy.workerCount)),
            snapshotLimit: policy.snapshotLimit,
            interRequestDelay: policy.interRequestDelay,
            flushInterval: policy.flushInterval,
            flushBatchSize: flushBatchSize,
            snapshotPassLimit: policy.snapshotPassLimit
        )
    }
}

private enum TVDeferredReadOutcome: Sendable {
    case skippedCurrent
    case read(TVMetadataEnrichmentResult)
}

@MainActor
private final class TVDeferredMetadataRunState {
    // crash-pattern: allow library-array-property 仅暂存单批待发布曲目（上限 16 首，满批或温控暂停即清空并随调用结束释放）
    var batch: [Song] = []
    var failedIDs: Set<String> = []
    var recentProcessingDuration: TimeInterval?
    var deliveryError: (any Error)?
    var coolPoller: Task<Void, Never>?
    var flushQueue: Task<Void, Never>?

    func enqueueFlush(
        apply: @escaping TVScanBatchHandler,
        scheduler: MetadataReadScheduler<Int, TVDeferredReadOutcome>
    ) {
        guard !batch.isEmpty, deliveryError == nil else { return }
        let toDeliver = batch
        batch.removeAll(keepingCapacity: true)
        let previous = flushQueue
        flushQueue = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, self.deliveryError == nil else { return }
            do {
                try await apply(toDeliver)
            } catch {
                self.deliveryError = error
                scheduler.configurationChanged()
            }
        }
    }

    func updateCoolingPoller(
        paused: Bool,
        apply: @escaping TVScanBatchHandler,
        scheduler: MetadataReadScheduler<Int, TVDeferredReadOutcome>
    ) {
        if paused {
            enqueueFlush(apply: apply, scheduler: scheduler)
            guard coolPoller == nil else { return }
            coolPoller = Task { @MainActor in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: TVDeferredMetadataPacing.hotPollInterval)
                    } catch {
                        return
                    }
                    scheduler.configurationChanged()
                }
            }
        } else if let poller = coolPoller {
            poller.cancel()
            coolPoller = nil
        }
    }

    func stopPoller() {
        coolPoller?.cancel()
        coolPoller = nil
    }
}

extension TVSourceScanner {
    func prepareDeferredMetadata(sourceID: String, index: [String: SourceSyncIndexedItem]) async {
        await metadataInspections.observeCommittedIndex(sourceID: sourceID, index: index)
    }

    /// Inventory already contains sidecar references; no directory walk is needed here.
    /// Uses `MetadataReadScheduler` for bounded concurrent background reads when idle
    /// and nominal, while throttling during playback and pausing cleanly under heat.
    @discardableResult
    func enrichDeferredMetadata(
        songs: [Song], source: MusicSource, credential: SourceCredential?,
        apply: @escaping TVScanBatchHandler
    ) async throws -> Set<String> {
        guard !songs.isEmpty else { return [] }
        let pool = TVMetadataReaderPool(source: source, credential: credential)
        let scheduler = MetadataReadScheduler<Int, TVDeferredReadOutcome>()
        let runState = TVDeferredMetadataRunState()

        let observers = [
            ProcessInfo.thermalStateDidChangeNotification,
            UserDefaults.didChangeNotification,
        ].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                Task { @MainActor in scheduler.configurationChanged() }
            }
        }
        defer {
            runState.stopPoller()
            observers.forEach { NotificationCenter.default.removeObserver($0) }
        }

        let deferredLimits: @MainActor () -> MetadataBackfillExecutionLimits = { [self] in
            let current = TVDeferredMetadataPacing.limits(
                environment: readingEnvironment(source.type == .local),
                preference: readingMode(),
                recentProcessingDuration: runState.recentProcessingDuration
            )
            runState.updateCoolingPoller(paused: current.workerCount == 0, apply: apply, scheduler: scheduler)
            return current
        }

        do {
            let cancelled = await scheduler.run(
                items: Array(songs.indices),
                limits: deferredLimits,
                shouldContinue: { runState.deliveryError == nil },
                fastPath: { [self] index in
                    let song = songs[index]
                    guard await metadataInspections.isCurrent(song) else { return nil }
                    return .skippedCurrent
                },
                read: { [self] index in
                    let song = songs[index]
                    let startedAt = ProcessInfo.processInfo.systemUptime
                    let cpuBefore = Self.processCPUTime()
                    let result = await readMetadata(song, SidecarDirectoryIndex<TVDirEntry>([]), pool)
                    let cost = MetadataBackfillExecutionPolicy.processingDuration(
                        cpuTimeBefore: cpuBefore,
                        cpuTimeAfter: Self.processCPUTime(),
                        fallback: ProcessInfo.processInfo.systemUptime - startedAt,
                        concurrentReads: max(1, scheduler.inFlightCount)
                    )
                    runState.recentProcessingDuration = runState.recentProcessingDuration.map {
                        max(cost, $0 * 0.8 + cost * 0.2)
                    } ?? cost
                    return .read(result)
                },
                completed: { [self] index, outcome in
                    guard case .read(let result) = outcome else { return }
                    let song = songs[index]
                    switch result.status {
                    case .enriched:
                        if !result.inspectionComplete { runState.failedIDs.insert(song.id) }
                        runState.batch.append(result.song)
                        await metadataInspections.record(result.song, complete: result.inspectionComplete)
                    case .failed, .timedOut:
                        runState.failedIDs.insert(song.id)
                    case .cancelled:
                        runState.deliveryError = CancellationError()
                        return
                    }
                    if runState.batch.count >= TVDeferredMetadataPacing.flushBatchSize {
                        runState.enqueueFlush(apply: apply, scheduler: scheduler)
                    }
                }
            )
            runState.stopPoller()
            await runState.flushQueue?.value
            if let deliveryError = runState.deliveryError { throw deliveryError }
            if cancelled { throw CancellationError() }
            try Task.checkCancellation()
            if !runState.batch.isEmpty { try await apply(runState.batch) }
            await metadataInspections.flush()
            await pool.closeAll()
            return runState.failedIDs
        } catch {
            runState.stopPoller()
            await runState.flushQueue?.value
            await metadataInspections.flush()
            await pool.closeAll()
            throw error
        }
    }
}
#endif
