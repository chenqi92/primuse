import Foundation
import PrimuseKit

// MARK: - 服务端同步(收藏、书架收藏、评分)在歌曲模型不在内存里时要问的几件事(S7e)

extension MusicLibrary {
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
                + statistics.groupingRebuilds + statistics.failures,
            exclusions: deviceLocalExclusionRevision
        )
    }

    /// 先等路上的写都被目录确认(最多 2 秒),再返回当前一致目录版本的记号。
    func settledAuthoritativeServerSyncRead() async -> ServerSyncReadToken? {
        #if DEBUG
        if Self.serverSyncReadsCannotAnswerForTesting { return nil }
        #endif
        guard let lookup = authoritativeCatalogLookup ?? lookupOutsideTheModel else { return nil }
        let writes = lookup.pendingWrites
        if writes.pendingCount > 0 || !writes.answersLikeMemory {
            guard await writes.waitUntilAcknowledged(through: writes.lastSequence, timeout: .seconds(2)) else { return nil }
        }
        return authoritativeServerSyncReadToken()
    }

    // MARK: Song likes

    /// 服务端「喜欢」对账读的那一次身份投影(`firstSongIDs`:这个源上按路径算出的条目 id → 第一首的 id)。
    func serverFavoriteMatches(
        reader: LibraryCatalogReader, sourceID: String, wanting wanted: Set<String>, sourceType: MusicSourceType
    ) async throws -> [String: String]? {
        guard let settled = await settledAuthoritativeServerSyncRead() else { return nil }
        let matches = try await reader.firstSongIDs(sourceID: sourceID, wanting: wanted) { path in
            ServerFavoriteWritebackPolicy.songID(fromConnectorPath: path, sourceType: sourceType)
        }
        guard authoritativeServerSyncReadToken() == settled else { return nil }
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
        guard (authoritativeCatalogLookup ?? lookupOutsideTheModel) != nil else { return nil }
        // 先只答「在」:按 id 读(待写登记先答,路上的写也看得见)、专辑那一页里有这个源的歌。全都「在」就不必等、不必扫。
        if let present = presentByID(probes), present.allSatisfy({ $0 == true }) { return present.map { _ in true } }
        for _ in 1...3 {
            guard let token = await settledAuthoritativeServerSyncRead(),
                  let lookup = authoritativeCatalogLookup ?? lookupOutsideTheModel,
                  var answers = presentByID(probes) else { return nil }
            var wanted: [String: (type: MusicSourceType, items: Set<String>)] = [:]
            for (index, probe) in probes.enumerated() where answers[index] == nil {
                switch probe.subject {
                case .song(_, let sourceType):
                    wanted[probe.sourceID, default: (type: sourceType, items: [])].items.insert(probe.itemID)
                case .album:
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
                    if !checksExclusions || storedSong(id: candidate.id) != nil { items.insert(candidate.itemID) }
                }
                present[sourceID] = items
            }
            guard authoritativeServerSyncReadToken() == token else { continue }
            return zip(probes, answers).map { probe, answer in
                answer ?? (present[probe.sourceID]?.contains(probe.itemID) ?? false)
            }
        }
        return nil
    }

    func serverRatedSongsOutsideTheModel(
        sourceID: String, sourceType: MusicSourceType, itemIDs: Set<String>, withAlbumIDs: Bool
    ) async -> [(songID: String, itemID: String, albumID: String?)]? {
        #if DEBUG
        if Self.serverSyncReadsCannotAnswerForTesting { return nil }
        #endif
        guard !itemIDs.isEmpty else { return [] }
        return await serverRatedSongsOutsideTheModel(
            sourceID: sourceID, sourceType: sourceType, matching: { itemIDs.contains($0) }, withAlbumIDs: withAlbumIDs
        )
    }

    /// 同上,条目由 `matching` 判:调用方手里已经有按条目 id 的字典时直接问它,不在主线程上为这一问把整库规模的键再建成一个集合。
    /// 调用方保证至少有一个条目可能命中(同上面「空集合直接答空」)。
    func serverRatedSongsOutsideTheModel(
        sourceID: String, sourceType: MusicSourceType, matching: @escaping @Sendable (String) -> Bool, withAlbumIDs: Bool
    ) async -> [(songID: String, itemID: String, albumID: String?)]? {
        await serverRatedSongsOutsideTheModel(
            sourceID: sourceID, sourceType: sourceType, matchingRow: { _, itemID in matching(itemID) }, withAlbumIDs: withAlbumIDs
        )
    }

    /// 同上,判的是整行(本机歌曲 id 与服务端条目 id 一起看):在目录那一遍里就把用不上的行丢掉,不先攒成整个源那么多行。
    /// 结果与「先全攒下来再按同一个判断筛」相同、先后相同。`withAlbumIDs` 时专辑 id 与歌在同一条语句里读出。
    func serverRatedSongsOutsideTheModel(
        sourceID: String, sourceType: MusicSourceType,
        matchingRow: @escaping @Sendable (_ songID: String, _ itemID: String) -> Bool, withAlbumIDs: Bool
    ) async -> [(songID: String, itemID: String, albumID: String?)]? {
        #if DEBUG
        if Self.serverSyncReadsCannotAnswerForTesting { return nil }
        #endif
        for _ in 1...3 {
            guard let token = await settledAuthoritativeServerSyncRead(),
                  let lookup = authoritativeCatalogLookup ?? lookupOutsideTheModel else { return nil }
            let catalog = lookup.catalog
            let rows = await Task.detached(priority: .utility) { () -> [(songID: String, itemID: String, albumID: String?)]? in
                let job = HeavyJobLedger.begin("rating.walk")
                defer { HeavyJobLedger.end(job) }
                var found: [(songID: String, itemID: String, albumID: String?)] = []
                do {
                    try catalog.forEachSongPathCueFlagAndAlbumID(.source(sourceID), withAlbumID: withAlbumIDs) { id, filePath, isCueTrack, albumID in
                        if let itemID = Self.serverRatingItemID(filePath: filePath, isCueTrack: isCueTrack, sourceType: sourceType),
                           matchingRow(id, itemID) {
                            found.append((id, itemID, albumID))
                        }
                        return true
                    }
                    return found
                } catch {
                    return nil
                }
            }.value
            guard let rows else { return nil }
            guard authoritativeServerSyncReadToken() == token else { continue }
            guard !deviceLocalExcludedSongIdentities.isEmpty else { return rows }
            return rows.filter { storedSong(id: $0.songID) != nil }
        }
        return nil
    }

    /// 服务端专辑评分要的分组(本机专辑 → 它的歌落在哪几张服务端专辑),在目录那一遍里边走边建,内存与专辑数同阶,
    /// 不先把整个源的歌攒成数组。本机移除了的歌要按 id 在主线程上筛(少见):那时走攒成数组的老路,结果相同。
    /// nil:此刻答不了(同 `serverRatedSongsOutsideTheModel`)。
    func serverAlbumGroupsOutsideTheModel(
        sourceID: String, sourceType: MusicSourceType, songAlbumIDs: [String: String]
    ) async -> ServerRatingSyncService.AlbumGroups? {
        #if DEBUG
        if Self.serverSyncReadsCannotAnswerForTesting { return nil }
        #endif
        guard !songAlbumIDs.isEmpty else { return ServerRatingSyncService.AlbumGroups() }
        for _ in 1...3 {
            guard let token = await settledAuthoritativeServerSyncRead(),
                  let lookup = authoritativeCatalogLookup ?? lookupOutsideTheModel else { return nil }
            if !deviceLocalExcludedSongIdentities.isEmpty {
                guard let rows = await serverRatedSongsOutsideTheModel(
                    sourceID: sourceID, sourceType: sourceType, matching: { songAlbumIDs[$0] != nil }, withAlbumIDs: true
                ) else { return nil }
                var groups = ServerRatingSyncService.AlbumGroups()
                for row in rows {
                    if let localAlbumID = row.albumID, let serverAlbumID = songAlbumIDs[row.itemID] {
                        groups.add(localAlbumID: localAlbumID, serverAlbumID: serverAlbumID)
                    }
                }
                return groups
            }
            let catalog = lookup.catalog
            let groups = await Task.detached(priority: .utility) { () -> ServerRatingSyncService.AlbumGroups? in
                let job = HeavyJobLedger.begin("rating.albums")
                defer { HeavyJobLedger.end(job) }
                var groups = ServerRatingSyncService.AlbumGroups()
                do {
                    try catalog.forEachSongPathCueFlagAndAlbumID(.source(sourceID), withAlbumID: true) { _, filePath, isCueTrack, albumID in
                        if let albumID,
                           let itemID = Self.serverRatingItemID(filePath: filePath, isCueTrack: isCueTrack, sourceType: sourceType),
                           let serverAlbumID = songAlbumIDs[itemID] {
                            groups.add(localAlbumID: albumID, serverAlbumID: serverAlbumID)
                        }
                        return true
                    }
                    return groups
                } catch {
                    return nil
                }
            }.value
            guard let groups else { return nil }
            guard authoritativeServerSyncReadToken() == token else { continue }
            return groups
        }
        return nil
    }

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

    func spokenWordShelfBooksOutsideTheModel(
        sourceID: String,
        serverBookID: @escaping @Sendable (String) -> String?
    ) async -> (books: [String: String], token: ServerSyncReadToken)? {
        for _ in 1...3 {
            guard let token = await settledAuthoritativeServerSyncRead(),
                  let lookup = authoritativeCatalogLookup ?? lookupOutsideTheModel else { return nil }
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
            guard authoritativeServerSyncReadToken() == token else { continue }
            return (books, token)
        }
        return nil
    }
}
