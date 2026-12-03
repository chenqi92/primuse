import Foundation
import PrimuseKit

extension MusicScraperService {
    /// 刮削整张歌单缺的元数据,不止前 `LibraryScale.maxMaterializedRows` 首。
    ///
    /// 歌单装得进一批(可见的歌不超过上限)时与原来一字不差:交给数组入口(`displayedSongs` 是页面上看到的那一列,
    /// 没给就按歌单顺序读),进度、顺序、断点都不变。比这大时手里只有 id(整张歌单的可见成员,歌单顺序、去重),
    /// 一轮里一批一批读歌、一批一批刮,一个进度、一次停止;断点记 id 串和已做完的位置,续跑从那里接着,
    /// 不从头来(断点的格式与小歌单的相同)。读不出来返回 `.readFailed` 并提示,不当作「歌单是空的」。
    @discardableResult
    func scrapeMissingMetadata(
        playlistID: String,
        in library: MusicLibrary,
        originPlaylistID: String? = nil,
        displayedSongs: [Song]? = nil,
        parts: ScrapeParts = .all,
        askToEmbedLyrics: Bool = true
    ) -> BatchScrapeStartResult {
        guard let visibleIDs = library.playlistSongIDs(visibleMembersOf: playlistID) else {
            MusicLibrary.reportWholeCollectionReadFailure("batch scrape playlist read")
            return .readFailed
        }
        guard visibleIDs.count > VisibleSongIDPager.batchSize else {
            return scrapeMissingMetadata(
                songs: displayedSongs ?? library.playlistSongs(playlistID), in: library,
                originPlaylistID: originPlaylistID, parts: parts, askToEmbedLyrics: askToEmbedLyrics
            )
        }
        var seen = Set<String>()
        let orderedIDs = visibleIDs.filter { seen.insert($0).inserted }
        return startScraping(
            songs: [], songIDs: orderedIDs, in: library, forceRescrape: false,
            originPlaylistID: originPlaylistID, parts: parts,
            lyricsEmbedding: askToEmbedLyrics ? .ask : .onlyIfAcknowledged
        )
    }
}

/// 一轮批量刮削一首一首往外给歌:数组入口是手里那一串;整张歌单(按 id)一批一批读,手里至多一批,
/// 用完才读下一批。`failed`:读下一批出了错,此前的歌有效,但没读完,不要当成「就这些」。
@MainActor
struct ScrapeSongFeed {
    // crash-pattern: allow library-array-property 至多一批(`LibraryScale.maxMaterializedRows`),或数组入口交来的有界列表
    private var batch: [Song]
    private var position = 0
    private var pager: VisibleSongIDPager?
    // crash-pattern: allow library-array-property 就是手里这一批(至多一批),给 `takeNewBatch()` 用
    private var newBatch: [Song]?

    /// 读下一批失败(`failed`)时这一轮停在那里:断点留着,告诉用户读取失败,不当成「歌单就到这里」而报完成。
    init(pendingSongs: [Song], pagedIDs: [String]?, library: MusicLibrary, resumeCheckpoint: MusicScraperService.ScrapeCheckpoint?) {
        self.init(
            pendingSongs: pendingSongs, pagedIDs: pagedIDs, library: library,
            resumeIndex: resumeCheckpoint.map { $0.hasPersistedSongCounts ? $0.nextSongIndex : 0 } ?? 0
        )
    }

    init(pendingSongs: [Song], pagedIDs: [String]?, library: MusicLibrary, resumeIndex: Int) {
        if let pagedIDs {
            batch = []
            pager = VisibleSongIDPager(library: library, ids: pagedIDs, from: resumeIndex)
        } else {
            batch = pendingSongs
        }
    }

    var failed: Bool { pager?.failed ?? false }

    mutating func next() -> Song? {
        while position >= batch.count {
            guard let songs = pager?.next() else { return nil }
            batch = songs
            newBatch = songs
            position = 0
        }
        defer { position += 1 }
        return batch[position]
    }

    /// 刚换了新一批时给出这一批(只有一次),好按这一批重算「同一首歌的几份」;数组入口永远是 nil。
    mutating func takeNewBatch() -> [Song]? {
        defer { newBatch = nil }
        return newBatch
    }
}

/// 续跑一份断点要的歌:断点不超过物化上限时是原来那两个数组(整串、从续跑位置起的);比它大的(整张歌单的刮削写出的)
/// 不装数组,`pagedIDs` 带着 id 串,`matchedCount` 只回答「有没有一首还在库里」(1 / 0)。读不出来时 init 返回 nil。
struct ScrapeResumeSongs {
    // crash-pattern: allow library-array-property 断点不超过物化上限时的原有两个数组;更大的断点这两个是空的
    let songs: [Song]
    // crash-pattern: allow library-array-property 同上
    let pendingSongs: [Song]
    let pagedIDs: [String]?
    let matchedCount: Int

    /// 读不出来不是「一首都没匹配上」:不清断点,也不开始。大断点的 id 在旁边的 id 文件里,文件缺了或对不上
    /// (`loadingLargeIDs` 没能读回)同样不续、也不从头来,按读取失败提示。
    @MainActor
    init?(checkpoint: MusicScraperService.ScrapeCheckpoint, startIndex: Int, library: MusicLibrary) {
        let songIDs = checkpoint.songIDs
        if checkpoint.largeIDs != nil, songIDs.isEmpty {
            MusicLibrary.reportWholeCollectionReadFailure("batch scrape ids file missing or mismatched")
            return nil
        }
        if songIDs.count > VisibleSongIDPager.batchSize {
            guard let any = library.anyVisibleSong(ofIDs: songIDs) else { return nil }
            songs = []
            pendingSongs = []
            pagedIDs = songIDs
            matchedCount = any ? 1 : 0
        } else {
            songs = songIDs.compactMap { library.unobservedVisibleSong(id: $0) }
            pendingSongs = songIDs.dropFirst(startIndex).compactMap { library.unobservedVisibleSong(id: $0) }
            pagedIDs = nil
            matchedCount = songs.count
        }
    }
}

extension MusicLibrary {
    /// 这些 id 里有没有一首还在库里(可见)。一批一批读,碰到第一首就停。nil:读不出来(不是「一首都没有」)。
    func anyVisibleSong(ofIDs ids: [String]) -> Bool? {
        var found = false
        guard forEachVisibleSongBatch(ofIDs: ids, { _ in found = true; return false }) else { return nil }
        return found
    }
}

extension MusicScraperService {
    /// 专辑封面、艺人图阶段的范围。数组入口按交来的歌算;整张歌单(按 id)一批一批读歌、只累加专辑与艺人的归属,
    /// 内存里不摆整张歌单。nil:读不出来,这一阶段不做(已提示读取失败)。
    static func artworkScope(
        of songs: [Song], orSongIDs ids: [String]?, in library: MusicLibrary
    ) -> (albums: [Album], artists: [Artist])? {
        guard let ids else { return artworkScope(of: songs, in: library) }
        var targets = ArtworkScopeTargets()
        guard library.forEachVisibleSongBatch(ofIDs: ids, { targets.absorb($0); return true }) else {
            MusicLibrary.reportWholeCollectionReadFailure("batch scrape artwork scope read")
            return nil
        }
        return artworkScope(targets: targets, in: library)
    }
}

/// 大断点(id 比一批多)旁边的 id 文件:断点本身每做 10 首写一次,不带这串 id,只带它的名字和个数(`ScrapeIDsFileRef`),
/// 对不上就不续。id 文件整轮只写一次(原子),轮结束或取消时与断点一起删。
struct ScrapeIDsFileRef: Codable, Equatable {
    var name: String
    var count: Int
}

enum ScrapeIDsFile {
    /// 测试用:写过几次 id 文件。
    nonisolated(unsafe) static var writeCount = 0
    private static let prefix = "scrape-ids-"
    private struct Payload: Codable { var ids: [String] }

    /// id 比一批多才写;写不成返回 nil(断点退回把 id 写在自己里面,慢一点但不丢)。
    static func writeIfLarge(_ ids: [String], runID: UUID, beside checkpointURL: URL) -> ScrapeIDsFileRef? {
        guard ids.count > VisibleSongIDPager.batchSize else { return nil }
        let ref = ScrapeIDsFileRef(name: prefix + runID.uuidString + ".json", count: ids.count)
        guard write(ids, ref: ref, beside: checkpointURL) else { return nil }
        removeAll(beside: checkpointURL, keeping: ref.name)
        return ref
    }

    @discardableResult
    static func write(_ ids: [String], ref: ScrapeIDsFileRef, beside checkpointURL: URL) -> Bool {
        guard let data = try? JSONEncoder().encode(Payload(ids: ids)),
              (try? data.write(to: checkpointURL.deletingLastPathComponent().appendingPathComponent(ref.name), options: .atomic)) != nil
        else { return false }
        writeCount += 1
        return true
    }

    /// nil:文件缺了、读不出来或个数对不上。
    static func load(_ ref: ScrapeIDsFileRef, beside checkpointURL: URL) -> [String]? {
        let url = checkpointURL.deletingLastPathComponent().appendingPathComponent(ref.name)
        guard let data = try? Data(contentsOf: url), let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.ids.count == ref.count else { return nil }
        return payload.ids
    }

    static func removeAll(beside checkpointURL: URL, keeping name: String?) {
        let directory = checkpointURL.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for file in names where file.hasPrefix(prefix) && file != name {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(file))
        }
    }
}

extension MusicScraperService.ScrapeCheckpoint {
    /// 落盘的样子:大断点不带 id(它们在 id 文件里)。上一版的解码器读到的就是空的 `songIDs`:不闪退、不续跑。
    var persisted: Self {
        guard largeIDs != nil else { return self }
        var copy = self
        copy.songIDs = []
        return copy
    }

    /// 启动时读回的断点补上 id 文件里的 id;文件缺了或对不上时 `songIDs` 留空、`largeIDs` 留着(断点保留,续跑时提示)。
    func loadingLargeIDs(beside checkpointURL: URL) -> Self {
        guard let ref = largeIDs, songIDs.isEmpty, let ids = ScrapeIDsFile.load(ref, beside: checkpointURL) else { return self }
        var copy = self
        copy.songIDs = ids
        return copy
    }

    /// 剩余队列重排之后 id 的先后变了:id 文件跟着重写(同一个名字和个数);写不成就退回把 id 写在断点里。
    mutating func rewriteLargeIDsFile(beside checkpointURL: URL) {
        guard let ref = largeIDs else { return }
        if !ScrapeIDsFile.write(songIDs, ref: ref, beside: checkpointURL) { largeIDs = nil }
    }
}
