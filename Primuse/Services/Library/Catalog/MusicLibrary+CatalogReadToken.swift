import Foundation
import PrimuseKit

// MARK: - 从曲库目录答「有没有」时那一刻的样子

extension MusicLibrary {
    /// 从曲库目录答「有没有」时那一刻的样子:路上的写(都已确认)、目录与它的连续段(冻结、不可读、对账、导入、分组重建、
    /// 出错次数之和)、本机移除。读之前取一份、读完再取一份,两份相同才说明这次读的是一个完整、一致的版本 ——
    /// 答「没有」(这个源上没有这张专辑的歌、书架上没有这本书、这个源上没有这个评分条目)只能在这样的读上答。
    struct ServerSyncReadToken: Equatable {
        let pendingWrites: ObjectIdentifier
        let sequence: UInt64
        let catalog: ObjectIdentifier
        let spell: Int
        let exclusions: UInt64
    }

    /// 此刻的样子;目录答不了、路上还有没确认的写、目录冻着或落后时 nil。
    func serverSyncReadToken() -> ServerSyncReadToken? {
        guard lookupOutsideTheModel != nil, let host = catalogHost else { return nil }
        let writes = host.pendingWrites
        let mirror = host.mirror
        guard writes.pendingCount == 0, writes.answersLikeMemory, !mirror.readsAreFrozen,
              let catalog = mirror.caughtUpCatalog, !catalog.isFrozenView else { return nil }
        let statistics = mirror.statistics
        return ServerSyncReadToken(
            pendingWrites: ObjectIdentifier(writes), sequence: writes.lastSequence, catalog: ObjectIdentifier(catalog),
            spell: statistics.frozenReads + statistics.unreadableSpells + statistics.resyncs + statistics.importRuns
                + statistics.regroupings + statistics.failures,
            exclusions: deviceLocalExclusionRevision
        )
    }

    /// 权威目录模式下的服务端同步一致性记号(不论过渡期模型是否在内存里均按目录版本核对)。
    func authoritativeServerSyncReadToken() -> ServerSyncReadToken? {
        #if DEBUG
        if Self.serverSyncReadsCannotAnswerForTesting { return nil }
        #endif
        guard (authoritativeCatalogLookup ?? lookupOutsideTheModel) != nil,
              let host = catalogHost else { return nil }
        let writes = host.pendingWrites
        let mirror = host.mirror
        guard writes.pendingCount == 0, writes.answersLikeMemory, !mirror.readsAreFrozen,
              let catalog = mirror.caughtUpCatalog, !catalog.isFrozenView else { return nil }
        let statistics = mirror.statistics
        return ServerSyncReadToken(
            pendingWrites: ObjectIdentifier(writes), sequence: writes.lastSequence, catalog: ObjectIdentifier(catalog),
            spell: statistics.frozenReads + statistics.unreadableSpells + statistics.resyncs + statistics.importRuns
                + statistics.regroupings + statistics.failures,
            exclusions: deviceLocalExclusionRevision
        )
    }

    #if DEBUG
    /// 测试用:服务端同步问目录的这几处一律答不了(目录读不了、写等不到确认时的样子)。
    static var serverSyncReadsCannotAnswerForTesting = false
    #endif

    /// 先等路上的写都被目录确认(最多 2 秒),再取此刻的样子。nil:目录答不了、写等不到确认。
    func settledServerSyncRead() async -> ServerSyncReadToken? {
        #if DEBUG
        if Self.serverSyncReadsCannotAnswerForTesting { return nil }
        #endif
        guard let lookup = lookupOutsideTheModel else { return nil }
        let writes = lookup.pendingWrites
        if writes.pendingCount > 0 || !writes.answersLikeMemory {
            guard await writes.waitUntilAcknowledged(through: writes.lastSequence, timeout: .seconds(2)) else { return nil }
        }
        return serverSyncReadToken()
    }
}
