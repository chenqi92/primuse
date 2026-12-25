import Foundation
import PrimuseKit

/// 音乐源「元数据状态」页在歌曲模型不在内存里时(真放掉、这次启动没装)从曲库目录算(U12):这个源的歌按库内顺序从目录
/// 按批物化(每批至多物化上限那么多),每批交给模型在内存里时的同一个计算(`computeRemainingCounts`,同一套判断、同一种
/// 展示行),账从记账存储按块取(同它在内存里那条路);有声与本机播客从目录的类别列认(同不装模型的启动)。展示行按批接起来
/// 就是库内顺序,与模型在内存里时一行不差;这个源的待办计数(页面头上那几个数)同一遍数出来。
/// 标成「不放进资料库」的文件夹里的不列:补读也不读它们。
/// 列出来的歌能不能「重读标签」也在这一遍里定下(同 `canRereadTags(songID:expectedSourceID:)`),行上不再逐首点查。
/// 目录读不了、读失败、取消时 nil:答不了,页面留着上一份或占用模型,不当成「没有待办」。
extension MetadataBackfillService {
    struct CatalogStatusDisplay: Sendable, Equatable {
        let items: [MetadataBackfillStatusDisplayItem]
        let summary: MetadataBackfillSourceSummary
        /// 列出来的里面能「重读标签」的那几首。
        // crash-pattern: allow song-id-collection-property 至多是 `items` 里的那几首(页面本来就留着这些展示行)
        let rereadableSongIDs: Set<String>
    }

    /// 一批几首(测试里改小,好跨批)。
    nonisolated(unsafe) static var catalogStatusBatchSize = LibraryScale.maxMaterializedRows

    /// 从曲库目录按批流式计算指定源的元数据状态页展示行与计数。
    func catalogStatusDisplay(forSource sourceID: String) async -> CatalogStatusDisplay? {
        guard library.isUsable, maintenance.isReady, backfillableSourceIDs().contains(sourceID),
              let reader = library.readableCatalogReader else { return nil }
        let bareOnly = bareOnlySourceIDs()
        let containerCodecOnly = containerCodecOnlySourceIDs()
        let disabled = library.disabledSourceIDs
        let store = maintenance
        let transient = sourceTransientFailureCounts
        let waitingForWiFi = isWaitingForWiFi
        let readable = manuallyReadableSourceIDs()
        let originalMedia = catalogProvidesOriginalMedia(sourceID)
        let batchSize = max(1, Self.catalogStatusBatchSize)
        do {
            return try await reader.readCancellable { catalog, cancellation in
                var items: [MetadataBackfillStatusDisplayItem] = []
                var summary = MetadataBackfillSourceSummary()
                var rereadable = Set<String>()
                var batch: [Song] = []
                func flush() throws {
                    guard !batch.isEmpty else { return }
                    let spoken = try catalog.songIDs(batch.map(\.id), inScope: LibrarySongScope(kinds: [.spokenWord, .podcast]))
                    let result = Self.computeRemainingCounts(RemainingCountsInput(
                        sourceIDs: [sourceID], bareOnlySourceIDs: bareOnly, containerCodecOnlySourceIDs: containerCodecOnly,
                        songs: batch, disabledSourceIDs: disabled, maintenance: store, sourceTransientFailureCounts: transient,
                        isWaitingForWiFi: waitingForWiFi, spokenWordSongIDs: spoken, displaySourceID: sourceID, catalog: nil
                    ))
                    items += result.displayItems
                    if let part = result.summaries[sourceID] { summary.add(part) }
                    let listed = Set(result.displayItems.map(\.songID))
                    for song in batch where listed.contains(song.id)
                        && Self.canRereadTags(song, readable: readable, originalMedia: originalMedia, disabled: disabled) {
                        rereadable.insert(song.id)
                    }
                    batch.removeAll(keepingCapacity: true)
                }
                try catalog.forEachSong(catalog.everythingListed(sourceID: sourceID)) { _, song in
                    guard !cancellation.isCancelled else { return false }
                    batch.append(song)
                    if batch.count >= batchSize { try flush() }
                    return true
                }
                if cancellation.isCancelled { throw CancellationError() }
                try flush()
                return CatalogStatusDisplay(items: items, summary: summary, rereadableSongIDs: rereadable)
            }
        } catch {
            plog("⚠️ Backfill status page from the catalog failed source=\(sourceID.prefix(8)): \(error)")
            return nil
        }
    }

    /// 同 `canRereadTags(for:)`,用先取好的那几样(这个源能不能手动读、目录给不给原始文件、停用的源),在主线程外判断。
    nonisolated static func canRereadTags(
        _ song: Song, readable: Set<String>, originalMedia: Bool, disabled: Set<String>
    ) -> Bool {
        !song.isCueTrack
            && !song.isStreamDescriptor
            && (readable.contains(song.sourceID) || (EmbeddedMediaTrackInventory.supports(song) && originalMedia))
            && !disabled.contains(song.sourceID)
    }
}

extension MetadataBackfillSourceSummary {
    /// 分批数出来的并起来(各项都是按首相加的数)。
    mutating func add(_ other: Self) {
        pendingInspectionCount += other.pendingInspectionCount
        waitingForWiFiCount += other.waitingForWiFiCount
        retryPendingCount += other.retryPendingCount
        sourceUnavailableCount += other.sourceUnavailableCount
        fileUnavailableCount += other.fileUnavailableCount
        unreadableTagsCount += other.unreadableTagsCount
        playableIncompleteCount += other.playableIncompleteCount
        stalledCount += other.stalledCount
    }
}
