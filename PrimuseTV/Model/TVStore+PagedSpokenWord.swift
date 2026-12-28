#if os(tvOS)
import Foundation
import Observation
import PrimuseKit
import SwiftUI

actor TVServerPagedBookCache {
    static let shared = TVServerPagedBookCache()

    private var absRecent = AudiobookshelfRecentItems()
    private var trChapters: [String: (fetchedAt: Date, chapters: [TingReaderChapter])] = [:]
    private var trBooks: [String: TingReaderBook] = [:]
    private static let trLifetime: TimeInterval = 300
    private static let maxTRBooks = 512
    private static let maxTRChapterBooks = 12

    func fetchPage(
        reference: ServerPagedBookReference,
        routedSource: MusicSource,
        credential: SourceCredential?,
        offset: Int,
        limit: Int
    ) async throws -> ServerBookChapterPage {
        switch reference.provider {
        case .audiobookshelf:
            let client = AudiobookshelfServiceClient(source: routedSource, credential: credential)
            let cacheKey = "\(routedSource.id):\(reference.itemID)"
            let item: AudiobookshelfCatalogItem
            if let hit = absRecent.item(for: cacheKey) {
                item = hit
            } else {
                guard let fetched = try await client.item(id: reference.itemID) else {
                    throw TVScanError.connectFailed
                }
                absRecent.insert(fetched)
                item = fetched
            }
            let progress = (try? await client.mediaProgress().filter { $0.libraryItemID == item.id }) ?? []
            let rawPage = item.chapterPage(
                sourceID: reference.sourceID,
                libraryID: item.libraryID,
                offset: offset,
                limit: limit,
                progressRecords: progress
            )
            return Self.canonicalizePageForTV(rawPage)

        case .tingReader:
            let client = TingReaderServiceClient(source: routedSource, credential: credential)
            let bookKey = "\(routedSource.id):\(reference.itemID)"
            let book: TingReaderBook
            if let known = trBooks[bookKey] {
                book = known
            } else if let fetched = try await client.book(id: reference.itemID) {
                if trBooks.count >= Self.maxTRBooks { trBooks.removeAll(keepingCapacity: true) }
                trBooks[bookKey] = fetched
                book = fetched
            } else {
                throw TVScanError.connectFailed
            }
            let now = Date()
            trChapters = trChapters.filter { now.timeIntervalSince($0.value.fetchedAt) < Self.trLifetime }
            let cachedUnpaged = trChapters[bookKey]?.chapters
            let fetched = try await client.fetchChapterPage(
                book: book,
                sourceID: reference.sourceID,
                offset: offset,
                limit: limit,
                cachedUnpagedChapters: cachedUnpaged
            )
            if let all = fetched.unpagedAllChapters {
                if trChapters.count >= Self.maxTRChapterBooks,
                   let oldest = trChapters.min(by: {
                       $0.value.fetchedAt.timeIntervalSinceReferenceDate < $1.value.fetchedAt.timeIntervalSinceReferenceDate
                   })?.key {
                    trChapters.removeValue(forKey: oldest)
                }
                trChapters[bookKey] = (now, all)
            }
            var page = fetched.page
            if page.resumeSongID == nil,
               let recent = try? await client.recentProgress() {
                let latest = recent
                    .filter { $0.bookID == book.id && !$0.progress.isFinished }
                    .max {
                        $0.progress.updatedAt.timeIntervalSinceReferenceDate
                            < $1.progress.updatedAt.timeIntervalSinceReferenceDate
                    }
                if let latest {
                    let resumeID = TingReaderCatalogBook.songID(sourceID: reference.sourceID, chapterID: latest.chapterID)
                    page = ServerBookChapterPage(
                        offset: page.offset,
                        limit: page.limit,
                        totalCount: page.totalCount,
                        totalDuration: page.totalDuration,
                        songs: page.songs,
                        embeddedChapters: page.embeddedChapters,
                        progressRecords: page.progressRecords,
                        resumeSongID: resumeID,
                        resumeChapterIndex: page.resumeChapterIndex
                    )
                }
            }
            return Self.canonicalizePageForTV(page)
        }
    }

    private static func canonicalizePageForTV(_ page: ServerBookChapterPage) -> ServerBookChapterPage {
        let songs = page.songs.map { original -> Song in
            var copy = original
            copy.id = TVScanPipelinePolicy.canonicalSongID(original.id)
            return copy
        }
        let progress = page.progressRecords.map { rec in
            ServerBookChapterPage.ProgressRecord(
                songID: TVScanPipelinePolicy.canonicalSongID(rec.songID),
                position: rec.position,
                duration: rec.duration,
                isFinished: rec.isFinished,
                updatedAt: rec.updatedAt
            )
        }
        return ServerBookChapterPage(
            offset: page.offset,
            limit: page.limit,
            totalCount: page.totalCount,
            totalDuration: page.totalDuration,
            songs: songs,
            embeddedChapters: page.embeddedChapters,
            progressRecords: progress,
            resumeSongID: page.resumeSongID.map(TVScanPipelinePolicy.canonicalSongID),
            resumeChapterIndex: page.resumeChapterIndex
        )
    }
}

@MainActor
final class TVPagedSpokenWordPlaybackTracker {
    struct Session {
        var reference: ServerPagedBookReference
        var windowStartOffset: Int
        var nextOffset: Int?
        var totalCount: Int
        var totalDuration: TimeInterval
        var isFetchingNextPage = false
    }

    static let shared = TVPagedSpokenWordPlaybackTracker()
    var activeSession: Session?
    private var fetchTask: Task<Void, Never>?

    private init() {}

    func install(
        reference: ServerPagedBookReference,
        windowStartOffset: Int,
        nextOffset: Int?,
        totalCount: Int,
        totalDuration: TimeInterval
    ) {
        fetchTask?.cancel()
        fetchTask = nil
        activeSession = Session(
            reference: reference,
            windowStartOffset: max(0, windowStartOffset),
            nextOffset: nextOffset,
            totalCount: max(0, totalCount),
            totalDuration: max(0, totalDuration)
        )
    }

    func clear() {
        fetchTask?.cancel()
        fetchTask = nil
        activeSession = nil
    }

    func scheduleFetch(_ work: @escaping @MainActor () async -> Void) {
        guard activeSession?.isFetchingNextPage == false else { return }
        activeSession?.isFetchingNextPage = true
        fetchTask = Task { @MainActor in await work() }
    }

    func recordFetchedPage(forBookKey bookKey: String, nextOffset: Int?, totalCount: Int) {
        guard activeSession?.reference.serverBookKey == bookKey else { return }
        let previousTotal = activeSession?.totalCount ?? 0
        activeSession?.nextOffset = nextOffset
        activeSession?.totalCount = max(previousTotal, totalCount)
    }
}

extension TVStore {
    func fetchPagedSpokenWordBookPage(
        reference: ServerPagedBookReference,
        offset: Int,
        limit: Int = ServerBookChapterPage.defaultPageSize
    ) async throws -> ServerBookChapterPage {
        guard let source = sourcesStore.sources.first(where: { $0.id == reference.sourceID }),
              source.isEnabled, !source.isDeleted else {
            throw TVScanError.connectFailed
        }
        let credential = TVCredentialStore.credential(for: source, bundle: credentialBundle)
        let page = try await scanner.withRoutedSource(source) { routedSource in
            try await TVServerPagedBookCache.shared.fetchPage(
                reference: reference,
                routedSource: routedSource,
                credential: credential,
                offset: offset,
                limit: limit
            )
        }
        if !page.progressRecords.isEmpty {
            let entries: [SpokenWordStore.ServerProgress] = page.progressRecords.map {
                ($0.songID, $0.position, $0.duration, $0.isFinished, $0.updatedAt)
            }
            let adopted = SpokenWordStore.shared.adoptServerProgress(
                entries[...],
                audiobookshelf: reference.provider == .audiobookshelf
            )
            if adopted > 0 { SpokenWordStore.shared.persistLocally(waitForWrite: false) }
        }
        return page
    }

    func playPagedSpokenWordWindow(
        reference: ServerPagedBookReference,
        songs: [Song],
        windowStartOffset: Int,
        nextOffset: Int?,
        totalCount: Int,
        totalDuration: TimeInterval,
        startingAt itemID: String?,
        resume: Bool
    ) -> Bool {
        guard !songs.isEmpty else { return false }
        var merged = transientServerSongs
        // 保留合理有界大小，防止无限累积历史临时曲目。
        if merged.count > 2_000 { merged.removeAll(keepingCapacity: true) }
        for song in songs { merged[song.id] = song }
        transientServerSongs = merged
        TVPagedSpokenWordPlaybackTracker.shared.install(
            reference: reference,
            windowStartOffset: windowStartOffset,
            nextOffset: nextOffset,
            totalCount: totalCount,
            totalDuration: totalDuration
        )
        let ids = songs.map(\.id)
        return playSpokenWordBook(songIDs: ids, startingAt: itemID, resume: resume)
    }

    func resolveAndPlayPagedSpokenWordFromShelf(
        reference: ServerPagedBookReference,
        resume: Bool = true
    ) async -> Bool {
        do {
            var page = try await fetchPagedSpokenWordBookPage(
                reference: reference,
                offset: 0,
                limit: ServerBookChapterPage.defaultPageSize
            )
            if let wanted = page.resumeSongID,
               !page.songs.contains(where: { $0.id == wanted }),
               let resumeIdx = page.resumeChapterIndex {
                let targetOffset = ServerBookChapterPage.pageOffset(containingIndex: resumeIdx)
                if targetOffset != page.offset {
                    page = try await fetchPagedSpokenWordBookPage(
                        reference: reference,
                        offset: targetOffset,
                        limit: ServerBookChapterPage.defaultPageSize
                    )
                }
            }
            let startID = page.resumeSongID.flatMap { id in page.songs.contains(where: { $0.id == id }) ? id : nil }
                ?? page.songs.first?.id
            return playPagedSpokenWordWindow(
                reference: reference,
                songs: page.songs,
                windowStartOffset: page.offset,
                nextOffset: page.nextOffset,
                totalCount: page.totalCount,
                totalDuration: page.totalDuration,
                startingAt: startID,
                resume: resume
            )
        } catch {
            if !(error is CancellationError) {
                plog("⚠️ TV paged spoken-word start failed: \(error.localizedDescription)")
            }
            return false
        }
    }

    func noteTVPagedSpokenWordAdvance(songID: String) {
        let tracker = TVPagedSpokenWordPlaybackTracker.shared
        guard let rawSong = transientServerSongs[songID],
              let reference = ServerPagedBookReference.fromAnyPath(sourceID: rawSong.sourceID, filePath: rawSong.filePath) else {
            if library.song(id: songID) != nil { tracker.clear() }
            return
        }
        // 更新目录代表行的汇总收听时间，让电视端「在听」同步置顶。
        if !reference.isPodcast {
            let bookEntryID = TVScanPipelinePolicy.canonicalSongID(reference.catalogEntrySongID)
            let chapterIndex = max(0, (rawSong.trackNumber ?? 1) - 1)
            let total = max(1, tracker.activeSession?.totalCount ?? (chapterIndex + 1))
            let totalDur = max(60, tracker.activeSession?.totalDuration ?? Double(total) * max(60, rawSong.duration))
            let approxPos = max(1, min(totalDur - 1, totalDur * (Double(chapterIndex) / Double(total))))
            _ = SpokenWordStore.shared.adoptServerProgress(
                songID: bookEntryID,
                position: approxPos,
                duration: totalDur,
                isFinished: false,
                updatedAt: Date(),
                audiobookshelf: reference.provider == .audiobookshelf
            )
        }
        guard let session = tracker.activeSession,
              session.reference.serverBookKey == reference.serverBookKey,
              let nextOffset = session.nextOffset,
              !session.isFetchingNextPage else {
            return
        }
        guard let currentPos = queue.firstIndex(of: songID),
              queue.count - 1 - currentPos <= 3 else {
            return
        }
        tracker.scheduleFetch { [weak self] in
            defer {
                if TVPagedSpokenWordPlaybackTracker.shared.activeSession?.reference.serverBookKey == reference.serverBookKey {
                    TVPagedSpokenWordPlaybackTracker.shared.activeSession?.isFetchingNextPage = false
                }
            }
            guard let self else { return }
            do {
                let page = try await self.fetchPagedSpokenWordBookPage(
                    reference: reference,
                    offset: nextOffset,
                    limit: ServerBookChapterPage.defaultPageSize
                )
                guard !Task.isCancelled,
                      TVPagedSpokenWordPlaybackTracker.shared.activeSession?.reference.serverBookKey == reference.serverBookKey else {
                    return
                }
                let existing = Set(self.queue)
                let additions = page.songs.filter { !existing.contains($0.id) }
                for song in additions { self.transientServerSongs[song.id] = song }
                TVPagedSpokenWordPlaybackTracker.shared.recordFetchedPage(
                    forBookKey: reference.serverBookKey,
                    nextOffset: page.nextOffset,
                    totalCount: page.totalCount
                )
                if !additions.isEmpty {
                    self.queue.append(contentsOf: additions.map(\.id))
                    self.spokenWordBookCache = SpokenWordCurrentBookCache()
                }
            } catch {
                if !(error is CancellationError) {
                    plog("⚠️ TV next spoken-word chapter page failed: \(error.localizedDescription)")
                }
            }
        }
    }

    func transientPagedSpokenWordBook(id: String, containing itemID: String?) -> SpokenWordCurrentBookCache.Grouped? {
        let candidates = queue.compactMap { transientServerSongs[$0] }
        guard !candidates.isEmpty else { return nil }
        let store = SpokenWordStore.shared
        let items = candidates.map { song -> SpokenWordBookItem in
            let stored = store.position(forSongID: song.id)
            return SpokenWordBookItem(
                song: song,
                knownDuration: stored?.duration,
                position: stored?.position,
                positionUpdatedAt: stored?.updatedAt,
                finishedAt: store.finishedDate(forSongID: song.id)
            )
        }
        let grouped = SpokenWordBookGrouping.books(from: items)
        guard let matched = grouped.first(where: { book in
            book.id == id || (itemID != nil && book.items.contains(where: { $0.id == itemID }))
        }) else {
            return nil
        }
        return .init(
            book: matched,
            untimedItemIDs: Set(candidates.lazy.filter { !($0.duration > 0) }.map(\.id))
        )
    }
}

@MainActor
@Observable
final class TVPagedSpokenWordDetailModel {
    private(set) var activeReference: ServerPagedBookReference?
    private(set) var windowStartOffset: Int = 0
    private(set) var nextOffset: Int?
    private(set) var totalCount: Int = 0
    private(set) var totalDuration: TimeInterval = 0
    // crash-pattern: allow library-array-property bounded paged chapters for the single opened TV audiobook
    private(set) var loadedSongs: [Song] = []
    private(set) var resumeSongID: String?
    private(set) var isLoadingInitial = false
    private(set) var isLoadingMore = false
    private(set) var errorMessage: String?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var moreTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt = 0

    init() {}
}

extension TVPagedSpokenWordDetailModel {
    static let pageSize = ServerBookChapterPage.defaultPageSize

    var pageRanges: [ServerBookChapterPage.PageRange] {
        ServerBookChapterPage.pageRanges(totalCount: totalCount, pageSize: Self.pageSize)
    }

    func prepareIfNeeded(for reference: ServerPagedBookReference, store: TVStore) {
        if activeReference == reference, (!loadedSongs.isEmpty || isLoadingInitial) { return }
        activeReference = reference
        loadPage(offset: 0, store: store)
    }

    func selectRange(_ range: ServerBookChapterPage.PageRange, store: TVStore) {
        guard activeReference != nil else { return }
        if windowStartOffset == range.offset, !loadedSongs.isEmpty, !isLoadingInitial { return }
        loadPage(offset: range.offset, store: store)
    }

    func retry(store: TVStore) {
        guard activeReference != nil else { return }
        loadPage(offset: windowStartOffset, store: store)
    }

    func loadNextPageIfNeeded(focusedIndex: Int, store: TVStore) {
        guard !isLoadingInitial, !isLoadingMore,
              let reference = activeReference,
              let targetNext = nextOffset,
              loadedSongs.count < 600,
              focusedIndex >= max(0, loadedSongs.count - 12) else {
            return
        }
        isLoadingMore = true
        let gen = generation
        moreTask = Task { @MainActor [weak self] in
            defer { if let self, self.generation == gen { self.isLoadingMore = false } }
            guard let self else { return }
            do {
                let page = try await store.fetchPagedSpokenWordBookPage(
                    reference: reference,
                    offset: targetNext,
                    limit: Self.pageSize
                )
                guard !Task.isCancelled, self.generation == gen else { return }
                var seen = Set(self.loadedSongs.lazy.map(\.id))
                self.loadedSongs.append(contentsOf: page.songs.filter { seen.insert($0.id).inserted })
                self.nextOffset = page.nextOffset
                self.totalCount = max(self.totalCount, page.totalCount)
                if page.totalDuration > 0 { self.totalDuration = page.totalDuration }
                if let resume = page.resumeSongID { self.resumeSongID = resume }
            } catch {
                if !(error is CancellationError) {
                    plog("⚠️ TV spoken-word detail next page failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func loadPage(offset: Int, store: TVStore) {
        guard let reference = activeReference else { return }
        loadTask?.cancel()
        moreTask?.cancel()
        isLoadingMore = false
        isLoadingInitial = true
        errorMessage = nil
        windowStartOffset = max(0, offset)
        loadedSongs = []
        nextOffset = nil
        generation &+= 1
        let gen = generation
        loadTask = Task { @MainActor [weak self] in
            defer { if let self, self.generation == gen { self.isLoadingInitial = false } }
            guard let self else { return }
            do {
                let page = try await store.fetchPagedSpokenWordBookPage(
                    reference: reference,
                    offset: offset,
                    limit: Self.pageSize
                )
                guard !Task.isCancelled, self.generation == gen else { return }
                self.windowStartOffset = page.offset
                self.loadedSongs = page.songs
                self.nextOffset = page.nextOffset
                self.totalCount = page.totalCount
                self.totalDuration = page.totalDuration
                self.resumeSongID = page.resumeSongID
            } catch {
                guard !Task.isCancelled, self.generation == gen else { return }
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func projectedBook(fallback: SpokenWordBook, storeRevision: Int) -> SpokenWordBook {
        _ = storeRevision
        guard !loadedSongs.isEmpty else { return fallback }
        let spoken = SpokenWordStore.shared
        let items = loadedSongs.map { song -> SpokenWordBookItem in
            let stored = spoken.position(forSongID: song.id)
            return SpokenWordBookItem(
                song: song,
                knownDuration: stored?.duration,
                position: stored?.position,
                positionUpdatedAt: stored?.updatedAt,
                finishedAt: spoken.finishedDate(forSongID: song.id)
            )
        }
        return SpokenWordBookGrouping.books(from: items).first ?? fallback
    }
}
#endif
