import Foundation
import PrimuseKit

@MainActor
final class PagedSpokenWordPlaybackTracker {
    struct Session {
        var reference: ServerPagedBookReference
        var windowStartOffset: Int
        var nextOffset: Int?
        var totalCount: Int
        var totalDuration: TimeInterval
        var isFetchingNextPage: Bool = false
    }

    static let shared = PagedSpokenWordPlaybackTracker()
    var activeSession: Session?
    private var fetchTask: Task<Void, Never>?

    private init() {}

    func project(_ window: SpokenWordBook) -> SpokenWordBook {
        guard let session = activeSession, session.reference.serverBookKey == window.id else { return window }
        return PagedSpokenWordProgress.forBook(session.reference).project(
            window, offset: session.windowStartOffset, totalCount: session.totalCount, totalDuration: session.totalDuration
        )
    }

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

    func clearIfUnrelated(to song: Song?) {
        guard let song else {
            fetchTask?.cancel()
            fetchTask = nil
            activeSession = nil
            return
        }
        guard let activeSession else { return }
        let ref = ServerPagedBookReference.fromAnyPath(sourceID: song.sourceID, filePath: song.filePath)
        if ref?.serverBookKey != activeSession.reference.serverBookKey {
            fetchTask?.cancel()
            fetchTask = nil
            self.activeSession = nil
        }
    }

    @discardableResult
    func scheduleFetch(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard activeSession?.isFetchingNextPage == false else { return nil }
        activeSession?.isFetchingNextPage = true
        let task = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            await work()
            // 同一本书跳到另一页也会重建会话，旧任务不能解除新请求的互斥。
            guard !Task.isCancelled else { return }
            self?.activeSession?.isFetchingNextPage = false
            self?.fetchTask = nil
        }
        fetchTask = task
        return task
    }

    func recordFetchedPage(forBookKey bookKey: String, nextOffset: Int?, totalCount: Int) {
        guard activeSession?.reference.serverBookKey == bookKey else { return }
        let previousTotal = activeSession?.totalCount ?? 0
        activeSession?.nextOffset = nextOffset
        activeSession?.totalCount = max(previousTotal, totalCount)
    }
}

extension AudioPlayerService {
    private static let pagedPrefetchRemainingThreshold = 3

    func installPagedSpokenWordSession(
        reference: ServerPagedBookReference,
        windowStartOffset: Int,
        nextOffset: Int?,
        totalCount: Int,
        totalDuration: TimeInterval = 0
    ) {
        PagedSpokenWordPlaybackTracker.shared.install(
            reference: reference,
            windowStartOffset: windowStartOffset,
            nextOffset: nextOffset,
            totalCount: totalCount,
            totalDuration: totalDuration
        )
        spokenWordBookCache = SpokenWordCurrentBookCache()
    }

    /// 切到远程按需分页加载的章节时：记录续播章锚点、更新本地书籍代表行进度，并在接近页尾时自动拉取下一页追加到队列。
    func notePagedSpokenWordTrackChange(to song: Song?) {
        let tracker = PagedSpokenWordPlaybackTracker.shared
        tracker.clearIfUnrelated(to: song)
        guard let song,
              let reference = ServerPagedBookReference.fromAnyPath(sourceID: song.sourceID, filePath: song.filePath),
              ServerPagedBookReference.fromCatalogEntry(sourceID: song.sourceID, filePath: song.filePath) == nil else {
            return
        }
        let chapterIndex = tracker.activeSession.flatMap { session in
            queueEntries.firstIndex { $0.song.id == song.id }.map { session.windowStartOffset + $0 }
        } ?? song.trackNumber.map { max(0, $0 - 1) }
        ServerPagedBookResumeStore.record(
            bookKey: reference.serverBookKey,
            chapterSongID: song.id,
            chapterIndex: chapterIndex
        )
        syncPagedCatalogBookEntryProgress(for: song, reference: reference, chapterIndex: chapterIndex)
        prefetchNextPagedSpokenWordChaptersIfNeeded(currentSong: song, reference: reference)
    }

    /// 把当前正在收听的单集进度同步折算到该书的本地目录代表行上，确保书架卡片「继续收听」与进度条实时更新。
    func syncPagedCatalogBookEntryProgress(
        for song: Song,
        reference: ServerPagedBookReference,
        chapterIndex: Int?
    ) {
        guard !reference.isPodcast else { return }
        let session = PagedSpokenWordPlaybackTracker.shared.activeSession
        let totalChapters = max(
            1,
            session?.reference.serverBookKey == reference.serverBookKey ? (session?.totalCount ?? 0) : 0,
            (chapterIndex ?? 0) + 1
        )
        let idx = min(max(0, chapterIndex ?? 0), totalChapters - 1)
        let chapterDuration = max(1, duration > 0 ? duration : song.duration)
        let localPos = min(max(0, currentTime), chapterDuration)
        let totalDur = (session?.reference.serverBookKey == reference.serverBookKey && (session?.totalDuration ?? 0) > 0)
            ? session!.totalDuration
            : Double(totalChapters) * chapterDuration
        let completedFraction = (Double(idx) + (localPos / chapterDuration)) / Double(totalChapters)
        let syntheticPosition = max(1, min(totalDur - 0.5, totalDur * completedFraction))
        _ = SpokenWordStore.shared.adoptServerProgress(
            songID: reference.catalogEntrySongID,
            position: syntheticPosition,
            duration: max(1, totalDur),
            isFinished: false,
            updatedAt: Date(),
            audiobookshelf: reference.provider == .audiobookshelf
        )
    }

    private func prefetchNextPagedSpokenWordChaptersIfNeeded(
        currentSong: Song,
        reference: ServerPagedBookReference
    ) {
        let tracker = PagedSpokenWordPlaybackTracker.shared
        guard let session = tracker.activeSession,
              session.reference.serverBookKey == reference.serverBookKey,
              let nextOffset = session.nextOffset,
              !session.isFetchingNextPage,
              let sourceManager else {
            return
        }
        var remaining = 0
        var reachedCurrent = false
        for entry in queueEntries.reversed() {
            let candidate = entry.song
            if candidate.id == currentSong.id {
                reachedCurrent = true
                break
            }
            if ServerPagedBookReference.fromAnyPath(
                sourceID: candidate.sourceID,
                filePath: candidate.filePath
            )?.serverBookKey == reference.serverBookKey {
                remaining += 1
                if remaining > Self.pagedPrefetchRemainingThreshold { return }
            }
        }
        guard reachedCurrent else { return }

        tracker.scheduleFetch { [weak self] in
            guard let self else { return }
            do {
                let page = try await sourceManager.fetchBookChapterPage(
                    reference: reference,
                    offset: nextOffset,
                    limit: ServerBookChapterPage.defaultPageSize
                )
                guard !Task.isCancelled,
                      PagedSpokenWordPlaybackTracker.shared.activeSession?.reference.serverBookKey == reference.serverBookKey else {
                    return
                }
                let existingIDs = Set(self.queueEntries.lazy.map(\.song.id))
                let additions = page.songs.filter { !existingIDs.contains($0.id) }
                PagedSpokenWordPlaybackTracker.shared.recordFetchedPage(
                    forBookKey: reference.serverBookKey,
                    nextOffset: page.nextOffset,
                    totalCount: page.totalCount
                )
                if !additions.isEmpty {
                    self.appendToQueue(additions)
                    self.spokenWordBookCache = SpokenWordCurrentBookCache()
                    plog("📚 Appended next spoken-word chapter page offset=\(nextOffset) count=\(additions.count) next=\(page.nextOffset.map(String.init) ?? "end")")
                }
            } catch {
                if !(error is CancellationError) {
                    plog("⚠️ Next spoken-word chapter page prefetch failed: \(error.localizedDescription)")
                }
            }
        }
    }

    /// 当本地目录只有一条未展开的书籍代表行时，用当前播放队列中的同书章节构建 `SpokenWordBook`。
    func pagedQueueSpokenWordBook(for song: Song, bookID: String) -> SpokenWordCurrentBookCache.Grouped? {
        guard let reference = ServerPagedBookReference.fromAnyPath(sourceID: song.sourceID, filePath: song.filePath) else {
            return nil
        }
        let members = queueEntries.lazy.map(\.song).filter { candidate in
            ServerPagedBookReference.fromAnyPath(sourceID: candidate.sourceID, filePath: candidate.filePath)?.serverBookKey == reference.serverBookKey
                && ServerPagedBookReference.fromCatalogEntry(sourceID: candidate.sourceID, filePath: candidate.filePath) == nil
        }
        guard !members.isEmpty else { return nil }
        let store = SpokenWordStore.shared
        let books = SpokenWordBookGrouping.books(
            from: members.map { SpokenWordBookSupport.item(for: $0, store: store) }
        )
        let matched = books.first { $0.id == bookID || $0.items.contains(where: { $0.id == song.id }) }
        return .init(
            book: matched,
            untimedItemIDs: Set(members.lazy.filter { !($0.duration > 0) }.map(\.id))
        )
    }
}
