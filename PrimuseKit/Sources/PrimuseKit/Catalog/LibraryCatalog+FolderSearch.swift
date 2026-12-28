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

            let allRowids = Array(Set(directRowids + subRowids))
            let hydrated = allRowids.isEmpty ? [:] : try Self.songsByRowid(allRowids, in: db)

            let directSongs = directRowids.compactMap { hydrated[$0] }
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
    }

    private static func escapeLikePattern(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    private static func relativeSubfolderPath(_ folderPath: String, under base: String) -> String {
        let normalizedPath = Self.normalizedDirectory(folderPath)
        guard !base.isEmpty else { return normalizedPath }
        let prefix = base + "/"
        if normalizedPath.hasPrefix(prefix) {
            return String(normalizedPath.dropFirst(prefix.count))
        }
        return normalizedPath
    }
}
