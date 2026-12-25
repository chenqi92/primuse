#if os(tvOS)
import Foundation
import PrimuseKit
import SQLite3

private let topologySQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Off-main SQLite persistence for opaque-ID cloud-drive folder topologies
/// (file parents, directory parents, and display names).
/// Eliminates synchronous `@MainActor` JSON decoding at launch and avoids keeping
/// three duplicate whole-library dictionaries resident on `TVStore`.
actor TVCloudFolderTopologyStore {
    struct Snapshot: Sendable, Equatable {
        let albumArtistIndex: AlbumArtistFolderIndex
        let spokenWordTopologies: [String: SpokenWordFolderTopology]
        let hasEntries: Bool
    }

    private enum Kind: Int32 {
        case fileParent = 0
        case directoryParent = 1
        case itemName = 2
    }

    private let directoryURL: URL
    private let databaseURL: URL
    nonisolated(unsafe) private var db: OpaquePointer?
    private var didMigrateLegacyJSON = false

    init(directoryURL: URL) {
        self.directoryURL = directoryURL
        self.databaseURL = directoryURL.appendingPathComponent("tv-folder-topology.sqlite")
    }

    deinit {
        if let db { sqlite3_close_v2(db) }
    }

    private var legacyFileParentsURL: URL { directoryURL.appendingPathComponent("album-artist-folders.json") }
    private var legacyDirectoryParentsURL: URL { directoryURL.appendingPathComponent("folder-directory-parents.json") }
    private var legacyItemNamesURL: URL { directoryURL.appendingPathComponent("folder-item-names.json") }

    private func openIfNeeded(creating: Bool) -> OpaquePointer? {
        if let db { return db }
        if !creating && !FileManager.default.fileExists(atPath: databaseURL.path) { return nil }
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let flags = (creating ? (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) : SQLITE_OPEN_READWRITE) | SQLITE_OPEN_FULLMUTEX
        var handle: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            return nil
        }
        sqlite3_busy_timeout(handle, 3_000)
        let ddl = """
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS tvCloudTopology (
                sourceID TEXT NOT NULL,
                kind INTEGER NOT NULL,
                itemKey TEXT NOT NULL,
                value TEXT NOT NULL,
                PRIMARY KEY (sourceID, kind, itemKey)
            );
            CREATE INDEX IF NOT EXISTS tvCloudTopology_source_kind
                ON tvCloudTopology(sourceID, kind);
            """
        guard sqlite3_exec(handle, ddl, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close_v2(handle)
            return nil
        }
        db = handle
        return handle
    }

    private func migrateLegacyJSONIfPresent() {
        guard !didMigrateLegacyJSON else { return }
        didMigrateLegacyJSON = true
        let legacyURLs: [(Kind, URL)] = [
            (.fileParent, legacyFileParentsURL),
            (.directoryParent, legacyDirectoryParentsURL),
            (.itemName, legacyItemNamesURL),
        ]
        let existing = legacyURLs.filter { FileManager.default.fileExists(atPath: $0.1.path) }
        guard !existing.isEmpty else { return }
        autoreleasepool {
            guard let handle = openIfNeeded(creating: true) else { return }
            guard sqlite3_exec(handle, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { return }
            let decoder = JSONDecoder()
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(
                handle,
                "INSERT OR IGNORE INTO tvCloudTopology (sourceID, kind, itemKey, value) VALUES (?, ?, ?, ?)",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK else {
                sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
                return
            }
            for (kind, url) in existing {
                guard let data = try? Data(contentsOf: url),
                      let nested = try? decoder.decode([String: [String: String]].self, from: data) else {
                    continue
                }
                for (sourceID, entries) in nested {
                    for (itemKey, value) in entries {
                        sqlite3_reset(stmt)
                        sqlite3_clear_bindings(stmt)
                        sqlite3_bind_text(stmt, 1, sourceID, -1, topologySQLiteTransient)
                        sqlite3_bind_int(stmt, 2, kind.rawValue)
                        sqlite3_bind_text(stmt, 3, itemKey, -1, topologySQLiteTransient)
                        sqlite3_bind_text(stmt, 4, value, -1, topologySQLiteTransient)
                        _ = sqlite3_step(stmt)
                    }
                }
            }
            guard sqlite3_exec(handle, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
                return
            }
            for (_, url) in existing {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    func hydrate(
        liveSourceIDs: Set<String>,
        rootNames: [String: [String: String]]
    ) -> Snapshot {
        migrateLegacyJSONIfPresent()
        guard let handle = openIfNeeded(creating: false) else {
            return Snapshot(albumArtistIndex: AlbumArtistFolderIndex(parentsBySource: [:]),
                            spokenWordTopologies: [:], hasEntries: false)
        }
        pruneDeadSources(keeping: liveSourceIDs, in: handle)
        return buildSnapshot(in: handle, rootNames: rootNames)
    }

    func record(
        sourceID: String,
        index: [String: SourceSyncIndexedItem],
        isCompleteListing: Bool,
        liveSourceIDs: Set<String>,
        rootNames: [String: [String: String]]
    ) -> Snapshot {
        migrateLegacyJSONIfPresent()
        let fileParents = AlbumArtistFolderIndex.parents(fromSyncIndex: index)
        let dirParents = SpokenWordFolderTopology.directoryParents(fromSyncIndex: index)
        let itemNames = SpokenWordFolderTopology.names(fromSyncIndex: index)

        let hasData = !fileParents.isEmpty || !dirParents.isEmpty || !itemNames.isEmpty
        guard let handle = openIfNeeded(creating: hasData) else {
            return Snapshot(albumArtistIndex: AlbumArtistFolderIndex(parentsBySource: [:]),
                            spokenWordTopologies: [:], hasEntries: false)
        }
        if sqlite3_exec(handle, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK {
            if isCompleteListing || !liveSourceIDs.contains(sourceID) {
                deleteRows(forSourceID: sourceID, in: handle)
            }
            if liveSourceIDs.contains(sourceID) {
                upsert(kind: .fileParent, sourceID: sourceID, entries: fileParents, in: handle)
                upsert(kind: .directoryParent, sourceID: sourceID, entries: dirParents, in: handle)
                upsert(kind: .itemName, sourceID: sourceID, entries: itemNames, in: handle)
            }
            _ = sqlite3_exec(handle, "COMMIT", nil, nil, nil)
        }
        pruneDeadSources(keeping: liveSourceIDs, in: handle)
        return buildSnapshot(in: handle, rootNames: rootNames)
    }

    func removeSources(
        _ sourceIDs: Set<String>,
        rootNames: [String: [String: String]]
    ) -> Snapshot {
        migrateLegacyJSONIfPresent()
        guard !sourceIDs.isEmpty, let handle = openIfNeeded(creating: false) else {
            return Snapshot(albumArtistIndex: AlbumArtistFolderIndex(parentsBySource: [:]),
                            spokenWordTopologies: [:], hasEntries: false)
        }
        if sqlite3_exec(handle, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK {
            for id in sourceIDs { deleteRows(forSourceID: id, in: handle) }
            _ = sqlite3_exec(handle, "COMMIT", nil, nil, nil)
        }
        return buildSnapshot(in: handle, rootNames: rootNames)
    }

    func topologies(rootNames: [String: [String: String]]) -> [String: SpokenWordFolderTopology] {
        migrateLegacyJSONIfPresent()
        guard let handle = openIfNeeded(creating: false) else { return [:] }
        return buildSnapshot(in: handle, rootNames: rootNames).spokenWordTopologies
    }

    func closeHandle() {
        guard let handle = db else { return }
        sqlite3_close_v2(handle)
        db = nil
    }

    private func deleteRows(forSourceID sourceID: String, in handle: OpaquePointer) {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(handle, "DELETE FROM tvCloudTopology WHERE sourceID = ?", -1, &stmt, nil) == SQLITE_OK else {
            return
        }
        sqlite3_bind_text(stmt, 1, sourceID, -1, topologySQLiteTransient)
        _ = sqlite3_step(stmt)
    }

    private func upsert(kind: Kind, sourceID: String, entries: [String: String], in handle: OpaquePointer) {
        guard !entries.isEmpty else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(
            handle,
            "INSERT OR REPLACE INTO tvCloudTopology (sourceID, kind, itemKey, value) VALUES (?, ?, ?, ?)",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK else { return }
        for (itemKey, value) in entries {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, sourceID, -1, topologySQLiteTransient)
            sqlite3_bind_int(stmt, 2, kind.rawValue)
            sqlite3_bind_text(stmt, 3, itemKey, -1, topologySQLiteTransient)
            sqlite3_bind_text(stmt, 4, value, -1, topologySQLiteTransient)
            _ = sqlite3_step(stmt)
        }
    }

    private func pruneDeadSources(keeping liveSourceIDs: Set<String>, in handle: OpaquePointer) {
        var stmt: OpaquePointer?
        var dead: [String] = []
        if sqlite3_prepare_v2(handle, "SELECT DISTINCT sourceID FROM tvCloudTopology", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let ptr = sqlite3_column_text(stmt, 0) {
                    let id = String(cString: ptr)
                    if !liveSourceIDs.contains(id) { dead.append(id) }
                }
            }
        }
        sqlite3_finalize(stmt)
        guard !dead.isEmpty else { return }
        if sqlite3_exec(handle, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK {
            for id in dead { deleteRows(forSourceID: id, in: handle) }
            _ = sqlite3_exec(handle, "COMMIT", nil, nil, nil)
        }
    }

    private func buildSnapshot(
        in handle: OpaquePointer,
        rootNames: [String: [String: String]]
    ) -> Snapshot {
        var fileParents: [String: [String: String]] = [:]
        var dirParents: [String: [String: String]] = [:]
        var itemNames: [String: [String: String]] = [:]
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(
            handle,
            "SELECT sourceID, kind, itemKey, value FROM tvCloudTopology",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK else {
            return Snapshot(albumArtistIndex: AlbumArtistFolderIndex(parentsBySource: [:]),
                            spokenWordTopologies: [:], hasEntries: false)
        }
        var rowCount = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let sourcePtr = sqlite3_column_text(stmt, 0),
                  let keyPtr = sqlite3_column_text(stmt, 2),
                  let valuePtr = sqlite3_column_text(stmt, 3) else { continue }
            let sourceID = String(cString: sourcePtr)
            let kind = sqlite3_column_int(stmt, 1)
            let itemKey = String(cString: keyPtr)
            let value = String(cString: valuePtr)
            rowCount += 1
            switch kind {
            case Kind.fileParent.rawValue:
                fileParents[sourceID, default: [:]][itemKey] = value
            case Kind.directoryParent.rawValue:
                dirParents[sourceID, default: [:]][itemKey] = value
            case Kind.itemName.rawValue:
                itemNames[sourceID, default: [:]][itemKey] = value
            default:
                break
            }
        }
        var topologies: [String: SpokenWordFolderTopology] = [:]
        topologies.reserveCapacity(fileParents.count)
        for (sourceID, files) in fileParents {
            topologies[sourceID] = SpokenWordFolderTopology(
                fileParents: files,
                directoryParents: dirParents[sourceID] ?? [:],
                names: itemNames[sourceID] ?? [:],
                rootNames: rootNames[sourceID] ?? [:]
            )
        }
        return Snapshot(
            albumArtistIndex: AlbumArtistFolderIndex(parentsBySource: fileParents),
            spokenWordTopologies: topologies,
            hasEntries: rowCount > 0
        )
    }
}
#endif
