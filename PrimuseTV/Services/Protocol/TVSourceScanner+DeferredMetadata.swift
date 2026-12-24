#if os(tvOS)
import Foundation
import PrimuseKit

/// 扫描之后在后台补读标签的快慢:一次只读一首;放歌时每首之间歇一歇,机器热了先停下,凉了接着读。
/// 与扫描时读标签(`TVSourceScanner.scan`)看的是同一份环境、同一套档位。
enum TVDeferredMetadataPacing {
    enum Step: Equatable {
        case read(after: TimeInterval)
        case wait
    }

    static let hotPollInterval: Duration = .seconds(1)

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
}

extension TVSourceScanner {
    func prepareDeferredMetadata(sourceID: String, index: [String: SourceSyncIndexedItem]) async {
        await metadataInspections.observeCommittedIndex(sourceID: sourceID, index: index)
    }

    /// Inventory already contains sidecar references; no directory walk is needed here.
    @discardableResult
    func enrichDeferredMetadata(
        songs: [Song], source: MusicSource, credential: SourceCredential?,
        apply: @escaping TVScanBatchHandler
    ) async throws -> Set<String> {
        let pool = TVMetadataReaderPool(source: source, credential: credential)
        var batch: [Song] = []
        var failedIDs: Set<String> = []
        var recentProcessingDuration: TimeInterval?
        do {
            for song in songs {
                try Task.checkCancellation()
                if await metadataInspections.isCurrent(song) { continue }
                var step = deferredReadingStep(source, recentProcessingDuration)
                if step == .wait, !batch.isEmpty {
                    // 不知道要歇多久,读好的先交出去。
                    try await apply(batch)
                    batch.removeAll(keepingCapacity: true)
                }
                while step == .wait {
                    try await Task.sleep(for: TVDeferredMetadataPacing.hotPollInterval)
                    step = deferredReadingStep(source, recentProcessingDuration)
                }
                if case .read(let delay) = step, delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                let startedAt = ProcessInfo.processInfo.systemUptime
                let cpuBefore = Self.processCPUTime()
                let result = await readMetadata(song, SidecarDirectoryIndex<TVDirEntry>([]), pool)
                try Task.checkCancellation()
                recentProcessingDuration = MetadataBackfillExecutionPolicy.processingDuration(
                    cpuTimeBefore: cpuBefore, cpuTimeAfter: Self.processCPUTime(),
                    fallback: ProcessInfo.processInfo.systemUptime - startedAt
                )
                if result.status != .enriched || !result.inspectionComplete { failedIDs.insert(song.id) }
                if result.status == .enriched {
                    batch.append(result.song)
                    await metadataInspections.record(result.song, complete: result.inspectionComplete)
                }
                if batch.count >= 16 {
                    try await apply(batch)
                    batch.removeAll(keepingCapacity: true)
                }
            }
            if !batch.isEmpty { try await apply(batch) }
            await metadataInspections.flush()
            await pool.closeAll()
            return failedIDs
        } catch {
            await metadataInspections.flush()
            await pool.closeAll()
            throw error
        }
    }

    private func deferredReadingStep(
        _ source: MusicSource, _ recentProcessingDuration: TimeInterval?
    ) -> TVDeferredMetadataPacing.Step {
        TVDeferredMetadataPacing.step(
            environment: readingEnvironment(source.type == .local),
            preference: readingMode(),
            recentProcessingDuration: recentProcessingDuration
        )
    }
}
#endif
