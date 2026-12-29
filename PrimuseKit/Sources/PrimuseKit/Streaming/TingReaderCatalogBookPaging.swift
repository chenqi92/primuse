import CryptoKit
import Foundation

extension TingReaderBook {
    /// 扫描时只把每本书存成一条目录代表行，不在扫描阶段拉取全书章节列表。
    public func catalogBookEntrySong(sourceID: String, isPodcast: Bool = false) -> Song {
        let coverReference = coverPath.map {
            TingReaderAPIProtocol.coverReference(bookID: id, libraryID: libraryID, coverPath: $0)
        }
        let artist = isPodcast ? author : (narrator ?? author)
        let signatureSource = [
            id, libraryID, libraryType ?? "", title, author ?? "", narrator ?? "",
            coverPath ?? "", genre ?? "", String(year ?? 0),
            String(reportedChapterCount ?? -1), String(Int(reportedDuration.rounded()))
        ].joined(separator: "|")
        let digest = SHA256.hash(data: Data(signatureSource.utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
        var song = Song(
            id: TingReaderAPIProtocol.catalogEntrySongID(sourceID: sourceID, bookID: id),
            title: title,
            albumID: id,
            albumTitle: title,
            artistName: artist,
            albumArtistName: author,
            trackNumber: 1,
            duration: reportedDuration,
            fileFormat: .mp3,
            filePath: TingReaderAPIProtocol.catalogEntryPath(bookID: id, isPodcast: isPodcast),
            sourceID: sourceID,
            genre: genre,
            year: year,
            dateAdded: createdAt ?? Date(),
            coverArtFileName: coverReference,
            revision: "tingreader-book:\(digest):\(Int(reportedDuration.rounded()))",
            serverLibraryID: libraryID.isEmpty ? nil : libraryID
        )
        song.contentMetadata = SongContentMetadata(
            isFileInspectionComplete: true,
            embeddedChapterCount: reportedChapterCount
        )
        return song
    }

    /// 将指定分页切片内的章节转换为播放与详情页所用的 `[Song]` 与进度记录。
    public func makeChapterPage(
        chaptersSlice: ArraySlice<TingReaderChapter>,
        offset: Int,
        limit: Int,
        totalCount: Int,
        totalDuration: TimeInterval = 0,
        sourceID: String,
        resumeSongID: String? = nil,
        resumeChapterIndex: Int? = nil
    ) -> ServerBookChapterPage {
        let coverReference = coverPath.map {
            TingReaderAPIProtocol.coverReference(bookID: id, libraryID: libraryID, coverPath: $0)
        }
        let artist = narrator ?? author
        var songs: [Song] = []
        var progressRecords: [ServerBookChapterPage.ProgressRecord] = []
        songs.reserveCapacity(chaptersSlice.count)

        for (localIndex, chapter) in chaptersSlice.enumerated() {
            let position = offset + localIndex
            let chapterTitle: String = if totalCount == 1 {
                title
            } else {
                chapter.title ?? chapter.fileStem ?? "\(title) \(position + 1)"
            }
            let fileExtension = chapter.fileExtension
            let songID = TingReaderCatalogBook.songID(sourceID: sourceID, chapterID: chapter.id)
            let digest = SHA256.hash(data: Data(chapter.path.utf8))
                .prefix(8)
                .map { String(format: "%02x", $0) }
                .joined()
            songs.append(
                Song(
                    id: songID,
                    title: chapterTitle,
                    albumID: id,
                    albumTitle: title,
                    artistName: artist,
                    albumArtistName: author,
                    trackNumber: position + 1,
                    duration: chapter.duration,
                    fileFormat: AudioFormat.from(fileExtension: fileExtension) ?? .mp3,
                    filePath: TingReaderAPIProtocol.trackPath(
                        bookID: id,
                        chapterID: chapter.id,
                        fileExtension: fileExtension
                    ),
                    sourceID: sourceID,
                    genre: genre,
                    year: year,
                    dateAdded: createdAt ?? Date(),
                    coverArtFileName: coverReference,
                    revision: "tingreader:\(digest):\(chapter.duration.rounded().finiteInt())",
                    serverLibraryID: libraryID.isEmpty ? nil : libraryID,
                    serverFilePath: chapter.path
                )
            )
            if let progress = TingReaderProgressPolicy.progress(for: chapter) {
                progressRecords.append(
                    ServerBookChapterPage.ProgressRecord(
                        songID: songID,
                        position: progress.position,
                        duration: progress.duration,
                        isFinished: progress.isFinished,
                        updatedAt: progress.updatedAt,
                        chapterIndex: position
                    )
                )
            }
        }

        let entireBook = offset == 0 && songs.count == totalCount && songs.allSatisfy { $0.duration > 0 }
        let effectiveDuration = totalDuration > 0 ? totalDuration
            : (reportedDuration > 0 ? reportedDuration : (entireBook ? songs.reduce(0) { $0 + $1.duration } : 0))
        return ServerBookChapterPage(
            offset: offset,
            limit: limit,
            totalCount: totalCount,
            totalDuration: effectiveDuration,
            songs: songs,
            embeddedChapters: [],
            progressRecords: progressRecords,
            resumeSongID: resumeSongID,
            resumeChapterIndex: resumeChapterIndex
        )
    }
}

public struct TingReaderChapterPageFetchResult: Sendable {
    public let page: ServerBookChapterPage
    /// 当服务端不支持分页参数而一次性返回裸数组时，连接器可将该全量章节放入有界 LRU 以免翻页时重复拉取。
    public let unpagedAllChapters: [TingReaderChapter]?

    public init(page: ServerBookChapterPage, unpagedAllChapters: [TingReaderChapter]? = nil) {
        self.page = page
        self.unpagedAllChapters = unpagedAllChapters
    }
}

extension TingReaderServiceClient {
    /// 按页请求单本书的章节：支持分页响应的服务端（如在线书源与新版接口）只取当前页 `limit` 章，不拉全书；
    /// 旧版裸数组响应则切片返回当前页并把全数组交给调用方有界缓存。
    public func fetchChapterPage(
        book: TingReaderBook,
        sourceID: String,
        offset: Int,
        limit: Int = ServerBookChapterPage.defaultPageSize,
        cachedUnpagedChapters: [TingReaderChapter]? = nil
    ) async throws -> TingReaderChapterPageFetchResult {
        let clampedOffset = max(0, offset)
        let clampedLimit = max(1, min(limit, TingReaderAPIProtocol.sourceChapterPageSize))
        if let cached = cachedUnpagedChapters {
            return Self.sliceUnpagedChapters(
                cached,
                book: book,
                sourceID: sourceID,
                offset: clampedOffset,
                limit: clampedLimit,
                retainsCache: false
            )
        }
        let path = "/api/books/\(TingReaderAPIProtocol.encodedPathComponent(book.id))/chapters"
        let payload = try await authorizedJSON(
            path: path,
            queryItems: TingReaderAPIProtocol.chapterPageQueryItems(offset: clampedOffset, limit: clampedLimit)
        )
        guard let parsed = TingReaderAPIProtocol.parseChapterPage(payload) else {
            throw TingReaderServiceError.invalidResponse(PMString("error.catalog.responseNotJSON"))
        }
        if !parsed.isPagedObject {
            let all = parsed.rawChapters.compactMap(TingReaderChapter.init(json:)).filter { !$0.isSystemSidecar }
            return Self.sliceUnpagedChapters(
                all,
                book: book,
                sourceID: sourceID,
                offset: clampedOffset,
                limit: clampedLimit,
                retainsCache: true
            )
        }
        let actualOffset = parsed.offset ?? clampedOffset
        // 服务端在 offset >= total 时可能回退最后一页，此时视作越界空页以避免重复追加。
        if clampedOffset > 0, actualOffset < clampedOffset {
            let total = parsed.total ?? actualOffset
            return TingReaderChapterPageFetchResult(
                page: ServerBookChapterPage(offset: clampedOffset, limit: clampedLimit, totalCount: total, songs: [])
            )
        }
        let chapters = parsed.rawChapters.compactMap(TingReaderChapter.init(json:)).filter { !$0.isSystemSidecar }
        let reportedTotal = parsed.total ?? book.reportedChapterCount ?? (
            parsed.rawChapters.count < clampedLimit
                ? clampedOffset + chapters.count
                : clampedOffset + chapters.count + 1
        )
        let page = book.makeChapterPage(
            chaptersSlice: chapters[...],
            offset: clampedOffset,
            limit: clampedLimit,
            totalCount: max(reportedTotal, clampedOffset + chapters.count),
            sourceID: sourceID
        )
        return TingReaderChapterPageFetchResult(page: page)
    }

    private static func sliceUnpagedChapters(
        _ all: [TingReaderChapter],
        book: TingReaderBook,
        sourceID: String,
        offset: Int,
        limit: Int,
        retainsCache: Bool
    ) -> TingReaderChapterPageFetchResult {
        let total = all.count
        let end = min(total, offset + limit)
        let slice = offset < end ? all[offset..<end] : ArraySlice()
        let totalDuration = all.allSatisfy { $0.duration > 0 } ? all.reduce(0) { $0 + $1.duration } : 0
        var latestIndex: Int?
        var latestTime: TimeInterval = -.infinity
        for (idx, ch) in all.enumerated() {
            guard let prog = TingReaderProgressPolicy.progress(for: ch), !prog.isFinished else { continue }
            let stamp = prog.updatedAt.timeIntervalSinceReferenceDate
            if stamp > latestTime {
                latestTime = stamp
                latestIndex = idx
            }
        }
        let resumeSongID = latestIndex.map { TingReaderCatalogBook.songID(sourceID: sourceID, chapterID: all[$0].id) }
        var page = book.makeChapterPage(
            chaptersSlice: slice,
            offset: offset,
            limit: limit,
            totalCount: total,
            totalDuration: totalDuration,
            sourceID: sourceID,
            resumeSongID: resumeSongID,
            resumeChapterIndex: latestIndex
        )
        // 把其余页中带进度的章节一并附在 progressRecords 里，方便打开书页时精准显示各章进度与整书完成度。
        if total > slice.count {
            var allProgress: [ServerBookChapterPage.ProgressRecord] = []
            for (index, ch) in all.enumerated() {
                guard let prog = TingReaderProgressPolicy.progress(for: ch) else { continue }
                allProgress.append(
                    ServerBookChapterPage.ProgressRecord(
                        songID: TingReaderCatalogBook.songID(sourceID: sourceID, chapterID: ch.id),
                        position: prog.position,
                        duration: prog.duration,
                        isFinished: prog.isFinished,
                        updatedAt: prog.updatedAt,
                        chapterIndex: index
                    )
                )
            }
            page = ServerBookChapterPage(
                offset: page.offset,
                limit: page.limit,
                totalCount: page.totalCount,
                totalDuration: page.totalDuration,
                songs: page.songs,
                embeddedChapters: page.embeddedChapters,
                progressRecords: allProgress,
                resumeSongID: page.resumeSongID,
                resumeChapterIndex: page.resumeChapterIndex
            )
        }
        return TingReaderChapterPageFetchResult(
            page: page,
            unpagedAllChapters: retainsCache ? all : nil
        )
    }
}

public enum TingReaderCatalogWalk {
    public static let chapterFetchConcurrency = 4

    public static func forEachBook(
        _ books: [TingReaderBook],
        client: TingReaderServiceClient,
        concurrency: Int = chapterFetchConcurrency,
        isolation: isolated (any Actor)? = #isolation,
        body: (TingReaderCatalogBook) async throws -> Void
    ) async throws {
        guard !books.isEmpty else { return }
        let fetch: @Sendable (TingReaderBook) async throws -> TingReaderCatalogBook? = { book in
            do {
                let chapters = try await ScanRequestRetryPolicy.asking {
                    try await client.chapters(bookID: book.id, libraryType: book.libraryType)
                }
                return TingReaderCatalogBook(book: book, chapters: chapters)
            } catch TingReaderServiceError.badServerResponse(let status)
                where TingReaderServiceClient.isInaccessibleBookStatus(status) {
                return nil
            }
        }
        try await withThrowingTaskGroup(of: TingReaderCatalogBook?.self) { group in
            var pending = books[...]
            for book in pending.prefix(max(1, concurrency)) {
                group.addTask { try await fetch(book) }
            }
            pending = pending.dropFirst(max(1, concurrency))
            while let result = try await group.next() {
                try Task.checkCancellation()
                if let result { try await body(result) }
                if let book = pending.popFirst() {
                    group.addTask { try await fetch(book) }
                }
            }
        }
    }
}

extension ServerBookChapterPage {
    /// 分页接口只给当页进度。最近记录即使全是已听完的章节，也要计入整本书。
    public func mergingTingReaderProgress(
        _ recent: [TingReaderListeningProgress], bookID: String, sourceID: String
    ) -> Self {
        var records = Dictionary(progressRecords.map { ($0.songID, $0) }, uniquingKeysWith: { a, b in
            a.updatedAt > b.updatedAt ? a : b
        })
        for entry in recent where entry.bookID == bookID {
            let id = TingReaderCatalogBook.songID(sourceID: sourceID, chapterID: entry.chapterID)
            let progress = entry.progress
            if let existing = records[id],
               existing.updatedAt.timeIntervalSinceReferenceDate >= progress.updatedAt.timeIntervalSinceReferenceDate {
                continue
            }
            records[id] = ProgressRecord(
                songID: id, position: progress.position, duration: progress.duration,
                isFinished: progress.isFinished, updatedAt: progress.updatedAt, chapterIndex: records[id]?.chapterIndex
            )
        }
        let resume = records.values.lazy.filter { !$0.isFinished && $0.position > 0 }
            .max { $0.updatedAt < $1.updatedAt }
        let index = resume.flatMap { record in songs.firstIndex { $0.id == record.songID } }
        return Self(
            offset: offset, limit: limit, totalCount: totalCount, totalDuration: totalDuration,
            songs: songs, embeddedChapters: embeddedChapters, progressRecords: Array(records.values),
            resumeSongID: resume?.songID, resumeChapterIndex: index.map { offset + $0 }
        )
    }
}
