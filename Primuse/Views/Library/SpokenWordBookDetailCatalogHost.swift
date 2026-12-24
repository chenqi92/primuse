import Foundation
import PrimuseKit
import SwiftUI

/// 单本书详情页的目录直读宿主:有曲库目录时只走 `songBook_book` 取这一本书及其章节,
/// 不为打开一本书把整库几十万章重新分组;无目录宿主(纯内存测试)时回退 `SpokenWordLibraryContent`。
struct SpokenWordBookDetailCatalogHost<Content: View>: View {
    let bookID: String
    let shownChapterIDs: Set<String>
    let collection: SpokenWordCollection
    @ViewBuilder var content: (SpokenWordLibrarySnapshot) -> Content

    @Environment(MusicLibrary.self) private var library
    @State private var snapshot = SpokenWordLibrarySnapshot(isPrepared: false)
    @State private var progressRevision = 0

    private struct LoadKey: Equatable {
        let bookID: String
        let collection: SpokenWordCollection
        let libraryRevision: UInt64
        let catalogBooks: UInt64?
        let progressRevision: Int
        let isReady: Bool
    }

    var body: some View {
        if library.catalogHost == nil {
            SpokenWordLibraryContent(collection: collection, content: content)
        } else {
            ZStack {
                if snapshot.isPrepared {
                    content(snapshot)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 120)
                }
            }
            .task(id: LoadKey(
                bookID: bookID,
                collection: collection,
                libraryRevision: SpokenWordCatalogShelf.groupingRevision(collection, in: library),
                catalogBooks: SpokenWordCatalogShelf.catalogBooksRevision(in: library),
                progressRevision: progressRevision,
                isReady: library.isReady
            )) {
                await loadSingleBook()
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseSpokenWordDidChange)) { _ in
                progressRevision &+= 1
            }
        }
    }

    @MainActor
    private func loadSingleBook() async {
        // 同书架:在后台听着书时不跟着每次记进度重读,回到前台读一次。
        guard await AppBackgroundFlag.flag.waitUntilCleared(),
              SpokenWordCatalogShelf.catalogBooksRevision(in: library) != nil else { return }
        let store = SpokenWordStore.shared
        if let answered = await SpokenWordCatalogShelf.book(id: bookID, collection, in: library, store: store) {
            guard !Task.isCancelled else { return }
            if let found = answered {
                publish(found)
                return
            }
            if !shownChapterIDs.isEmpty,
               let migratedID = await resolveMigratedBookID(),
               let migratedAnswer = await SpokenWordCatalogShelf.book(id: migratedID, collection, in: library, store: store),
               !Task.isCancelled,
               let found = migratedAnswer {
                publish(found)
                return
            }
            snapshot = SpokenWordLibrarySnapshot(isPrepared: true)
        }
    }

    @MainActor
    private func publish(_ found: (book: SpokenWordBook, songs: [Song])) {
        let byID = Dictionary(found.songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        snapshot = SpokenWordLibrarySnapshot(
            books: [found.book],
            songsByID: byID,
            archivedBookIDs: [],
            isPrepared: true
        )
    }

    @MainActor
    private func resolveMigratedBookID() async -> String? {
        guard let reader = library.readableCatalogReader else { return nil }
        let kind = SpokenWordCatalogShelf.kind(collection)
        let probeIDs = Array(shownChapterIDs.prefix(32))
        guard let placements = try? await reader.read({ try $0.bookPlacementsAtPoint(songIDs: probeIDs) }) else {
            return nil
        }
        var counts: [String: Int] = [:]
        for placement in placements.values where placement.kind == kind {
            counts[placement.bookID, default: 0] += 1
        }
        return counts.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key
    }
}
