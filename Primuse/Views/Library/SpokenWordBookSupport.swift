import Foundation
import PrimuseKit

// 有声书起播、清缓存、章节位置与摘要这几个共用的小方法,从 SpokenWordLibraryView.swift 挪出来单放。

enum SpokenWordBookSupport {
    @MainActor @discardableResult
    static func removeAllCaches(
        _ book: SpokenWordBook,
        songs: [Song],
        sourceManager: SourceManager,
        coordinator: AlwaysDownloadCoordinator
    ) -> Task<Void, Never> {
        coordinator.setEnabled(false, forBook: book.id, title: title(of: book), songIDs: songs.map(\.id))
        // 章节尚未下载完整时也可能已有分段缓存，不能只清理 downloadedSongs。
        return sourceManager.removeOfflineDownloads(songs)
    }

    /// 这次运行里读到过的旁路书目(打开书页时读的);没读过、没有都是 nil。
    @MainActor
    static func knownMetadata(bookID: String) -> SpokenWordBookMetadata? {
        SpokenWordBookIntroLoader.rememberedMetadata(bookID: bookID) ?? nil
    }

    /// 界面上写的书名与作者行。书架、首页、CarPlay 和正在播放都用它,同一本书到哪儿都是同一个名字。
    @MainActor
    static func names(of book: SpokenWordBook) -> SpokenWordBookNames {
        SpokenWordNaming.book(book, metadata: knownMetadata(bookID: book.id))
    }

    /// 只要书名时用它。
    @MainActor
    static func title(of book: SpokenWordBook) -> String {
        SpokenWordNaming.title(of: book, metadata: knownMetadata(bookID: book.id))
    }

    /// 书页上每一章的名字,和 `book.items` 一一对应。正在放这本书时,服务器的章节名、文件自带的章节名也算进来,
    /// 和播放页的目录、锁屏写的是同一个。
    @MainActor
    static func chapterNames(
        in book: SpokenWordBook,
        metadata: SpokenWordBookMetadata?,
        player: AudioPlayerService,
        library: MusicLibrary
    ) -> [SpokenWordChapterName] {
        // 改了章节名时书页跟着重画。
        _ = library.generatedChaptersRevision
        let playing = playingFile(in: book, player: player)
        return SpokenWordNaming.chapters(
            of: book,
            names: SpokenWordNaming.book(book, metadata: metadata),
            playing: playing,
            server: playing == nil ? nil : player.serverSpokenWordChapters,
            saved: { library.generatedChapters(for: $0) }
        )
    }

    /// 正在放的就是这本书时,正在放的那个文件。
    @MainActor
    private static func playingFile(in book: SpokenWordBook, player: AudioPlayerService) -> SpokenWordPlayingFile? {
        guard player.currentItemIsAudiobook, let file = player.spokenWordPlayingFile,
              book.items.contains(where: { $0.id == file.itemID }) else { return nil }
        return file
    }

    /// 书里某一章的名字,给旁边没有序号列的地方用(首页的「继续」、搜索结果)。
    /// - Parameter player: 放的就是这本书时,服务器的章节名也算进来,和锁屏写同一个。
    @MainActor
    static func chapterTitle(
        of item: SpokenWordBookItem,
        in book: SpokenWordBook,
        library: MusicLibrary?,
        player: AudioPlayerService? = nil
    ) -> String {
        guard let place = book.items.firstIndex(where: { $0.id == item.id }) else { return item.title }
        let playing = player.flatMap { playingFile(in: book, player: $0) }
        return SpokenWordChapterNamer(
            names(of: book), items: book.items, playing: playing,
            server: playing == nil ? nil : player?.serverSpokenWordChapters
        ).name(of: item, number: book.chapterNumber(at: place), saved: library?.generatedChapters(for: item.id)).line
    }

    /// 收听记录里的一条有声书怎么写,和锁屏、目录同一套规矩;记录里存的原文不改。不是有声书时为 nil。
    ///
    /// 手边没有整本书:标题只是书名时看文件名,也说不出是哪一章的就写书名,不猜是第几章。
    @MainActor
    static func recordedNames(
        _ entry: PlayHistoryStore.Entry, song: Song?, library: MusicLibrary?
    ) -> SpokenWordPlayingNames? {
        guard entry.content?.kind == .spokenWord else { return nil }
        let sourceID = song?.sourceID ?? entry.content?.sourceID ?? entry.sourceID
        // 曲库型服务器的路径只是条目 id。
        let readsPath = !SpokenWordBookSourcePaths.catalogSourceIDs.contains(sourceID)
        let path = readsPath ? song?.filePath ?? entry.content?.filePath : nil
        return SpokenWordNaming.recorded(
            title: entry.songTitle,
            bookTitle: entry.albumTitle,
            author: song?.albumArtistName ?? entry.artistName,
            narrator: entry.artistName,
            trackNumber: song?.trackNumber,
            fileName: path.map { SpokenWordBookSourcePaths.groupingPath(sourceID: sourceID, filePath: $0) },
            duration: song?.duration ?? entry.content?.duration ?? 0,
            saved: song.flatMap { library?.generatedChapters(for: $0.id) }
        )
    }

    @MainActor
    static func item(for song: Song, store: SpokenWordStore) -> SpokenWordBookItem {
        let stored = store.position(forSongID: song.id)
        return SpokenWordBookItem(
            song: song,
            knownDuration: stored?.duration,
            position: stored?.position,
            positionUpdatedAt: stored?.updatedAt,
            finishedAt: store.finishedDate(forSongID: song.id)
        )
    }

    /// Plays the book as the queue, so finishing one chapter continues into
    /// the next one rather than into unrelated music. Starts from `itemID`,
    /// or from where the listener left off. When `position` is supplied (for
    /// example tapping an embedded chapter or bookmark inside a single-file
    /// M4B), opens directly at that offset.
    @MainActor
    static func play(
        _ book: SpokenWordBook,
        songs: [Song],
        from itemID: String?,
        at position: TimeInterval? = nil,
        player: AudioPlayerService
    ) {
        let page = book.pagedProgress
        let targetID = itemID ?? book.resumeItemID
        let needsAnotherPage = page?.needsPlaybackPage(targetID: targetID, songs: songs) == true
        if let pagedRef = ServerPagedBookReference.catalogOnlyReference(for: book)
            ?? (needsAnotherPage ? ServerPagedBookReference.fromBookID(book.id) : nil) {
            Task { @MainActor in
                guard let resolved = await SpokenWordCatalogShelf.resolvePagedServerBookSongs(
                    reference: pagedRef,
                    requestedItemID: page == nil ? itemID : targetID,
                    requestedIndex: page.map { $0.resumeIndex ?? 0 }
                ), !resolved.songs.isEmpty else { return }
                let startID = [targetID, resolved.book.resumeItemID].compactMap { $0 }.first { id in
                    resolved.songs.contains { $0.id == id }
                } ?? resolved.songs.first?.id
                play(resolved.book, songs: resolved.songs, from: startID, at: position, player: player)
            }
            return
        }
        if songs.isEmpty, let library = player.library {
            Task { @MainActor in
                guard let resolved = await SpokenWordCatalogShelf.resolveBookSongs(id: book.id, in: library),
                      !resolved.songs.isEmpty else { return }
                play(resolved.book, songs: resolved.songs, from: itemID, at: position, player: player)
            }
            return
        }
        guard let index = prepareStart(of: book, songs: songs, from: itemID) else { return }
        let target = songs[index]
        if let position, player.currentSong?.id == target.id {
            player.seekToTappedLine(at: max(0, position))
            return
        }
        if let position {
            player.pendingSpokenWordSeekOverride = (target.id, max(0, position))
        }
        if let page, let reference = ServerPagedBookReference.fromBookID(book.id) {
            let end = page.offset + songs.count
            player.installPagedSpokenWordSession(
                reference: reference, windowStartOffset: page.offset,
                nextOffset: end < page.totalCount ? end : nil,
                totalCount: page.totalCount, totalDuration: page.totalDuration
            )
        }
        Task { await player.play(queue: songs, startingAt: index, startsAtChosenSong: itemID != nil || position != nil || SongloftAudiobookIndex.bookID(target) == nil) }
    }

    /// The queue index playing `book` starts at: `itemID`, or where the
    /// listener left off. A finished item heard again stays finished and
    /// resumes from where its replay stopped, or from the top. CarPlay
    /// shares this and plays through its own path.
    @MainActor
    static func prepareStart(of book: SpokenWordBook, songs: [Song], from itemID: String?) -> Int? {
        guard !songs.isEmpty else { return nil }
        let startID = SpokenWordCarPlayShelfPolicy.startItemID(for: book, requested: itemID) ?? songs[0].id
        return songs.firstIndex { $0.id == startID } ?? 0
    }

    /// The "now listening" book: the in-progress one heard most recently.
    static func nowListening(in books: [SpokenWordBook]) -> SpokenWordBook? {
        books.filter(\.isInProgress)
            .max { ($0.lastListenedAt ?? .distantPast) < ($1.lastListenedAt ?? .distantPast) }
    }

    /// "Chapter 3 of 12" for the item playing (when the book is playing) or
    /// the one Continue starts from; nil for a single-item book or when every
    /// item is finished.
    @MainActor
    static func chapterPosition(
        _ book: SpokenWordBook, playingItemID: String? = nil, defaults: UserDefaults = .standard
    ) -> String? {
        if let total = book.catalogChapterCount, total > 1 {
            guard book.canContinue || playingItemID != nil else { return nil }
            guard let anchor = ServerPagedBookResumeStore.anchor(forBookKey: book.id, defaults: defaults),
                  playingItemID == nil || playingItemID == anchor.chapterSongID,
                  let index = anchor.chapterIndex, (0..<total).contains(index) else { return chapterSummary(book) }
            return String(format: String(localized: "spoken_word_chapter_position_format"), index + 1, total)
        }
        guard book.chapterCount > 1,
              let itemID = SpokenWordNowListeningPolicy.chapterItemID(of: book, playingItemID: playingItemID),
              let index = book.items.firstIndex(where: { $0.id == itemID }) else { return nil }
        return String(
            format: String(localized: "spoken_word_chapter_position_format"),
            book.chapterNumber(at: index),
            book.chapterCount
        )
    }

    @MainActor
    static func subtitle(_ book: SpokenWordBook, authorOverride: String? = nil) -> String {
        var parts: [String] = []
        if let author = authorOverride ?? names(of: book).author { parts.append(author) }
        if let chapters = chapterSummary(book) { parts.append(chapters) }
        return parts.joined(separator: " · ")
    }

    private static func chapterSummary(_ book: SpokenWordBook) -> String? {
        // 目录代表行的完成标记属于整本书，不能拿它推算已听完的章节数。
        if let total = book.catalogChapterCount, total > 1 {
            return String(format: String(localized: "spoken_word_chapter_count %lld"), total)
        }
        guard book.chapterCount > 1 else { return nil }
        return String(format: String(localized: "spoken_word_book_progress_format"),
                      book.finishedCount, book.chapterCount)
    }

    /// The header line under the author: chapter progress and total length.
    static func summary(_ book: SpokenWordBook) -> String {
        var parts: [String] = []
        if let chapters = chapterSummary(book) { parts.append(chapters) }
        if book.totalDuration > 0 {
            parts.append(ChapterTimeFormatter.string(from: book.totalDuration))
        }
        return parts.joined(separator: " · ")
    }
}
