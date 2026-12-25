#if os(tvOS)
import Foundation
import PrimuseKit

// MARK: - Catalog-backed source counts, scan helpers, snapshot reconciliation, and ID migration

extension TVStore {
    /// 全库(含停用源)每个源的歌曲数:优先用目录 GROUP BY 缓存与 `MusicLibrary` 源计数,不整库遍历 `[Song]`。
    func allSongCountsBySource() -> [String: Int] {
        if let counts = catalogLookups.songCountsBySource() { return counts }
        let counts = library.songCountsBySourceID()
        if !counts.isEmpty { return counts }
        return (try? caughtUpCatalog?.songCountsBySource(.everything)) ?? [:]
    }

    func sourceSongCount(_ sourceID: String) -> Int {
        if let count = allSongCountsBySource()[sourceID] { return count }
        return (try? caughtUpCatalog?.songCount(.source(sourceID))) ?? 0
    }

    func storedSongsInSource(_ sourceID: String) async throws -> ([Song], [String: String]) {
        guard await library.settledServerSyncRead() != nil, let catalog = caughtUpCatalog else {
            throw LibraryCatalogReaderError.unavailable
        }
        let read = Task.detached(priority: .utility) {
            var collected: [Song] = []
            var files: [String: String] = [:]
            try catalog.forEachSong(.source(sourceID)) { _, song in
                try Task.checkCancellation()
                collected.append(song)
                let key = Self.scanFileIdentity(song)
                if files[key] == nil { files[key] = song.id }
                return true
            }
            return (collected, files)
        }
        return try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() }
    }

    struct ScanDeletionEvidence: Codable, Sendable {
        let connectionIdentity: String
        let roots: [String]
        let missingCounts: [String: Int]

        nonisolated func save(to url: URL) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(self).write(to: url, options: .atomic)
        }
    }

    /// 入库和断点恢复已经处理了列到的行。只用 ID 和路径核对范围、仅歌单曲目和缺失证词。
    nonisolated static func scanPruningPlan(
        _ listed: [Song], sourceID: String, catalog: LibraryCatalog, folders: [String]?,
        retained: [SongLocalRemovalEntry], tracked: Set<String>, mode: ServerCatalogRemovalMode,
        connection: String, roots: [String], evidenceURL: URL
    ) throws -> (kept: Set<String>, removalCount: Int, staleRetained: Bool, collectionOnly: Set<String>,
                 evidence: ScanDeletionEvidence?, hold: TVCatalogDeletionHold?) {
        try scanPruningPlan(
            listedIDs: Set(listed.lazy.map(\.id)),
            sourceID: sourceID,
            catalog: catalog,
            folders: folders,
            retained: retained,
            tracked: tracked,
            mode: mode,
            connection: connection,
            roots: roots,
            evidenceURL: evidenceURL
        )
    }

    /// Streaming overload using only discovered song IDs without retaining whole-source `[Song]` in memory.
    nonisolated static func scanPruningPlan(
        listedIDs: Set<String>, sourceID: String, catalog: LibraryCatalog, folders: [String]?,
        retained: [SongLocalRemovalEntry], tracked: Set<String>, mode: ServerCatalogRemovalMode,
        connection: String, roots: [String], evidenceURL: URL
    ) throws -> (kept: Set<String>, removalCount: Int, staleRetained: Bool, collectionOnly: Set<String>,
                 evidence: ScanDeletionEvidence?, hold: TVCatalogDeletionHold?) {
        var kept = listedIDs
        func outside(_ path: String) -> Bool {
            guard let folders else { return false }
            return !folders.contains { TVFolderRescanPolicy.contains(filePath: path, inDirectory: $0) }
        }
        for entry in retained where outside(entry.song.filePath) { kept.insert(entry.song.id) }
        let stale = retained.contains { !kept.contains($0.song.id) }
        let collectionOnly = tracked.subtracting(kept)
        var count = 0
        var missing = Set<String>()
        try catalog.forEachSongIdentity(.source(sourceID)) { _, id, path in
            try Task.checkCancellation()
            if collectionOnly.contains(id) || outside(path) {
                kept.insert(id)
            } else {
                count += 1
                if !kept.contains(id) { missing.insert(id) }
            }
            return true
        }
        guard folders == nil else { return (kept, missing.count, stale, [], nil, nil) }
        let previous = (try? Data(contentsOf: evidenceURL)).flatMap {
            try? JSONDecoder().decode(ScanDeletionEvidence.self, from: $0)
        }
        let carried = previous.flatMap {
            $0.connectionIdentity == connection && $0.roots == roots ? $0.missingCounts : nil
        } ?? [:]
        let plan = ServerCatalogDeletionConfirmationPolicy.plan(
            missing: missing, existingCount: count, previousMissingCounts: carried,
            previousEvidenceRevision: nil, currentRevision: nil, authority: .authoritative, removalMode: mode
        )
        kept.formUnion(plan.pendingSongIDs)
        let hold = plan.hasPendingConfirmations ? TVCatalogDeletionHold(
            songCount: plan.pendingSongIDs.count,
            remainingScans: ServerCatalogDeletionConfirmationPolicy.remainingMassDisappearanceWitnesses(
                unresolvedSongIDs: Array(plan.pendingSongIDs), missingCounts: plan.missingCounts
            )
        ) : nil
        let evidence = ScanDeletionEvidence(connectionIdentity: connection, roots: roots, missingCounts: plan.missingCounts)
        return (kept, missing.count - plan.pendingSongIDs.count, stale, collectionOnly, evidence, hold)
    }

    struct SettledSnapshotPreservation: Sendable {
        let token: MusicLibrary.ServerSyncReadToken?
        let catalogURL: URL?
        let sourceIDs: Set<String>
    }

    /// Waits for the local catalog to settle so `prepareTVPayloadInstall` can stream locally-scanned
    /// songs directly from SQLite (`preservingCatalogURL`) without loading `[Song]` into RAM.
    func settledLocallyScannedCatalogForSnapshot(settle: Duration = .seconds(30)) async -> SettledSnapshotPreservation? {
        guard !locallyScannedSourceIDs.isEmpty else {
            return SettledSnapshotPreservation(token: nil, catalogURL: nil, sourceIDs: [])
        }
        let deadline = ContinuousClock.now.advanced(by: settle)
        var token = await library.settledServerSyncRead()
        while token == nil, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
            token = await library.settledServerSyncRead()
        }
        guard let token, let catalog = library.catalogHost?.mirror.caughtUpCatalog, !catalog.isFrozenView else {
            plog("⚠️ TVStore: catalog not settled; snapshot install skipped to keep TV-scanned songs")
            return nil
        }
        return SettledSnapshotPreservation(
            token: token,
            catalogURL: URL(fileURLWithPath: catalog.path),
            sourceIDs: locallyScannedSourceIDs
        )
    }

    /// 装手机或 iCloud 快照前读电视本机扫过的歌(随新快照留下)。读不全就 nil,这次别装:漏读的歌会随整库替换从目录删掉,
    /// 歌单成员、喜欢、最近播放跟着清掉(局域网发送端会重传,云端下次引导再试)。先等目录落定 —— 路上的写都确认、分组重建
    /// 放掉冻结视图,最多等 `settle`;读或解码出错、读的途中目录换了版本(冻结、不可读、对账、重建)都算没读全。
    func locallyScannedSongs(settle: Duration = .seconds(30)) async -> [Song]? {
        guard !locallyScannedSourceIDs.isEmpty else { return [] }
        let deadline = ContinuousClock.now.advanced(by: settle)
        var token = await library.settledServerSyncRead()
        while token == nil, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
            token = await library.settledServerSyncRead()
        }
        guard let token, let catalog = library.catalogHost?.mirror.caughtUpCatalog, !catalog.isFrozenView else {
            plog("⚠️ TVStore: catalog not settled; snapshot install skipped to keep TV-scanned songs")
            return nil
        }
        let sourceIDs = locallyScannedSourceIDs.sorted()
        let readResult: Result<[Song], Error> = await Task.detached(priority: .userInitiated) {
            var collected: [Song] = []
            do {
                for sourceID in sourceIDs {
                    try catalog.forEachSong(.source(sourceID)) { _, song in
                        if Task.isCancelled { return false }
                        collected.append(song)
                        return true
                    }
                    if Task.isCancelled { break }
                }
                return .success(collected)
            } catch {
                return .failure(error)
            }
        }.value
        guard !Task.isCancelled else { return nil }
        let collected: [Song]
        switch readResult {
        case .success(let songs):
            collected = songs
        case .failure(let error):
            plog("⚠️ TVStore: TV-scanned songs unreadable (\(error.localizedDescription)); snapshot install skipped")
            return nil
        }
        guard library.serverSyncReadToken() == token else {
            plog("⚠️ TVStore: catalog changed while reading TV-scanned songs; snapshot install skipped")
            return nil
        }
        return collected
    }

    func firstVisibleAlbum() -> TVAlbum? {
        _ = libraryContentRevision
        _ = albumArtworkPaletteRevision
        if let wall = catalogAlbumWall?.wall, wall.rows.count > 0 {
            let first = wall.rows.element(at: 0)
            if first.songCount > 0 { return albumMapper.map(first) }
        }
        if let catalog = caughtUpCatalog {
            var foundAlbumID: String?
            try? catalog.forEachSong(.visibleMusic) { _, song in
                guard let id = song.albumID, !id.isEmpty else { return true }
                foundAlbumID = id
                return false
            }
            if let id = foundAlbumID, let album = library.visibleAlbum(id: id) {
                return albumMapper.map(album)
            }
        }
        return albums.first(where: { !songIDs(forAlbum: $0.id).isEmpty }) ?? albums.first
    }

    func leadingVisibleSongs(limit: Int) -> [TVSong] {
        _ = libraryContentRevision
        let capped = max(0, min(limit, LibraryScale.maxMaterializedRows))
        guard capped > 0 else { return [] }
        if let catalog = caughtUpCatalog {
            var collected: [Song] = []
            collected.reserveCapacity(capped)
            try? catalog.forEachSong(.visibleMusic) { _, song in
                collected.append(song)
                return collected.count < capped
            }
            let mapper = songMapper
            return collected.map(mapper.map)
        }
        return Array(songs.prefix(capped))
    }

    func standaloneVisibleSongIDs() -> [String] {
        guard let catalog = caughtUpCatalog else { return [] }
        var standalone: [Song] = []
        try? catalog.forEachSong(.visible) { _, song in
            if song.albumID == nil {
                standalone.append(song)
            }
            return standalone.count < LibraryScale.maxMaterializedRows
        }
        return AlbumTrackOrder.sorted(standalone).map(\.id)
    }

    /// 服务端整书进度用文件路径对照。归书由目录决定，每批只查这本书的成员。
    func adoptServerSpokenWordBookProgress(
        _ records: [String: TVServerSpokenWordProgress], around song: Song,
        store: SpokenWordStore = .shared, isCurrent: () -> Bool
    ) async {
        let isABS = AudiobookshelfAPIProtocol.trackReference(from: song.filePath) != nil
        guard !records.isEmpty, let bookID = spokenWordBookID(forSongID: song.id), let catalog = caughtUpCatalog,
              let ids = try? catalog.spokenWordBookSongIDs(id: bookID) else { return }
        var adopted = 0
        let batch = LibraryScale.importBatchSize
        for start in stride(from: 0, to: ids.count, by: batch) {
            let slice = Array(ids[start...].prefix(batch))
            guard !Task.isCancelled, isCurrent(),
                  let songs = await library.sourceVisibleSongsOffTheMain(song.sourceID, ids: slice) else { return }
            guard let count = await store.adoptServerProgressInBatches(songs, audiobookshelf: isABS, isCurrent: isCurrent, resolve: { member in
                guard member.id != song.id, let record = records[member.filePath] else { return nil }
                return (member.id, record.position, record.duration, record.isFinished, record.updatedAt)
            }) else { return }
            adopted += count
        }
        if adopted > 0 { store.persistLocally(waitForWrite: false) }
    }

    func spokenWordPlaybackBook(
        id: String, kind: TVSpokenWordShelfKind, containing itemID: String? = nil
    ) -> SpokenWordCurrentBookCache.Grouped {
        guard let raw = try? caughtUpCatalog?.spokenWordBookDetails(id: id, kind: kind.contentKind),
              itemID == nil || raw.items.contains(where: { $0.id == itemID }) else {
            return .init(book: nil)
        }
        let store = SpokenWordStore.shared
        let book = SpokenWordBookGrouping.updatingProgress(of: raw) {
            $0.replacingProgress(store.progress(forSongID: $0.id), songHasDuration: $0.duration > 0)
        }
        return .init(book: book, untimedItemIDs: Set(raw.items.lazy.filter { !($0.duration > 0) }.map(\.id)))
    }

    /// Ting Reader 进度按章节算出的歌曲 id 在电视上取歌。电视存的是规范化的短 id(`TVScanPipelinePolicy.canonicalSongID`:
    /// 扫描入库与装快照后的迁移都这样存),按长 id 问一首也对不上;没迁移完的长 id 也一并问。nil:目录此刻答不了。
    func tingReaderChapterSongs(sourceID: String, ids: [String]) async -> [Song]? {
        await library.sourceVisibleSongsOffTheMain(sourceID, ids: ids.flatMap { [TVScanPipelinePolicy.canonicalSongID($0), $0] })
    }

    func localPodcastQueue(showID: String, from episodeID: String? = nil) -> [String] {
        guard let book = spokenWordPlaybackBook(id: showID, kind: .localPodcasts).book else { return [] }
        let settings = LocalPodcastShowSettingsStore.shared.settings(for: showID)
        let ordered = LocalPodcastEpisodeListPolicy.ordered(book.items, settings: settings)
        guard let start = episodeID ?? LocalPodcastEpisodeListPolicy.startItemID(
            in: ordered, resumeItemID: book.resumeItemID, canContinue: book.canContinue
        ) else { return [] }
        return LocalPodcastEpisodeListPolicy.continuation(from: start, in: ordered, order: settings.order)
            .compactMap { library.unobservedVisibleSong(id: $0.id)?.isPlayable == true ? $0.id : nil }
    }

    func appleMusicLibraryRowID(for target: AppleMusicLikeTarget) -> String? {
        guard let rowID = appleMusicLibraryRows.rowID(for: Self.identity(of: target), in: library),
              library.song(id: rowID) != nil else { return nil }
        return rowID
    }

    func matchPendingAppleMusicLikes() async {
        let cutoff = Date().addingTimeInterval(-Self.pendingAppleMusicLikeLifetime)
        var resolved = false
        for (itemID, pending) in pendingAppleMusicLikes {
            let rowID = await appleMusicLibraryRows.settledRowID(for: Self.identity(of: pending.target), in: library)
            guard canMutateLibrary else { return }
            guard pendingAppleMusicLikes[itemID] != nil else { continue }
            if let rowID, library.song(id: rowID) != nil {
                library.setLiked(songID: rowID, isLiked: true, propagatesServerMutation: true)
                setPendingAppleMusicLike(nil, for: itemID)
                resolved = true
            } else if pending.requestedAt < cutoff {
                setPendingAppleMusicLike(nil, for: itemID)
            }
        }
        if resolved { rebuildLookupCaches() }
    }

    static func identity(of target: AppleMusicLikeTarget) -> AppleMusicTrackIdentity {
        AppleMusicTrackIdentity(
            itemID: target.itemID, title: target.title, artist: target.artist,
            album: target.album, duration: target.duration
        )
    }

    /// 一次分段直传里各批封面共用的对照表,整库只读一遍。曲库换了、会话结束就换一份新的:
    /// 那时还在读的那次把结果放进换下来的旧表,不会带进新会话。
    @MainActor
    final class LANArtworkEligibility {
        var names: PortableCoverEligibility?
    }

    /// 只记住读完整的结果。目录一时读不了就在 `settle` 内再试;还是读不了、或任务取消时给 nil,什么都不记,
    /// 下一批重新读 —— 不能当成「一张都装不了」,那样这次传输剩下的封面会全被略过。
    func eligibleLANArtworkNames(
        assetStore: MetadataAssetStore = .shared, settle: Duration = .seconds(3)
    ) async -> PortableCoverEligibility? {
        let session = lanArtworkEligibility
        let deadline = ContinuousClock.now.advanced(by: settle)
        var reason = "catalog not readable"
        repeat {
            if let names = session.names { return names }
            if let catalog = caughtUpCatalog {
                let read = Task.detached(priority: .userInitiated) {
                    try LibrarySnapshotSync.portableArtworkEligibleNamesFromCatalog(
                        catalog, assetStore: assetStore, isCancelled: { Task.isCancelled }
                    )
                }
                let result = await withTaskCancellationHandler { await read.result } onCancel: { read.cancel() }
                guard !Task.isCancelled else { return nil }
                switch result {
                case .success(let names):
                    session.names = names
                    return names
                case .failure(let error):
                    reason = error.localizedDescription
                }
            }
            try? await Task.sleep(for: .milliseconds(200))
        } while ContinuousClock.now < deadline && !Task.isCancelled
        plog("⚠️ TVStore: receiving songs unreadable (\(reason)); artwork batch not installed")
        return nil
    }

    /// 目录里同一个文件还留着手机那一行的(以前同步到一半中断),并到本机扫到的那一行。装快照时已经按文件认过,
    /// 平常一行也对不上,只读不写。对照表在主线程外建。
    func adoptTVSongIDsForLocallyScannedFiles(before: [Song]) async {
        let sourceIDs = locallyScannedSourceIDs
        guard !before.isEmpty, !sourceIDs.isEmpty, let catalog = caughtUpCatalog else { return }
        let replacements = await Task.detached(priority: .userInitiated) {
            let tvIDByFile = Dictionary(
                before.lazy
                    .filter { sourceIDs.contains($0.sourceID) }
                    .map { (Self.scanFileIdentity($0), $0.id) },
                uniquingKeysWith: { first, _ in first }
            )
            guard !tvIDByFile.isEmpty else { return [String: String]() }
            var matched: [String: String] = [:]
            for sourceID in sourceIDs.sorted() {
                try? catalog.forEachSong(.source(sourceID)) { _, song in
                    if let tvID = tvIDByFile[Self.scanFileIdentity(song)], tvID != song.id {
                        matched[song.id] = tvID
                    }
                    return true
                }
            }
            return matched
        }.value
        guard !replacements.isEmpty, await library.remapSongIDsInBackground(replacements) else { return }
        applySongIDReplacements(replacements, remapLibrary: false)
        plog("TVStore: matched \(replacements.count) phone rows to TV-scanned files after sync")
    }

    /// 目录里还用整串 id 的行改成电视的短 id。改动排进目录的写队列,这里等它落定再返回:
    /// 不等的话紧接着读目录的人看到的还是旧行(以前装完快照比前后总数,数到的一直是没删之前的,那行日志从没出现过)。
    func canonicalizeLegacySongIDs() async -> Bool {
        while !Task.isCancelled {
            let generation = library.songMutationGenerationForMaintenance
            guard let catalog = caughtUpCatalog else { return true }
            let types = Dictionary(
                sourcesStore.allSources.map { ($0.id, $0.type) },
                uniquingKeysWith: { first, _ in first }
            )
            let plan = await Task.detached(priority: .userInitiated) {
                Self.legacySongIDMigrationFromCatalog(catalog, sourceTypes: types)
            }.value
            guard !Task.isCancelled else { return false }
            guard generation == library.songMutationGenerationForMaintenance else { continue }
            guard !plan.replacements.isEmpty else { return true }
            guard await library.remapSongIDsInBackground(plan.replacements) else { return false }
            locallyScannedSourceIDs.formUnion(plan.sourceIDs)
            applySongIDReplacements(plan.replacements, remapLibrary: false)
            defaults.set(Array(locallyScannedSourceIDs), forKey: "tv.scannedSourceIDs")
            _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()
            plog("TVStore: collapsed \(plan.replacements.count) rows still under a phone id")
            return true
        }
        return false
    }

    func migrateLegacySongIDs() {
        guard let catalog = caughtUpCatalog else { return }
        let types = Dictionary(
            sourcesStore.allSources.map { ($0.id, $0.type) },
            uniquingKeysWith: { first, _ in first }
        )
        let plan = Self.legacySongIDMigrationFromCatalog(catalog, sourceTypes: types)
        locallyScannedSourceIDs.formUnion(plan.sourceIDs)
        applySongIDReplacements(plan.replacements)
        defaults.set(Array(locallyScannedSourceIDs), forKey: "tv.scannedSourceIDs")
    }

    nonisolated static func legacySongIDMigration(
        songs: [Song],
        sourceTypes: [String: MusicSourceType]
    ) -> (replacements: [String: String], sourceIDs: Set<String>) {
        var replacements: [String: String] = [:]
        var sources = Set<String>()
        for raw in songs {
            guard let short = TVSnapshotSongIDMatcher.shortenedID(
                raw.id, sourceID: raw.sourceID, filePath: raw.filePath, sourceType: sourceTypes[raw.sourceID]
            ) else { continue }
            replacements[raw.id] = short
            sources.insert(raw.sourceID)
        }
        return (replacements, sources)
    }

    nonisolated static func legacySongIDMigrationFromCatalog(
        _ catalog: LibraryCatalog,
        sourceTypes: [String: MusicSourceType]
    ) -> (replacements: [String: String], sourceIDs: Set<String>) {
        var replacements: [String: String] = [:]
        var sources = Set<String>()
        try? catalog.forEachSong(.everything) { _, raw in
            if let short = TVSnapshotSongIDMatcher.shortenedID(
                raw.id, sourceID: raw.sourceID, filePath: raw.filePath, sourceType: sourceTypes[raw.sourceID]
            ) {
                replacements[raw.id] = short
                sources.insert(raw.sourceID)
            }
            return true
        }
        return (replacements, sources)
    }

    /// 服务器曲库自动刷新记下的源身份。和手机同一口径带上连接器的字段版本：
    /// 版本升了（如飞牛补上 CUE 分轨起止时间）就当身份变了，整源重扫一次。
    /// 也和手机一样不含线路：手机上点选线路、加外网地址或隧道、Plex 地址自动刷新，都不让电视整库重扫。
    func serverCatalogIdentity(for source: MusicSource) -> String {
        ServerCatalogAutoRefreshPolicy.routeIndependentIdentity(for: source)
    }

    struct TVFolderMarkPlan: Sendable {
        let folders: [String: String]
        let rowidsByAlbum: [String: [Int32]]
        // crash-pattern: allow library-array-property 仅含写队列中尚未落盘的少量挂起曲目
        let pendingSongsByAlbum: [String: [Song]]
    }

    /// Streams every row of `sourceID` without truncating at `LibraryScale.maxMaterializedRows`
    /// so `album.nfo` folder marks cover 100% of albums and never wipe signatures past row 5,000.
    func folderMarkAlbumPlan(sourceID: String) async -> TVFolderMarkPlan? {
        guard let lookup = library.rangeLookupOutsideTheModel else { return nil }
        let catalog = lookup.catalog
        let pending = lookup.pendingWrites.pendingLookups()
        let result = await Task.detached(priority: .utility) { () throws -> TVFolderMarkPlan in
            var pathsByAlbum: [String: [String]] = [:]
            var rowidsByAlbum: [String: [Int32]] = [:]
            var pendingSongsByAlbum: [String: [Song]] = [:]
            var others: [String] = []
            var handledIDs = Set<String>()
            try catalog.forEachFolderMarkRow(sourceID: sourceID) { row in
                try Task.checkCancellation()
                let effectiveID = row.id
                switch pending[effectiveID] {
                case .deleted:
                    handledIDs.insert(effectiveID)
                    return true
                case .present(let song):
                    handledIDs.insert(effectiveID)
                    guard song.sourceID == sourceID, !song.filePath.isEmpty else { return true }
                    if let albumID = song.albumID, !song.isStreamDescriptor {
                        pathsByAlbum[albumID, default: []].append(song.filePath)
                        pendingSongsByAlbum[albumID, default: []].append(song)
                    } else {
                        others.append(song.filePath)
                    }
                    return true
                case .unknown, .renamed, nil:
                    guard !row.filePath.isEmpty else { return true }
                    let ext = (row.filePath as NSString).pathExtension.lowercased()
                    let isStreamDesc = PrimuseConstants.supportedStreamDescriptorExtensions.contains(ext)
                    if let albumID = row.albumID, !albumID.isEmpty, !isStreamDesc {
                        pathsByAlbum[albumID, default: []].append(row.filePath)
                        rowidsByAlbum[albumID, default: []].append(row.rowid)
                    } else {
                        others.append(row.filePath)
                    }
                    return true
                }
            }
            for (id, entry) in pending where !handledIDs.contains(id) {
                guard case .present(let song) = entry,
                      song.sourceID == sourceID, !song.filePath.isEmpty else { continue }
                if let albumID = song.albumID, !song.isStreamDescriptor {
                    pathsByAlbum[albumID, default: []].append(song.filePath)
                    pendingSongsByAlbum[albumID, default: []].append(song)
                } else {
                    others.append(song.filePath)
                }
            }
            let folders = LibraryInsightFolderPolicy.albumFolders(
                tracksByAlbum: pathsByAlbum,
                otherTrackPaths: others
            )
            return TVFolderMarkPlan(
                folders: folders,
                rowidsByAlbum: rowidsByAlbum,
                pendingSongsByAlbum: pendingSongsByAlbum
            )
        }.result
        guard case .success(let plan) = result, !Task.isCancelled else { return nil }
        return plan
    }

    /// Materializes a single album's tracks off `@MainActor` for `album.nfo` mark application.
    func folderMarkSongsForAlbum(
        sourceID: String,
        rowids: [Int32],
        pendingSongs: [Song]
    ) async -> [Song]? {
        guard let lookup = library.rangeLookupOutsideTheModel else {
            return pendingSongs.isEmpty ? nil : pendingSongs
        }
        let catalog = lookup.catalog
        let pending = lookup.pendingWrites.pendingLookups()
        let result = await Task.detached(priority: .utility) { () throws -> [Song] in
            guard !rowids.isEmpty else { return [] }
            var loaded: [Song] = []
            loaded.reserveCapacity(rowids.count)
            for start in stride(from: 0, to: rowids.count, by: LibraryScale.maxMaterializedRows) {
                try Task.checkCancellation()
                let slice = Array(rowids[start..<min(rowids.count, start + LibraryScale.maxMaterializedRows)])
                loaded.append(contentsOf: try catalog.songs(rowids: slice))
            }
            return loaded
        }.result
        guard case .success(let loaded) = result, !Task.isCancelled else { return nil }
        var combined = library.currentSongs(fromRows: loaded, pending: pending) { $0.sourceID == sourceID }.songs
        if !pendingSongs.isEmpty {
            var seen = Set(combined.lazy.map(\.id))
            for song in pendingSongs where seen.insert(song.id).inserted {
                combined.append(song)
            }
        }
        return combined
    }

    func folderMarkSongs(sourceID: String) async -> [Song]? {
        guard let lookup = library.rangeLookupOutsideTheModel else { return nil }
        let catalog = lookup.catalog
        let pending = lookup.pendingWrites.pendingLookups()
        let rows = await Task.detached(priority: .utility) {
            let list = try catalog.rowList(.source(sourceID, includesDisabled: false))
            return try catalog.songs(rowids: list.rowids.prefix(LibraryScale.maxMaterializedRows))
        }.result
        guard case .success(let songs) = rows, !Task.isCancelled else { return nil }
        return library.currentSongs(fromRows: songs, pending: pending) { $0.sourceID == sourceID }.songs
    }

    func postScanDeferredSongIDs(sourceID: String) async -> [String] {
        _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()
        guard let catalog = caughtUpCatalog else { return [] }
        return await Task.detached(priority: .utility) {
            var ids: [String] = []
            try? catalog.forEachSongIdentity(.source(sourceID)) { _, id, _ in
                ids.append(id)
                return true
            }
            return ids
        }.value
    }

    func serverFavoriteMatchedSongIDs(
        snapshot: ServerFavoriteSnapshot,
        source: MusicSource
    ) async -> [String]? {
        guard let catalog = caughtUpCatalog else { return nil }
        let favorites = Set(snapshot.itemIDs)
        let kept = snapshot.isComplete ? [] : library.likedSongIDSnapshot()
        let sourceID = source.id, sourceType = source.type
        return await Task.detached(priority: .utility) { () -> [String]? in
            var matched: [String] = []
            do {
                try catalog.forEachSongIdentity(.source(sourceID)) { _, id, filePath in
                    if kept.contains(id) || ServerFavoriteWritebackPolicy.songID(
                        fromConnectorPath: filePath, sourceType: sourceType
                    ).map(favorites.contains) == true {
                        matched.append(id)
                    }
                    return true
                }
            } catch {
                return nil
            }
            return matched
        }.value
    }

    func containerCodecCandidateSongIDs(
        for source: MusicSource,
        unreadableIDs: Set<String>
    ) async -> [String] {
        guard let catalog = caughtUpCatalog else { return [] }
        let sourceID = source.id, sourceType = source.type
        return await Task.detached(priority: .utility) { () -> [String] in
            var ids: [String] = []
            try? catalog.forEachSong(.source(sourceID)) { _, song in
                if Self.needsContainerCodecRead(song, sourceType: sourceType),
                   ContainerAudioCodecPolicy.catalogBitRateWarrantsHeaderRead(
                       bitRateKbps: song.bitRate,
                       container: song.fileFormat
                   ),
                   !unreadableIDs.contains(song.id) {
                    ids.append(song.id)
                }
                return true
            }
            return ids
        }.value
    }

    func fetchAutoContinuationSongIDs(
        seeds: [Song],
        recentIDs: Set<String>,
        excluding: Set<String>
    ) async -> [String] {
        guard let catalog = await library.continuationCatalogOutsideTheModel() else { return [] }
        return await MusicDiscoveryCatalogTable.compute(catalog) { pass in
            MusicDiscoveryEngine.continuationSongIDs(
                seeds: seeds,
                index: pass.table,
                recentIDs: recentIDs,
                excluding: excluding,
                limit: QueueContinuationPolicy.batchSize,
                isCancelled: { Task.isCancelled }
            )
        } ?? []
    }

    func smartPlaylistMatchedSongIDs(for playlistID: String) -> [String] {
        guard let sp = library.smartPlaylists.first(where: { $0.id == playlistID }) else { return [] }
        return SmartPlaylistEngine.currentMatchedSongIDs(sp, in: library, history: .shared)
    }

    /// 同 `playlistTrackIDs`,智能歌单在主线程外匹配:命中得多时缓存没留整份 id,要重新扫一遍整库。
    func playlistTrackIDsOffTheMain(_ playlist: TVPlaylist) async -> [String] {
        guard playlist.kind == .smart else { return playlistTrackIDs(playlist) }
        guard let sp = library.smartPlaylists.first(where: { $0.id == playlist.id }) else { return [] }
        return await SmartPlaylistEngine.matchedSongIDs(sp, in: library, history: .shared)
    }

    /// 目录正忙(扫描在写、在重建)时,停用、移除音乐源只等一小会儿就让页面重读,读到的还是藏起来之前的内容;首页区块和
    /// 智能歌单卡片只跟着 `libraryContentRevision` 重读,目录换好之后再推进一次,不然停用的源的歌一直留在上面。
    func rereadOnceTheCatalogHidesDisabledSources() {
        guard let host = library.catalogHost, host.mirror.stillShowsDisabledSources,
              catalogStillHidingSources !== host else { return }
        catalogStillHidingSources = host
        host.revisions.addListener { [weak self, weak host] change in
            guard let self, let host else { return false }
            guard change.invalidatesEverything, !host.mirror.stillShowsDisabledSources else { return true }
            catalogStillHidingSources = nil
            libraryContentRevision &+= 1
            publishTopShelf()
            return false
        }
    }

    /// 长按菜单里「混音播放」亮不亮。缓存里只有前面几首、那几首都不能进混音时照样亮着:后面还有没看过的。
    func canPlaySmartMedley(_ playlist: TVPlaylist) -> Bool {
        guard let sp = library.smartPlaylists.first(where: { $0.id == playlist.id }) else { return false }
        let card = SmartPlaylistEngine.currentMatchCard(sp, in: library, history: .shared)
        return !card.isComplete || canPlayMedley(songIDs: card.songIDs)
    }

    #if DEBUG
    func demoStandaloneArtworkSong() async -> Song? {
        guard let catalog = caughtUpCatalog else { return nil }
        var candidates: [Song] = []
        try? catalog.forEachSong(.visible) { _, song in
            if song.albumID?.isEmpty != false, song.coverArtFileName?.isEmpty == false {
                candidates.append(song)
            }
            return candidates.count < 64
        }
        for song in candidates {
            if await TVArtworkLoader.shared.songCover(
                songID: song.id,
                coverRef: song.coverArtFileName
            ) != nil {
                return song
            }
        }
        return nil
    }
    #endif
}
#endif
