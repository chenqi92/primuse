import Foundation
import PrimuseKit

// MARK: - 服务端同步(收藏、书架收藏、评分)在歌曲模型不在内存里时要问的几件事(S7e)

extension MusicLibrary {
    /// 从曲库目录答「有没有」时那一刻的样子:路上的写(都已确认)、目录与它的连续段(冻结、不可读、对账、导入、分组重建、
    /// 出错次数之和,同 S7a)、本机移除。读之前取一份、读完再取一份,两份相同才说明这次读的是一个完整、一致的版本 ——
    /// 答「没有」(这个源上没有这张专辑的歌、书架上没有这本书、这个源上没有这个评分条目)只能在这样的读上答。
    struct ServerSyncReadToken: Equatable {
        let pendingWrites: ObjectIdentifier
        let sequence: UInt64
        let catalog: ObjectIdentifier
        let spell: Int
        let exclusions: UInt64
    }

    /// 此刻的样子;模型在内存里、目录这条路答不了、路上还有没确认的写、目录冻着或落后时 nil。
    func serverSyncReadToken() -> ServerSyncReadToken? {
        guard !songModelAnswersFromMemory, lookupOutsideTheModel != nil, let host = catalogHost else { return nil }
        let writes = host.pendingWrites
        let mirror = host.mirror
        guard writes.pendingCount == 0, writes.answersLikeMemory, !mirror.readsAreFrozen,
              let catalog = mirror.caughtUpCatalog, !catalog.isFrozenView else { return nil }
        let statistics = mirror.statistics
        return ServerSyncReadToken(
            pendingWrites: ObjectIdentifier(writes), sequence: writes.lastSequence, catalog: ObjectIdentifier(catalog),
            spell: statistics.frozenReads + statistics.unreadableSpells + statistics.resyncs + statistics.importRuns
                + statistics.groupingRebuilds + statistics.failures,
            exclusions: deviceLocalExclusionRevision
        )
    }

    #if DEBUG
    /// 测试用:服务端同步问目录的这几处一律答不了(目录读不了、写等不到确认时的样子),不经按 id 读那条会顺带装模型的路。
    static var serverSyncReadsCannotAnswerForTesting = false
    #endif

    /// 先等路上的写都被目录确认(最多 2 秒,同 AM-a / 续播),再取此刻的样子。nil:模型在内存里、目录答不了、写等不到确认。
    func settledServerSyncRead() async -> ServerSyncReadToken? {
        #if DEBUG
        if Self.serverSyncReadsCannotAnswerForTesting { return nil }
        #endif
        guard !songModelAnswersFromMemory, let lookup = lookupOutsideTheModel else { return nil }
        let writes = lookup.pendingWrites
        if writes.pendingCount > 0 || !writes.answersLikeMemory {
            guard await writes.waitUntilAcknowledged(through: writes.lastSequence, timeout: .seconds(2)) else { return nil }
        }
        return serverSyncReadToken()
    }

    // MARK: Song likes

    /// 服务端「喜欢」对账读的那一次身份投影(`firstSongIDs`:这个源上按路径算出的条目 id → 第一首的 id)。模型在内存里时
    /// 照旧直接读(同以前)。不在时这次读要从一个完整、一致的目录版本里答(21c):清单完整时,服务端喜欢的歌在本机对不上
    /// 就不进「这个源喜欢的」,本机原来的喜欢会被撤掉 —— 先等路上的写确认,读完样子没变才给。nil:这一轮不落地、什么都不撤。
    func serverFavoriteMatches(
        reader: LibraryCatalogReader, sourceID: String, wanting wanted: Set<String>, sourceType: MusicSourceType
    ) async throws -> [String: String]? {
        let settled = isReady ? nil : await settledServerSyncRead()
        if !isReady, settled == nil { return nil }
        let matches = try await reader.firstSongIDs(sourceID: sourceID, wanting: wanted) { path in
            ServerFavoriteWritebackPolicy.songID(fromConnectorPath: path, sourceType: sourceType)
        }
        if let settled, serverSyncReadToken() != settled { return nil }
        return matches
    }

    // MARK: Ratings

    /// 评分条目「还在不在」要问的一条(`ServerRatingSyncService.hasItem(for:)` 的输入):歌曲目标带打分的那首的 id,
    /// 专辑目标带绑着它的那张本机专辑的 id。
    struct ServerRatingItemProbe: Sendable {
        enum Subject: Sendable {
            case song(id: String, sourceType: MusicSourceType)
            case album(id: String)
        }

        let sourceID: String
        let itemID: String
        let subject: Subject
    }

    /// 同 `ServerRatingSyncService.itemID(of:sourceID:sourceType:)`:这个源上、不是 CUE 分轨、不是流描述文件的歌的服务端条目 id。
    nonisolated static func serverRatingItemID(
        filePath: String, isCueTrack: Bool, sourceType: MusicSourceType
    ) -> String? {
        guard !isCueTrack, !Song.isStreamDescriptor(filePath: filePath) else { return nil }
        return ServerRatingWritebackPolicy.songID(fromConnectorPath: filePath, sourceType: sourceType)
    }

    /// `hasItem(for:)` 在歌曲模型不在内存里时的答法,一批一起答,与输入一一对应。同装着时的判法:
    /// - 歌曲目标:按 id 取打分的那首(待写登记 → 行缓存 → 目录),条目 id 对得上就在;否则看这个源上有没有哪首(不是 CUE
    ///   分轨、不是流描述文件)的条目 id 是它 —— 装着时沿整库数组走一遍,这里在主线程外按库内顺序流式扫这个源的
    ///   (id, 路径, CUE 标志)一遍,只留要找的那几个条目的命中,本机移除的再按 id 筛掉。内存与要找的条目数同阶。
    /// - 专辑目标:那张专辑的可见歌曲(目录按专辑的读法,至多 `maxMaterializedRows` 首)里有没有这个源上的。
    ///
    /// 答「不在」的那几条要从一个完整、一致的版本里答(21c):先等路上的写确认,读完时样子(`serverSyncReadToken`)没变;
    /// 变了就从头再读,最多三次。nil:此刻答不了(模型在内存里、目录答不了、读失败、专辑那一页给满了上限、一直在变)——
    /// 不是「不在」,调用方不能拿它去作废、去跳过。
    func serverRatingItemPresence(_ probes: [ServerRatingItemProbe]) async -> [Bool]? {
        guard !probes.isEmpty else { return [] }
        #if DEBUG
        if Self.serverSyncReadsCannotAnswerForTesting { return nil }
        #endif
        guard !songModelAnswersFromMemory, lookupOutsideTheModel != nil else { return nil }
        // 先只答「在」:按 id 读(待写登记先答,路上的写也看得见)、专辑那一页里有这个源的歌。全都「在」就不必等、不必扫。
        if let present = presentByID(probes), present.allSatisfy({ $0 == true }) { return present.map { _ in true } }
        for _ in 1...3 {
            guard let token = await settledServerSyncRead(), let lookup = lookupOutsideTheModel,
                  var answers = presentByID(probes) else { return nil }
            var wanted: [String: (type: MusicSourceType, items: Set<String>)] = [:]
            for (index, probe) in probes.enumerated() where answers[index] == nil {
                switch probe.subject {
                case .song(_, let sourceType):
                    wanted[probe.sourceID, default: (type: sourceType, items: [])].items.insert(probe.itemID)
                case .album:
                    // 专辑那一页(至多上限)里没有这个源的歌:在一致的版本上就是「不在」。
                    answers[index] = false
                }
            }
            var present: [String: Set<String>] = [:]
            let checksExclusions = !deviceLocalExcludedSongIdentities.isEmpty
            for (sourceID, query) in wanted {
                let catalog = lookup.catalog
                let candidates = await Task.detached(priority: .utility) { () -> [(id: String, itemID: String)]? in
                    var found: [(id: String, itemID: String)] = []
                    var foundItems = Set<String>()
                    do {
                        try catalog.forEachSongPathAndCueFlag(.source(sourceID)) { id, filePath, isCueTrack in
                            guard let itemID = Self.serverRatingItemID(
                                filePath: filePath, isCueTrack: isCueTrack, sourceType: query.type
                            ), query.items.contains(itemID) else { return true }
                            found.append((id, itemID))
                            foundItems.insert(itemID)
                            // 没有本机移除时每个条目有一首就够了;有的话命中的那首可能被移除,接着找。
                            return checksExclusions || foundItems.count < query.items.count
                        }
                    } catch {
                        return nil
                    }
                    return found
                }.value
                guard let candidates else { return nil }
                var items = Set<String>()
                for candidate in candidates where !items.contains(candidate.itemID) {
                    // 本机移除的不在内存模型里:按 id 读一次,读法本身就把它们去掉(`admittedOutsideTheModel`)。
                    if !checksExclusions || storedSong(id: candidate.id) != nil { items.insert(candidate.itemID) }
                }
                present[sourceID] = items
            }
            // 读的这一会儿别处写了(扫描的一批、补读、iCloud 的墓碑……)或者模型装回来了:这一份不作数,从头再读。
            guard serverSyncReadToken() == token else { continue }
            return zip(probes, answers).map { probe, answer in
                answer ?? (present[probe.sourceID]?.contains(probe.itemID) ?? false)
            }
        }
        return nil
    }

    /// 只按 id 与专辑那一页答「在」:在的是 true,别的(打分的那首不在或换了条目、专辑那一页里没有这个源的歌)是 nil,
    /// 留给一致的版本去答。nil(整个):专辑那一页读不了、或者给满了上限还没有这个源的歌。
    private func presentByID(_ probes: [ServerRatingItemProbe]) -> [Bool?]? {
        var answers = [Bool?](repeating: nil, count: probes.count)
        for (index, probe) in probes.enumerated() {
            switch probe.subject {
            case .song(let id, let sourceType):
                if let song = storedSong(id: id), song.sourceID == probe.sourceID,
                   Self.serverRatingItemID(filePath: song.filePath, isCueTrack: song.isCueTrack, sourceType: sourceType)
                    == probe.itemID {
                    answers[index] = true
                }
            case .album(let id):
                guard let songs = songsFromTheCatalog(forAlbum: id) else { return nil }
                if songs.contains(where: { $0.sourceID == probe.sourceID }) {
                    answers[index] = true
                } else if songs.count >= LibraryScale.maxMaterializedRows {
                    return nil
                }
            }
        }
        return answers
    }

    // MARK: Ting Reader shelf

    /// 这个源在书架上的书:服务端书 id → 书架上的书 id(同一本服务端书的条目分在几本里时取库内顺序第一条的),同
    /// `ServerBookFavoriteSyncService.localBooks` 从 `spokenWordBookAssignments` 算的那一份。歌曲模型不在内存里时用:
    /// 先等路上的写确认,在主线程外流式读目录(`songBook` 里记的就是书架分书的结果),只留每本服务端书的第一本 ——
    /// 结果与书数同阶,不攒整个书架的条目;读完样子没变才给(书架上少一本,对账会把它当成本机没有、丢掉它的基线)。
    /// `serverBookID` 把路径认成服务端书 id。另给读的那一刻的样子:调用方之后又等了别的(收藏顺序的成员资格),落地前
    /// 拿它再比一次。nil:此刻答不了(模型在内存里、目录答不了、读失败、一直在变)。
    func spokenWordShelfBooksOutsideTheModel(
        sourceID: String,
        serverBookID: @escaping @Sendable (String) -> String?
    ) async -> (books: [String: String], token: ServerSyncReadToken)? {
        for _ in 1...3 {
            guard let token = await settledServerSyncRead(), let lookup = lookupOutsideTheModel else { return nil }
            let catalog = lookup.catalog
            let books = await Task.detached(priority: .utility) { () -> [String: String]? in
                var result: [String: String] = [:]
                do {
                    try catalog.forEachSpokenWordBookAssignment(sourceID: sourceID) { filePath, bookID in
                        if let serverID = serverBookID(filePath), result[serverID] == nil { result[serverID] = bookID }
                        return true
                    }
                } catch {
                    return nil
                }
                return result
            }.value
            guard let books else { return nil }
            guard serverSyncReadToken() == token else { continue }
            return (books, token)
        }
        return nil
    }
}
