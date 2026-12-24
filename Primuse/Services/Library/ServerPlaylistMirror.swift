import Foundation
import PrimuseKit

@MainActor
enum ServerPlaylistMirror {
    struct SyncResult {
        /// 已同步名称和封面的歌单数，包含曲目仍待匹配的歌单。
        var syncedPlaylistCount = 0
        var matchedTrackCount = 0
        /// 服务端有曲目但本地一首都没匹配上的歌单数。
        var unresolvedPlaylistCount = 0
    }

    /// 最近一次同步判定为当前账户不能加歌的镜像歌单。只放内存: 冷启动后几秒
    /// 就会重新同步一次, 在那之前宁可让用户试一次、由服务端拒绝。
    private(set) static var readOnlyPlaylistIDs: Set<String> = []
    private static var renamableReadOnlyIDs: Set<String> = []

    static func allowsRename(_ localID: String) -> Bool {
        !readOnlyPlaylistIDs.contains(localID) || renamableReadOnlyIDs.contains(localID)
    }

    private static var writeRevision: UInt64 = 0
    private static var confirmedWriteRevisions: [String: UInt64] = [:]
    /// 每张镜像最近一次照着落地的服务器明细摘要(多重集, 重复项算次数)。重排写回前拿它和服务器
    /// 眼下的明细比(#449); 只放内存, 冷启动后到第一次同步之前没有, 那时只比成员。
    private static var appliedTrackMultisets: [String: ServerPlaylistReorderPolicy.TrackMultiset] = [:]

    /// 每张镜像落过几次明细。要等很久才能落的那一份据此认出途中已经换上了更新的。
    private static var landings: [String: UInt64] = [:]

    static func appliedTrackMultiset(for localID: String) -> ServerPlaylistReorderPolicy.TrackMultiset? {
        appliedTrackMultisets[localID]
    }

    /// 成员照着这份明细整份换过时记下; 只换了封面、或沿用了旧成员时这份明细就不是镜像的依据了。
    fileprivate static func recordApplied(_ serverPlaylist: ServerPlaylist, localID: String, replacedMembers: Bool) {
        landings[localID, default: 0] &+= 1
        if serverPlaylist.isReadOnly { readOnlyPlaylistIDs.insert(localID) }
        else { readOnlyPlaylistIDs.remove(localID) }
        if serverPlaylist.canRenameWithReadOnlyTracks { renamableReadOnlyIDs.insert(localID) }
        else { renamableReadOnlyIDs.remove(localID) }
        appliedTrackMultisets[localID] = replacedMembers
            ? ServerPlaylistReorderPolicy.TrackMultiset(serverPlaylist.trackIDs)
            : nil
    }

    private static func applyDescription(_ playlist: ServerPlaylist, localID: String, library: MusicLibrary) {
        if let description = playlist.descriptionText {
            library.updatePlaylistDescription(id: localID, description: description, fromServer: true)
        }
    }

    /// 服务端曲目 → 本地歌曲的对照结果。只由值算出(这个源的歌 + 服务端快照),
    /// 可以在主线程外算好, 主线程只做落地。
    struct PreparedSnapshot: Sendable {
        fileprivate struct Entry: Sendable {
            let serverPlaylist: ServerPlaylist
            let localID: String
            // crash-pattern: allow song-id-collection-property bounded matched song IDs of a single server playlist
            let songIDs: [String]
            let memberIDs: [String]
            let pendingEntries: [PlaylistPendingEntry]
            /// 曲库里没有、服务端能按 ID 直接播的曲目, 落地前先入库(见 `admitCollectionOnlySongs`)。
            // crash-pattern: allow library-array-property bounded collection-only tracks of a single server playlist
            let playlistOnlySongs: [Song]
            let missingCount: Int
            let logContext: String
        }
        fileprivate let entries: [Entry]
        /// 歌单引用到、在本地按服务端 ID 对上的曲目数(以前是整源建了对照的曲目数)。
        fileprivate let indexedTrackCount: Int
        /// false:算的时候曲库目录此刻不可读,没有歌可对照。这样的结果不落地
        /// (落下去是把成员都换成占位、把没出现的镜像歌单删掉)。
        var isMatched = true
    }

    static func apply(
        snapshot: ServerPlaylistSnapshot,
        source: MusicSource,
        library: MusicLibrary,
        readRevision: UInt64? = nil
    ) -> SyncResult {
        guard let prepared = prepareSynchronouslyFromCatalog(
            snapshot: snapshot, sourceID: source.id, sourceType: source.type, library: library
        ) else {
            return apply(
                PreparedSnapshot(entries: [], indexedTrackCount: 0, isMatched: false),
                snapshot: snapshot, source: source, library: library, readRevision: readRevision
            )
        }
        return apply(prepared, snapshot: snapshot, source: source, library: library,
                     readRevision: readRevision)
    }

    /// `apply(snapshot:)`,但对照在主线程外算(`prepareOffMain`),算好再过一次闸才落。电视端整轮同步收尾用:
    /// 同步的那个要在主线程上冲洗目录、建整源对照、按标题走一遍歌,大曲库正在入库时主线程会被它卡住。
    static func applyOffMain(
        snapshot: ServerPlaylistSnapshot, source: MusicSource, library: MusicLibrary,
        readRevision: UInt64? = nil, fence: @MainActor () -> Bool
    ) async -> SyncResult {
        let prepared = await prepareOffMain(snapshot: snapshot, source: source, library: library)
        guard fence() else { return SyncResult() }
        return apply(prepared, snapshot: snapshot, source: source, library: library, readRevision: readRevision)
    }

    /// 整库建索引、逐首对照放到主线程外: 几万首的曲库加上几十个歌单, 在主线程上
    /// 要卡一百多毫秒, 正好赶上冷启动后首页出现。回来之后调用方要重新过闸。
    static func prepareOffMain(
        snapshot: ServerPlaylistSnapshot,
        source: MusicSource,
        library: MusicLibrary
    ) async -> PreparedSnapshot {
        let sourceID = source.id
        let sourceType = source.type
        // 对照要对着刚扫进来的歌算; 在主线程外等目录写完, 等不到就这一轮不落, 下一轮再来。
        if let host = library.catalogHost, await !host.catchUpWithQueuedWrites() {
            plog("\(logContext(sourceID: sourceID, sourceType: sourceType)) catalog prepare deferred: queued writes not committed")
            return PreparedSnapshot(entries: [], indexedTrackCount: 0, isMatched: false)
        }
        if let reader = LibraryCatalogAccess.reader(for: library) {
            do {
                return try await prepareFromCatalog(
                    snapshot: snapshot, sourceID: sourceID, sourceType: sourceType, reader: reader
                )
            } catch is CancellationError {
                return PreparedSnapshot(entries: [], indexedTrackCount: 0)
            } catch {
                plog("\(logContext(sourceID: sourceID, sourceType: sourceType)) catalog prepare failed: \(error.localizedDescription)")
            }
        }
        return prepareSynchronouslyFromCatalog(
            snapshot: snapshot, sourceID: sourceID, sourceType: sourceType, library: library
        ) ?? PreparedSnapshot(entries: [], indexedTrackCount: 0, isMatched: false)
    }

    private static func prepareSynchronouslyFromCatalog(
        snapshot: ServerPlaylistSnapshot,
        sourceID: String,
        sourceType: MusicSourceType,
        library: MusicLibrary
    ) -> PreparedSnapshot? {
        guard let host = library.catalogHost else { return nil }
        host.flushAuthoritativeWritesSync()
        guard let catalog = host.mirror.caughtUpCatalog else { return nil }
        let wanted = referencedItemIDs(in: snapshot.playlists)
        guard let index = try? syncServerItemIndex(sourceID: sourceID, wanting: wanted, catalog: catalog) else {
            return nil
        }
        let subjects = Self.unresolvedSubjects(in: snapshot, index: index)
        var matchingSongs: [Song] = []
        if !subjects.isEmpty {
            let titles = Set(subjects.map { ExternalTrackMatchPolicy.normalizedCoreTitle($0.title) }).subtracting([""])
            if !titles.isEmpty {
                matchingSongs = (try? catalog.songs(matchingCoreTitles: titles, scope: .visible))?.songs ?? []
            }
        }
        return prepare(
            snapshot: snapshot, sourceID: sourceID, sourceType: sourceType,
            index: index, matchingSongs: matchingSongs
        )
    }

    nonisolated fileprivate static func syncServerItemIndex(
        sourceID: String,
        wanting wanted: Set<String>?,
        catalog: LibraryCatalog
    ) throws -> [String: String] {
        if let wanted, wanted.isEmpty { return [:] }
        var result: [String: String] = [:]
        try catalog.forEachSongIdentity(.source(sourceID)) { _, id, filePath in
            guard let value = ServerPlaylistIdentity.serverItemID(fromFilePath: filePath),
                  result[value] == nil else { return true }
            if let wanted {
                guard wanted.contains(value) else { return true }
                result[value] = id
                return result.count < wanted.count
            }
            result[value] = id
            return true
        }
        return result
    }

    /// 按 id 没对上、也不是服务端直接能播的曲目:落地时要跨源按标题找。
    nonisolated private static func unresolvedSubjects(
        in snapshot: ServerPlaylistSnapshot,
        index: [String: String]
    ) -> [ExternalTrackMatchPolicy.Subject] {
        snapshot.playlists.flatMap { playlist in
            playlist.tracks.compactMap { track -> ExternalTrackMatchPolicy.Subject? in
                guard let id = track.externalID,
                      index[id] == nil, playlist.playableSongs[id] == nil else { return nil }
                return .init(title: track.title, artists: track.artists, duration: track.duration)
            }
        }
    }

    /// 曲库目录可读时:对照只查这个源里歌单引用到的 id(只读身份投影),跨源按标题找的候选
    /// 只取同歌名主体的可见歌 —— `PlaylistEntryMatcher(songs:matching:)` 本来就只看这些,结果相同。
    private static func prepareFromCatalog(
        snapshot: ServerPlaylistSnapshot,
        sourceID: String,
        sourceType: MusicSourceType,
        reader: LibraryCatalogReader
    ) async throws -> PreparedSnapshot {
        let index = try await reader.serverItemIndex(sourceID: sourceID, wanting: referencedItemIDs(in: snapshot.playlists))
        let subjects = Self.unresolvedSubjects(in: snapshot, index: index)
        var candidates: [Song] = []
        if !subjects.isEmpty {
            candidates = try await reader.songs(
                matchingCoreTitles: Set(subjects.map { ExternalTrackMatchPolicy.normalizedCoreTitle($0.title) }),
                scope: .visible
            )
        }
        try Task.checkCancellation()
        let matchingSongs = candidates
        // 自动刷新、扫描收尾途中退到后台的:每两张歌单之间也歇(`LibraryPasses.readingServerPages`),别的调用没有设。
        let rest = LibraryPasses.pageRest
        let worker = Task.detached(priority: .utility) { () async -> PreparedSnapshot in
            let matcher = ServerPlaylistMirror.matcher(
                for: snapshot, index: index, matchingSongs: matchingSongs, isCancelled: { Task.isCancelled }
            )
            var entries: [PreparedSnapshot.Entry] = []
            for playlist in snapshot.playlists {
                await rest?()
                guard !Task.isCancelled else { return PreparedSnapshot(entries: [], indexedTrackCount: 0) }
                entries.append(ServerPlaylistMirror.preparedEntry(
                    playlist, sourceID: sourceID, sourceType: sourceType, index: index, matcher: matcher
                ))
            }
            return PreparedSnapshot(entries: entries, indexedTrackCount: index.count)
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    nonisolated private static func prepare(
        snapshot: ServerPlaylistSnapshot,
        sourceID: String,
        sourceType: MusicSourceType,
        index: [String: String],
        matchingSongs: [Song]
    ) -> PreparedSnapshot {
        let matcher = Self.matcher(for: snapshot, index: index, matchingSongs: matchingSongs)
        let entries = snapshot.playlists.map { serverPlaylist in
            preparedEntry(
                serverPlaylist, sourceID: sourceID, sourceType: sourceType,
                index: index, matcher: matcher
            )
        }
        return PreparedSnapshot(entries: entries, indexedTrackCount: index.count)
    }

    /// 按 id 没对上的曲目跨源按标题找用的匹配器;都对上了就不建。
    nonisolated private static func matcher(
        for snapshot: ServerPlaylistSnapshot, index: [String: String], matchingSongs: [Song],
        isCancelled: () -> Bool = { false }
    ) -> PlaylistEntryMatcher? {
        let subjects = unresolvedSubjects(in: snapshot, index: index)
        guard !subjects.isEmpty, !isCancelled() else { return nil }
        return PlaylistEntryMatcher(songs: matchingSongs, matching: subjects, isCancelled: isCancelled)
    }

    nonisolated private static func preparedEntry(
        _ playlist: ServerPlaylist,
        sourceID: String,
        sourceType: MusicSourceType,
        index: [String: String],
        matcher: PlaylistEntryMatcher? = nil
    ) -> PreparedSnapshot.Entry {
        lazy var metadata = Dictionary(playlist.tracks.compactMap { track in
            track.externalID.map { ($0, track) }
        }, uniquingKeysWith: { first, _ in first })
        var songIDs: [String] = []
        var members: [String] = []
        var pending: [PlaylistPendingEntry] = []
        var playlistOnlySongs: [Song] = []
        var seen = Set<String>()
        var missingCount = 0
        for trackID in playlist.trackIDs {
            guard !trackID.isEmpty else { continue }
            // 目录命中优先，其次用服务端可以直接播放的歌。只有两边都缺失才需要建占位或跨源匹配。
            let indexed = index[trackID]
            let playable = indexed == nil ? playlist.playableSongs[trackID] : nil
            let songID: String
            if let resolved = indexed ?? playable?.id {
                songID = resolved
            } else {
                let track = metadata[trackID]
                let entry = PlaylistPendingEntry(
                    id: PlaylistPendingEntry.idPrefix + ServerPlaylistIdentity.playlistID(
                        sourceID: sourceID, serverPlaylistID: trackID
                    ),
                    title: track?.title ?? "", artists: track?.artists ?? [], album: track?.album,
                    duration: track?.duration, origin: sourceType.rawValue,
                    externalID: trackID, serverSourceID: sourceID
                )
                guard let match = matcher?.matchServerEntry(entry) else {
                    missingCount += 1
                    if seen.insert(entry.id).inserted {
                        members.append(entry.id)
                        pending.append(entry)
                    }
                    continue
                }
                songID = match.id
            }
            guard seen.insert(songID).inserted else { continue }
            songIDs.append(songID)
            members.append(songID)
            if let playable { playlistOnlySongs.append(playable) }
        }
        let context = logContext(sourceID: sourceID, sourceType: sourceType)
        return PreparedSnapshot.Entry(
            serverPlaylist: playlist,
            localID: ServerPlaylistIdentity.playlistID(sourceID: sourceID, serverPlaylistID: playlist.id),
            songIDs: songIDs, memberIDs: members, pendingEntries: pending,
            playlistOnlySongs: playlistOnlySongs,
            missingCount: missingCount,
            logContext: "\(context) playlist=\(LogRedactionPolicy.digest(playlist.id)) received=\(playlist.trackIDs.count) expected=\(playlist.reportedTrackCount ?? playlist.trackIDs.count)"
        )
    }

    nonisolated private static func logContext(sourceID: String, sourceType: MusicSourceType) -> String {
        "Server playlists source=\(LogRedactionPolicy.digest(sourceID)) type=\(sourceType.rawValue)"
    }

    static func apply(
        _ prepared: PreparedSnapshot,
        snapshot: ServerPlaylistSnapshot,
        source: MusicSource,
        library: MusicLibrary,
        readRevision: UInt64? = nil
    ) -> SyncResult {
        var result = SyncResult()
        // 落地对着曲库改歌单:歌曲模型不在内存里、小状态也落不了时不落。对照是对着空的歌曲表算的时候(成员全是占位)
        // `isMatched` 为 false,不落;放掉之后对照由目录算,落地经的那几个入口都走小状态那条路(AM-a),
        // 要 `addSongs` 的(新的仅歌单歌曲)照旧排队等模型,后面的跟着排,先后不变。
        guard library.isUsable || library.hasAuthoritativeCatalog || library.appliesSmallStateWithoutTheModel,
              prepared.isMatched else { return result }
        let context = logContext(sourceID: source.id, sourceType: source.type)
        let prefix = ServerPlaylistIdentity.playlistIDPrefix(sourceID: source.id)
        var existingMirrorsByID: [String: Playlist] = [:]
        var previousIDs = Set<String>()
        for playlist in library.allPlaylists where playlist.id.hasPrefix(prefix) {
            previousIDs.insert(playlist.id)
            existingMirrorsByID[playlist.id] = playlist
        }
        let suppressedIDs = Set(library.hiddenMirrorPlaylists(forSourceID: source.id).map(\.playlistID))
        var keepIDs = ServerPlaylistReconciliationPolicy.mirrorIDsToKeep(
            sourceID: source.id,
            synchronizedServerPlaylistIDs: snapshot.playlists.map(\.id),
            failedServerPlaylistIDs: snapshot.failedPlaylistIDs.union(snapshot.unchangedPlaylistIDs)
        )
        let playlistOnlySongs = prepared.entries.flatMap(\.playlistOnlySongs)
        if !playlistOnlySongs.isEmpty {
            library.admitCollectionOnlySongs(playlistOnlySongs, sourceID: source.id, indexMaintenance: .immediate)
        }

        var batchItems: [MusicLibrary.MirrorPlaylistBatchItem] = []
        batchItems.reserveCapacity(prepared.entries.count)
        let unnamedTitle = String(localized: "library_folder_apple_music_unnamed_playlist")

        for entry in prepared.entries {
            let serverPlaylist = entry.serverPlaylist
            let localID = entry.localID
            if let readRevision, (confirmedWriteRevisions[localID] ?? 0) > readRevision { continue }
            let songIDs = entry.songIDs
            let playlistContext = entry.logContext

            let resolvedTitle: String
            if !serverPlaylist.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resolvedTitle = serverPlaylist.name
            } else if let existingName = existingMirrorsByID[localID]?.name,
                      !existingName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resolvedTitle = existingName
            } else {
                resolvedTitle = unnamedTitle
            }
            keepIDs.insert(localID)
            result.syncedPlaylistCount += 1

            let serverHasTracks = Self.serverHasTracks(serverPlaylist)
            if songIDs.isEmpty, serverHasTracks {
                result.unresolvedPlaylistCount += 1
            }
            let metadataOnly = entry.memberIDs.isEmpty && serverHasTracks
            let preservesExisting = songIDs.isEmpty && serverHasTracks
            batchItems.append(MusicLibrary.MirrorPlaylistBatchItem(
                localID: localID,
                name: resolvedTitle,
                description: serverPlaylist.descriptionText,
                coverArtPath: serverPlaylist.coverArtReference,
                memberIDs: entry.memberIDs,
                pendingEntries: entry.pendingEntries,
                metadataOnlyRetainingMembers: metadataOnly,
                preservingExistingSongs: preservesExisting
            ))
            if metadataOnly {
                plog("\(playlistContext) stage=match result=metadata-only reason=no-local-match local_matched_ids=\(prepared.indexedTrackCount) retained_existing=\(previousIDs.contains(localID))")
                recordApplied(serverPlaylist, localID: localID, replacedMembers: false)
            } else {
                recordApplied(serverPlaylist, localID: localID, replacedMembers: !preservesExisting)
                result.matchedTrackCount += songIDs.count
                pdiag("\(playlistContext) stage=match result=applied matched_unique=\(songIDs.count) playlist_only=\(entry.playlistOnlySongs.count) missing=\(entry.missingCount) pending=\(entry.pendingEntries.count) hidden_manual=\(suppressedIDs.contains(localID))")
            }
        }

        let didMutatePlaylists = library.applyMirrorPlaylistBatch(
            batchItems,
            pruneWithPrefix: snapshot.isIndexComplete ? prefix : nil,
            keepingIDs: keepIDs
        )
        // 渐进写入可能已把歌单更新到最终状态。即使成员没变，播放队列和收藏也可能刚释放仅歌单曲目。
        if didMutatePlaylists || !playlistOnlySongs.isEmpty
            || !CollectionOnlySongStore.shared.songIDs(forSourceID: source.id).isEmpty {
            library.releaseUnreferencedCollectionOnlySongs(sourceID: source.id)
        }
        let remainingMirrors = library.allPlaylists.filter { $0.id.hasPrefix(prefix) }
        let remainingIDs = Set(remainingMirrors.filter { !$0.isDeleted }.map(\.id))
        let visibleIDs: Set<String>
        if source.type != .appleMusic, library.disabledSourceIDs.isEmpty {
            visibleIDs = remainingIDs.subtracting(suppressedIDs)
        } else {
            visibleIDs = Set(library.listedPlaylists(hidingBySource: library.playlistIDsHiddenByDisabledSources()).map(\.id)).intersection(remainingIDs)
        }
        let manuallyHiddenIDs = remainingIDs.intersection(suppressedIDs)
        let automaticallyHiddenIDs = remainingIDs.subtracting(visibleIDs).subtracting(manuallyHiddenIDs)
        let listedCount = Set(snapshot.playlists.map(\.id)).union(snapshot.failedPlaylistIDs).union(snapshot.unchangedPlaylistIDs).count
        plog("""
            \(context) stage=apply result=\(snapshot.isIndexComplete ? "complete" : "partial") index_complete=\(snapshot.isIndexComplete) listed=\(listedCount) detailed=\(snapshot.playlists.count) \
            unchanged=\(snapshot.unchangedPlaylistIDs.count) detail_failed=\(snapshot.failedPlaylistIDs.count) applied=\(result.syncedPlaylistCount) \
            unresolved=\(result.unresolvedPlaylistCount) local_matched_ids=\(prepared.indexedTrackCount) \
            local=\(remainingIDs.count) visible=\(visibleIDs.count) hidden_manual=\(manuallyHiddenIDs.count) \
            hidden_source=\(automaticallyHiddenIDs.count) suppressions=\(suppressedIDs.count) \
            source_disabled=\(library.disabledSourceIDs.contains(source.id)) pruned=\(previousIDs.subtracting(remainingMirrors.map(\.id)).count)
            """)
        return result
    }

    struct AppliedMirror: Sendable {
        let localID: String
        /// 还有对不上曲库的曲目,或者有几首在这台设备上被移出了曲库:曲库变了之后镜像也可能要跟着变。
        let hasGaps: Bool
    }

    /// 这一轮的明细整份落到了镜像上的那几个,键是服务端歌单 id。曲库还没就绪而排着队的、一首都没对上只换了
    /// 封面名字的、读取途中用户刚改过而让开的,镜像都不是照着这份明细来的,不在里面。
    static func fullyApplied(_ prepared: PreparedSnapshot, library: MusicLibrary) -> [String: AppliedMirror] {
        let excluded = library.deviceLocalExcludedSongsByID
        var applied: [String: AppliedMirror] = [:]
        for entry in prepared.entries where !(entry.memberIDs.isEmpty && serverHasTracks(entry.serverPlaylist)) {
            let members = excluded.isEmpty ? entry.memberIDs : entry.memberIDs.filter { excluded[$0] == nil }
            guard library.rawSongIDs(forPlaylist: entry.localID) == members else { continue }
            applied[entry.serverPlaylist.id] = AppliedMirror(
                localID: entry.localID, hasGaps: !entry.pendingEntries.isEmpty || members.count != entry.memberIDs.count
            )
        }
        return applied
    }

    /// 同步途中每读全一个歌单就先落地, 不必等整轮读完。只新建/覆盖, 从不删除:
    /// 哪些镜像该删只有整轮的快照说了算, 半路中断时已显示的歌单留到下一轮核对。
    /// 曲目未匹配时先显示占位，跨源匹配在后台与收尾的 prepare 中完成。
    @MainActor
    final class ProgressiveApplier {
        private let source: MusicSource
        private let library: MusicLibrary
        let readRevision: UInt64
        private var indexTask: Task<Void, Never>?
        /// 这一轮用的整源对照, 第一张带曲目的歌单要对照时走一遍整源建好, 后面的歌单都问它。每首 8 个字节,
        /// 不是整源的 `[String: String]`。以前每张歌单各走一遍: 有对不上的歌就走不到提前结束, 几十张歌单就是几十遍。
        private var itemRows: LibraryServerItemRows?
        /// 只缓存已经查询并命中/核对过的歌单引用曲目映射。
        private var resolvedItemIDs: [String: String] = [:]
        private var queriedItemIDs: Set<String> = []
        /// 保留正在后台对照的队首，后到的排在它后面。没轮到的交给整轮收尾。
        private var waiting: [ServerPlaylist] = []
        private var isFinished = false

        init(source: MusicSource, library: MusicLibrary) {
            self.source = source
            self.library = library
            self.readRevision = ServerPlaylistMirror.writeRevision
        }

        /// 等待目录队列写完（后续按批只查询歌单实际引用的曲目 ID）。
        func prepareIndex() async {
            if let host = library.catalogHost {
                _ = await host.catchUpWithQueuedWrites()
            }
        }

        /// 当场落地这一张, 并顺带把排队等待的歌单一并落地, 仅按引用到的曲目 ID 增量查询。
        func apply(_ serverPlaylist: ServerPlaylist) {
            guard library.isUsable || library.hasAuthoritativeCatalog else { return }
            flushWaitingWithoutIndex()
            let missing = ServerPlaylistMirror.referencedItemIDs(in: [serverPlaylist]).subtracting(queriedItemIDs)
            if !missing.isEmpty {
                guard let fetched = wantedIndex(for: missing) else { return }
                queriedItemIDs.formUnion(missing)
                for (itemID, songID) in fetched { resolvedItemIDs[itemID] = songID }
            }
            applyEntry(serverPlaylist, index: resolvedItemIDs)
        }

        /// 同 `apply`, 但对照全在主线程外: 歌单里只要有一首本地对不上, 就得走完整个源, 几十万首时主线程会停几秒。
        /// 目录还欠着歌没写时等它写完(对着缺歌的目录落会把成员换成占位), 读不了时隔一会儿再对。扫描途中要等多久说不准,
        /// 调用方不该一直等着; 等的时候整轮同步换上了更新的一份、歌单删掉了, 手里这份就不落了。
        @discardableResult
        func applyOffMain(_ serverPlaylist: ServerPlaylist) -> Task<Void, Never> {
            let localID = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: serverPlaylist.id)
            let landing = ServerPlaylistMirror.landings[localID]
            let context = "\(ServerPlaylistMirror.logContext(sourceID: source.id, sourceType: source.type)) playlist=\(LogRedactionPolicy.digest(serverPlaylist.id)) stage=refresh"
            return Task {
                var delays = Self.offMainRetryDelays[...]
                while true {
                    if let entries = await entriesOffMain(for: serverPlaylist) {
                        guard ServerPlaylistMirror.landings[localID] == landing, library.playlist(id: localID)?.isDeleted == false else {
                            plog("\(context) result=skipped reason=superseded")
                            return
                        }
                        applyPreparedEntries(entries)
                        return
                    }
                    guard library.catalogHost?.mirror.isStopped != true, let delay = delays.popFirst() else {
                        plog("\(context) result=dropped reason=catalog-unavailable")
                        return
                    }
                    plog("\(context) result=retrying reason=catalog-unavailable")
                    try? await Task.sleep(for: delay)
                }
            }
        }

        /// 目录写完了歌、只是读不了时隔多久再对一次; 都不成就留给下一轮同步。
        private static let offMainRetryDelays: [Duration] = [.seconds(2), .seconds(10), .seconds(60)]

        /// nil: 目录此刻答不了。
        private func entriesOffMain(for serverPlaylist: ServerPlaylist) async -> [PreparedSnapshot.Entry]? {
            guard library.isUsable || library.hasAuthoritativeCatalog else { return nil }
            if let host = library.catalogHost, await !host.waitUntilWritten(through: host.pendingWrites.lastSequence) { return nil }
            guard let reader = LibraryCatalogAccess.reader(for: library) else { return nil }
            let wanted = await Self.missingIDs(in: [serverPlaylist], queried: [])
            guard let index = try? await reader.serverItemIndex(sourceID: source.id, wanting: wanted) else { return nil }
            return await Self.prepareBatch([serverPlaylist], sourceID: source.id, sourceType: source.type, index: index)
        }

        /// 同步途中逐张读回来时用, 调用方已经过了闸(扫描仍是当前这一轮、源没被停用)。
        /// 对照还没按批查回之前先排着, 不在主线程上走目录。
        func enqueue(_ serverPlaylist: ServerPlaylist) {
            guard !isFinished, library.isUsable || library.hasAuthoritativeCatalog else { return }
            if waiting.isEmpty, serverPlaylist.trackIDs.isEmpty, serverPlaylist.tracks.isEmpty {
                applyEntry(serverPlaylist, index: resolvedItemIDs)
                return
            }
            waiting.append(serverPlaylist)
            startIndexIfNeeded()
        }

        /// 整轮读完、收尾对照之前调用: 放掉批查询缓存和没轮到的歌单。
        func finish() {
            isFinished = true
            indexTask?.cancel()
            indexTask = nil
            itemRows = nil
            resolvedItemIDs = [:]
            queriedItemIDs = []
            waiting = []
        }

        private func wantedIndex(for wantedIDs: Set<String>) -> [String: String]? {
            guard !wantedIDs.isEmpty else { return [:] }
            guard let host = library.catalogHost else { return nil }
            host.flushAuthoritativeWritesSync()
            guard let catalog = host.mirror.caughtUpCatalog else { return nil }
            return try? ServerPlaylistMirror.syncServerItemIndex(
                sourceID: source.id,
                wanting: wantedIDs,
                catalog: catalog
            )
        }

        private func flushWaitingWithoutIndex() {
            guard !waiting.isEmpty else { return }
            let missing = ServerPlaylistMirror.referencedItemIDs(in: waiting).subtracting(queriedItemIDs)
            if !missing.isEmpty {
                guard let fetched = wantedIndex(for: missing) else { return }
                queriedItemIDs.formUnion(missing)
                for (itemID, songID) in fetched { resolvedItemIDs[itemID] = songID }
            }
            // 同步写入接管了队首，不能再让旧的异步结果覆盖它。
            indexTask?.cancel()
            indexTask = nil
            let pending = waiting
            waiting = []
            applyEntries(pending, index: resolvedItemIDs)
        }

        private func startIndexIfNeeded() {
            guard indexTask == nil, !isFinished, !waiting.isEmpty else { return }
            indexTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled else { return }
                while !self.waiting.isEmpty {
                    await LibraryPasses.pageRest?()
                    let batch = self.waiting
                    let wanted = await Self.missingIDs(in: batch, queried: self.queriedItemIDs)
                    guard !Task.isCancelled else { return }
                    let fetched = await self.lookUp(wanted)
                    guard !Task.isCancelled, !self.isFinished else { return }
                    guard let fetched else { break }
                    self.queriedItemIDs.formUnion(wanted)
                    for (itemID, songID) in fetched { self.resolvedItemIDs[itemID] = songID }
                    let entries = await Self.prepareBatch(
                        batch, sourceID: self.source.id, sourceType: self.source.type, index: self.resolvedItemIDs
                    )
                    await UserScrollActivityMonitor.shared.waitUntilSettled()
                    guard !Task.isCancelled, !self.isFinished else { return }
                    self.waiting.removeFirst(batch.count)
                    self.applyPreparedEntries(entries)
                    if Task.isCancelled { return }
                }
                self.indexTask = nil
            }
        }

        @concurrent
        private nonisolated static func missingIDs(in batch: [ServerPlaylist], queried: Set<String>) async -> Set<String> {
            ServerPlaylistMirror.referencedItemIDs(in: batch).subtracting(queried)
        }

        @concurrent
        private nonisolated static func prepareBatch(
            _ batch: [ServerPlaylist], sourceID: String, sourceType: MusicSourceType, index: [String: String]
        ) async -> [PreparedSnapshot.Entry] {
            var entries: [PreparedSnapshot.Entry] = []
            for playlist in batch {
                await LibraryPasses.pageRest?()
                guard !Task.isCancelled else { return [] }
                entries.append(ServerPlaylistMirror.preparedEntry(
                    playlist, sourceID: sourceID, sourceType: sourceType, index: index
                ))
            }
            return entries
        }

        /// 这批歌单引用到的曲目 → 本地歌曲。目录等到上限还没写完时不查(给 nil): 对着缺歌的目录逐张落地会把成员
        /// 换成占位, 交给收尾那次对照。
        private func lookUp(_ wanted: Set<String>) async -> [String: String]? {
            guard !wanted.isEmpty else { return [:] }
            if let host = library.catalogHost, await !host.catchUpWithQueuedWrites() { return nil }
            guard let reader = LibraryCatalogAccess.reader(for: library) else { return nil }
            do {
                if itemRows == nil { itemRows = try await reader.serverItemRows(sourceID: source.id) }
                guard let itemRows else { return nil }
                return try await reader.songIDs(forServerItems: wanted, in: itemRows, sourceID: source.id)
            } catch is CancellationError {
                return nil
            } catch {
                plog("Server playlists source=\(LogRedactionPolicy.digest(source.id)) catalog index failed: \(error.localizedDescription)")
                return nil
            }
        }

        private func applyEntry(_ serverPlaylist: ServerPlaylist, index: [String: String]) {
            applyEntries([serverPlaylist], index: index)
        }

        private func applyEntries(_ serverPlaylists: [ServerPlaylist], index: [String: String]) {
            applyPreparedEntries(serverPlaylists.map {
                ServerPlaylistMirror.preparedEntry($0, sourceID: source.id, sourceType: source.type, index: index)
            })
        }

        private func applyPreparedEntries(_ entries: [PreparedSnapshot.Entry]) {
            var batchItems: [MusicLibrary.MirrorPlaylistBatchItem] = []
            batchItems.reserveCapacity(entries.count)
            var playlistOnlySongs: [Song] = []
            for entry in entries {
                let serverPlaylist = entry.serverPlaylist
                let localID = entry.localID
                guard (confirmedWriteRevisions[localID] ?? 0) <= readRevision else { continue }
                if !entry.playlistOnlySongs.isEmpty {
                    playlistOnlySongs.append(contentsOf: entry.playlistOnlySongs)
                }
                let serverHasTracks = ServerPlaylistMirror.serverHasTracks(serverPlaylist)
                let metadataOnly = entry.memberIDs.isEmpty && serverHasTracks
                let preservesExisting = entry.songIDs.isEmpty && serverHasTracks
                batchItems.append(MusicLibrary.MirrorPlaylistBatchItem(
                    localID: localID,
                    name: ServerPlaylistMirror.resolvedName(serverPlaylist.name, localID: localID, library: library),
                    description: serverPlaylist.descriptionText,
                    coverArtPath: serverPlaylist.coverArtReference,
                    memberIDs: entry.memberIDs,
                    pendingEntries: entry.pendingEntries,
                    metadataOnlyRetainingMembers: metadataOnly,
                    preservingExistingSongs: preservesExisting
                ))
                ServerPlaylistMirror.recordApplied(
                    serverPlaylist, localID: localID, replacedMembers: !metadataOnly && !preservesExisting
                )
            }
            if !playlistOnlySongs.isEmpty {
                library.admitCollectionOnlySongs(
                    playlistOnlySongs, sourceID: source.id, indexMaintenance: .deferredIncremental
                )
            }
            if !batchItems.isEmpty {
                library.applyMirrorPlaylistBatch(batchItems, pruneWithPrefix: nil, keepingIDs: [])
            }
        }
    }

    private static func recordWrite(localID: String) {
        writeRevision &+= 1
        confirmedWriteRevisions[localID] = writeRevision
    }

    /// 只更新已有镜像的名字，不用改名前读取的成员覆盖并发的加歌和排序。
    static func applyRename(localID: String, name: String, library: MusicLibrary) {
        guard ServerPlaylistIdentity.isMirrorPlaylist(localID),
              library.playlist(id: localID)?.isDeleted == false else { return }
        recordWrite(localID: localID)
        library.ensurePlaylist(id: localID, name: name)
    }

    /// 往服务端歌单加完歌后, 用服务端回读的明细刷新这一个镜像, 不必等下一轮
    /// 整源同步。
    static func applyAppended(
        _ serverPlaylist: ServerPlaylist,
        source: MusicSource,
        library: MusicLibrary
    ) {
        recordWrite(localID: ServerPlaylistIdentity.playlistID(
            sourceID: source.id, serverPlaylistID: serverPlaylist.id
        ))
        // 新建的落地器没有整源对照, 只为这一张引用到的曲目对一遍。
        ProgressiveApplier(source: source, library: library).apply(serverPlaylist)
    }

    /// 同 `applyAppended`, 对照在主线程外做, 给出去的任务落完才结束。服务器已经写成了, 调用方取消、不等都照样落地。
    @discardableResult
    static func applyAppendedOffMain(
        _ serverPlaylist: ServerPlaylist,
        source: MusicSource,
        library: MusicLibrary
    ) -> Task<Void, Never> {
        recordWrite(localID: ServerPlaylistIdentity.playlistID(
            sourceID: source.id, serverPlaylistID: serverPlaylist.id
        ))
        return ProgressiveApplier(source: source, library: library).applyOffMain(serverPlaylist)
    }

    /// 服务器明细每一项在这张镜像里是哪个成员(歌或置灰占位), 与明细逐位对应, 规则和落地时相同。
    /// 一项有几个说得通的成员时(按 id 对上的歌、置灰占位、跨源按标题对上的歌)用镜像眼下用着的那个:
    /// 加歌、移歌后只按 id 落地, 整轮同步还会按标题补对, 两种落地方式不能被当成内容变了。
    static func memberIDsByPosition(
        of serverPlaylist: ServerPlaylist,
        source: MusicSource,
        library: MusicLibrary,
        preferring members: Set<String>
    ) async -> [String] {
        let sourceID = source.id
        let sourceType = source.type
        // 等不到也照读: 对不上时调用方按「服务器上变了」处理, 不会照着它重写。
        _ = await library.catalogHost?.catchUpWithQueuedWrites()
        if let reader = LibraryCatalogAccess.reader(for: library) {
            do {
                let index = try await reader.serverItemIndex(
                    sourceID: sourceID, wanting: referencedItemIDs(in: [serverPlaylist])
                )
                let titles = Set(positionUnresolvedEntries(
                    serverPlaylist, sourceID: sourceID, sourceType: sourceType, index: index, preferring: members
                ).map { ExternalTrackMatchPolicy.normalizedCoreTitle($0.entry.title) })
                var candidates: [Song] = []
                if !titles.isEmpty {
                    candidates = try await reader.songs(matchingCoreTitles: titles, scope: .visible)
                }
                let matchingSongs = candidates
                let worker = Task.detached(priority: .userInitiated) {
                    ServerPlaylistMirror.positionMembers(
                        serverPlaylist, sourceID: sourceID, sourceType: sourceType, index: index,
                        matchingSongs: matchingSongs, preferring: members
                    )
                }
                return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            } catch is CancellationError {
                return []
            } catch {
                plog("\(logContext(sourceID: sourceID, sourceType: sourceType)) catalog positions failed: \(error.localizedDescription)")
            }
        }
        return []
    }

    nonisolated private static func positionMembers(
        _ playlist: ServerPlaylist,
        sourceID: String,
        sourceType: MusicSourceType,
        songs: [Song],
        matchingSongs: [Song],
        preferring members: Set<String>
    ) -> [String] {
        let index = serverItemIndex(sourceID: sourceID, songs: songs, wanting: referencedItemIDs(in: [playlist]))
        return positionMembers(
            playlist, sourceID: sourceID, sourceType: sourceType, index: index,
            matchingSongs: matchingSongs, preferring: members
        )
    }

    /// 按 id 对不上、镜像里也没有它的置灰占位的那些位置(落地时会去别的源按标题找)。
    nonisolated private static func positionUnresolvedEntries(
        _ playlist: ServerPlaylist,
        sourceID: String,
        sourceType: MusicSourceType,
        index: [String: String],
        preferring members: Set<String>
    ) -> [(offset: Int, entry: PlaylistPendingEntry)] {
        let metadata = Dictionary(playlist.tracks.compactMap { track in
            track.externalID.map { ($0, track) }
        }, uniquingKeysWith: { first, _ in first })
        var result: [(offset: Int, entry: PlaylistPendingEntry)] = []
        for (offset, trackID) in playlist.trackIDs.enumerated() where !trackID.isEmpty {
            let pending = PlaylistPendingEntry.idPrefix + ServerPlaylistIdentity.playlistID(sourceID: sourceID, serverPlaylistID: trackID)
            guard index[trackID] == nil, playlist.playableSongs[trackID] == nil, !members.contains(pending) else { continue }
            let track = metadata[trackID]
            result.append((offset, PlaylistPendingEntry(
                id: pending,
                title: track?.title ?? "", artists: track?.artists ?? [], album: track?.album,
                duration: track?.duration, origin: sourceType.rawValue, externalID: trackID, serverSourceID: sourceID
            )))
        }
        return result
    }

    nonisolated private static func positionMembers(
        _ playlist: ServerPlaylist,
        sourceID: String,
        sourceType: MusicSourceType,
        index: [String: String],
        matchingSongs: [Song],
        preferring members: Set<String>
    ) -> [String] {
        let metadata = Dictionary(playlist.tracks.compactMap { track in
            track.externalID.map { ($0, track) }
        }, uniquingKeysWith: { first, _ in first })
        func pendingID(_ trackID: String) -> String {
            PlaylistPendingEntry.idPrefix + ServerPlaylistIdentity.playlistID(sourceID: sourceID, serverPlaylistID: trackID)
        }
        var result: [String?] = []
        result.reserveCapacity(playlist.trackIDs.count)
        for (offset, trackID) in playlist.trackIDs.enumerated() {
            // 读不出 id 的项各占一个不会和别人重名的位置, 原位不动。
            guard !trackID.isEmpty else {
                result.append("\u{1}unreadable-\(offset)")
                continue
            }
            let pending = pendingID(trackID)
            if let direct = index[trackID] ?? playlist.playableSongs[trackID]?.id {
                result.append(members.contains(direct) || !members.contains(pending) ? direct : pending)
            } else {
                result.append(members.contains(pending) ? pending : nil)
            }
        }
        // 剩下的是镜像里没有它的置灰占位、也没有按 id 对上的: 落地时会去别的源按标题找。
        let unresolved = result.indices.filter { result[$0] == nil }
        if !unresolved.isEmpty {
            let entries = unresolved.map { offset -> PlaylistPendingEntry in
                let trackID = playlist.trackIDs[offset]
                let track = metadata[trackID]
                return PlaylistPendingEntry(
                    id: pendingID(trackID),
                    title: track?.title ?? "", artists: track?.artists ?? [], album: track?.album,
                    duration: track?.duration, origin: sourceType.rawValue, externalID: trackID, serverSourceID: sourceID
                )
            }
            let subjects = entries.map {
                ExternalTrackMatchPolicy.Subject(title: $0.title, artists: $0.artists, duration: $0.duration)
            }
            let matcher = PlaylistEntryMatcher(songs: matchingSongs, matching: subjects, isCancelled: { Task.isCancelled })
            for (offset, entry) in zip(unresolved, entries) {
                result[offset] = matcher.matchServerEntry(entry)?.id ?? entry.id
            }
        }
        return result.map { $0 ?? "" }
    }

    /// 刚在服务端建好的歌单先落一个空镜像: 接下来加歌要是失败了, 再复制一次会认出这个同名
    /// 歌单往里加, 不会在服务器上再建一个。
    static func applyCreated(
        _ serverPlaylist: ServerPlaylist,
        source: MusicSource,
        library: MusicLibrary
    ) {
        let localID = ServerPlaylistIdentity.playlistID(
            sourceID: source.id,
            serverPlaylistID: serverPlaylist.id
        )
        library.ensurePlaylist(id: localID, name: resolvedName(serverPlaylist.name, localID: localID, library: library))
        if let description = serverPlaylist.descriptionText {
            library.updatePlaylistDescription(id: localID, description: description, fromServer: true)
        }
    }

    /// 自报数量与实际给出的条目, 任一说有就算有: 自报数量缺省、写成 0 或比实际少时,
    /// 不能因此把"一首都没对上"当成"歌单空了"去清空现有镜像。
    fileprivate static func serverHasTracks(_ serverPlaylist: ServerPlaylist) -> Bool {
        max(serverPlaylist.reportedTrackCount ?? 0, serverPlaylist.trackIDs.count) > 0
    }

    private static func resolvedName(_ name: String, localID: String, library: MusicLibrary) -> String {
        if !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return name }
        if let existing = library.playlist(id: localID)?.name,
           !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return existing }
        return String(localized: "library_folder_apple_music_unnamed_playlist")
    }

    /// 这批歌单引用到的服务端曲目 ID: 顺序表里的, 加上带元数据的曲目上的。
    nonisolated fileprivate static func referencedItemIDs(in playlists: [ServerPlaylist]) -> Set<String> {
        var ids = Set<String>()
        for playlist in playlists {
            for trackID in playlist.trackIDs where !trackID.isEmpty {
                ids.insert(trackID)
            }
            for track in playlist.tracks {
                if let id = track.externalID, !id.isEmpty { ids.insert(id) }
            }
        }
        return ids
    }

    /// 服务端原生 item ID → 本地 `Song.id`, 只收 `wanted` 里的 ID。结果与整源对照里
    /// 这些 ID 的那部分相同, 字典只有歌单引用到的那么大。
    ///
    /// 只取该源的歌: 不同源可能有同样的服务端 ID(两个 Navidrome 各自的自增
    /// ID), 混在一起会把歌单指到别的服务器上的歌。
    nonisolated private static func serverItemIndex(
        sourceID: String,
        songs: [Song],
        wanting wanted: Set<String>
    ) -> [String: String] {
        guard !wanted.isEmpty else { return [:] }
        return ServerPlaylistIdentity.itemIndex(
            wanting: wanted,
            candidates: songs.lazy
                .filter { $0.sourceID == sourceID }
                .map { (filePath: $0.filePath, songID: $0.id) }
        )
    }

    /// 保序去重 —— 服务端歌单允许同一首歌重复出现, 但 `playlistSongs` 以
    /// songID 为键, 重复项会在持久化时被折叠。这里提前去掉, 让写入的顺序
    /// 与最终展示一致。
    fileprivate static func uniqued(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }
}
