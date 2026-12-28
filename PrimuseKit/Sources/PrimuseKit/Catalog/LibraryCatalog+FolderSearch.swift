import Foundation
import GRDB

public struct LibraryFolderSubfolderMatch: Identifiable, Sendable {
    public let song: Song
    public let relativeSubfolder: String

    public var id: String { song.id }

    public init(song: Song, relativeSubfolder: String) {
        self.song = song
        self.relativeSubfolder = relativeSubfolder
    }
}

public struct LibraryFolderSearchResults: Sendable {
    // crash-pattern: allow library-array-property bounded in-folder search results (<= 150 direct matches)
    public let directMatches: [Song]
    public let subfolderMatches: [LibraryFolderSubfolderMatch]

    public var isEmpty: Bool {
        directMatches.isEmpty && subfolderMatches.isEmpty
    }

    public init(directMatches: [Song] = [], subfolderMatches: [LibraryFolderSubfolderMatch] = []) {
        self.directMatches = directMatches
        self.subfolderMatches = subfolderMatches
    }
}

extension LibraryCatalog {
    /// 页面节点可能合并扫描根，也可能只含服务端 ID。以目录索引的成员为准。
    public func searchSongsInFolder(
        nodeID: LibraryFolderNodeID,
        index: LibraryFolderIndex,
        query: String,
        limitPerSection: Int = 150,
        isCancelled: () -> Bool = { false }
    ) throws -> LibraryFolderSearchResults {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, index.node(withID: nodeID) != nil else { return .init() }
        let cap = min(max(1, limitPerSection), 250)
        let pattern = "%\(Self.escapeLikePattern(trimmed))%"
        guard let source = try reader.read({ db in
            try Int64.fetchOne(db, sql: "SELECT key FROM source WHERE id = ?", arguments: [nodeID.sourceID])
        }) else { return .init() }

        func matches(in folders: some Sequence<LibraryFolderNodeID>) throws -> [Int32] {
            var found = [Int32]()
            var page = [Int32]()
            page.reserveCapacity(900)

            func flush() throws {
                guard !page.isEmpty else { return }
                if isCancelled() { throw CancellationError() }
                let hits = try reader.read { db in
                    var args: StatementArguments = [source]
                    args += StatementArguments(page)
                    args += [pattern, pattern, pattern, cap - found.count]
                    return try Int32.fetchAll(db, sql: """
                        SELECT rowid FROM song NOT INDEXED WHERE sourceKey = ? AND rowid IN (\(Self.placeholders(page.count)))
                        AND (title LIKE ? ESCAPE '\\' OR artistName LIKE ? ESCAPE '\\' OR filePath LIKE ? ESCAPE '\\')
                        ORDER BY title COLLATE NOCASE, rowid LIMIT ?
                        """, arguments: args)
                }
                found.append(contentsOf: hits)
                page.removeAll(keepingCapacity: true)
            }

            for folder in folders {
                if isCancelled() { throw CancellationError() }
                let rows = try LibraryFolderCatalogSongOrder.rowids(
                    in: folder, scope: .displayed, index: index, catalog: self, isCancelled: isCancelled
                )
                for row in rows {
                    page.append(row)
                    if page.count == 900 {
                        try flush()
                        if found.count == cap { return found }
                    }
                }
            }
            try flush()
            return found
        }

        let directHits = try matches(in: CollectionOfOne(nodeID))
        let children = LibraryFolderBrowsePolicy.displayedChildIDs(in: index, of: nodeID)
        let subHits = try matches(in: children.lazy.flatMap { index.subtreeIDs(of: $0) })
        if isCancelled() { throw CancellationError() }
        let base = LibraryFolderBrowsePolicy.collapsedScanRoot(in: index, for: nodeID)?.id ?? nodeID
        return try reader.read { db in
            try Self.folderResults(direct: directHits, descendants: subHits, directory: base.normalizedRelativePath, in: db)
        }
    }

    /// Bounded in-folder search returning direct matches inside `directory` first and
    /// matching songs inside descendant subfolders separately (#711).
    public func searchSongsInFolder(
        sourceID: String,
        directory: String,
        query: String,
        limitPerSection: Int = 150
    ) throws -> LibraryFolderSearchResults {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return LibraryFolderSearchResults() }
        let cap = min(max(1, limitPerSection), 250)
        let normalizedDir = Self.normalizedDirectory(directory)
        let escaped = Self.escapeLikePattern(trimmed)
        let pattern = "%\(escaped)%"

        return try reader.read { db in
            guard let sourceKey = try Int64.fetchOne(
                db,
                sql: "SELECT key FROM source WHERE id = ?",
                arguments: [sourceID]
            ) else {
                return LibraryFolderSearchResults()
            }

            let rootFolderKey = try Self.folderKey(sourceID: sourceID, path: normalizedDir, in: db)

            // 1. Direct matches inside the currently open folder.
            let directRowids: [Int32]
            if let rootFolderKey {
                directRowids = try Int32.fetchAll(
                    db,
                    sql: """
                        SELECT s.rowid FROM song s
                        WHERE s.sourceKey = ? AND s.folderKey = ?
                          AND (s.title LIKE ? ESCAPE '\\' OR s.artistName LIKE ? ESCAPE '\\' OR s.filePath LIKE ? ESCAPE '\\')
                        ORDER BY s.title COLLATE NOCASE
                        LIMIT ?
                        """,
                    arguments: [sourceKey, rootFolderKey, pattern, pattern, pattern, cap]
                )
            } else {
                directRowids = []
            }

            // 2. Matches inside any descendant subfolder under the currently open folder.
            let subRowids: [Int32]
            if let rootFolderKey {
                subRowids = try Int32.fetchAll(
                    db,
                    sql: """
                        WITH RECURSIVE subtree(key) AS (
                            SELECT f.key FROM folder f
                            WHERE f.parentKey = ? AND f.sourceKey = ?
                            UNION ALL
                            SELECT f.key FROM folder f
                            JOIN subtree ON f.parentKey = subtree.key
                            WHERE f.sourceKey = ?
                        )
                        SELECT s.rowid FROM song s
                        JOIN subtree ON s.folderKey = subtree.key
                        WHERE s.sourceKey = ?
                          AND (s.title LIKE ? ESCAPE '\\' OR s.artistName LIKE ? ESCAPE '\\' OR s.filePath LIKE ? ESCAPE '\\')
                        ORDER BY s.filePath COLLATE NOCASE, s.title COLLATE NOCASE
                        LIMIT ?
                        """,
                    arguments: [rootFolderKey, sourceKey, sourceKey, sourceKey, pattern, pattern, pattern, cap]
                )
            } else if normalizedDir.isEmpty {
                subRowids = try Int32.fetchAll(
                    db,
                    sql: """
                        SELECT s.rowid FROM song s
                        WHERE s.sourceKey = ? AND s.folderKey IS NOT NULL
                          AND (s.title LIKE ? ESCAPE '\\' OR s.artistName LIKE ? ESCAPE '\\' OR s.filePath LIKE ? ESCAPE '\\')
                        ORDER BY s.filePath COLLATE NOCASE, s.title COLLATE NOCASE
                        LIMIT ?
                        """,
                    arguments: [sourceKey, pattern, pattern, pattern, cap]
                )
            } else {
                subRowids = []
            }

            return try Self.folderResults(direct: directRowids, descendants: subRowids, directory: normalizedDir, in: db)
        }
    }

    private static func folderResults(
        direct directRowids: [Int32], descendants subRowids: [Int32], directory normalizedDir: String, in db: Database
    ) throws -> LibraryFolderSearchResults {
        let allRowids = Array(Set(directRowids + subRowids))
        let hydrated = allRowids.isEmpty ? [:] : try Self.songsByRowid(allRowids, in: db)

        let directSongs = directRowids.compactMap { hydrated[$0] }.sorted {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
        let subMatches = subRowids.compactMap { rowid -> LibraryFolderSubfolderMatch? in
            guard let song = hydrated[rowid] else { return nil }
            let folderDir = AlbumArtistInferencePolicy.directory(ofPath: song.filePath)
            let rel = Self.relativeSubfolderPath(folderDir, under: normalizedDir)
            return LibraryFolderSubfolderMatch(song: song, relativeSubfolder: rel)
        }.sorted { lhs, rhs in
            let folderOrder = lhs.relativeSubfolder.localizedStandardCompare(rhs.relativeSubfolder)
            if folderOrder != .orderedSame { return folderOrder == .orderedAscending }
            return lhs.song.title.localizedStandardCompare(rhs.song.title) == .orderedAscending
        }
        return LibraryFolderSearchResults(directMatches: directSongs, subfolderMatches: subMatches)
    }

    private static func escapeLikePattern(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    private static func relativeSubfolderPath(_ folderPath: String, under base: String) -> String {
        let components = folderPath.split(separator: "/")
        let prefix = base.split(separator: "/")
        if components.count >= prefix.count, zip(components, prefix).allSatisfy({
            $0.caseInsensitiveCompare(String($1)) == .orderedSame
        }) {
            return components.dropFirst(prefix.count).joined(separator: "/")
        }
        return components.joined(separator: "/")
    }
}
