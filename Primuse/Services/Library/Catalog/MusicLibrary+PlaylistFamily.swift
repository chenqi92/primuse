import Foundation
import PrimuseKit

// MARK: - 歌单这一族在歌曲模型不在内存里时(S7c)

/// 建歌单、导入与合并导入、亲手点亮占位、文件夹歌单的成员、「我喜欢」的整份替换、iCloud 冲突时的歌单与播放记录合并,
/// 以及歌单占位、带走的标记的自动匹配:歌曲模型放掉之后(或者从没装过)不排队等模型,从小状态与曲库目录答,落地的与
/// 模型在内存里时相同。模型在内存里时(开关关着时总是这样)每一处在第一个条件就回到原来那条路。
///
/// 「答不了」从不当成「没有」:目录此刻读不出、读的途中曲库变了、候选多到取不全,就照旧排队等模型(入口),或者这一次不配
/// (占位与带走的标记:留着,下一次曲库变了、或者装回来之后再配)—— 一个成员、一条占位、一个喜欢都不因此去掉。
extension MusicLibrary {
    // MARK: iCloud 冲突时的合并

    /// `mergeRemotePlaylist` 认身份要的全部:服务器那一份的身份,加上这张歌单还在等认领的身份(合并之前先把本机成员与
    /// 同步基线里它们占着的 id 换成认出来的歌)。CK-b 的候选要盖住这两样,合并才不排队。
    func remoteMergeIdentities(playlistID: String, _ additional: [SongIdentity]) -> [SongIdentity] {
        guard let waiting = pendingPlaylistIdentities[playlistID], !waiting.isEmpty else { return additional }
        return additional + waiting.map(\.identity)
    }

    /// CloudKit 排落地计划时把这张歌单还在等认领的身份一起读出。
    func waitingSongIdentities(forPlaylist playlistID: String) -> [SongIdentity] {
        pendingPlaylistIdentities[playlistID]?.map(\.identity) ?? []
    }

    // MARK: 等认领的身份只按 id 重试(iOS 前台)

    /// `flushPendingIdentities(exactIDOnly: true)` 在模型不在内存里时的索引(S7c):按 id 在不在,用 CK-b 读好的那一份;本机文件源的
    /// 相对路径,用候选里可见的、本机文件源上的行(库内顺序)—— 同 `makeDeviceLocalPathIndex` 从可见数组里按源取的那些。候选的读法
    /// 本来就收路径对得上的行(`identityCandidates`)。几个本机文件源上有同一个相对路径时,数组那一边按源的集合顺序排(集合顺序本身
    /// 每次进程不定),这里按库内顺序。nil:模型在内存里、没装上候选、候选盖不住这些身份 —— 调用方照旧读可见数组。
    func catalogExactIDResolutionIndex(for identities: [SongIdentity]) -> IdentityResolutionIndex? {
        guard let resolution = activeCatalogIdentityResolution,
              catalogIdentityResolution(resolution, covers: identities) else { return nil }
        var index = IdentityResolutionIndex(songIDByCloudPath: [:], titleCandidates: [:])
        index.presentSongIDs = resolution.presentIDs
        let requested = Set(identities.lazy.filter(SongIdentityDeviceLocalPathMatch.isEligible).map(\.filePath))
        guard !requested.isEmpty, let sourceIDs = deviceLocalSourceIDsProvider?(), !sourceIDs.isEmpty else { return index }
        let disabled = preparingDisabledSourceIDs ?? disabledSourceIDs
        for song in resolution.rows
        where sourceIDs.contains(song.sourceID) && !disabled.contains(song.sourceID) && requested.contains(song.filePath) {
            index.deviceLocalPathCandidates[song.filePath, default: []].append(Self.deviceLocalPathCandidate(song))
        }
        return index
    }

    // MARK: 建歌单、导入、合并导入、文件夹歌单

    /// 合并导入要比的歌:导入里已经对上的歌,和目标歌单现在的成员(按它们的歌名、艺人、时长认重复)。
    func importMergeAskedIDs(_ members: [PlaylistImportMember], intoPlaylist playlistID: String) -> [String] {
        var asked = playlistSongIDs[playlistID] ?? []
        for case .song(let id, _) in members { asked.append(id) }
        return asked
    }

    /// 批量导入一次问齐整批歌:新建歌单只问「在不在曲库里」(`presentSongIDsOutsideTheModel`,零整行解码),只有合并进已有
    /// 歌单的那几份才解码整行算匹配键(`rowsForWritingWithoutTheModel`)。去「我喜欢」的那几份由 `importLikedMembers` 一起读。
    func importAccessForSmallState(
        _ writes: [PlaylistImportWrite], orDeferring work: @escaping @MainActor () -> Void,
        caller: StaticString = #function
    ) -> SmallStateSongAccess? {
        var presenceIDs: [String] = []
        var mergeIDs: [String] = []
        for write in writes {
            switch write {
            case .newPlaylist(_, let members):
                for case .song(let id, _) in members { presenceIDs.append(id) }
            case .merge(let members, let playlistID):
                mergeIDs.append(contentsOf: importMergeAskedIDs(members, intoPlaylist: playlistID))
            case .likedSongs:
                continue
            }
        }
        guard !mergeIDs.isEmpty else {
            return songPresenceForSmallState(presenceIDs, orDeferring: work, caller: caller)
        }
        if let lookup = smallStateWritesWithoutTheModel {
            let present: Set<String>?
            if presenceIDs.isEmpty {
                present = []
            } else if deviceLocalExcludedSongIdentities.isEmpty, deviceLocalExcludedSongsByID.isEmpty {
                present = presentSongIDsOutsideTheModel(presenceIDs)
                #if DEBUG
                if present != nil { Self.smallStatePresenceReadsForTesting?.append(presenceIDs.count) }
                #endif
            } else {
                present = rowsForWritingWithoutTheModel(presenceIDs, lookup: lookup).map { Set($0.keys) }
            }
            if let present, let rows = rowsForWritingWithoutTheModel(mergeIDs, lookup: lookup) {
                return .present(present, rows: rows)
            }
        }
        if deferringUntilReady(work, caller: caller) { return nil }
        return .memory
    }

    /// 文件夹歌单换成员要问的歌:交来的每一份成员(不在曲库里的照旧滤掉)。
    func folderMembershipAskedIDs(_ memberships: [String: [String]], _ expectedBindings: [String: PlaylistFolderBinding]) -> [String] {
        var asked: [String] = []
        for (playlistID, members) in memberships where expectedBindings[playlistID] != nil {
            asked.append(contentsOf: members)
        }
        return asked
    }

    // MARK: 「我喜欢」的整份替换与本地播客分流

    /// `replacePlaylistSongs` 替换「我喜欢」时问歌的读法。模型在内存里(或者此刻小状态不能不靠模型落盘):同以前,排队或
    /// `.memory`。放掉之后:`likedPodcastIDsOutsideTheModel` 把已提交目录的类别列与 `pendingWrites` 在途覆盖层合起来判,
    /// 后台扫描或补读在途时不再排队装模型,只在目录本身不可读或正在对账/重分组时才照旧排队;成员在不在只走存在性读法。
    func likedReplacementAccess(
        _ songIDs: [String], orDeferring work: @escaping @MainActor () -> Void
    ) -> SmallStateSongAccess? {
        let caller: StaticString = "replacePlaylistSongs(playlistID:songIDs:)"
        guard smallStateWritesWithoutTheModel != nil else {
            return deferringUntilReady(work, caller: caller) ? nil : .present([])
        }
        guard likedPodcastIDsOutsideTheModel() != nil else {
            return deferringUntilReady(work, caller: caller) ? nil : .present([])
        }
        let current = playlistSongIDs[Self.likedSongsPlaylistID] ?? []
        return songPresenceForSmallState(songIDs + current, orDeferring: work, caller: caller)
    }

    func likedReplacementPodcastTest(_ access: SmallStateSongAccess) -> ((String) -> Bool)? {
        switch access {
        case .memory, .stored, .present:
            guard let podcastIDs = likedPodcastIDsOutsideTheModel() else { return { _ in true } }
            guard !podcastIDs.isEmpty else { return nil }
            return { podcastIDs.contains($0) }
        }
    }

    func isLocalPodcastOutsideTheModel(
        _ song: Song, genreVerdicts: inout [String: ListeningContentKind]
    ) -> Bool {
        guard isVisibleOutsideTheModel(song), admittedOutsideTheModel(song) != nil,
              !visibleContentClassification.collectionOnlySongIDs.contains(song.id) else { return false }
        return visibleContentClassification.kind(of: song, genreVerdicts: &genreVerdicts) == .podcast
    }

    /// 模型不在内存里时「我喜欢」里的本地播客单集:已提交目录的类别列与 `pendingWrites` 在途覆盖层合起来判 ——
    /// 在途删掉的不算,在途写入或改名的直接按覆盖层那一行判播客分类,其余问目录的 `.podcast` 范围。路上没有未确认写入
    /// 时按目录修订号与成员修订号记住。只在模型已在内存里、或目录本身不可读 / 正在对账重分组时返回 nil。
    func likedPodcastIDsOutsideTheModel() -> Set<String>? {
        guard let lookup = lookupOutsideTheModel, let host = catalogHost, !host.mirror.readsAreFrozen else { return nil }
        let catalogRevision = (host.mirror.mirroredStoreRevision ?? host.revisions.catalogRevision)
            &+ Int64(bitPattern: localPodcastContentRevision)
        let canMemoize = lookup.pendingWrites.pendingCount == 0
            && queuedSongFieldEdits.isEmpty
            && preparingDisabledSourceIDs == nil
        if canMemoize, let memo = likedPodcastIDsOutsideTheModelMemo,
           memo.catalog == catalogRevision, memo.membership == playlistMembershipRevision {
            return memo.ids
        }
        let liked = playlistSongIDs[Self.likedSongsPlaylistID] ?? []
        guard !liked.isEmpty else {
            if canMemoize { likedPodcastIDsOutsideTheModelMemo = (catalogRevision, playlistMembershipRevision, []) }
            return []
        }
        let pending = lookup.pendingWrites.lookups(liked)
        var ids = Set<String>()
        var catalogAsked: [String] = []
        var verdicts: [String: ListeningContentKind] = [:]
        do {
            for (offset, id) in liked.enumerated() {
                if queuedSongFieldEdits[id] != nil {
                    if let song = withQueuedFieldEdits(try lookup.song(id: id)),
                       isLocalPodcastOutsideTheModel(song, genreVerdicts: &verdicts) {
                        ids.insert(id)
                    }
                    continue
                }
                switch pending?[offset] ?? .unknown {
                case .unknown:
                    catalogAsked.append(id)
                case .deleted:
                    break
                case .present(let song):
                    if isLocalPodcastOutsideTheModel(song, genreVerdicts: &verdicts) {
                        ids.insert(id)
                    }
                case .renamed:
                    if let song = try lookup.song(id: id),
                       isLocalPodcastOutsideTheModel(song, genreVerdicts: &verdicts) {
                        ids.insert(id)
                    }
                }
            }
            if !catalogAsked.isEmpty {
                // 按 id 读专用的连接(与连接池里那条同一句、同一口径):主线程上算歌单成员(Siri 推荐、歌单页)时要它,
                // 扫描收尾时池里两条读连接都被后台占着,排队要等好几秒(真机 d10 量到 8 s)。
                let candidates = try lookup.catalog.songIDsAtPoint(catalogAsked, kinds: [.podcast])
                if deviceLocalExcludedSongIdentities.isEmpty, preparingDisabledSourceIDs == nil {
                    ids.formUnion(candidates)
                } else if !candidates.isEmpty {
                    let ordered = Array(candidates)
                    let page = LibraryScale.maxMaterializedRows
                    for start in stride(from: 0, to: ordered.count, by: page) {
                        let chunk = Array(ordered[start..<min(ordered.count, start + page)])
                        for song in try lookup.catalog.songs(ids: chunk)
                        where isVisibleOutsideTheModel(song) && admittedOutsideTheModel(song) != nil {
                            ids.insert(song.id)
                        }
                    }
                }
            }
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
        if canMemoize {
            likedPodcastIDsOutsideTheModelMemo = (catalogRevision, playlistMembershipRevision, ids)
        }
        return ids
    }

    /// 模型不在内存里时喜欢的本地播客单集(`likedLocalPodcastSongs()`):喜欢的歌里算作播客的那些,
    /// 按同一条先后规则排,再按 id 取可见的。nil:模型在内存里,或者目录此刻答不了。
    func likedLocalPodcastSongsOutsideTheModel() -> [Song]? {
        guard let podcastIDs = likedPodcastIDsOutsideTheModel(), let lookup = lookupOutsideTheModel else { return nil }
        guard !podcastIDs.isEmpty else { return [] }
        let liked = playlistSongIDs[Self.likedSongsPlaylistID] ?? []
        let ordered = LikedSongsPodcastSplitPolicy.podcastsNewestFirst(liked) { podcastIDs.contains($0) }
        return visibleSongsOutsideTheModel(ids: ordered, lookup: lookup)
    }

    /// 模型不在内存里时把歌单成员里可见的逐首交给 `accumulator`(`playlistBrowseSummary`),按 id 分批从目录取。
    /// false:途中目录答不了,调用方照旧答。
    func considerVisibleMembersOutsideTheModel(
        _ ids: [String], lookup: LibraryCatalogSongLookup, into accumulator: inout PlaylistBrowseArtworkAccumulator
    ) -> Bool {
        let page = LibraryScale.maxMaterializedRows
        var considered = accumulator
        for start in stride(from: 0, to: ids.count, by: page) {
            guard let songs = visibleSongsOutsideTheModel(ids: Array(ids[start..<min(ids.count, start + page)]), lookup: lookup) else {
                return false
            }
            for song in songs { considered.consider(song) }
        }
        accumulator = considered
        return true
    }

    // MARK: 歌单占位与带走的标记的自动匹配

    /// 占位、带走的标记此刻能不能不靠模型去配:模型不在内存里,小状态落得了盘,前面没有排着的突变(有的话落地会越到它们前头,
    /// 交给装好之后那一次)。
    var matchesPlaceholdersWithoutTheModel: Bool {
        smallStateWritesWithoutTheModel != nil
    }

    /// 上一次不靠模型配完的那一刻:读法记号、停用的源、占位(或带走的标记的修订号)。都没变时不再读目录 —— 同模型在内存里时
    /// 的 `playlistPendingCheckedState` / `carriedSongMarksCheckedState`(那两样按内存里的代数记,模型不在时按 id 的写不动它们)。
    struct PlaceholderCheck: Equatable {
        let token: ServerSyncReadToken
        let disabled: Set<String>
        let entries: [String: PlaylistPendingEntry]?
        let marksRevision: UInt64?
    }

    /// 按库记(每个 App 一个库;测试里几个库各记各的)。
    @MainActor private static var placeholderChecks: [ObjectIdentifier: PlaceholderCheck] = [:]
    @MainActor private static var carriedMarksChecks: [ObjectIdentifier: PlaceholderCheck] = [:]
    @MainActor private static var startupDeferredIDs: Set<ObjectIdentifier> = []

    func setStartupPlaylistResolutionDeferred(_ deferred: Bool) {
        if deferred { _ = Self.startupDeferredIDs.insert(ObjectIdentifier(self)) }
        else { _ = Self.startupDeferredIDs.remove(ObjectIdentifier(self)) }
    }

    private func placeholderCheck(entries: [String: PlaylistPendingEntry]?, marksRevision: UInt64?) -> PlaceholderCheck? {
        serverSyncReadToken().map {
            PlaceholderCheck(token: $0, disabled: preparingDisabledSourceIDs ?? disabledSourceIDs, entries: entries, marksRevision: marksRevision)
        }
    }

    #if DEBUG
    /// 测试:占位与带走的标记去目录找候选时一律答不了。
    nonisolated(unsafe) static var placeholderMatchingCannotAnswerForTesting = false
    #endif

    /// `schedulePlaylistPendingResolution` 的入口判定:曲库在 `.preparing`(第一次发布之前、或者歌曲模型不在内存里)时返回 true,
    /// 调用方照旧返回 —— 模型放掉之后小状态落得了盘时先在这里排上一次从目录找候选的配对。模型在内存里:false,走原来那条路。
    func pendingResolutionWaitsForTheModel(after delay: Duration) -> Bool {
        guard !Self.startupDeferredIDs.contains(ObjectIdentifier(self)) else { return true }
        if matchesPlaceholdersWithoutTheModel { schedulePlaylistPendingResolutionWithoutTheModel(after: delay) }
        return true
    }

    func carriedMarksResolutionWaitsForTheModel(after delay: Duration) -> Bool {
        guard !Self.startupDeferredIDs.contains(ObjectIdentifier(self)) else { return true }
        if matchesPlaceholdersWithoutTheModel, !loadedCarriedSongMarks().isEmpty { scheduleCarriedMarksResolutionWithoutTheModel(after: delay) }
        return true
    }

    /// 占位在模型不在内存里时的配对:与模型在内存里时同一个去抖、同一个让路(场景切换、滑动)、同一个匹配器
    /// (`matchPendingEntries`),候选从目录一个版本里读(`placeholderCandidatesWithoutTheModel`)。读之后曲库(读法记号)或
    /// 占位变了:不落,重新排一次;模型装回来了、或者前面排了突变:不落,装好之后发布时那一次会再配。
    private func schedulePlaylistPendingResolutionWithoutTheModel(after delay: Duration) {
        playlistPendingResolutionTask?.cancel()
        playlistPendingResolutionGeneration &+= 1
        let generation = playlistPendingResolutionGeneration
        playlistPendingResolutionTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled, generation == self.playlistPendingResolutionGeneration else { return }
            if self.isDeferringSceneTransitionPublications {
                self.playlistPendingResolutionTask = nil
                self.schedulePlaylistPendingResolution(after: .seconds(10))
                return
            }
            #if os(iOS) || os(macOS)
            await UserScrollActivityMonitor.shared.waitUntilSettled()
            guard !Task.isCancelled, generation == self.playlistPendingResolutionGeneration else { return }
            #endif
            let entries = self.playlistPendingEntries
            if let check = self.placeholderCheck(entries: entries, marksRevision: nil), Self.placeholderChecks[ObjectIdentifier(self)] == check {
                self.playlistPendingResolutionTask = nil
                return
            }
            guard !entries.isEmpty, self.matchesPlaceholdersWithoutTheModel else {
                if generation == self.playlistPendingResolutionGeneration { self.playlistPendingResolutionTask = nil }
                return
            }
            #if os(iOS) || os(macOS)
            self.retryMissingNetEaseDetails(in: entries)
            #endif
            let matchQuery = await Task.detached(priority: .utility) { Self.pendingMatchQuery(entries) }.value
            guard !Task.isCancelled, generation == self.playlistPendingResolutionGeneration,
                  entries == self.playlistPendingEntries, self.matchesPlaceholdersWithoutTheModel,
                  let read = await self.placeholderCandidatesWithoutTheModel(matchQuery, keepsLibraryNonEmpty: true) else {
                if generation == self.playlistPendingResolutionGeneration { self.playlistPendingResolutionTask = nil }
                return
            }
            let cache = self.playlistEntryMatchKeyCache
            self.playlistPendingMatchPassCount += 1
            let candidates = read.songs
            let worker = Task.detached(priority: .utility) {
                Self.matchPendingEntries(entries, against: candidates, keyCache: cache, isCancelled: { Task.isCancelled })
            }
            let outcome = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            await self.waitForSourceRemoval()
            #if os(iOS) || os(macOS)
            await UserScrollActivityMonitor.shared.waitUntilSettled()
            #endif
            guard !Task.isCancelled, generation == self.playlistPendingResolutionGeneration else { return }
            self.playlistPendingResolutionTask = nil
            guard self.matchesPlaceholdersWithoutTheModel else { return }
            guard entries == self.playlistPendingEntries, self.serverSyncReadToken() == read.token else {
                self.schedulePlaylistPendingResolution()
                return
            }
            self.applyPendingResolutions(outcome, presentSongIDs: read.presentIDs)
            Self.placeholderChecks[ObjectIdentifier(self)] = PlaceholderCheck(
                token: read.token, disabled: self.preparingDisabledSourceIDs ?? self.disabledSourceIDs,
                entries: self.playlistPendingEntries, marksRevision: nil
            )
            plog("🎵 S7c: pending playlist entries matched without the song model entries=\(entries.count) candidates=\(read.presentIDs.count) lit=\(outcome.resolved.count) suggestions=\(outcome.suggestions.count)")
        }
    }

    /// 带走的标记在模型不在内存里时的配对:同上,匹配器是 `matchCarriedMarks`,还回去的是 `applyCarriedMarks`(按 id 再认一次
    /// 目标在不在、评分评论与喜欢都是小状态)。
    private func scheduleCarriedMarksResolutionWithoutTheModel(after delay: Duration) {
        carriedSongMarksResolutionTask?.cancel()
        carriedSongMarksResolutionGeneration &+= 1
        let generation = carriedSongMarksResolutionGeneration
        carriedSongMarksResolutionTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled, generation == self.carriedSongMarksResolutionGeneration else { return }
            if self.isDeferringSceneTransitionPublications {
                self.carriedSongMarksResolutionTask = nil
                self.scheduleCarriedMarksResolution(after: .seconds(10))
                return
            }
            #if os(iOS) || os(macOS)
            await UserScrollActivityMonitor.shared.waitUntilSettled()
            guard !Task.isCancelled, generation == self.carriedSongMarksResolutionGeneration else { return }
            #endif
            let entries = Array(self.loadedCarriedSongMarks().values)
            let revision = self.carriedSongMarksRevision
            if let check = self.placeholderCheck(entries: nil, marksRevision: revision), Self.carriedMarksChecks[ObjectIdentifier(self)] == check {
                self.carriedSongMarksResolutionTask = nil
                return
            }
            guard !entries.isEmpty, self.matchesPlaceholdersWithoutTheModel else {
                if generation == self.carriedSongMarksResolutionGeneration { self.carriedSongMarksResolutionTask = nil }
                return
            }
            let matchQuery = await Task.detached(priority: .utility) { Self.carriedMarksMatchQuery(entries) }.value
            guard !Task.isCancelled, generation == self.carriedSongMarksResolutionGeneration,
                  revision == self.carriedSongMarksRevision, self.matchesPlaceholdersWithoutTheModel,
                  let read = await self.placeholderCandidatesWithoutTheModel(matchQuery, keepsLibraryNonEmpty: false) else {
                if generation == self.carriedSongMarksResolutionGeneration { self.carriedSongMarksResolutionTask = nil }
                return
            }
            let cache = self.playlistEntryMatchKeyCache
            let candidates = read.songs
            let resolutions = await Task.detached(priority: .utility) {
                Self.matchCarriedMarks(entries, against: candidates, keyCache: cache)
            }.value
            await self.waitForSourceRemoval()
            #if os(iOS) || os(macOS)
            await UserScrollActivityMonitor.shared.waitUntilSettled()
            #endif
            guard !Task.isCancelled, generation == self.carriedSongMarksResolutionGeneration else { return }
            self.carriedSongMarksResolutionTask = nil
            guard self.matchesPlaceholdersWithoutTheModel else { return }
            guard revision == self.carriedSongMarksRevision, self.serverSyncReadToken() == read.token else {
                self.scheduleCarriedMarksResolution()
                return
            }
            Self.carriedMarksChecks[ObjectIdentifier(self)] = PlaceholderCheck(
                token: read.token, disabled: self.preparingDisabledSourceIDs ?? self.disabledSourceIDs,
                entries: nil, marksRevision: revision
            )
            self.applyCarriedMarks(resolutions)
        }
    }

    /// `matchPendingEntries` 要的候选:原来那首的 id(删源留下的占位)、服务器条目(镜像的占位)、元数据匹配的读法。
    /// 读法取每一条可能走到元数据匹配的占位的(比匹配器真正要的那几条宽一些:多读的候选匹配器按自己的标题再筛掉,结果不变)。
    nonisolated static func pendingMatchQuery(_ entries: [String: PlaylistPendingEntry]) -> LibraryPlaylistMatchQuery {
        var query = LibraryPlaylistMatchQuery()
        for entry in entries.values {
            if let former = entry.formerSongID { query.ids.insert(former) }
            if let source = entry.serverSourceID, let item = entry.externalID {
                query.serverItems[source, default: []].insert(item)
            }
            guard entry.hasPlayableMetadata,
                  !(entry.serverSourceID != nil && entry.origin == MusicSourceType.tingReader.rawValue) else { continue }
            let subjects = entry.serverSourceID != nil ? [entry.matchSubject] : ExternalPlaylistTrack(
                title: entry.title, artists: entry.artists, album: entry.album, duration: entry.duration
            ).matchSubjects
            query.subjects.append(contentsOf: subjects)
        }
        return query
    }

    /// `matchCarriedMarks` 要的候选:原来那首的 id 回来了没有、元数据匹配的读法(所有标记的,比真正要的宽一些,同上)。
    nonisolated static func carriedMarksMatchQuery(_ entries: [CarriedSongMarks]) -> LibraryPlaylistMatchQuery {
        LibraryPlaylistMatchQuery(ids: Set(entries.map(\.id)), subjects: entries.map(\.matchSubject))
    }

    /// 从目录读出的候选:可见(不在停用的源里)、本机没移除的,库内顺序 —— 正是内存那一遍从 `visibleSongs` 里会筛出来的那些。
    struct PlaceholderCandidates {
        // crash-pattern: allow library-array-property 不超过物化上限(候选读的 limit),配完即丢
        let songs: [Song]
        let presentIDs: Set<String>
        let token: ServerSyncReadToken
    }

    /// 一个不会被认成任何东西的行:标题、路径、源都是空的,id 不会是谁原来的 id。
    nonisolated static let placeholderMatchSentinel = Song(
        id: "\u{0}s7c-placeholder-match-sentinel", title: "", fileFormat: .mp3, filePath: "", sourceID: ""
    )

    /// 先等路上的写都被目录确认,取读法记号(S7e),在主线程外从目录一个版本里读候选(`playlistMatchCandidates`),读完记号
    /// 没变才作数(变了从头再读,至多三次)。nil:此刻答不了 —— 目录读不了、写等不到确认、一直在变、候选多到取不全。
    ///
    /// `keepsLibraryNonEmpty`:`matchPendingEntries` 在整份可见曲库为空时什么都不做,不为空而一个候选都没有时会撤掉不再成立的
    /// 「可能是」。候选为空而可见的曲库不空时放一行认不成任何东西的(`placeholderMatchSentinel`),两边走同一支。
    func placeholderCandidatesWithoutTheModel(
        _ query: LibraryPlaylistMatchQuery, keepsLibraryNonEmpty: Bool
    ) async -> PlaceholderCandidates? {
        #if DEBUG
        if Self.placeholderMatchingCannotAnswerForTesting { return nil }
        #endif
        for _ in 1...3 {
            guard let token = await settledServerSyncRead(), let lookup = lookupOutsideTheModel else { return nil }
            let catalog = lookup.catalog
            let started = ContinuousClock.now
            let read = await Task.detached(priority: .utility) { () -> LibraryPlaylistMatchCandidates?? in
                do {
                    return .some(try catalog.readingOneVersion { version in
                        try version.playlistMatchCandidates(
                            query,
                            serverItemID: { ServerPlaylistIdentity.serverItemID(fromFilePath: $0) },
                            coreTitle: { ExternalTrackMatchPolicy.normalizedCoreTitle($0) }
                        )
                    }.value)
                } catch {
                    return nil
                }
            }.value
            guard case .some(.some(let candidates)) = read else {
                plog("🎵 S7c: placeholder candidates unavailable (catalog error or more than the cap); matched after the next load")
                return nil
            }
            guard serverSyncReadToken() == token else { continue }
            let disabled = preparingDisabledSourceIDs ?? disabledSourceIDs
            var songs = candidates.songs.filter { !disabled.contains($0.sourceID) && admittedOutsideTheModel($0) != nil }
            let present = Set(songs.map(\.id))
            if keepsLibraryNonEmpty, songs.isEmpty,
               candidates.sourcesWithSongs.contains(where: { !disabled.contains($0) }) {
                songs = [Self.placeholderMatchSentinel]
            }
            #if DEBUG
            Self.placeholderCandidateReadsForTesting?.append(present.count)
            Self.placeholderCandidatePathsForTesting?.append(candidates.usedMatchKeyIndex ? "index" : "walk")
            #endif
            let milliseconds = Int((ContinuousClock.now - started) / .milliseconds(1))
            plog("🎵 S7c: placeholder candidates from the catalog asked=\(query.ids.count)+\(query.serverItems.count)+\(query.subjects.count) "
                + "candidates=\(present.count) ms=\(milliseconds) "
                + "path=\(candidates.usedMatchKeyIndex ? "index" : "walk")")
            return PlaceholderCandidates(songs: songs, presentIDs: present, token: token)
        }
        return nil
    }

    #if DEBUG
    /// 测试:设成空数组之后记下每一次从目录读到的候选数(可见、本机没移除的)。
    nonisolated(unsafe) static var placeholderCandidateReadsForTesting: [Int]?

    /// 测试:与 `placeholderCandidateReadsForTesting` 同步记下每一次元数据候选走的路("index":标题主体的键;"walk":整库现算)。
    nonisolated(unsafe) static var placeholderCandidatePathsForTesting: [String]?

    /// 测试:等这一次带走的标记配完(同 `waitForPendingPlaylistResolution`)。
    func waitForCarriedMarksResolution() async {
        while let task = carriedSongMarksResolutionTask { await task.value }
    }
    #endif

    // MARK: - Disabled source visibility & targeted mutation revisions

    func resetDisabledSourceCaches() {
        // 停用集合变了:账本里的可播放数是按旧集合记的。
        invalidateSourceCountLedger()
        disabledSourcePlaylistCache = nil
        playlistVisibleSummaries.removeAll(keepingCapacity: true)
        likedPodcastIDsOutsideTheModelMemo = nil
    }

    private func catalogHasSongs(inSources sources: Set<String>) -> Bool {
        guard !sources.isEmpty else { return false }
        if let lookup = authoritativeCatalogLookup ?? lookupOutsideTheModel,
           let counts = try? lookup.songCountsBySource() {
            return sources.contains { (counts[$0] ?? 0) > 0 }
        }
        let cached = songCountsBySourceID()
        return sources.contains { (cached[$0] ?? 0) > 0 }
    }

    func updateDisabledSourceIDs(_ ids: Set<String>) {
        if isPreparing {
            preparingDisabledSourceIDs = ids
            return
        }
        if deferringUntilReady({ [weak self] in self?.updateDisabledSourceIDs(ids) }) {
            return
        }
        disabledSourceIDsRequestGeneration &+= 1
        guard ids != disabledSourceIDs else { return }
        let changedSources = ids.symmetricDifference(disabledSourceIDs)
        let affectsStoredSongs = catalogHasSongs(inSources: changedSources)
        disabledSourceIDs = ids
        resetDisabledSourceCaches()
        syncCatalogInputs()
        // 主线程上等不起扫描积压的写入:到点没写完时先按现在的目录刷新,写完目录再发一次变化。
        catalogHost?.flushAuthoritativeWritesBriefly()
        catalogCollectionLookups = CatalogCollectionLookups()
        playlistCollectionRevision &+= 1
        spotlightIndexRevision &+= 1
        if affectsStoredSongs {
            visibleCacheGeneration &+= 1
            visibleLookupGeneration &+= 1
            musicSongsRevision &+= 1
            visibleSongIndexGeneration &+= 1
            visibleSongCollectionRevision &+= 1
            visibleAlbumsRevision &+= 1
            albumArtistCreditsRevision &+= 1
            releaseCategoryRevision &+= 1
            releaseCategoryMembershipRevision &+= 1
            albumArtworkLookupRevision &+= 1
            smartPlaylistCatalogMatchRevision &+= 1
            for sourceID in changedSources {
                sourceSongListStates[sourceID]?.publish(replacedIDs: nil, invalidatesSort: true)
            }
        }
        let syntheticChange = LibraryCatalogChange(
            insertedRowids: [], updatedRowids: [], deletedRowids: [],
            touchedSourceIDs: changedSources, invalidatesEverything: affectsStoredSongs, catalogRevision: 0
        )
        catalogDidChangeWhileTheModelIsOut(syntheticChange)
        invalidateSearchCaches()
        schedulePlaylistPendingResolution()
        scheduleCarriedMarksResolution()
    }

    func updateDisabledSourceIDsInBackground(_ ids: Set<String>) async {
        guard !Task.isCancelled else { return }
        if isPreparing {
            preparingDisabledSourceIDs = ids
            return
        }
        disabledSourceIDsRequestGeneration &+= 1
        let request = disabledSourceIDsRequestGeneration
        guard ids != disabledSourceIDs else { return }
        await Task.detached(priority: .userInitiated) {}.value
        guard !Task.isCancelled, request == disabledSourceIDsRequestGeneration else { return }
        await waitForSourceRemoval()
        guard !Task.isCancelled, request == disabledSourceIDsRequestGeneration else { return }
        if isPreparing {
            preparingDisabledSourceIDs = ids
            return
        }
        guard ids != disabledSourceIDs else { return }
        let changedSources = ids.symmetricDifference(disabledSourceIDs)
        let affectsStoredSongs = catalogHasSongs(inSources: changedSources)
        disabledSourceIDs = ids
        resetDisabledSourceCaches()
        syncCatalogInputs()
        if let host = catalogHost {
            if let count = try? host.mirror.caughtUpCatalog?.songCount(.everything),
               count <= LibraryScale.maxMaterializedRows {
                host.flushAuthoritativeWritesSync()
            } else {
                _ = await host.waitUntilAuthoritativeWritesCommitted()
                await host.mirror.waitUntilIdle()
            }
        }
        catalogCollectionLookups = CatalogCollectionLookups()
        playlistCollectionRevision &+= 1
        spotlightIndexRevision &+= 1
        if affectsStoredSongs {
            visibleCacheGeneration &+= 1
            visibleLookupGeneration &+= 1
            musicSongsRevision &+= 1
            visibleSongIndexGeneration &+= 1
            visibleSongCollectionRevision &+= 1
            visibleAlbumsRevision &+= 1
            albumArtistCreditsRevision &+= 1
            releaseCategoryRevision &+= 1
            releaseCategoryMembershipRevision &+= 1
            albumArtworkLookupRevision &+= 1
            smartPlaylistCatalogMatchRevision &+= 1
            for sourceID in changedSources {
                sourceSongListStates[sourceID]?.publish(replacedIDs: nil, invalidatesSort: true)
            }
            if let catalog = catalogHost?.mirror.caughtUpCatalog,
               ((try? catalog.songCount(.everything)) ?? .max) <= LibraryScale.maxMaterializedRows {
                applySmallCatalogClassificationAndCountsSync(catalog: catalog, structuralChange: true)
            } else {
                await refreshClassificationAndCountsFromTheCatalog()
            }
        } else {
            refreshSourceIDsWithPlayableSongs()
        }
        invalidateSearchCaches()
        schedulePlaylistPendingResolution()
        scheduleCarriedMarksResolution()
    }

    struct PrePersistSongChangeDelta {
        var structuralMembership = false
        var albums = false
        var artistCredits = false
        var releaseCategoryInputs = false
        var releaseCategoryMembership = false
        var artwork = false
        var smartPlaylists = false
        var spokenChanged = false
        var podcastChanged = false
        var ambientChanged = false
        var musicVideoChanged = false
        var musicVideoBecamePresent = false
        var spokenDelta = 0
        // crash-pattern: allow song-id-collection-property 单批写入同步分类增量集
        var spokenInserted: Set<String> = []
        // crash-pattern: allow song-id-collection-property 单批写入同步分类移除集
        var spokenRemoved: Set<String> = []
        // crash-pattern: allow song-id-collection-property 单批写入同步环境音增量集
        var ambientInserted: Set<String> = []
        // crash-pattern: allow song-id-collection-property 单批写入同步环境音移除集
        var ambientRemoved: Set<String> = []
        var structuralSources: Set<String> = []
        var broadcastAllSources = false
        // crash-pattern: allow song-id-collection-property 单批按源就地替换通知 id 集
        var inPlaceBySource: [String: (ids: Set<String>, invalidatesSort: Bool)] = [:]
        /// 这一批对每源歌数的改动(账本用,见 `MusicLibrary+SourceCountLedger`)。
        var sourceCounts = SourceCountDelta()
    }

    func capturePrePersistSongChangeDelta(
        upserts: [Song],
        deletingIDs: Set<String>,
        renaming: [String: String]
    ) -> PrePersistSongChangeDelta {
        var delta = PrePersistSongChangeDelta()
        let disabled = disabledSourceIDs
        let classification = visibleContentClassification
        var genreVerdicts: [String: ListeningContentKind] = [:]
        func visibleKind(_ song: Song) -> ListeningContentKind? {
            guard !disabled.contains(song.sourceID),
                  !classification.collectionOnlySongIDs.contains(song.id),
                  admittedOutsideTheModel(song) != nil else { return nil }
            return classification.kind(of: song, genreVerdicts: &genreVerdicts)
        }

        guard upserts.count <= LibraryScale.maxMaterializedRows,
              deletingIDs.count <= LibraryScale.maxMaterializedRows,
              let lookup = authoritativeCatalogLookup ?? lookupOutsideTheModel else {
            delta.structuralMembership = true
            delta.albums = true
            delta.artistCredits = true
            delta.releaseCategoryInputs = true
            delta.releaseCategoryMembership = true
            delta.artwork = true
            delta.smartPlaylists = true
            delta.broadcastAllSources = !deletingIDs.isEmpty || !renaming.isEmpty
            for song in upserts { delta.structuralSources.insert(song.sourceID) }
            delta.sourceCounts = .unknown(upserts: upserts, disabled: disabled)
            return delta
        }

        // 每源歌数账本要的:要删的行、原来的行。读不出来的是 nil(账本不当成「没有」)。
        var removedRows: [Song]? = []

        if !deletingIDs.isEmpty {
            delta.structuralMembership = true
            delta.albums = true
            delta.artistCredits = true
            delta.releaseCategoryInputs = true
            delta.releaseCategoryMembership = true
            delta.artwork = true
            delta.smartPlaylists = true
            let fetchedDeleted = try? lookup.songs(ids: Array(deletingIDs))
            let deletedList = fetchedDeleted?.compactMap { $0 } ?? []
            removedRows = fetchedDeleted == nil ? nil : deletedList
            if deletedList.count < deletingIDs.count { delta.broadcastAllSources = true }
            for del in deletedList {
                delta.structuralSources.insert(del.sourceID)
                delta.spokenRemoved.insert(del.id)
                delta.ambientRemoved.insert(del.id)
                switch visibleKind(del) {
                case .spokenWord?:
                    delta.spokenDelta -= 1
                    delta.spokenChanged = true
                case .podcast?:
                    delta.podcastChanged = true
                case .ambient?:
                    delta.ambientChanged = true
                default:
                    break
                }
                if !disabled.contains(del.sourceID), del.referencedMusicVideoPath != nil {
                    delta.musicVideoChanged = true
                }
            }
            for id in deletingIDs {
                if spokenWordSongIDs.contains(id) { delta.spokenRemoved.insert(id) }
                if ambientSongIDs.contains(id) {
                    delta.ambientRemoved.insert(id)
                    delta.ambientChanged = true
                }
            }
        }

        if !renaming.isEmpty {
            delta.structuralMembership = true
            delta.albums = true
            delta.artistCredits = true
            delta.releaseCategoryInputs = true
            delta.releaseCategoryMembership = true
            delta.artwork = true
            delta.smartPlaylists = true
            delta.broadcastAllSources = true
            for (oldID, newID) in renaming where oldID != newID {
                if spokenWordSongIDs.contains(oldID) {
                    delta.spokenRemoved.insert(oldID)
                    delta.spokenInserted.insert(newID)
                }
                if ambientSongIDs.contains(oldID) {
                    delta.ambientRemoved.insert(oldID)
                    delta.ambientInserted.insert(newID)
                }
            }
        }

        let fetchedPrevious: [Song?]? = upserts.isEmpty ? [] : (try? lookup.songs(ids: upserts.map(\.id)))
        let previousRows = fetchedPrevious ?? Array(repeating: nil, count: upserts.count)
        for (song, prev) in zip(upserts, previousRows) {
            let oldKind = prev.flatMap(visibleKind)
            let newKind = visibleKind(song)
            let prevVisible = prev.map { !disabled.contains($0.sourceID) && !classification.collectionOnlySongIDs.contains($0.id) && admittedOutsideTheModel($0) != nil } ?? false
            let nowVisible = !disabled.contains(song.sourceID) && !classification.collectionOnlySongIDs.contains(song.id) && admittedOutsideTheModel(song) != nil

            if oldKind != .spokenWord && newKind == .spokenWord {
                delta.spokenDelta += 1
                delta.spokenChanged = true
                delta.spokenInserted.insert(song.id)
            } else if oldKind == .spokenWord && newKind != .spokenWord {
                delta.spokenDelta -= 1
                delta.spokenChanged = true
                if newKind != .podcast { delta.spokenRemoved.insert(song.id) }
            } else if oldKind == .spokenWord && newKind == .spokenWord,
                      let prev,
                      prev.albumTitle != song.albumTitle || prev.artistName != song.artistName
                        || prev.albumArtistName != song.albumArtistName || prev.title != song.title
                        || prev.contentMetadata?.embeddedChapterCount != song.contentMetadata?.embeddedChapterCount {
                delta.spokenChanged = true
            }

            if oldKind != .podcast && newKind == .podcast {
                delta.podcastChanged = true
                delta.spokenInserted.insert(song.id)
            } else if oldKind == .podcast && newKind != .podcast {
                delta.podcastChanged = true
                if newKind != .spokenWord { delta.spokenRemoved.insert(song.id) }
            } else if oldKind == .podcast && newKind == .podcast,
                      let prev,
                      prev.albumTitle != song.albumTitle || prev.artistName != song.artistName
                        || prev.albumArtistName != song.albumArtistName || prev.filePath != song.filePath {
                delta.podcastChanged = true
            }

            if oldKind != .ambient && newKind == .ambient {
                delta.ambientChanged = true
                delta.ambientInserted.insert(song.id)
            } else if oldKind == .ambient && newKind != .ambient {
                delta.ambientChanged = true
                delta.ambientRemoved.insert(song.id)
            }

            let oldMV = prevVisible && prev?.referencedMusicVideoPath != nil
            let newMV = nowVisible && song.referencedMusicVideoPath != nil
            if oldMV != newMV {
                delta.musicVideoChanged = true
                if newMV { delta.musicVideoBecamePresent = true }
            }

            guard let prev else {
                noteDirtyAlbumInferenceTitle(song.albumTitle)
                delta.structuralMembership = true
                delta.albums = true
                delta.artistCredits = true
                delta.releaseCategoryInputs = true
                delta.releaseCategoryMembership = true
                delta.artwork = true
                delta.smartPlaylists = true
                delta.structuralSources.insert(song.sourceID)
                continue
            }

            if prev.sourceID != song.sourceID || prevVisible != nowVisible {
                delta.structuralSources.insert(prev.sourceID)
                delta.structuralSources.insert(song.sourceID)
                if prevVisible != nowVisible { delta.structuralMembership = true }
            } else {
                let sortChanged = prev.title != song.title || prev.artistName != song.artistName
                    || prev.albumTitle != song.albumTitle || prev.duration != song.duration
                    || prev.dateAdded != song.dateAdded || prev.year != song.year
                    || prev.trackNumber != song.trackNumber || prev.discNumber != song.discNumber
                var entry = delta.inPlaceBySource[song.sourceID] ?? ([], false)
                entry.ids.insert(song.id)
                if sortChanged { entry.invalidatesSort = true }
                delta.inPlaceBySource[song.sourceID] = entry
            }

            if prev.coverArtFileName != song.coverArtFileName || prev.artistArtworkFileName != song.artistArtworkFileName
                || prev.albumID != song.albumID || prev.artistID != song.artistID || prevVisible != nowVisible {
                delta.artwork = true
            }
            let trackCreditsChanged = (prev.contentMetadata?.artistCredits ?? []) != (song.contentMetadata?.artistCredits ?? [])
            if trackCreditsChanged || prev.albumID != song.albumID || prev.albumTitle != song.albumTitle || prev.albumVersion != song.albumVersion
                || prev.artistID != song.artistID || prev.artistName != song.artistName
                || prev.albumArtistName != song.albumArtistName || prev.sourceArtistNames != song.sourceArtistNames
                || prev.year != song.year || prev.genre != song.genre || prev.coverArtFileName != song.coverArtFileName
                || prev.dateAdded != song.dateAdded || prev.isExternal != song.isExternal || prevVisible != nowVisible
                || (prev.duration != song.duration && (!(song.albumID ?? "").isEmpty || !(song.albumTitle ?? "").isEmpty)) {
                delta.albums = true
            }
            if trackCreditsChanged || prev.artistID != song.artistID || prev.artistName != song.artistName
                || prev.albumArtistName != song.albumArtistName || prev.sourceArtistNames != song.sourceArtistNames
                || prev.albumID != song.albumID || prevVisible != nowVisible {
                delta.artistCredits = true
            }
            if prev.albumID != song.albumID || prevVisible != nowVisible {
                delta.releaseCategoryInputs = true
                delta.releaseCategoryMembership = true
            } else if prev.contentMetadata?.releaseType != song.contentMetadata?.releaseType
                || prev.albumTitle != song.albumTitle || prev.title != song.title
                || prev.genre != song.genre || prev.duration != song.duration {
                delta.releaseCategoryInputs = true
            }
            if prev.title != song.title || prev.artistName != song.artistName || prev.albumTitle != song.albumTitle
                || prev.genre != song.genre || prev.year != song.year || prev.duration != song.duration
                || prev.bitRate != song.bitRate || prev.fileFormat != song.fileFormat || prev.sourceID != song.sourceID {
                delta.smartPlaylists = true
            }
        }
        delta.sourceCounts = SourceCountDelta.make(
            upserts: upserts, previousRows: fetchedPrevious, removedRows: removedRows, hasRenames: !renaming.isEmpty,
            hasExclusions: !deviceLocalExcludedSongIdentities.isEmpty, disabled: disabled
        )
        return delta
    }

    func applyPostPersistSongChangeDelta(_ delta: PrePersistSongChangeDelta) {
        releasedChapterTitles.removeAll(keepingCapacity: true)
        catalogCollectionLookups = CatalogCollectionLookups()
        visibleLookupGeneration &+= 1
        if delta.structuralMembership {
            visibleCacheGeneration &+= 1
            visibleSongIndexGeneration &+= 1
            visibleSongCollectionRevision &+= 1
        }
        if delta.albums { visibleAlbumsRevision &+= 1 }
        if delta.artistCredits { albumArtistCreditsRevision &+= 1 }
        if delta.releaseCategoryInputs { releaseCategoryRevision &+= 1 }
        if delta.releaseCategoryMembership { releaseCategoryMembershipRevision &+= 1 }
        if delta.artwork { albumArtworkLookupRevision &+= 1 }
        if delta.smartPlaylists { smartPlaylistCatalogMatchRevision &+= 1 }

        var classificationSetsChanged = false
        if !delta.spokenInserted.isEmpty || !delta.spokenRemoved.isEmpty {
            var next = spokenWordSongIDs
            next.subtract(delta.spokenRemoved)
            next.formUnion(delta.spokenInserted)
            if next != spokenWordSongIDs {
                spokenWordSongIDs = next
                classificationSetsChanged = true
            }
        }
        if !delta.ambientInserted.isEmpty || !delta.ambientRemoved.isEmpty {
            var next = ambientSongIDs
            next.subtract(delta.ambientRemoved)
            next.formUnion(delta.ambientInserted)
            if next != ambientSongIDs {
                ambientSongIDs = next
                classificationSetsChanged = true
            }
            if hasAmbientContent != !next.isEmpty { hasAmbientContent = !next.isEmpty }
        }
        if delta.spokenDelta != 0 {
            let nextCount = max(0, spokenWordSongCount + delta.spokenDelta)
            if spokenWordSongCount != nextCount { spokenWordSongCount = nextCount }
            if hasSpokenWordContent != (nextCount > 0) { hasSpokenWordContent = nextCount > 0 }
        }
        if delta.spokenChanged { spokenWordContentRevision &+= 1 }
        if delta.podcastChanged {
            likedPodcastIDsOutsideTheModelMemo = nil
            localPodcastContentRevision &+= 1
        }
        if delta.ambientChanged { ambientContentRevision &+= 1 }
        if delta.musicVideoChanged {
            if delta.musicVideoBecamePresent && !hasMusicVideoContent { hasMusicVideoContent = true }
            musicVideoContentRevision &+= 1
        }

        if delta.broadcastAllSources {
            for state in sourceSongListStates.values {
                state.publish(replacedIDs: nil, invalidatesSort: true)
            }
        } else {
            for sourceID in delta.structuralSources {
                sourceSongListStates[sourceID]?.publish(replacedIDs: nil, invalidatesSort: true)
            }
            for (sourceID, update) in delta.inPlaceBySource where !delta.structuralSources.contains(sourceID) {
                sourceSongListStates[sourceID]?.publish(replacedIDs: update.ids, invalidatesSort: update.invalidatesSort)
            }
        }

        // 入库批次在主线程上跑:按这一批自己的改动更新每源歌数账本,不在主线程上整表聚合
        // (账本不能信时请求一次主线程外的重数,见 `MusicLibrary+SourceCountLedger`)。
        applySourceCountDelta(delta.sourceCounts)
        if delta.structuralMembership || classificationSetsChanged {
            PlayHistoryStore.shared.refreshClassification(library: self)
        }
    }
}

extension MusicLibrary.SmallStateSongAccess {
    var isOutsideTheModel: Bool {
        if case .memory = self { return false }
        return true
    }

    /// 合并导入按 id 取行:内存那一份照旧走 `storedSong(id:)`(nil),目录那一份查入口处读好的表。
    var storedRowLookup: ((String) -> Song?)? {
        switch self {
        case .memory:
            return nil
        case .stored(let rows), .present(_, let rows):
            return { rows[$0] }
        }
    }
}
