#if os(tvOS)
import Foundation
import Observation
import PrimuseKit

enum TVSpokenWordShelfKind: Sendable {
    case books
    case localPodcasts

    var contentKind: LibraryCatalogContentKind {
        self == .books ? .spokenWord : .podcast
    }
}

/// 每本书只留下卡片需要的字段。章节列表在打开详情或播放时按书取。
struct TVSpokenWordShelfItem: SpokenWordShelfBook, Hashable, Sendable {
    let id: String
    let title: String
    let taggedTitle: String
    let author: String?
    let chapterCount: Int
    let finishedCount: Int
    let lastListenedAt: Date?
    let resumeItemID: String?
    let resumeTitle: String?
    let coverSongID: String
    let canContinue: Bool
    let fractionComplete: Double
    let remainingDuration: TimeInterval?

    var isFinished: Bool { chapterCount > 0 && finishedCount == chapterCount }
    var isInProgress: Bool { lastListenedAt != nil && !isFinished }

    /// 书名、作者和「继续」那一章按播放页、手机上的写法;本机播客节目照它自己的名字。
    init(_ book: SpokenWordBook, isPodcast: Bool = false) {
        let names = isPodcast ? nil : SpokenWordNaming.book(book)
        id = book.id
        title = names?.title ?? book.title
        taggedTitle = book.title
        author = isPodcast ? book.author : names?.author
        chapterCount = book.chapterCount
        finishedCount = book.finishedCount
        lastListenedAt = book.lastListenedAt
        resumeItemID = book.resumeItemID
        if let names, book.canContinue, let place = book.items.firstIndex(where: { $0.id == book.resumeItemID }) {
            resumeTitle = SpokenWordChapterNamer(names, items: book.items)
                .name(of: book.items[place], number: place + 1).line
        } else {
            resumeTitle = book.resumeItem?.title
        }
        coverSongID = book.resumeItemID ?? book.items.first?.id ?? ""
        canContinue = book.canContinue
        fractionComplete = book.fractionComplete
        remainingDuration = book.remainingDuration
    }

    static func read(
        from catalog: LibraryCatalog, kind: LibraryCatalogContentKind,
        progress: [String: SpokenWordBookProgressIndex.Progress] = [:],
        cancellation: LibraryCatalogCancellationFlag? = nil
    ) throws -> [Self] {
        var cards: [Self] = []
        try catalog.forEachSpokenWordBook(kind: kind, progress: progress) { book in
            if cancellation?.isCancelled == true { throw CancellationError() }
            cards.append(Self(book, isPodcast: kind == .podcast))
        }
        return cards.sorted(by: SpokenWordBookGrouping.shelfOrder)
    }
}

@MainActor
@Observable
final class TVSpokenWordShelfModel {
    private(set) var books: [TVSpokenWordShelfItem] = []
    private(set) var preparedInputs: Inputs?
    @ObservationIgnored private var requestRevision: UInt = 0
    @ObservationIgnored private var lastProgress: ProgressSnapshot?

    init() {}
}

extension TVSpokenWordShelfModel {
    var isPrepared: Bool { preparedInputs != nil }

    struct Inputs: Equatable {
        let kind: TVSpokenWordShelfKind
        let catalogRevision: UInt64
        let orderRevision: Int
        let storeRevision: Int

        @MainActor
        init?(_ kind: TVSpokenWordShelfKind, library: MusicLibrary) {
            guard let host = library.catalogHost, host.revisions.isReadable else { return nil }
            self.kind = kind
            catalogRevision = host.revisions.books
            orderRevision = SpokenWordChapterOrderStore.shared.revision
            storeRevision = SpokenWordStore.shared.revision
        }
    }

    /// 只引用进度存储已有的写时复制快照，不另建全库章节索引。
    private struct ProgressSnapshot: Sendable {
        let positions: [String: SpokenWordStore.StoredPosition]
        let finishedAt: [String: Date]

        @MainActor
        init() {
            positions = SpokenWordStore.shared.positions
            finishedAt = SpokenWordStore.shared.finishedAt
        }

        // 批量同步涉及许多章节时，一次顺序遍历比逐本重读更合适。
        private static let incrementalLimit = 64

        nonisolated func changes(since previous: Self) -> [String]? {
            var changed: [String] = []
            for (id, value) in positions where previous.positions[id] != value {
                changed.append(id)
                if changed.count > Self.incrementalLimit { return nil }
            }
            for id in previous.positions.keys where positions[id] == nil {
                changed.append(id)
                if changed.count > Self.incrementalLimit { return nil }
            }
            for (id, value) in finishedAt where previous.finishedAt[id] != value {
                changed.append(id)
                if changed.count > Self.incrementalLimit { return nil }
            }
            for id in previous.finishedAt.keys where finishedAt[id] == nil {
                changed.append(id)
                if changed.count > Self.incrementalLimit { return nil }
            }
            return changed
        }

        nonisolated func cards(
            in catalog: LibraryCatalog, kind: LibraryCatalogContentKind,
            previous: Self?, existing: [TVSpokenWordShelfItem], cancellation: LibraryCatalogCancellationFlag
        ) throws -> [TVSpokenWordShelfItem] {
            if cancellation.isCancelled { throw CancellationError() }
            let progress = TVSiriVocabularyRefresher.progress(positions: positions, finishedAt: finishedAt)
            guard let previous, let changed = changes(since: previous) else {
                return try TVSpokenWordShelfItem.read(
                    from: catalog, kind: kind, progress: progress, cancellation: cancellation
                )
            }
            // 只保存了进度时，只更新受影响的书，避免每隔几秒重读所有章节。
            let placements = try catalog.bookPlacementsAtPoint(songIDs: changed)
            let ids = Set(placements.values.filter { $0.kind == kind }.map(\.bookID))
            guard !ids.isEmpty else { return existing }
            var cards = existing
            for index in cards.indices where ids.contains(cards[index].id) {
                if cancellation.isCancelled { throw CancellationError() }
                if let book = try catalog.spokenWordBookDetails(id: cards[index].id, kind: kind, progress: progress) {
                    cards[index] = TVSpokenWordShelfItem(book, isPodcast: kind == .podcast)
                }
            }
            return cards.sorted(by: SpokenWordBookGrouping.shelfOrder)
        }
    }

    func refresh(_ kind: TVSpokenWordShelfKind, in library: MusicLibrary) async {
        guard !Task.isCancelled, let inputs = Inputs(kind, library: library), inputs != preparedInputs,
              let reader = library.readableCatalogReader else { return }
        requestRevision &+= 1
        let request = requestRevision
        let previous = preparedInputs
        let reuse = previous?.kind == kind && previous?.catalogRevision == inputs.catalogRevision
            && previous?.orderRevision == inputs.orderRevision
        let saved = reuse ? lastProgress : nil
        let snapshot = ProgressSnapshot()
        let existing = books
        let cancellation = LibraryCatalogCancellationFlag()
        do {
            let result = try await withTaskCancellationHandler {
                try await reader.read { catalog in
                    try snapshot.cards(
                        in: catalog, kind: kind.contentKind, previous: saved, existing: existing, cancellation: cancellation
                    )
                }
            } onCancel: {
                cancellation.cancel()
            }
            // 目录的变更通知可能晚于读快照到达。只让更新的请求取代这次，保留实际读过的版本供下次刷新。
            guard !Task.isCancelled, request == requestRevision else { return }
            books = result
            preparedInputs = inputs
            lastProgress = snapshot
        } catch is CancellationError {
            return
        } catch {
            plog("TV spoken word shelf read failed (\(error))")
        }
    }
}

extension TVStore {
    func loadSpokenWordBook(
        _ card: TVSpokenWordShelfItem, kind: TVSpokenWordShelfKind, previous: SpokenWordBook? = nil
    ) async -> SpokenWordBook? {
        guard let reader = readableCatalogReader, !Task.isCancelled else { return nil }
        let positions = SpokenWordStore.shared.positions
        let finishedAt = SpokenWordStore.shared.finishedAt
        do {
            return try await reader.read { catalog in
                let progress = TVSiriVocabularyRefresher.progress(positions: positions, finishedAt: finishedAt)
                let id = previous?.id ?? card.id
                if let book = try catalog.spokenWordBookDetails(id: id, kind: kind.contentKind, progress: progress) {
                    return book
                }
                var counts: [String: Int] = [:]
                func count(_ ids: [String]) throws {
                    for value in try catalog.bookPlacementsAtPoint(songIDs: ids).values where value.kind == kind.contentKind {
                        counts[value.bookID, default: 0] += 1
                    }
                }
                if let previous {
                    let batch = LibraryScale.maxMaterializedRows
                    for start in stride(from: 0, to: previous.items.count, by: batch) {
                        try count(previous.items[start...].prefix(batch).map(\.id))
                    }
                } else {
                    try count([card.coverSongID])
                }
                guard let replacement = counts.max(by: {
                    $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value
                })?.key else { return nil }
                return try catalog.spokenWordBookDetails(id: replacement, kind: kind.contentKind, progress: progress)
            }
        } catch {
            plog("TV spoken word chapter list read failed (\(error))")
            return nil
        }
    }
}
#endif
