import Foundation
import PrimuseKit

extension MusicScraperService {
    /// 刮削整张歌单缺的元数据,不止前 `LibraryScale.maxMaterializedRows` 首。
    ///
    /// 歌单装得进一批、页面又交来了看到的那一列(`displayedSongs`)时直接交给数组入口,次序照页面。其余的先在主线程外
    /// 读出可见成员(歌单顺序、去重):装得进一批的仍走数组入口;比一批多的手里只有 id,一轮里一批一批读歌、一批一批刮,
    /// 一个进度、一次停止,断点记 id 串和已做完的位置。读不出来提示读取失败,不当作「歌单是空的」。
    @discardableResult
    func scrapeMissingMetadata(
        playlistID: String,
        in library: MusicLibrary,
        originPlaylistID: String? = nil,
        displayedSongs: [Song]? = nil,
        parts: ScrapeParts = .all,
        askToEmbedLyrics: Bool = true
    ) -> BatchScrapeStartResult {
        let memberCount = library.playlistMemberIDs(playlistID).count
        if memberCount == 0 || (displayedSongs != nil && memberCount <= VisibleSongIDPager.batchSize) {
            return scrapeMissingMetadata(
                songs: memberCount == 0 ? [] : displayedSongs ?? [], in: library,
                originPlaylistID: originPlaylistID, parts: parts, askToEmbedLyrics: askToEmbedLyrics
            )
        }
        return prepareScraping(
            ScrapePreparationRequest(
                scope: .playlist(id: playlistID, displayedIDs: displayedSongs?.map(\.id)),
                originPlaylistID: originPlaylistID, parts: parts,
                lyricsEmbedding: askToEmbedLyrics ? .ask : .onlyIfAcknowledged
            ),
            songCount: memberCount, in: library
        )
    }
}

/// 一轮批量刮削一首一首往外给歌:数组入口是手里那一串;按 id 的一批一批在主线程外读,手里至多一批,
/// 用完才读下一批。`failed`:读下一批出了错,此前的歌有效,但没读完,不要当成「就这些」。
@MainActor
struct ScrapeSongFeed {
    // crash-pattern: allow library-array-property 至多一批(`LibraryScale.maxMaterializedRows`),或数组入口交来的有界列表
    private var batch: [Song]
    private var position = 0
    // crash-pattern: allow library-array-property 就是手里这一批(至多一批),给 `takeNewBatch()` 用
    private var newBatch: [Song]?
    private let library: MusicLibrary
    /// 这一轮的 id 串,歌按它一批一批读;数组入口没有。
    private let idList: ScrapeIDList?
    /// 下一批从 id 串的哪一位读起(已经删掉的也占位置)。
    private var offset = 0
    // crash-pattern: allow song-id-collection-property 手里这一批的 id(至多一批),用来认出每首在整串里的位置
    private var batchIDs: [String] = []
    /// `batchIDs` 从整串的哪一位起,找到了第几个。
    private var batchStart = 0
    private var batchCursor = 0
    /// 最近给出的那首在整串 id 里的位置,断点按它推进;数组入口没有。
    private(set) var lastPosition: Int?
    private(set) var failed = false

    /// 读下一批失败(`failed`)时这一轮停在那里:断点留着,告诉用户读取失败,不当成「歌单就到这里」而报完成。
    init(pendingSongs: [Song], idList: ScrapeIDList?, library: MusicLibrary, resumeIndex: Int) {
        self.library = library
        self.idList = idList
        batch = idList == nil ? pendingSongs : []
        offset = max(0, resumeIndex)
    }

    /// 手里已经有一小串 id 的。
    init(pendingSongs: [Song], pagedIDs: [String]?, library: MusicLibrary, resumeIndex: Int) {
        self.init(
            pendingSongs: pendingSongs, idList: pagedIDs.map(ScrapeIDList.memory), library: library, resumeIndex: resumeIndex
        )
    }

    /// 下一首。按 id 的一批可以刮上几个小时:读出来之后源被停用的不再给。
    mutating func next() async -> Song? {
        while true {
            while position < batch.count {
                let song = batch[position]
                position += 1
                guard idList != nil else { return song }
                let place = placeInList(of: song.id)
                if library.isVisibleOutsideTheModel(song) {
                    lastPosition = place
                    return song
                }
            }
            guard let idList, offset < idList.count, !failed, !Task.isCancelled else { return nil }
            guard let read = await library.scrapeSongBatch(idList, at: offset) else {
                failed = true
                return nil
            }
            (batchIDs, batchStart, batchCursor) = (read.ids, offset, 0)
            offset = min(idList.count, offset + MusicLibrary.scrapeBatchSize)
            position = 0
            batch = read.songs
            // 整批都已经删掉时没有新的一批,接着读下一批。
            if !read.songs.isEmpty { newBatch = read.songs }
        }
    }

    /// 歌与 id 的先后相同,从上一首之后往后找:走完一批只扫一遍。
    private mutating func placeInList(of songID: String) -> Int? {
        guard let index = batchIDs[batchCursor...].firstIndex(of: songID) else { return nil }
        batchCursor = index + 1
        return batchStart + index
    }

    /// 刚换了新一批时给出这一批(只有一次),好按这一批重算「同一首歌的几份」;数组入口永远是 nil。
    mutating func takeNewBatch() -> [Song]? {
        defer { newBatch = nil }
        return newBatch
    }
}

/// 续跑一份断点要的歌。
enum ScrapeResumeSongs {
    /// 断点装得进一批:整串、从续跑位置起的。
    case songs(all: [Song], pending: [Song])
    /// 比一批多:只给 id 串,歌由 `ScrapeSongFeed` 一批一批读。
    case paged(ScrapeIDList)
    /// 读全了,一首都不在库里了。
    case noneVisible
    /// 曲库此刻读不出来,不是「一首都没匹配上」。
    case unreadable
    /// 大断点旁边的 id 文件缺了或对不上。
    case missingIDs

    @MainActor
    static func read(
        _ checkpoint: MusicScraperService.ScrapeCheckpoint, beside checkpointURL: URL, in library: MusicLibrary
    ) async -> Self {
        let songIDs = checkpoint.songIDs
        var list = ScrapeIDList.memory(songIDs)
        if let ref = checkpoint.largeIDs {
            if let pages = await ScrapeIDsFile.openOffTheMain(
                ref, beside: checkpointURL, deferredToEnd: checkpoint.deferredToEnd ?? []
            ) {
                list = .file(pages)
            } else if songIDs.isEmpty {
                return .missingIDs
            }
        }
        if checkpoint.largeIDs != nil || songIDs.count > MusicLibrary.scrapeBatchSize {
            // 只要有一首还在就接着刮:碰到第一批有歌的就停。
            var offset = 0
            while offset < list.count {
                guard !Task.isCancelled, let batch = await library.scrapeSongBatch(list, at: offset) else { return .unreadable }
                if !batch.songs.isEmpty { return .paged(list) }
                offset += MusicLibrary.scrapeBatchSize
            }
            return .noneVisible
        }
        guard let songs = await library.scrapeSongBatch(songIDs, at: 0) else { return .unreadable }
        guard !songs.isEmpty else { return .noneVisible }
        let pendingIDs = Set(songIDs.dropFirst(checkpoint.resumeIndex))
        return .songs(all: songs, pending: songs.filter { pendingIDs.contains($0.id) })
    }
}
