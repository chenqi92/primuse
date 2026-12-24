import Foundation
import PrimuseKit

struct SiriSpokenWordBookSummary: Sendable, Equatable, Identifiable {
    let id: String
    /// 书名和作者按 App 里的写法(`SpokenWordNaming`)。
    let title: String
    let author: String?
    /// 标签里的书名:照它说也找得到这本书。
    let taggedTitle: String
    let isInProgress: Bool
    let lastListenedAt: Date?

    init(_ book: SpokenWordBook) {
        let names = SpokenWordNaming.book(book)
        id = book.id
        title = names.title
        author = names.author
        taggedTitle = book.title
        isInProgress = book.isInProgress
        lastListenedAt = book.lastListenedAt
    }
}

struct SiriSpokenWordBookSummaryMemo: Sendable, Equatable {
    let libraryRevision: UInt64
    let catalogBooksRevision: UInt64?
    let storeRevision: Int
    let summaries: [SiriSpokenWordBookSummary]
}

@MainActor
extension AppServices {
    /// 供 Siri 建议、按书名查找与「继续听书」意图读取的轻量有声书摘要。
    /// 曲库有声修订号、目录归书修订号与听书进度修订号均未变时直接命中缓存;
    /// 缓存未命中时在主线程外从 SQLite `book` + `songBook` 聚合,绝不在 `@MainActor` 跑大数组归书。
    func siriSpokenWordBookSummariesWhenReady() async -> [SiriSpokenWordBookSummary] {
        let deadline = ContinuousClock.now + .seconds(8)
        _ = await musicLibrary.whenUsable(timeout: .seconds(8))
        await Self.waitForReadableCatalog(musicLibrary, until: deadline)
        if let summaries = await computeOrReuseSiriBookSummaries() {
            return summaries
        }
        return Self.siriSpokenWordBooks(in: musicLibrary).map(SiriSpokenWordBookSummary.init)
    }

    /// 按「接着听」排好的前 50 本书(只留 id 与标题);任务取消时返回 nil。
    func siriCatalogBookList() async -> [(id: String, title: String)]? {
        guard let summaries = await computeOrReuseSiriBookSummaries(), !Task.isCancelled else {
            return siriCatalogBookSummaries?.summaries.prefix(50).map { (id: $0.id, title: $0.title) }
        }
        return summaries.prefix(50).map { (id: $0.id, title: $0.title) }
    }

    private func computeOrReuseSiriBookSummaries() async -> [SiriSpokenWordBookSummary]? {
        let store = SpokenWordStore.shared
        let libRevision = musicLibrary.spokenWordContentRevision
        let catalogRevision = musicLibrary.catalogHost?.revisions.isReadable == true
            ? musicLibrary.catalogHost?.revisions.books
            : nil
        let storeRevision = store.revision
        if let memo = siriCatalogBookSummaries,
           memo.libraryRevision == libRevision,
           memo.catalogBooksRevision == catalogRevision,
           memo.storeRevision == storeRevision {
            return memo.summaries
        }

        if let books = await Self.siriSpokenWordBooksOutsideTheModel(library: musicLibrary) {
            guard !Task.isCancelled else { return nil }
            let readRevision = musicLibrary.spokenWordContentRevision
            let readCatalogRevision = musicLibrary.catalogHost?.revisions.isReadable == true
                ? musicLibrary.catalogHost?.revisions.books
                : nil
            let readStoreRevision = store.revision
            // 上千本书逐本取名也不占主线程。
            let summaries = await Task.detached(priority: .utility) { books.map(SiriSpokenWordBookSummary.init) }.value
            guard !Task.isCancelled else { return nil }
            siriCatalogBookSummaries = SiriSpokenWordBookSummaryMemo(
                libraryRevision: readRevision,
                catalogBooksRevision: readCatalogRevision,
                storeRevision: readStoreRevision,
                summaries: summaries
            )
            return summaries
        }

        guard musicLibrary.catalogHost == nil, musicLibrary.isReady else { return nil }
        let songs = Self.syncCatalogKindSongs(.spokenWord, in: musicLibrary)
        let positions = store.positions
        let finishedAt = store.finishedAt
        let worker = Task.detached(priority: .utility) { () throws -> [SiriSpokenWordBookSummary] in
            let items = try songs.map { song in
                try Task.checkCancellation()
                let stored = positions[song.id]
                return SpokenWordBookItem(
                    song: song,
                    knownDuration: stored?.duration,
                    position: stored?.position,
                    positionUpdatedAt: stored?.updatedAt,
                    finishedAt: finishedAt[song.id]
                )
            }
            return SpokenWordBookGrouping.books(from: items).map(SiriSpokenWordBookSummary.init)
        }
        let summaries = await withTaskCancellationHandler {
            try? await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard let summaries, !Task.isCancelled else { return nil }
        siriCatalogBookSummaries = SiriSpokenWordBookSummaryMemo(
            libraryRevision: musicLibrary.spokenWordContentRevision,
            catalogBooksRevision: nil,
            storeRevision: store.revision,
            summaries: summaries
        )
        return summaries
    }
}
