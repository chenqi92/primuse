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
    public let trackCount: Int
    /// Includes removed books and shows. Only expand replacements after a complete, consistent listing.
    public let affectedItems: Set<String>
    public let replacements: [Replacement]
    /// 清单里有、服务端却给不出内容的书。本机原有的行不动,别的书照常更新。
    public let unreadBooks: [AudiobookshelfUnreadBooks.Book]
    fileprivate let upgrades: AudiobookshelfInventory?

    public var hasSignatureUpgrades: Bool { upgrades != nil }

    /// The old scan has no listing fingerprint. Copy verified signatures into the next committed index in small chunks.
    public func upgradedSignatures(for itemIDs: Set<String>) throws -> [String: String] {
        guard let upgrades, !itemIDs.isEmpty else { return [:] }
        return try upgrades.upgradedSignatures(for: itemIDs)
    }
}

/// A private SQLite temporary database per pass. It closes with the pass, including on cancellation.
/// The durable baseline is the revision of each track already in the committed scan index.
fileprivate final class AudiobookshelfInventory: Sendable {
    private let db: DatabaseQueue

    init() throws {
        db = try DatabaseQueue(path: "")
        try db.write { db in
            try db.execute(sql: """
                CREATE TABLE remoteItems (
                    id TEXT PRIMARY KEY, library TEXT NOT NULL, signature TEXT NOT NULL,
                    tracks INTEGER NOT NULL, versioned INTEGER NOT NULL, legacyKey TEXT NOT NULL,
                    title TEXT NOT NULL, book INTEGER NOT NULL
                ) WITHOUT ROWID;
                CREATE TABLE localItems (
                    id TEXT PRIMARY KEY, signature TEXT NOT NULL, tracks INTEGER NOT NULL, title TEXT
                ) WITHOUT ROWID;
                """)
        }
    }

    func append(_ rows: [AudiobookshelfCatalogItem], library: AudiobookshelfLibrary) throws {
        try db.write { db in
            let insert = try db.makeStatement(sql: "INSERT OR IGNORE INTO remoteItems VALUES (?,?,?,?,?,?,?,?)")
            for row in rows {
                guard (row.reportedSongCount ?? 0) >= 0, row.libraryID.isEmpty || row.libraryID == library.id,
                      row.mediaType.rawValue == library.mediaType.rawValue else { throw AudiobookshelfDeltaError.unstableListing }
                let stamp = (row.updatedAt?.timeIntervalSince1970 ?? 0) * 1000
                let millis = Int64(exactly: stamp.rounded(.towardZero)) ?? 0
                let legacyKey = "\(row.mediaType.rawValue):\(millis)"
                try insert.execute(arguments: [row.id, library.id, row.catalogSignature(in: library),
                                               row.reportedSongCount ?? -1, millis > 0, legacyKey, row.title, row.mediaType == .book])
                guard db.changesCount == 1 else { throw AudiobookshelfDeltaError.unstableListing }
            }
        }
    }

    func revision() throws -> String {
        try db.read { db in
            var digest = SHA256()
            let cursor = try String.fetchCursor(db, sql: "SELECT signature FROM remoteItems ORDER BY id")
            while let value = try cursor.next() { digest.update(data: Data(value.utf8)) }
            return "abs-list-v2:" + Data(digest.finalize()).base64EncodedString()
        }
    }

    /// Collapse consecutive files from the same book before writing. Files may arrive out of order.
    func compare(count: Int, title: (Int) -> String?, local: (Int) -> (path: String, revision: String?)) throws {
        try db.write { db in
            let insert = try db.makeStatement(sql: """
                INSERT INTO localItems VALUES (?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET tracks=tracks+excluded.tracks,
                    signature=CASE WHEN signature=excluded.signature AND title IS excluded.title THEN signature ELSE '' END
                """)
            var lastID = "", lastSignature = "", tracks = 0
            var lastTitle: String?
            func flush() throws {
                if tracks > 0 { try insert.execute(arguments: [lastID, lastSignature, tracks, lastTitle]) }
            }
            for index in 0..<count {
                if index.isMultiple(of: 500) { try Task.checkCancellation() }
                let row = local(index)
                guard let id = AudiobookshelfAPIProtocol.itemID(fromTrackPath: row.path) else {
                    throw AudiobookshelfDeltaError.needsFullWalk
                }
                let fields = row.revision?.split(separator: ":", omittingEmptySubsequences: false) ?? []
                var signature = ""
                var localTitle: String?
                if fields.count == 4, fields[0] == "audiobookshelf", fields[3].hasPrefix("abs2-") {
                    signature = String(fields[3])
                } else if fields.count == 3, fields[0] == "audiobookshelf",
                          let stamp = Int64(fields[1]), stamp > 0, let size = Int64(fields[2]), size >= 0,
                          let ref = AudiobookshelfAPIProtocol.trackReference(from: row.path) {
                    switch ref.kind {
                    case .file: signature = "book:\(stamp)"
                    case .episode: signature = "podcast:\(stamp)"
                    }
                    localTitle = title(index)
                }
                if id != lastID || lastSignature != signature || lastTitle != localTitle {
                    try flush()
                    lastID = id
                    lastTitle = localTitle
                    lastSignature = signature
                    tracks = 0
                }
                tracks += 1
            }
            try flush()
        }
    }

    struct Change {
        let id: String
        let libraryID: String?
        let signature: String?
        let trackCount: Int
        let previousCount: Int
        let title: String?
    }

    func upgradedSignatures(for ids: Set<String>) throws -> [String: String] {
        guard ids.count <= 500 else { throw AudiobookshelfDeltaError.needsFullWalk }
        return try db.read { db in
            var result = [String: String]()
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
            let cursor = try Row.fetchCursor(db, sql: "SELECT id, signature FROM upgrades WHERE id IN (\(placeholders))",
                                             arguments: StatementArguments(ids))
            while let row = try cursor.next() { result[row["id"]] = row["signature"] }
            return result
        }
    }

    func changes(forced: Set<String>) throws -> (changes: [Change], migrated: Bool) {
        try db.write { db in
            let limit = LibraryScale.maxMaterializedRows
            if !forced.isEmpty {
                let force = try db.makeStatement(sql: "UPDATE remoteItems SET versioned=0 WHERE id=?")
                for id in forced { try force.execute(arguments: [id]) }
            }
            // Require a known positive count, matching kind and timestamp on every file. Never migrate an event hint.
            try db.execute(sql: """
                CREATE TABLE upgrades(id TEXT PRIMARY KEY, signature TEXT NOT NULL) WITHOUT ROWID;
                INSERT INTO upgrades SELECT r.id, r.signature FROM remoteItems r JOIN localItems l ON l.id=r.id
                WHERE r.versioned=1 AND r.tracks>0 AND r.tracks=l.tracks AND r.legacyKey=l.signature
                    AND (l.title IS NULL OR l.title=r.title);
                """)
            let migrated = db.changesCount > 0
            let rows = try Row.fetchCursor(db, sql: """
                SELECT r.id, r.library, r.signature, r.tracks, coalesce(l.tracks,0) AS prior, r.title
                FROM remoteItems r LEFT JOIN localItems l ON r.id=l.id
                WHERE (l.id IS NULL AND r.tracks!=0)
                   OR (r.signature!=l.signature AND NOT EXISTS (SELECT 1 FROM upgrades WHERE id=r.id))
                   OR (r.tracks!=l.tracks AND (r.tracks>=0 OR r.book=0))
                   OR (r.versioned=0 AND r.tracks!=0)
                UNION ALL
                SELECT l.id, NULL, NULL, 0, l.tracks, NULL
                FROM localItems l LEFT JOIN remoteItems r ON l.id=r.id WHERE r.id IS NULL
                """)
            var changes = [Change]()
            var budget = limit
            while let row = try rows.next() {
                let count: Int = row["tracks"]
                let prior: Int = row["prior"]
                guard max(count, prior) <= budget, changes.count < limit else {
                    throw AudiobookshelfDeltaError.needsFullWalk
                }
                budget -= max(count, prior)
                changes.append(Change(id: row["id"], libraryID: row["library"], signature: row["signature"],
                                      trackCount: count, previousCount: prior, title: row["title"]))
            }
            return (changes, migrated)
        }
    }
}

extension AudiobookshelfAPIProtocol {
    /// The item component is all we need while walking the local index. Avoid parsing every file extension.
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
        let inventory = try AudiobookshelfInventory()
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
            return (listing.count, listing.revision)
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
        let snapshot = try await inventory(libraries: libraries, blockSize: blockSize, progress: progress)
        try snapshot.store.compare(count: localCount, title: legacyTitle, local: local)
        let (changes, migrated) = try snapshot.store.changes(forced: forced)
        var replacements = [AudiobookshelfCatalogDelta.Replacement]()
        var count = changes.reduce(localCount) { $0 - $1.previousCount }
        var budget = LibraryScale.maxMaterializedRows
        var unread = [AudiobookshelfUnreadBooks.Book]()
        var unreadRun = AudiobookshelfUnreadRun()
        var pending = [AudiobookshelfInventory.Change]()
        for change in changes where change.libraryID != nil && change.trackCount != 0 {
            if let signature = change.signature, avoiding.contains(where: { $0.id == change.id && $0.avoidedSignature == signature }) {
                unread.append(.init(id: change.id, title: change.title ?? "", avoidedSignature: signature))
                count += change.previousCount
            } else {
                pending.append(change)
            }
        }
        var start = 0
        while start < pending.count {
            try Task.checkCancellation()
            // An empty podcast may omit numEpisodes. Read that show alone, without expanding unrelated books.
            var end = start + 1
            if pending[start].trackCount > 0 {
                while end < pending.count, end - start < catalogExpansionPageLimit, pending[end].trackCount > 0 { end += 1 }
            } else if libraries.first(where: { $0.id == pending[start].libraryID })?.mediaType == .book {
                while end < pending.count, end - start < 4, pending[end].trackCount < 0,
                      pending[end].libraryID == pending[start].libraryID { end += 1 }
            }
            let batch = pending[start..<end]
            start = end
            let details = try await expandedCatalogItems(ids: batch.map(\.id))
            try unreadRun.note(details)
            for row in batch {
                // 一本读不出来就整次作废,会退回整库走查,而且每次刷新都这样:跳过它,别的照常更新。
                guard let item = details.items[row.id] else {
                    unread.append(.init(id: row.id, title: row.title ?? "",
                                        avoidedSignature: details.stoppingIDs.contains(row.id) ? row.signature : nil))
                    count += row.previousCount
                    continue
                }
                guard let signature = row.signature,
                      let library = libraries.first(where: { $0.id == row.libraryID }),
                      item.libraryID.isEmpty || item.libraryID == library.id,
                      item.mediaType.rawValue == library.mediaType.rawValue, item.mediaIsComplete,
                      let actual = item.reportedSongCount, row.trackCount < 0 || actual == row.trackCount
                else { throw AudiobookshelfDeltaError.unstableListing }
                guard actual <= budget else { throw AudiobookshelfDeltaError.needsFullWalk }
                budget -= actual
                count += actual
                replacements.append(.init(library: library, item: item, signature: signature))
            }
        }
        if !changes.isEmpty {
            let after = try await inventory(libraries: libraries, blockSize: blockSize, progress: nil)
            guard after.revision == snapshot.revision else { throw AudiobookshelfDeltaError.unstableListing }
        }
        let affected = Set(changes.map(\.id)).subtracting(unread.map(\.id))
        return .init(revision: snapshot.revision, trackCount: count, affectedItems: affected, replacements: replacements,
                     unreadBooks: unread, upgrades: migrated ? snapshot.store : nil)
    }
}
