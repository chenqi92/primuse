import Foundation
import PrimuseKit
import SwiftUI

/// S4(6c 单元 4 U8a):有声书架与本机播客节目在歌曲模型不在内存里时从曲库目录取。
///
/// 书架的分组(`SpokenWordBookGrouping`)看的是整类内容(书按标签、文件夹连起来),所以这里取的是与
/// `SpokenWordCollection.songs(in:)` 同一组歌 —— 可见的有声书(或本机播客)章节,库内顺序 —— 交给同一个分组,
/// 书、书的先后、章数、章节标题与模型在内存里时一模一样。只要一本书时只读它所在的连通块
/// (`spokenBookClosureSongs`,分组只看连通块,结果相同)。都在主线程外读;目录答不了时 nil(不是「没有书」)。
enum SpokenWordCatalogShelf {
    static func scope(_ collection: SpokenWordCollection) -> LibrarySongScope {
        switch collection {
        case .books: LibrarySongScope(kinds: [.spokenWord])
        case .localPodcasts: LibrarySongScope(kinds: [.podcast])
        }
    }

    static func kind(_ collection: SpokenWordCollection) -> LibraryCatalogContentKind {
        collection == .books ? .spokenWord : .podcast
    }

    /// 同 `collection.songs(in:)`:这一类的可见歌,库内顺序。
    @MainActor
    static func songs(_ collection: SpokenWordCollection, in library: MusicLibrary) async -> [Song]? {
        guard let reader = library.readableCatalogReader else { return nil }
        do {
            return try await reader.reduceSongs(scope(collection), into: [Song]()) { songs, song in
                songs.append(song)
                return true
            }
        } catch {
            plog("📚 spoken-word shelf from the catalog failed: \(error)")
            return nil
        }
    }

    /// 书架上的书,带此刻的进度,与书架页(`SpokenWordBooksModel`)分出来的相同。
    /// 直接读目录里预分好的 `book` + `songBook`,不解码整库 `Song`、不重跑 `SpokenWordBookGroupingRules.assign`。
    /// 相同目录修订号与进度版本的并发调用合并为单次读取,避免 Siri 与界面同时占满两条读连接。
    private struct InFlightBooksKey: Hashable {
        let libraryID: ObjectIdentifier
        let kind: LibraryCatalogContentKind
        let booksRevision: UInt64?
        let storeRevision: Int
    }

    @MainActor
    private static var inFlightBooksTasks: [InFlightBooksKey: Task<[SpokenWordBook]?, Never>] = [:]

    @MainActor
    static func books(
        _ collection: SpokenWordCollection = .books,
        in library: MusicLibrary,
        store: SpokenWordStore = .shared
    ) async -> [SpokenWordBook]? {
        guard let reader = library.readableCatalogReader else { return nil }
        let kind = kind(collection)
        let key = InFlightBooksKey(
            libraryID: ObjectIdentifier(library),
            kind: kind,
            booksRevision: catalogBooksRevision(in: library),
            storeRevision: store.revision
        )
        if let existing = inFlightBooksTasks[key] {
            return await existing.value
        }
        let progress = SpokenWordBookProgressIndex.storedProgress(
            positions: store.positions,
            finishedAt: store.finishedAt
        )
        let task = Task { () -> [SpokenWordBook]? in
            do {
                return try await reader.read { catalog in
                    try catalog.spokenWordBooks(kind: kind, progress: progress)
                }
            } catch {
                plog("📚 spoken-word books from the catalog failed: \(error)")
                return nil
            }
        }
        inFlightBooksTasks[key] = task
        let result = await task.value
        if inFlightBooksTasks[key] == task {
            inFlightBooksTasks.removeValue(forKey: key)
        }
        return result
    }

    /// 书架分组快照所需的索引与封面歌(小库含章节歌字典,大库只物化每本书首章封面歌)。
    @MainActor
    static func shelf(
        _ collection: SpokenWordCollection = .books,
        in library: MusicLibrary,
        store: SpokenWordStore = .shared
    ) async -> LibraryCatalog.SpokenWordCatalogShelfResult? {
        guard let reader = library.readableCatalogReader else { return nil }
        let kind = kind(collection)
        let progress = SpokenWordBookProgressIndex.storedProgress(
            positions: store.positions,
            finishedAt: store.finishedAt
        )
        do {
            return try await reader.read { catalog in
                try catalog.spokenWordShelf(kind: kind, progress: progress)
            }
        } catch {
            plog("📚 spoken-word shelf result from the catalog failed: \(error)")
            return nil
        }
    }

    /// 一本书(或一档本机播客节目):章节、先后、书名同书架。直接走 `songBook_book` 索引取该书章节,
    /// 不读整个书架。不在(或不是这一类)时 `.some(nil)`;目录答不了时 nil。
    @MainActor
    static func book(
        id bookID: String,
        _ collection: SpokenWordCollection = .books,
        in library: MusicLibrary,
        store: SpokenWordStore = .shared
    ) async -> (book: SpokenWordBook, songs: [Song])?? {
        guard let reader = library.readableCatalogReader else { return nil }
        let kind = kind(collection)
        let progress = SpokenWordBookProgressIndex.storedProgress(
            positions: store.positions,
            finishedAt: store.finishedAt
        )
        do {
            let found = try await reader.read { catalog in
                try catalog.spokenWordBook(id: bookID, kind: kind, progress: progress)
            }
            return .some(found)
        } catch {
            plog("📚 spoken-word book from the catalog failed: \(error)")
            return nil
        }
    }

    /// 按书 id 取该书排序好的章节歌(先试有声书再试本机播客,或从内存曲库回退)。
    @MainActor
    static func resolveBookSongs(
        id bookID: String,
        preferred collection: SpokenWordCollection = .books,
        in library: MusicLibrary,
        store: SpokenWordStore = .shared
    ) async -> (book: SpokenWordBook, songs: [Song])? {
        let candidates: [SpokenWordCollection] = collection == .books ? [.books, .localPodcasts] : [.localPodcasts, .books]
        for candidate in candidates {
            if let answered = await book(id: bookID, candidate, in: library, store: store),
               let resolved = answered {
                if let pagedRef = ServerPagedBookReference.catalogOnlyReference(for: resolved.book),
                   let paged = await resolvePagedServerBookSongs(reference: pagedRef, store: store) {
                    return paged
                }
                return resolved
            }
        }
        for candidate in candidates {
            let loaded = candidate.songs(in: library)
            guard !loaded.isEmpty else { continue }
            let books = await grouped(loaded, store: store)
            if let matched = books.first(where: { $0.id == bookID }) {
                if let pagedRef = ServerPagedBookReference.catalogOnlyReference(for: matched),
                   let paged = await resolvePagedServerBookSongs(reference: pagedRef, store: store) {
                    return paged
                }
                let byID = Dictionary(loaded.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                return (matched, matched.items.compactMap { byID[$0.id] })
            }
        }
        if let directRef = ServerPagedBookReference.fromBookID(bookID, isPodcast: collection == .localPodcasts),
           let paged = await resolvePagedServerBookSongs(reference: directRef, store: store) {
            return paged
        }
        return nil
    }

    @MainActor
    static func resolvePagedServerBookSongs(
        reference: ServerPagedBookReference,
        requestedItemID: String? = nil,
        requestedIndex: Int? = nil,
        store: SpokenWordStore = .shared
    ) async -> (book: SpokenWordBook, songs: [Song])? {
        do {
            let resolved = try await AppServices.shared.sourceManager.resolveInitialBookPlaybackPage(
                for: reference,
                requestedItemID: requestedItemID, requestedIndex: requestedIndex
            )
            let page = resolved.page
            guard !page.songs.isEmpty else { return nil }
            AppServices.shared.playerService.installPagedSpokenWordSession(
                reference: reference,
                windowStartOffset: page.offset,
                nextOffset: page.nextOffset,
                totalCount: page.totalCount,
                totalDuration: page.totalDuration
            )
            let grouped = await grouped(page.songs, store: store)
            guard let book = grouped.first else { return nil }
            let projected = PagedSpokenWordProgress.forBook(reference).project(
                book, offset: page.offset, totalCount: page.totalCount, totalDuration: page.totalDuration, store: store
            )
            return (projected, page.songs)
        } catch {
            if !(error is CancellationError) {
                plog("⚠️ Paged server book playback resolution failed: \(error.localizedDescription)")
            }
            return nil
        }
    }

    /// 书架的本数与章数,同 `spokenWordBookCount` / `spokenWordChapterCount`(带内嵌章节的文件按章节数算)。
    /// 资料库入口、Mac 侧栏在这次启动没装模型时用。
    @MainActor
    static func counts(in library: MusicLibrary) async -> SpokenWordShelfCounts? {
        guard let reader = library.readableCatalogReader else { return nil }
        do {
            let totals = try await reader.read { try $0.spokenWordTotals() }
            return SpokenWordShelfCounts(books: totals.books, chapters: totals.chapters)
        } catch {
            plog("📚 spoken-word counts from the catalog failed: \(error)")
            return nil
        }
    }

    /// 同 `SpokenWordBooksModel.refresh` 的分法:按歌分组,再按存下的进度更新。
    @MainActor
    private static func grouped(_ songs: [Song], store: SpokenWordStore) async -> [SpokenWordBook] {
        let progress = SpokenWordBookProgressIndex.storedProgress(positions: store.positions, finishedAt: store.finishedAt)
        return await Task.detached(priority: .userInitiated) {
            var index = SpokenWordBookProgressIndex(items: songs.map { SpokenWordBookItem(song: $0) })
            index.update(progress)
            return index.books
        }.value
    }

    /// 曲库目录此刻的归书修订号:曲库可用、目录读得了时才有;否则 nil。
    /// 视图读它时跟着目录变(`LibraryCatalogRevisions` 是可观察的)。
    @MainActor
    static func catalogBooksRevision(in library: MusicLibrary) -> UInt64? {
        guard library.isUsable, let revisions = library.catalogHost?.revisions,
              revisions.isReadable else { return nil }
        return revisions.books
    }

    /// 分好的书还能不能接着用:这一类内容的修订号,加上章节顺序改过几次(#573)。
    /// 两个数都只增不减,哪个变了和都跟着变;只是进度变了时和不变,书架照旧只重算进度。
    @MainActor
    static func groupingRevision(_ collection: SpokenWordCollection, in library: MusicLibrary) -> UInt64 {
        collection.revision(in: library) &+ UInt64(SpokenWordChapterOrderStore.shared.revision)
    }
}

/// 书架的本数与章数。
struct SpokenWordShelfCounts: Equatable, Sendable {
    let books: Int
    let chapters: Int
}

/// 页面在的时候,曲库这一类内容或有声内容那份账(进度、听完、归档)一变,就让 `model` 在后台重分。
/// 只读分好的快照、不需要 `SpokenWordLibraryContent` 那层包装的页面(Mac 首页)直接挂这个。
///
/// 歌曲模型不在内存里时(U8a):内容没变(这一类的修订号、曲库目录都没动过)只按新进度重算,不交整份歌、
/// 不读目录;否则从曲库目录读这一类的歌重分(`SpokenWordCatalogShelf`),与模型在内存里时分出来的相同。
/// 目录也答不了时分好的书架留着,还没分好过的显示占位。
struct SpokenWordBooksRefresh: ViewModifier {
    let collection: SpokenWordCollection
    let model: SpokenWordBooksModel
    @Environment(MusicLibrary.self) private var library
    @State private var progressRevision = 0
    /// 上一次按内存里的歌曲模型分组时曲库目录的归书修订号。模型放掉后目录没再动过,内存里分好的书就是目录里的样子。
    @State private var catalogBooksAtMemoryGrouping: UInt64?

    private struct RefreshIdentity: Equatable {
        let libraryRevision: UInt64
        let progressRevision: Int
        /// 曲库装好时有声内容可能还是空的(修订号不动),也要再分一次,好让书架知道真没有书。
        let libraryIsReady: Bool
        /// 歌曲模型不在内存里时跟着曲库目录走;在内存里时是 nil,与以前相同。
        let catalogBooks: UInt64?
    }

    func body(content: Content) -> some View {
        content
            .task(id: RefreshIdentity(
                libraryRevision: SpokenWordCatalogShelf.groupingRevision(collection, in: library),
                progressRevision: progressRevision,
                libraryIsReady: library.isReady, catalogBooks: SpokenWordCatalogShelf.catalogBooksRevision(in: library)
            )) {
                await refresh()
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseSpokenWordDidChange)) { _ in
                progressRevision &+= 1
            }
    }

    private func refresh() async {
        // 在后台听着书,进度隔十几秒就记一次,每次都会走到这里:没有人在看书架,回到前台只按那时的进度算一次。
        guard await AppBackgroundFlag.flag.waitUntilCleared() else { return }
        let revision = SpokenWordCatalogShelf.groupingRevision(collection, in: library)
        let store = SpokenWordStore.shared
        func inputs(ready: Bool, catalog: UInt64? = nil) -> SpokenWordBooksModel.Inputs {
            .init(collection: collection, libraryRevision: revision, storeRevision: store.revision,
                  libraryIsReady: ready, catalogBooksRevision: catalog)
        }
        func regroup(_ songs: [Song], _ inputs: SpokenWordBooksModel.Inputs) async {
            await model.refresh(songs: songs, positions: store.positions, finishedAt: store.finishedAt,
                                archived: store.archivedBookIDs, inputs: inputs)
        }
        if let songs = collection.songsIfLoaded(in: library) {
            let revisions = library.catalogHost?.revisions
            catalogBooksAtMemoryGrouping = revisions?.isReadable == true ? revisions?.books : nil
            await regroup(songs, inputs(ready: true))
            return
        }
        let catalogBooks = SpokenWordCatalogShelf.catalogBooksRevision(in: library)
        // 目录在模型放掉之后没动过:内容就是按内存分好的那一份(标 nil,与按内存分的输入相同)。
        let content = catalogBooks == catalogBooksAtMemoryGrouping ? nil : catalogBooks
        if let settled = model.settledInputs, settled.collection == collection,
           settled.libraryRevision == revision, settled.catalogBooksRevision == content {
            // 内容没变:分组照旧,只按新的进度重算(不交整份歌,不读目录)。
            await regroup([], inputs(ready: true, catalog: content))
            return
        }
        if catalogBooks != nil {
            // 扫描、补读这类连着改目录的时候,分好的书架不必每一下都重读:停一会儿再读。
            if model.isSettled {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
            }
            // 这一次没读出来:分好的书架留着,还没分好过的显示占位,隔一会儿再读,不等曲库下一次变化。
            let shelf = await library.untilTheCatalogAnswers { () -> LibraryCatalog.SpokenWordCatalogShelfResult? in
                if let shelf = await SpokenWordCatalogShelf.shelf(collection, in: library, store: store) { return shelf }
                if !Task.isCancelled, !model.isSettled { await regroup([], inputs(ready: false)) }
                return nil
            }
            guard let shelf else { return }
            await model.refresh(
                catalogShelf: shelf,
                positions: store.positions,
                finishedAt: store.finishedAt,
                archived: store.archivedBookIDs,
                inputs: inputs(ready: true, catalog: content)
            )
            return
        }
        // 模型不在、目录也答不了:分好的书架留着,不发一份空书架;还没分好过的照旧按未就绪分一次,显示占位。
        guard !model.isSettled else { return }
        await regroup([], inputs(ready: false))
    }
}

extension View {
    /// 这次启动还没分过书(没装过歌曲模型:有有声内容,书数却还是 0)时,书架的本数与章数从曲库目录数,
    /// 写进 `counts`;分过就写 nil,读曲库记着的那一份(`spokenWordBookCount` / `spokenWordChapterCount`)。
    func spokenWordCatalogShelfCounts(_ counts: Binding<SpokenWordShelfCounts?>) -> some View {
        modifier(SpokenWordCatalogShelfCountsModifier(counts: counts))
    }
}

private struct SpokenWordCatalogShelfCountsModifier: ViewModifier {
    @Binding var counts: SpokenWordShelfCounts?
    @Environment(MusicLibrary.self) private var library

    private struct Key: Equatable {
        let needed: Bool
        let catalogBooks: UInt64?
    }

    private var key: Key {
        let needed = library.isUsable && library.hasSpokenWordContent && library.spokenWordBookCount == 0
        return Key(needed: needed, catalogBooks: needed ? SpokenWordCatalogShelf.catalogBooksRevision(in: library) : nil)
    }

    func body(content: Content) -> some View {
        let key = key
        return content.task(id: key) {
            guard key.needed else {
                if counts != nil { counts = nil }
                return
            }
            guard key.catalogBooks != nil else { return }
            if counts != nil {
                // 目录连着在变时停一会儿再数。
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
            }
            guard let next = await SpokenWordCatalogShelf.counts(in: library), !Task.isCancelled else { return }
            if counts != next { counts = next }
        }
    }
}
