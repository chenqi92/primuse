import Foundation
import PrimuseKit

/// 一次还没读出歌曲的批量刮削请求。只记「刮哪些」,读到一半离开前台时整份留着,回来重新读。
struct ScrapePreparationRequest {
    enum Scope {
        /// 整库的可见音乐(不含有声内容、播客与停用的源),库内顺序。
        case visibleMusic
        /// 页面上那一列的 id,按给的顺序。
        case songIDs([String])
        /// 页面从曲库目录列出的那一列,按显示的先后。
        case displayedRows(ScrapeDisplayedRows)
        /// 一张歌单的可见成员。装得进一批时按页面上看到的先后(`displayedIDs`),否则按歌单顺序。
        case playlist(id: String, displayedIDs: [String]?)
    }

    let scope: Scope
    /// 开始之前就定下:调用方据此认出这一轮的完成结果。
    var runID = UUID()
    var forceRescrape = false
    var originPlaylistID: String?
    var parts: ScrapeParts = .all
    var lyricsEmbedding: MusicScraperService.BatchLyricsEmbedding = .ask
}

/// 页面上从目录列出的一列。排序、查找、来源都已经体现在行号的先后里,这里只记范围和怎么取行号,不带整串 id。
struct ScrapeDisplayedRows {
    /// 换成 id 时再按它核一遍:这期间删掉、停用的不算在内。
    let scope: LibrarySongScope
    /// 点下去时页面上的首数。
    let count: Int
    /// 整列行号(4 字节一行),按显示的先后。nil 是取的途中被取消。
    let rowids: @MainActor () async -> ContiguousArray<Int32>?
}

/// 读出来的范围:装得进一批的是歌,比一批多的只有 id(整库和页面上从目录列出的那一串直接在文件里,不进内存)。
enum ScrapeSelection {
    case songs([Song])
    case songIDs(ScrapeIDList)
}

extension MusicScraperService {
    @discardableResult
    func scrapeMissingMetadata(in library: MusicLibrary) -> BatchScrapeStartResult {
        scrapeWholeLibrary(in: library, forceRescrape: false)
    }

    @discardableResult
    func rescrapeLibrary(in library: MusicLibrary) -> BatchScrapeStartResult {
        scrapeWholeLibrary(in: library, forceRescrape: true)
    }

    /// 刮削页面上那一整列缺的元数据:只交 id,多少首都不装进数组,次序照给的。
    @discardableResult
    func scrapeMissingMetadata(songIDs: [String], in library: MusicLibrary) -> BatchScrapeStartResult {
        guard !songIDs.isEmpty else { return .empty }
        return prepareScraping(ScrapePreparationRequest(scope: .songIDs(songIDs)), songCount: songIDs.count, in: library)
    }

    /// 同上,页面的列表来自曲库目录时用:交的是行号,id 在主线程外一批一批读、直接写进文件。
    @discardableResult
    func scrapeMissingMetadata(displayedRows rows: ScrapeDisplayedRows, in library: MusicLibrary) -> BatchScrapeStartResult {
        guard rows.count > 0 else { return .empty }
        return prepareScraping(ScrapePreparationRequest(scope: .displayedRows(rows)), songCount: rows.count, in: library)
    }

    /// 整库刮削只管音乐:有声内容按章节名去音乐库里匹配只会把书弄乱。单独选中的有声条目仍照常刮。
    private func scrapeWholeLibrary(in library: MusicLibrary, forceRescrape: Bool) -> BatchScrapeStartResult {
        prepareScraping(
            ScrapePreparationRequest(scope: .visibleMusic, forceRescrape: forceRescrape),
            songCount: LibraryCountsModel.musicSongCount(in: library) ?? 0, in: library
        )
    }

    /// 先占住「正在刮削」,歌和 id 在主线程外读好再开始。`songCount` 是此刻手里的数,确切的首数读完才知道。
    /// 读不出来(整库的 id 文件写不成也算)只提示,原有的断点不动;读完才换成这一轮的断点。
    @discardableResult
    func prepareScraping(
        _ request: ScrapePreparationRequest, songCount: Int, in library: MusicLibrary, allowBackgroundExecution: Bool = false
    ) -> BatchScrapeStartResult {
        if let refusal = batchScrapeRefusal(parts: request.parts, allowBackgroundExecution: allowBackgroundExecution) {
            return refusal
        }
        guard library.authoritativeCatalogLookup != nil || library.rangeLookupOutsideTheModel != nil else {
            MusicLibrary.reportWholeCollectionReadFailure("batch scrape selection read")
            return .readFailed
        }
        let checkpointURL = scrapeCheckpointURL
        runScrapePreparation(
            request: request, runID: request.runID, originPlaylistID: request.originPlaylistID, songCount: songCount
        ) {
            await library.scrapeSelection(request.scope, beside: checkpointURL)
        } finish: { [self] selection in
            var songs: [Song] = []
            var songIDs: ScrapeIDList?
            switch selection {
            case .songs(let read)?: songs = read
            case .songIDs(let ids)?: songIDs = ids
            case nil:
                MusicLibrary.reportWholeCollectionReadFailure("batch scrape selection read")
                return
            }
            let result = startScraping(
                songs: songs, songIDs: songIDs, runID: request.runID, in: library, forceRescrape: request.forceRescrape,
                allowBackgroundExecution: allowBackgroundExecution, originPlaylistID: request.originPlaylistID,
                parts: request.parts, lyricsEmbedding: request.lyricsEmbedding
            )
            if case .started = result { return }
            plog("MusicScraperService: prepared batch scrape did not start (\(result))")
        }
        // 要不要先问嵌歌词只看设置,此刻就知道;确认框等读出首数再弹。
        if case .ask = request.lyricsEmbedding, BatchLyricsEmbeddingConsentPolicy.needsConfirmation(
            wouldEmbed: Self.batchWouldEmbedLyrics(parts: request.parts, settings: ScraperSettings.load()),
            acknowledged: UserDefaults.standard.bool(forKey: Self.batchLyricsEmbeddingAcknowledgedKey)
        ) { return .awaitingConfirmation }
        return .started(runID: request.runID, songCount: songCount)
    }

    /// 从断点接着刮。id 文件和歌都在主线程外读;读不出来、id 文件对不上时断点原样留着,也不从头来。
    /// 只有读全了、确实一首都不在库里了,才清断点。
    func resumeScraping(from checkpoint: ScrapeCheckpoint, in library: MusicLibrary, allowBackgroundExecution: Bool) {
        guard batchScrapeRefusal(
            parts: checkpoint.parts ?? .all, allowBackgroundExecution: allowBackgroundExecution
        ) == nil else { return }
        let checkpointURL = scrapeCheckpointURL
        let disabledSourceIDs = library.disabledPlaybackSourceIDs
        runScrapePreparation(
            request: nil, runID: checkpoint.runID, originPlaylistID: checkpoint.originPlaylistID, songCount: checkpoint.songCount
        ) {
            await ScrapeResumeSongs.read(checkpoint, beside: checkpointURL, in: library)
        } finish: { [self] resumed in
            // 读的途中迟到的写回结果可能改过断点里的计数:以内存里此刻的为准,只换 id 这一项。
            guard var current = scrapeCheckpoint, current.runID == checkpoint.runID else { return }
            var songs: [Song] = []
            var pendingSongs: [Song]?
            var songIDs: ScrapeIDList?
            switch resumed {
            case .missingIDs:
                MusicLibrary.reportWholeCollectionReadFailure("batch scrape ids file missing or mismatched")
                return
            case .unreadable:
                MusicLibrary.reportWholeCollectionReadFailure("batch scrape resume read")
                // 没续上不是「续上之后闪退」:下次打开照常自动续。
                if current.launchResumeIndex != nil {
                    current.launchResumeIndex = nil
                    scrapeCheckpoint = current
                    writeScrapeCheckpoint(current)
                }
                return
            case .noneVisible:
                // 读的途中停用的源变了:这份「一首都没有」已经过时,留着断点下次再看。
                guard ScrapeResumePolicy.clearsCheckpoint(
                    libraryIsReady: library.isReady || library.isUsable, matchedSongs: 0
                ), library.disabledPlaybackSourceIDs == disabledSourceIDs else { return }
                clearScrapeCheckpoint()
                return
            case .songs(let all, let pending):
                songs = all
                pendingSongs = pending
            case .paged(let ids):
                songIDs = ids
                current.songIDs = ids.inMemory
                scrapeCheckpoint = current
            }
            plog("MusicScraperService: resuming batch scrape from checkpoint at \(current.resumeIndex)/\(current.songCount) background=\(allowBackgroundExecution)")
            startScraping(
                songs: songs, pendingSongs: pendingSongs, songIDs: songIDs, in: library,
                forceRescrape: current.forceRescrape, saveCheckpoint: false,
                allowBackgroundExecution: allowBackgroundExecution, resumeCheckpoint: current
            )
        }
    }

    nonisolated static func uniqueSongs(_ songs: [Song]) -> [Song] {
        var seen = Set<String>()
        return songs.filter { seen.insert($0.id).inserted }
    }
}

/// 批量刮削取歌:id 按整个范围给(只是 id),歌一批一批按 id 读;读都在主线程外,主线程上只对这一批按此刻的
/// 移除、停用与排队的改动再核一遍。nil 一律是「读不出来」或被取消,不是「没有歌」。
extension MusicLibrary {
    /// 一批几首,也是「装进数组还是只拿 id」的界线。
    static var scrapeBatchSize: Int { wholeCollectionBatchSize(VisibleSongIDPager.batchSize) }

    /// `checkpointURL`:整库或页面上那一列比一批多时,id 文件写在这份断点旁边。
    func scrapeSelection(
        _ scope: ScrapePreparationRequest.Scope, beside checkpointURL: URL
    ) async -> ScrapeSelection? {
        let ids: ScrapeIDList
        switch scope {
        case .visibleMusic:
            guard let all = await visibleMusicScrapeIDs(beside: checkpointURL) else { return nil }
            ids = all
        case .songIDs(let displayed):
            ids = .memory(await Self.uniqueIDsOffTheMain(displayed))
        case .displayedRows(let rows):
            guard let displayed = await displayedScrapeIDs(rows, beside: checkpointURL) else { return nil }
            ids = displayed
        case .playlist(let playlistID, let displayedIDs):
            let members = await Self.uniqueIDsOffTheMain(playlistMemberIDs(playlistID))
            guard let visible = await visibleSongIDsOffTheMain(among: members) else { return nil }
            ids = .memory(visible.count > Self.scrapeBatchSize ? visible : (displayedIDs ?? visible))
        }
        guard ids.count <= Self.scrapeBatchSize else { return .songIDs(ids) }
        guard let batch = await scrapeSongBatch(ids, at: 0) else { return nil }
        return .songs(batch.songs)
    }

    /// 从 `offset` 起的一批:这一段 id,和其中此刻可见的歌,先后不变。
    func scrapeSongBatch(_ list: ScrapeIDList, at offset: Int) async -> (ids: [String], songs: [Song])? {
        guard VisibleSongIDPager.failsReadAt?(offset) != true else { return nil }
        guard offset < list.count else { return ([], []) }
        guard let ids = await list.ids(in: offset..<min(list.count, offset + Self.scrapeBatchSize)),
              let songs = await visibleSongsOffTheMain(ids: ids, limit: ids.count) else { return nil }
        return (ids, songs)
    }

    func scrapeSongBatch(_ ids: [String], at offset: Int) async -> [Song]? {
        await scrapeSongBatch(.memory(ids), at: offset)?.songs
    }

    /// 这些 id(至多一批)此刻的样子;读不到的不在结果里,调用方照用手里那一份。
    func currentSongsByIDOffTheMain(_ ids: [String]) async -> [String: Song] {
        guard let songs = await scrapeSongBatch(ids, at: 0) else { return [:] }
        return Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// 整库可见音乐的 id,库内顺序,与 `catalogScopedSongs(.visibleMusic)` 是同一批歌,只是不截断、不取出整行。
    ///
    /// 从目录一行一行流出来:装得进一批的留在内存;多的边读边写进断点旁边的 id 文件,手里从不留着整串。
    /// 文件里记的是 id,不是行号:目录迁移、重建之后照样认得出是哪首。文件写不成时同读不出来,这一轮不开始。
    func visibleMusicScrapeIDs(beside checkpointURL: URL) async -> ScrapeIDList? {
        guard let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return nil }
        let pending = lookup.pendingWrites.pendingLookups()
        let disabled = disabledPlaybackSourceIDs
        let inlineLimit = Self.scrapeBatchSize
        let all: ScrapeIDList
        do {
            all = try await Self.scrapeRead { isCancelled in
                // 路上改名的:目录里还是旧 id 那一行,交出去的要是新 id。
                var renamed: [String: String] = [:]
                for (newID, entry) in pending {
                    if case .renamed(let oldID) = entry { renamed[oldID] = newID }
                }
                // 改名改到一首已有的歌上时,目录里两行都在:只交一次。至多是还在路上的那几首。
                var handedOutRenames = Set<String>()
                let writer = ScrapeIDsWriter(beside: checkpointURL, inlineLimit: inlineLimit)
                try lookup.catalog.forEachSongIdentity(.visibleMusic) { _, id, _ in
                    switch pending[id] ?? .unknown {
                    case .unknown:
                        try writer.append(id)
                    case .renamed:
                        if handedOutRenames.insert(id).inserted { try writer.append(id) }
                    case .present(let newer):
                        if !disabled.contains(newer.sourceID) { try writer.append(id) }
                    case .deleted:
                        if let newID = renamed[id], handedOutRenames.insert(newID).inserted { try writer.append(newID) }
                    }
                    return !isCancelled()
                }
                if isCancelled() { throw CancellationError() }
                // 读的途中整库被换掉:这一串对不上现在的曲库。
                guard lookup.pendingWrites.answersLikeMemory else { throw LibraryCatalogReaderError.unavailable }
                return try writer.finish()
            }
        } catch is CancellationError {
            return nil
        } catch {
            noteWholeLibrarySelectionFailure(error)
            return nil
        }
        // 本机移除要看整首歌才认得出:有移除过的才逐批核,没有就不读行。
        guard !deviceLocalExcludedSongIdentities.isEmpty else { return all }
        return await visibleScrapeIDs(among: all, beside: checkpointURL)
    }

    /// 页面上从目录列出的那一列的 id,先后不变:行号一批一批换成 id,边换边写。装得进一批的留在内存,多的进断点旁边的 id 文件,
    /// 手里只有行号和这一批 id。目录里已经没有的、不在页面范围里的跳过;本机移除的等读歌的时候再核,与按 id 交来的一样。
    private func displayedScrapeIDs(_ rows: ScrapeDisplayedRows, beside checkpointURL: URL) async -> ScrapeIDList? {
        guard let rowids = await rows.rowids(),
              let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel else { return nil }
        let scope = rows.scope
        let batchSize = Self.scrapeBatchSize
        do {
            return try await Self.scrapeRead { isCancelled in
                let writer = ScrapeIDsWriter(beside: checkpointURL, inlineLimit: batchSize)
                var start = 0
                while start < rowids.count {
                    if isCancelled() { throw CancellationError() }
                    let end = min(rowids.count, start + batchSize)
                    let ids = try lookup.catalog.songIDs(atRowids: Array(rowids[start..<end])).compactMap { $0 }
                    let listed = try lookup.catalog.songIDs(ids, inScope: scope)
                    for id in ids where listed.contains(id) { try writer.append(id) }
                    start = end
                }
                if isCancelled() { throw CancellationError() }
                // 读的途中整库被换掉:这一串对不上现在的曲库。
                guard lookup.pendingWrites.answersLikeMemory else { throw LibraryCatalogReaderError.unavailable }
                return try writer.finish()
            }
        } catch is CancellationError {
            return nil
        } catch {
            noteWholeLibrarySelectionFailure(error)
            return nil
        }
    }

    /// `list` 里此刻可见的那些,先后不变。一批一批读、一批一批写到另一份;`list` 的文件没人用了就自己删。
    private func visibleScrapeIDs(among list: ScrapeIDList, beside checkpointURL: URL) async -> ScrapeIDList? {
        let writer = ScrapeIDsWriter(beside: checkpointURL, inlineLimit: Self.scrapeBatchSize)
        var start = 0
        while start < list.count {
            let range = start..<min(list.count, start + LibraryScale.maxMaterializedRows)
            guard !Task.isCancelled, let ids = await list.ids(in: range),
                  let songs = await visibleSongsOffTheMain(ids: ids, limit: ids.count) else { return nil }
            let visible = songs.map(\.id)
            do {
                try await Self.scrapeRead { _ in
                    for id in visible { try writer.append(id) }
                }
            } catch {
                noteWholeLibrarySelectionFailure(error)
                return nil
            }
            start = range.upperBound
        }
        do {
            return try await Self.scrapeRead { _ in try writer.finish() }
        } catch {
            noteWholeLibrarySelectionFailure(error)
            return nil
        }
    }

    /// 盘写不进去不是目录读失败,分开记。
    private func noteWholeLibrarySelectionFailure(_ error: Error) {
        if error is ScrapeIDsFileError {
            plog("MusicScraperService: scrape ids file could not be written, the run does not start: \(error)")
        } else {
            noteCatalogByIDReadFailure(error)
        }
    }

    /// `ids` 里此刻可见的那些,先后不变。一批一批读,手里只留 id。
    func visibleSongIDsOffTheMain(among ids: [String]) async -> [String]? {
        var visible: [String] = []
        visible.reserveCapacity(ids.count)
        var start = 0
        while start < ids.count {
            guard !Task.isCancelled else { return nil }
            let batch = Array(ids[start..<min(ids.count, start + LibraryScale.maxMaterializedRows)])
            guard let songs = await visibleSongsOffTheMain(ids: batch, limit: batch.count) else { return nil }
            for song in songs { visible.append(song.id) }
            start += batch.count
        }
        return visible
    }

    nonisolated static func uniqueIDsOffTheMain(_ ids: [String]) async -> [String] {
        await Task.detached(priority: .userInitiated) {
            var seen = Set<String>(minimumCapacity: ids.count)
            return ids.filter { seen.insert($0).inserted }
        }.value
    }

    /// 在全局队列上做一段同步的目录读(不占协作线程池);所在任务取消后 `isCancelled` 为真,读的一方自己停。
    nonisolated static func scrapeRead<Value: Sendable>(
        _ body: @escaping @Sendable (_ isCancelled: @escaping @Sendable () -> Bool) throws -> Value
    ) async throws -> Value {
        let flag = LibraryCatalogCancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try body { flag.isCancelled } })
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }
}
