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
        coordinator.setEnabled(false, forBook: book.id, title: book.title, songIDs: songs.map(\.id))
        // 章节尚未下载完整时也可能已有分段缓存，不能只清理 downloadedSongs。
        return sourceManager.removeOfflineDownloads(songs)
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
    static func chapterPosition(_ book: SpokenWordBook, playingItemID: String? = nil) -> String? {
        guard book.chapterCount > 1,
              let itemID = SpokenWordNowListeningPolicy.chapterItemID(of: book, playingItemID: playingItemID),
              let index = book.items.firstIndex(where: { $0.id == itemID }) else { return nil }
        return String(
            format: String(localized: "spoken_word_chapter_position_format"),
            index + 1,
            book.chapterCount
        )
    }

    static func subtitle(_ book: SpokenWordBook, authorOverride: String? = nil) -> String {
        var parts: [String] = []
        if let author = authorOverride ?? book.author { parts.append(author) }
        if book.chapterCount > 1 {
            parts.append(String(
                format: String(localized: "spoken_word_book_progress_format"),
                book.finishedCount,
                book.chapterCount
            ))
        }
        return parts.joined(separator: " · ")
    }

    /// The header line under the author: chapter progress and total length.
    static func summary(_ book: SpokenWordBook) -> String {
        var parts: [String] = []
        if book.chapterCount > 1 {
            parts.append(String(
                format: String(localized: "spoken_word_book_progress_format"),
                book.finishedCount,
                book.chapterCount
            ))
        }
        if book.totalDuration > 0 {
            parts.append(ChapterTimeFormatter.string(from: book.totalDuration))
        }
        return parts.joined(separator: " · ")
    }
}
