import Foundation
import PrimuseKit

// MARK: - 服务端同步(收藏、书架收藏、评分)在歌曲模型不在内存里时要问的几件事(S7e)

extension MusicLibrary {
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

    /// 扫描读到的服务端评分(`ServerRatingSyncService.serverRatingsObserved` / `serverAlbumRatingsObserved`,S7c)在歌曲模型不在内存里时
    /// 要的那几首:这个源上、不是 CUE 分轨、不是流描述文件、条目 id 在 `itemIDs` 里的歌,(id, 条目 id),库内顺序 —— 装着时沿
    /// `library.songs` 走一遍筛出来的正是这些。`withAlbumIDs`:顺带给每一首此刻所在的专辑(目录按 `effectiveAlbumRef` 归的那一张,
    /// 只看启用的源,同装着时 `song.albumID`);没有专辑的那首是 nil。
    ///
    /// 采纳会改本机的评分,要从一个完整、一致的版本里答(21c):先等路上的写确认,在主线程外流式读这个源的 (id, 路径, CUE 标志)
    /// 与专辑,读完记号(`serverSyncReadToken`)没变才给,变了从头再读,至多三次;本机移除的按 id 筛掉(读法本身就把它们去掉)。
    /// nil:此刻答不了(模型在内存里、目录答不了、读失败、一直在变)—— 调用方这一次不采纳,下一次走查再看(同以前没就绪时)。
    func serverRatedSongsOutsideTheModel(
        sourceID: String, sourceType: MusicSourceType, itemIDs: Set<String>, withAlbumIDs: Bool
    ) async -> [(songID: String, itemID: String, albumID: String?)]? {
        #if DEBUG
        if Self.serverSyncReadsCannotAnswerForTesting { return nil }
        #endif
        guard !itemIDs.isEmpty else { return [] }
        for _ in 1...3 {
            guard let token = await settledServerSyncRead(), let lookup = lookupOutsideTheModel else { return nil }
            let catalog = lookup.catalog
            let rows = await Task.detached(priority: .utility) { () -> [(songID: String, itemID: String, albumID: String?)]? in
                var found: [(songID: String, itemID: String, albumID: String?)] = []
                do {
                    try catalog.forEachSongPathAndCueFlag(.source(sourceID)) { id, filePath, isCueTrack in
                        if let itemID = Self.serverRatingItemID(filePath: filePath, isCueTrack: isCueTrack, sourceType: sourceType),
                           itemIDs.contains(itemID) {
                            found.append((id, itemID, nil))
                        }
                        return true
                    }
                    guard withAlbumIDs, !found.isEmpty else { return found }
                    var albums: [String: String] = [:]
                    let ids = found.map(\.songID)
                    for start in stride(from: 0, to: ids.count, by: LibraryScale.maxMaterializedRows) {
                        let chunk = Array(ids[start..<min(ids.count, start + LibraryScale.maxMaterializedRows)])
                        albums.merge(try catalog.visibleAlbumIDs(forSongIDs: chunk)) { first, _ in first }
                    }
                    return found.map { ($0.songID, $0.itemID, albums[$0.songID]) }
                } catch {
                    return nil
                }
            }.value
            guard let rows else { return nil }
            guard serverSyncReadToken() == token else { continue }
            guard !deviceLocalExcludedSongIdentities.isEmpty else { return rows }
            // 本机移除的不在内存模型里:按 id 读一次,读法本身就把它们去掉(`admittedOutsideTheModel`)。
            return rows.filter { storedSong(id: $0.songID) != nil }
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
