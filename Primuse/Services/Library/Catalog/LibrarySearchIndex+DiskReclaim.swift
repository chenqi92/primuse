import Foundation
import GRDB
import PrimuseKit

extension LibrarySearchIndex {
    /// 从索引里删行时一笔事务删几行。一行要从四张全文表和状态表里各删一次，碰到的页很散；一笔多删些，同一页只写一次。
    /// 按 24 万行的索引量过：每笔 512 行时每行写 15.6 KiB，4,096 行时 10.8 KiB。删行不用算拼音，一笔仍然很快。
    static let metadataRemovalBatchSize = 4_096

    func databaseDirectoryURL() -> URL {
        #if os(tvOS)
        let base = fileManager.primuseDirectoryURL(for: .cachesDirectory)
        #else
        let base = fileManager.primuseDirectoryURL(for: .applicationSupportDirectory)
        #endif
        return storageDirectory ?? base.appendingPathComponent("Primuse", isDirectory: true)
    }

    func openDatabaseIfNeeded() -> DatabasePool? {
        switch databaseState {
        case .ready(let pool):
            return pool
        case .unavailable:
            return nil
        case .unopened:
            do {
                let directory = databaseDirectoryURL()
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                // 异步读主要用于增量索引和恢复，连接池等待队列和后台写入任务用同一优先级。
                var configuration = Configuration()
                configuration.qos = .utility
                let pool = try DatabasePool(
                    path: directory.appendingPathComponent("library-search.sqlite").path,
                    configuration: configuration
                )
                try? Self.applyJournalLimit(to: pool)
                try Self.migrate(pool)
                // 专辑、艺人文本按搜索页实例分开存,上一次运行留下的作废,曲库目录那份留着;没有要清的不开写事务。
                try LibraryCollectionSearchStore.removeLeftoverRows(in: pool)
                databaseState = .ready(pool)
                return pool
            } catch {
                databaseState = .unavailable
                plog("🔎 Search index unavailable: \(error.localizedDescription)")
                return nil
            }
        }
    }

    /// 搜索库此刻能不能整理:库已经存在、没在做(或欠着)索引准备。在 actor 上问一下就走,压实本身不在 actor 里做
    /// (一次 `VACUUM` 可能几分钟,放在 actor 里搜索会一直排队)。
    func diskReclaimTarget() -> DatabasePool? {
        guard !isPreparing, !Self.isPreparationPending() else { return nil }
        if case .unopened = databaseState {
            let path = databaseDirectoryURL().appendingPathComponent("library-search.sqlite").path
            guard fileManager.fileExists(atPath: path) else { return nil }
        }
        return dbPool
    }

    /// 写连接上的日志上限:逐连接的设置,所以对写连接设一次。
    nonisolated static func applyJournalLimit(to pool: DatabasePool) throws {
        try pool.writeWithoutTransaction { db in try SQLiteDiskReclaim.applyJournalSizeLimit(on: db) }
    }

    func hasStoredCollectionSearchRows() throws -> Bool {
        guard let pool = dbPool else { return false }
        return try pool.read { try LibraryCollectionSearchStore.hasStoredRows(in: $0) }
    }

    func makeCollectionSearchIndex() -> LibraryCatalogSearchIndex? {
        guard let pool = dbPool else { return nil }
        return LibraryCatalogSearchIndex(database: pool)
    }

    static func migrate(_ pool: DatabasePool) throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration(baseSchemaVersion) { db in
            try db.create(table: "metadataSearchState") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("songID", .text).notNull().unique()
                t.column("fingerprint", .text).notNull()
            }
            try db.create(virtualTable: "metadataLexicalFts", using: FTS5()) { t in
                t.tokenizer = FTS5TokenizerDescriptor(components: ["trigram"])
                t.column("title")
                t.column("artist")
                t.column("album")
                t.column("genre")
            }
            try db.create(virtualTable: "metadataPinyinFts", using: FTS5()) { t in
                t.tokenizer = .unicode61()
                t.prefixes = [1, 2, 3, 4]
                t.column("title")
                t.column("artist")
                t.column("album")
                t.column("initials")
                t.column("compact")
            }

            try db.create(table: "lyricsSearchDocuments") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("songID", .text).notNull().unique()
                t.column("signature", .text).notNull()
                t.column("originalText", .text).notNull()
                t.column("pinyinText", .text).notNull()
                t.column("compactPinyin", .text).notNull()
                t.column("initials", .text).notNull()
                t.column("timestamps", .blob).notNull()
            }
            try db.create(virtualTable: "lyricsOriginalFts", using: FTS5()) { t in
                t.tokenizer = FTS5TokenizerDescriptor(components: ["trigram"])
                t.column("originalText")
            }
            try db.create(virtualTable: "lyricsPinyinFts", using: FTS5()) { t in
                t.tokenizer = .unicode61()
                t.prefixes = [2, 3, 4]
                t.column("pinyinText")
                t.column("compactPinyin")
                t.column("initials")
            }
        }
        migrator.registerMigration(substringSchemaVersion) { db in
            try db.create(virtualTable: "metadataPinyinSubstringFts", using: FTS5()) { t in
                t.tokenizer = FTS5TokenizerDescriptor(components: ["trigram"])
                t.column("compact")
                t.column("initials")
            }
            try db.create(virtualTable: "lyricsPinyinSubstringFts", using: FTS5()) { t in
                t.tokenizer = FTS5TokenizerDescriptor(components: ["trigram"])
                t.column("compactPinyin")
                t.column("initials")
            }
            try db.execute(sql: """
                INSERT INTO metadataPinyinSubstringFts (rowid, compact, initials)
                SELECT rowid, compact, initials FROM metadataPinyinFts
                """)
            try db.execute(sql: """
                INSERT INTO lyricsPinyinSubstringFts (rowid, compactPinyin, initials)
                SELECT rowid, compactPinyin, initials FROM lyricsPinyinFts
                """)
        }
        migrator.registerMigration(externalContentSchemaVersion) { db in
            for table in ["lyricsOriginalFts", "lyricsPinyinFts", "lyricsPinyinSubstringFts"] {
                for suffix in ["ai", "ad", "au"] {
                    try db.execute(sql: "DROP TRIGGER IF EXISTS \"__\(table)_\(suffix)\"")
                }
                try db.execute(sql: "DROP TABLE IF EXISTS \"\(table)\"")
            }
            try db.create(virtualTable: "lyricsOriginalFts", using: FTS5()) { t in
                t.tokenizer = FTS5TokenizerDescriptor(components: ["trigram"])
                t.synchronize(withTable: "lyricsSearchDocuments")
                t.column("originalText")
            }
            try db.create(virtualTable: "lyricsPinyinFts", using: FTS5()) { t in
                t.tokenizer = .unicode61()
                t.prefixes = [2, 3, 4]
                t.synchronize(withTable: "lyricsSearchDocuments")
                t.column("pinyinText")
                t.column("compactPinyin")
                t.column("initials")
            }
            try db.create(virtualTable: "lyricsPinyinSubstringFts", using: FTS5()) { t in
                t.tokenizer = FTS5TokenizerDescriptor(components: ["trigram"])
                t.synchronize(withTable: "lyricsSearchDocuments")
                t.column("compactPinyin")
                t.column("initials")
            }
            try db.create(table: "searchIndexMaintenance", ifNotExists: true) { t in
                t.column("key", .text).primaryKey()
            }
            try db.execute(
                sql: "INSERT OR IGNORE INTO searchIndexMaintenance (key) VALUES ('vacuum_v3')"
            )
        }
        migrator.registerMigration(displayPathSchemaVersion) { db in
            try db.create(virtualTable: "metadataPathFts", using: FTS5()) { t in
                t.tokenizer = FTS5TokenizerDescriptor(components: ["trigram"])
                t.column("path")
            }
            maintenanceDefaults.set(true, forKey: preparationPendingKey)
        }
        migrator.registerMigration(incrementalAllSongsSchemaVersion) { _ in
            maintenanceDefaults.set(true, forKey: preparationPendingKey)
        }
        migrator.registerMigration("v6_server_reported_song_paths") { _ in
            maintenanceDefaults.removeObject(forKey: reportedPathsPreparedKey)
        }
        migrator.registerMigration(collectionSearchSchemaVersion) { db in
            try LibraryCollectionSearchStore.createTables(in: db)
        }
        migrator.registerMigration(catalogCursorSchemaVersion) { db in
            try db.execute(sql: """
                CREATE TABLE catalogChangeCursor (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    epoch TEXT NOT NULL,
                    seq INTEGER NOT NULL
                )
                """)
        }
        try migrator.migrate(pool)
        let needsVacuum = try pool.read { db in
            try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM searchIndexMaintenance WHERE key = 'vacuum_v3')"
            ) ?? false
        }
        if needsVacuum {
            try pool.writeWithoutTransaction { db in
                try db.execute(sql: "VACUUM")
                try db.execute(sql: "DELETE FROM searchIndexMaintenance WHERE key = 'vacuum_v3'")
            }
        }
    }
}
