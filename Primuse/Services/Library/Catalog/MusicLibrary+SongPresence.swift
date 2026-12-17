import Foundation
import PrimuseKit

// MARK: - 「这首还在不在曲库里」只读 id(歌曲模型不在内存里时,歌单与最近播放的清理及存在性检查用)

extension MusicLibrary {
    #if DEBUG
    /// 测试:按 id / 源列只问存在性(零整行解码)答出的批,每批记传入的 id 数。
    nonisolated(unsafe) static var smallStatePresenceReadsForTesting: [Int]?
    /// 测试:小状态或行写入走 `rowsForWritingWithoutTheModel` 解码整首歌的批,每批记传入的 id 数。
    nonisolated(unsafe) static var smallStateRowReadsForTesting: [Int]?
    #endif

    /// 按歌单分批查行号。重复成员只保留第一项，尚在等待匹配的成员保留原位。
    nonisolated static func checkedMemberships(
        reader: LibraryCatalogReader, playlists: [String: [String]], history: [String],
        identities: [String: [PendingSongIdentity]], placeholders: [String: PlaylistPendingEntry],
        pending: [String: LibrarySongOverlay.Lookup], retained: [String: Song],
        prefixes: [String: String], tombstones: Set<String>
    ) async throws -> (playlists: [String: [String]], history: [String], placeholders: [String: PlaylistPendingEntry], removed: Int) {
        try await reader.readCancellable { catalog, cancellation in
            func present(_ id: String, stored: Bool) -> Bool {
                switch pending[id] {
                case .present?, .renamed?: return true
                case .deleted?: break
                case .unknown?, nil: if stored { return true }
                }
                guard let song = retained[id] else { return false }
                let key = LibrarySongAdmissionPolicy.identityKey(
                    prefix: prefixes[song.sourceID], sourceID: song.sourceID, filePath: song.filePath
                )
                return !tombstones.contains(key)
            }

            func checked(_ ids: [String], playlist: String?) throws -> [String] {
                let waiting = Set((playlist.flatMap { identities[$0] } ?? []).map { $0.identity.songID })
                var seen = Set<String>()
                var kept = [String]()
                let size = LibraryScale.maxMaterializedRows
                for start in stride(from: 0, to: ids.count, by: size) {
                    try cancellation.check()
                    let chunk = Array(ids[start..<min(start + size, ids.count)])
                    for (id, row) in zip(chunk, try catalog.rowids(forIDs: chunk)) {
                        let inLibrary = present(id, stored: row != nil)
                        if playlist != nil {
                            guard inLibrary || placeholders[id] != nil || waiting.contains(id),
                                  seen.insert(id).inserted else { continue }
                        } else if !inLibrary { continue }
                        kept.append(id)
                    }
                }
                return kept
            }

            var result = playlists
            var removed = 0
            for (key, members) in playlists {
                let kept = try checked(members, playlist: key)
                if kept.count != members.count {
                    result[key] = kept
                    removed += members.count - kept.count
                }
            }
            return (result, try checked(history, playlist: nil),
                    Self.referencedPendingEntries(placeholders, memberships: result), removed)
        }
    }

    /// 歌单成员与最近播放的清理在模型不在内存里时问的「这些 id 还在不在曲库里」:没有本机移除的歌时,答案只看 id
    /// (待写登记里路上的改动先算,改名而来的按旧 id 查,其余读目录的源那一列),不按 id 把整首歌解出来 —— 一份几千首的
    /// 歌单整遍核对时那要在主线程上解几千行(S7a 量过:10 万首 247 ms,50 万首 766 ms)。与解出整首再看在不在的答案
    /// 相同(同一个按 id 的解析,`LibraryCatalogSongLookup.sourceIDs(ids:)`)。
    ///
    /// nil:这条捷径此刻不用 —— 有本机移除的歌(要按身份筛、留着的那一份也算在),或者目录此刻答不了;调用方照旧按整首
    /// 读(那条路答不了就什么都不清)。
    func presentSongIDsOutsideTheModel(_ ids: [String]) -> Set<String>? {
        guard deviceLocalExcludedSongIdentities.isEmpty, deviceLocalExcludedSongsByID.isEmpty,
              let lookup = lookupOutsideTheModel else { return nil }
        do {
            let sources = try lookup.sourceIDs(ids: ids)
            return Set(zip(ids, sources).compactMap { id, source in source == nil ? nil : id })
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 只问「这些 id 在不在曲库里」的小状态突变入口(`createPlaylist`、文件夹歌单成员、`resolvePendingEntry`、整份替换等):
    /// 模型不在内存里时优先走 `presentSongIDsOutsideTheModel`(只读 id / 源列,分批 `IN` 查询,零整行解码);有本机移除的
    /// 歌时才退回 `rowsForWritingWithoutTheModel` 按身份筛。目录此刻答不了或前面排着突变时照旧排队等模型。
    func songPresenceForSmallState(
        _ ids: [String], orDeferring work: @escaping @MainActor () -> Void, caller: StaticString = #function
    ) -> SmallStateSongAccess? {
        if let lookup = smallStateWritesWithoutTheModel {
            if ids.isEmpty { return .present([]) }
            if deviceLocalExcludedSongIdentities.isEmpty, deviceLocalExcludedSongsByID.isEmpty {
                if let present = presentSongIDsOutsideTheModel(ids) {
                    #if DEBUG
                    Self.smallStatePresenceReadsForTesting?.append(ids.count)
                    #endif
                    return .present(present)
                }
            } else if let rows = rowsForWritingWithoutTheModel(ids, lookup: lookup) {
                return .present(Set(rows.keys))
            }
        }
        if deferringUntilReady(work, caller: caller) { return nil }
        return .memory
    }
}

extension MusicLibrary {
    /// 这些 id 里已经不在曲库里的(与逐首 `storedSong(id:) == nil` 同一口径):没有本机移除的歌时按批问
    /// (`presentSongIDsOutsideTheModel`,一句几百个 id,走按 id 读专用的连接),有时按批读出存着的行、按身份筛。
    /// 播放会话记忆在扫描剪枝之后核对整条队列与续接名单,原来逐首在主线程上查,几千首就卡十几秒(真机 d10 量到 14 s)。
    ///
    /// nil:目录此刻答不了(写还没确认、读失败):调用方不能当「都不在了」。
    func absentSongIDsOutsideTheModel(_ ids: [String]) -> Set<String>? {
        guard !ids.isEmpty else { return [] }
        #if DEBUG
        if Self.absentSongIDsCannotAnswerForTesting { return nil }
        Self.absentSongIDBatchesForTesting?.append(ids.count)
        #endif
        if deviceLocalExcludedSongIdentities.isEmpty, deviceLocalExcludedSongsByID.isEmpty {
            guard let present = presentSongIDsOutsideTheModel(ids) else { return nil }
            return Set(ids.filter { !present.contains($0) })
        }
        // 读失败要答「答不了」:逐首 `storedSong(id:)` 分不出读失败与不在,扫描收尾读错一次就把整条队列与续接名单当成已删。
        guard let lookup = lookupOutsideTheModel, let rows = rowsForWritingWithoutTheModel(ids, lookup: lookup) else { return nil }
        return Set(ids.filter { rows[$0] == nil })
    }

    /// 同上,`ids` 可以很长(续接名单可以是整个曲库,在映射文件里):按 `batchSize` 一批问,批与批之间让出主线程,
    /// 不攒成一个整库的数组。哪一批答不了就整个答不了(nil)。
    func absentSongIDsOutsideTheModel<S: Sequence>(among ids: S, batchSize: Int = 500) async -> Set<String>?
    where S.Element == String {
        var absent = Set<String>()
        var batch: [String] = []
        batch.reserveCapacity(batchSize)
        for id in ids {
            batch.append(id)
            guard batch.count >= batchSize else { continue }
            guard let found = absentSongIDsOutsideTheModel(batch) else { return nil }
            absent.formUnion(found)
            batch.removeAll(keepingCapacity: true)
            await Task.yield()
        }
        guard !batch.isEmpty else { return absent }
        guard let found = absentSongIDsOutsideTheModel(batch) else { return nil }
        return absent.union(found)
    }

    #if DEBUG
    /// 测试:`absentSongIDsOutsideTheModel` 每一批问的 id 数。
    nonisolated(unsafe) static var absentSongIDBatchesForTesting: [Int]?
    /// 测试:当作目录此刻答不了。
    nonisolated(unsafe) static var absentSongIDsCannotAnswerForTesting = false
    #endif
}

extension MusicLibrary {
    /// 这位艺人名下有没有 Apple Music 资料库里的歌(封面视图据此决定要不要去取 Apple Music 的艺人图)。
    /// 能按目录直接答时只问「有没有」(`artistSourcePresence`,碰到第一首就停,按 id 读专用的连接),不把名下的歌整份
    /// 列出来逐首解码 —— 封面视图在主线程上为每位艺人问一次,大艺人几千首,还排在连接池后面(真机 d12)。
    func artistHasAppleMusicSongs(_ artistID: String) -> Bool {
        if let answer = artistHasSongs(inSource: AppleMusicLibraryIdentity.sourceID, artistID: artistID) { return answer }
        return artistSongs(artistID).contains { $0.sourceID == AppleMusicLibraryIdentity.sourceID }
    }

    /// 头像和编辑器可以等后台读取。仅有专辑署名或带有本机移除记录时，点查答不了，要按可见歌曲再判断。
    func artistHasAppleMusicSongsOffTheMain(_ artistID: String, allowCatalogEstimate: Bool = false) async -> Bool {
        let sourceID = AppleMusicLibraryIdentity.sourceID
        // 自动选头像图源时允许忽略待写入和本机移除的少数行，编辑器则按实际可见歌曲判断。
        let exact = deviceLocalExcludedSongIdentities.isEmpty && deviceLocalExcludedSongsByID.isEmpty
            && lookupOutsideTheModel?.pendingWrites.pendingCount == 0
        if exact || allowCatalogEstimate,
           let reader = readableCatalogReader,
           let presence = try? await reader.read({ try $0.artistSourcePresence(artistID: artistID, sourceID: sourceID) }),
           presence.hasSongs {
            return presence.songsInSource
        }
        guard !Task.isCancelled, let songs = await artistSongsOffTheMain(artistID) else { return false }
        return songs.contains { $0.sourceID == sourceID }
    }

    /// 只在与逐首看一定相同时给答案:没有本机移除的歌(那要按身份筛)、路上没有没确认的写(列歌时要按待写登记改过的
    /// 样子看)、名下有歌(只当过专辑艺人的人要按署名的专辑另算)。nil:调用方照原来整份列歌判。
    func artistHasSongs(inSource sourceID: String, artistID: String) -> Bool? {
        guard deviceLocalExcludedSongIdentities.isEmpty, deviceLocalExcludedSongsByID.isEmpty,
              let lookup = lookupOutsideTheModel, lookup.pendingWrites.pendingCount == 0,
              let presence = try? lookup.catalog.artistSourcePresence(artistID: artistID, sourceID: sourceID),
              presence.hasSongs else { return nil }
        observeCatalogSongs()
        return presence.songsInSource
    }
}

extension LibraryCatalogSongLookup {
    /// 候选仅来自本机移除记录，启动时复用同一次按源统计得到的源 ID。
    func localExclusionCandidates(
        retainedSongs: [String: Song], identities: Set<String>, sourceIDs: [String]
    ) throws -> [Song] {
        guard !identities.isEmpty else { return [] }
        var candidateIDs = Set(retainedSongs.keys)
        for retained in retainedSongs.values {
            if let id = try catalog.songID(sourceID: retained.sourceID, filePath: retained.filePath) {
                candidateIDs.insert(id)
            }
        }
        for identity in identities {
            for sourceID in sourceIDs where identity.hasPrefix(sourceID + ":") {
                let filePath = String(identity.dropFirst(sourceID.count + 1))
                if let id = try catalog.songID(sourceID: sourceID, filePath: filePath) {
                    candidateIDs.insert(id)
                }
            }
        }
        return try songs(ids: Array(candidateIDs)).compactMap { $0 }
    }
}
