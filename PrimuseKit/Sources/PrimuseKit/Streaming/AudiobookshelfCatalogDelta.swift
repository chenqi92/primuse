import CryptoKit
import Foundation
import GRDB

extension AudiobookshelfCatalogItem {
    /// Always fingerprint the minified row. Expanded responses have different author and duration fields.
    public func catalogSignature(in library: AudiobookshelfLibrary) -> String {
        var digest = SHA256()
        func append(_ value: String) {
            digest.update(data: Data("\(value.utf8.count):\(value)".utf8))
        }
        for value in [library.id, library.name, library.mediaType.rawValue, id, mediaType.rawValue,
                      title, subtitle ?? "", String(publishedYear ?? 0), String(hasCover), String(duration),
                      String(reportedSongCount ?? -1)] { append(value) }
        for date in [addedAt, updatedAt] { append(String(((date?.timeIntervalSince1970 ?? 0) * 1000).rounded())) }
        for list in [authors, narrators, seriesNames, genres] {
            append(String(list.count))
            for value in list { append(value) }
        }
        return "abs2-" + Data(digest.finalize().prefix(16)).base64EncodedString()
    }

    public func catalogSongs(sourceID: String, libraryID: String, signature: String) -> [Song] {
        makeSongs(sourceID: sourceID).map { original in
            var song = original
            song.serverLibraryID = libraryID
            song.revision = (song.revision ?? "") + ":" + signature
            return song
        }
    }

    /// 扫描与增量同步写入本地目录的书籍/播客代表行(一本书一条,不展开单集)。
    public func catalogBookEntries(sourceID: String, libraryID: String, signature: String) -> [Song] {
        guard reportedSongCount != 0 else { return [] }
        return [catalogBookEntrySong(sourceID: sourceID, libraryID: libraryID, signature: signature)]
    }

    /// 精简书单足以识别没有音轨的书和上次让服务端退出的条目，不为核实它们而展开章节。
    public func unreadBook(signature: String, previous: AudiobookshelfUnreadBooks.Book?) -> AudiobookshelfUnreadBooks.Book? {
        guard (mediaType == .book && reportedSongCount == 0)
                || (previous?.id == id && previous?.avoidedSignature == signature) else { return nil }
        return .init(id: id, title: title, avoidedSignature: signature)
    }
}

public enum AudiobookshelfDeltaError: Error {
    case needsFullWalk
    case unstableListing
}

public struct AudiobookshelfCatalogDelta: Sendable {
    public struct Replacement: Sendable {
        public let library: AudiobookshelfLibrary
        public let item: AudiobookshelfCatalogItem
        public let signature: String
    }
    public let revision: String
    /// 当前可读的书籍 / 播客节目总条数（一本书计 1 条）。
    public let trackCount: Int
    /// Includes removed books/shows and legacy expanded-file books being folded into a single book entry.
    public let affectedItems: Set<String>
    public let replacements: [Replacement]
    public let unreadBooks: [AudiobookshelfUnreadBooks.Book]

    public var hasSignatureUpgrades: Bool { false }

    public func upgradedSignatures(for itemIDs: Set<String>) throws -> [String: String] {
        [:]
    }
}

/// 每次增量比对使用私有临时内存 SQLite，只对比精简书单(`minified=1`)的签名，完全不请求单集展开接口。
fileprivate struct AudiobookshelfInventory: Sendable {
    private let db: DatabaseQueue
    private var rowsByID: [String: (library: AudiobookshelfLibrary, item: AudiobookshelfCatalogItem, signature: String)] = [:]

    init() throws {
        db = try DatabaseQueue(path: "")
        try db.write { db in
            try db.execute(sql: """
                CREATE TABLE remoteItems (
                    id TEXT PRIMARY KEY,
                    library TEXT NOT NULL,
                    signature TEXT NOT NULL,
                    tracks INTEGER NOT NULL
                ) WITHOUT ROWID;
                CREATE TABLE localItems (
                    id TEXT PRIMARY KEY,
                    signature TEXT NOT NULL,
                    rows INTEGER NOT NULL,
                    isBookEntry INTEGER NOT NULL
                ) WITHOUT ROWID;
                """)
        }
    }

    mutating func append(_ rows: [AudiobookshelfCatalogItem], library: AudiobookshelfLibrary) throws {
        var added: [(String, AudiobookshelfLibrary, AudiobookshelfCatalogItem, String)] = []
        added.reserveCapacity(rows.count)
        try db.write { db in
            let insert = try db.makeStatement(sql: "INSERT OR IGNORE INTO remoteItems VALUES (?,?,?,?)")
            for row in rows {
                guard (row.reportedSongCount ?? 0) >= 0,
                      row.libraryID.isEmpty || row.libraryID == library.id,
                      row.mediaType.rawValue == library.mediaType.rawValue else {
                    throw AudiobookshelfDeltaError.unstableListing
                }
                let signature = row.catalogSignature(in: library)
                try insert.execute(arguments: [row.id, library.id, signature, row.reportedSongCount ?? -1])
                guard db.changesCount == 1 else { throw AudiobookshelfDeltaError.unstableListing }
                added.append((row.id, library, row, signature))
            }
        }
        for (id, lib, row, sig) in added {
            rowsByID[id] = (lib, row, sig)
        }
    }

    func entry(for id: String) -> (library: AudiobookshelfLibrary, item: AudiobookshelfCatalogItem, signature: String)? {
        rowsByID[id]
    }

    func unreadBooks(avoiding: [AudiobookshelfUnreadBooks.Book]) throws -> [AudiobookshelfUnreadBooks.Book] {
        let previous = Dictionary(avoiding.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [AudiobookshelfUnreadBooks.Book] = []
        for (id, entry) in rowsByID {
            if let book = entry.item.unreadBook(signature: entry.signature, previous: previous[id]) {
                guard result.count < AudiobookshelfUnreadBooks.maximumCount else { throw AudiobookshelfDeltaError.needsFullWalk }
                result.append(book)
            }
        }
        return result.sorted { $0.id < $1.id }
    }

    func nonEmptyBookCount() throws -> Int {
        try db.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM remoteItems WHERE tracks != 0") ?? 0
        }
    }

    func revision() throws -> String {
        try db.read { db in
            var digest = SHA256()
            let cursor = try String.fetchCursor(db, sql: "SELECT signature FROM remoteItems ORDER BY id")
            while let value = try cursor.next() { digest.update(data: Data(value.utf8)) }
            return "abs-list-v3:" + Data(digest.finalize()).base64EncodedString()
        }
    }

    func compare(count: Int, local: (Int) -> (path: String, revision: String?)) throws {
        try db.write { db in
            let insert = try db.makeStatement(sql: """
                INSERT INTO localItems VALUES (?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET
                    rows = rows + excluded.rows,
                    isBookEntry = 0,
                    signature = ''
                """)
            for index in 0..<count {
                if index.isMultiple(of: 500) { try Task.checkCancellation() }
                let row = local(index)
                guard let id = AudiobookshelfAPIProtocol.itemID(fromTrackPath: row.path) else {
                    throw AudiobookshelfDeltaError.needsFullWalk
                }
                let isBookEntry = AudiobookshelfAPIProtocol.catalogEntryReference(from: row.path) != nil
                var signature = ""
                if isBookEntry,
                   let rev = row.revision,
                   rev.hasPrefix("audiobookshelf-book:"),
                   let lastColon = rev.lastIndex(of: ":") {
                    let tail = String(rev[rev.index(after: lastColon)...])
                    if tail.hasPrefix("abs2-") {
                        signature = tail
                    }
                }
                try insert.execute(arguments: [id, signature, 1, isBookEntry ? 1 : 0])
            }
        }
    }

    struct Change {
        let id: String
        let isPresentOnRemote: Bool
        let localRowCount: Int
    }

    func changes(forced: Set<String>) throws -> [Change] {
        try db.read { db in
            let limit = LibraryScale.maxMaterializedRows
            let rows = try Row.fetchCursor(db, sql: """
                SELECT r.id AS id, 1 AS present, coalesce(l.rows, 0) AS prior, r.signature AS rsig,
                       coalesce(l.signature, '') AS lsig, coalesce(l.isBookEntry, 0) AS isBook, r.tracks AS tracks
                FROM remoteItems r LEFT JOIN localItems l ON r.id = l.id
                WHERE (l.id IS NULL AND r.tracks != 0)
                   OR (l.id IS NOT NULL AND r.tracks == 0)
                   OR (l.id IS NOT NULL AND (l.isBookEntry == 0 OR l.rows != 1 OR r.signature != l.signature))
                UNION ALL
                SELECT l.id AS id, 0 AS present, l.rows AS prior, '' AS rsig,
                       l.signature AS lsig, l.isBookEntry AS isBook, 0 AS tracks
                FROM localItems l LEFT JOIN remoteItems r ON l.id = r.id
                WHERE r.id IS NULL
                """)
            var changedByID: [String: Change] = [:]
            var rowBudget = limit
            while let row = try rows.next() {
                let id: String = row["id"]
                let present: Int = row["present"]
                let tracks: Int = row["tracks"]
                let prior: Int = row["prior"]
                let willStayPresent = present != 0 && tracks != 0
                let weight = max(willStayPresent ? 1 : 0, prior)
                guard weight <= rowBudget, changedByID.count < limit else {
                    throw AudiobookshelfDeltaError.needsFullWalk
                }
                rowBudget -= weight
                changedByID[id] = Change(id: id, isPresentOnRemote: willStayPresent, localRowCount: prior)
            }
            for id in forced where changedByID[id] == nil {
                if let entry = rowsByID[id], entry.item.reportedSongCount != 0 {
                    guard changedByID.count < limit, rowBudget >= 1 else {
                        throw AudiobookshelfDeltaError.needsFullWalk
                    }
                    rowBudget -= 1
                    changedByID[id] = Change(id: id, isPresentOnRemote: true, localRowCount: 1)
                }
            }
            return Array(changedByID.values)
        }
    }
}

extension AudiobookshelfAPIProtocol {
    /// The item component is all we need while walking the local index (works for both catalog entries and single tracks).
    public static func itemID(fromTrackPath path: String) -> String? {
        let prefix = "/audiobookshelf/items/"
        guard path.hasPrefix(prefix) else { return nil }
        let tail = path.dropFirst(prefix.count)
        guard let end = tail.firstIndex(of: "/"), end != tail.startIndex else { return nil }
        let id = String(tail[..<end])
        return id.contains("%") ? id.removingPercentEncoding : id
    }
}

extension AudiobookshelfServiceClient {
    private func inventory(
        libraries: [AudiobookshelfLibrary], blockSize: Int, progress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> (store: AudiobookshelfInventory, count: Int, revision: String) {
        var inventory = try AudiobookshelfInventory()
        var itemCount = 0
        for library in libraries {
            var page = 0, received = 0
            var expected: Int?
            repeat {
                try Task.checkCancellation()
                let block = try await libraryItemBlock(libraryID: library.id, blockIndex: page, blockSize: blockSize)
                guard let total = block.total else { throw AudiobookshelfDeltaError.needsFullWalk }
                guard total >= received, total <= Int.max - itemCount, expected == nil || total == expected,
                      block.rows.count == min(blockSize, total - received) else {
                    throw AudiobookshelfDeltaError.unstableListing
                }
                expected = total
                try inventory.append(block.rows, library: library)
                received += block.rows.count
                page += 1
                progress?(itemCount + received, itemCount + total)
                if received == total { break }
            } while true
            itemCount += received
        }
        return (inventory, itemCount, try inventory.revision())
    }

    public func catalogChangeStatus(libraries: [AudiobookshelfLibrary]) async throws -> (itemCount: Int, contentRevision: String?) {
        do {
            let listing = try await inventory(libraries: libraries, blockSize: Self.pageSize, progress: nil)
            return (try listing.store.nonEmptyBookCount(), listing.revision)
        } catch AudiobookshelfDeltaError.needsFullWalk {
            return try await catalogSnapshot(libraries: libraries)
        }
    }

    public func catalogDelta(
        libraries: [AudiobookshelfLibrary], localCount: Int, blockSize: Int = pageSize, forced: Set<String> = [],
        avoiding: [AudiobookshelfUnreadBooks.Book] = [],
        progress: (@Sendable (Int, Int) -> Void)? = nil,
        legacyTitle: @Sendable (Int) -> String? = { _ in nil },
        local: @Sendable (Int) -> (path: String, revision: String?)
    ) async throws -> AudiobookshelfCatalogDelta {
        _ = legacyTitle
        let snapshot = try await inventory(libraries: libraries, blockSize: blockSize, progress: progress)
        try snapshot.store.compare(count: localCount, local: local)
        let unread = try snapshot.store.unreadBooks(avoiding: avoiding)
        let skipped = Set(unread.map(\.id))
        let changes = try snapshot.store.changes(forced: forced).filter { !skipped.contains($0.id) }
        var replacements: [AudiobookshelfCatalogDelta.Replacement] = []
        replacements.reserveCapacity(changes.count)
        for change in changes where change.isPresentOnRemote {
            guard let found = snapshot.store.entry(for: change.id) else {
                throw AudiobookshelfDeltaError.unstableListing
            }
            replacements.append(.init(library: found.library, item: found.item, signature: found.signature))
        }
        let affected = Set(changes.map(\.id))
        let totalBooks = try snapshot.store.nonEmptyBookCount()
        return .init(
            revision: snapshot.revision,
            trackCount: totalBooks,
            affectedItems: affected,
            replacements: replacements,
            unreadBooks: unread
        )
    }
}
