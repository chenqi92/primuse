import Foundation
import GRDB

/// 「仅歌单」的歌(服务端歌单、收藏里有而曲库走查里没有的,见 `CollectionOnlySongStore`)不进分组指纹:
/// 它们变了只把类别对不上的那几行整行重算派生,和 `apply` 走同一条增量路,不整库重建。
///
/// 以前它们算在指纹里,收藏或歌单同步每放掉、加回一批仅歌单的歌,整库就重建一遍:81 万首的库上一遍要半个多小时,
/// 其间目录读冻结(扫描等不到目录安定而报错)、冻结的读快照挡着检查点,预写日志涨到十几 GB,
/// 进程被杀后下次打开要在主线程上把它读一遍(启动被看门狗杀)。
extension LibraryCatalog {
    /// 认作「就是按这份输入建的」的指纹:新指纹;1.15.1 及以前把仅歌单 id 也算进去的旧指纹——按当前这份仅歌单 id 算的,
    /// 和按目录里此刻是仅歌单的那几行算的(上次整库重建用的就是它们)。
    static func acceptedGroupingFingerprints(
        for configuration: LibraryGroupingConfiguration, in db: Database, albumGroupingVersion: Int? = nil
    ) throws -> Set<String> {
        func fingerprint(_ ids: Set<String>) -> String {
            configuration.legacyFingerprint(collectionOnlySongIDs: ids, albumGroupingVersion: albumGroupingVersion)
        }
        var accepted: Set<String> = [
            fingerprint([]), fingerprint(configuration.classification.collectionOnlySongIDs),
        ]
        let stored = Set(try String.fetchAll(
            db, sql: "SELECT id FROM song WHERE kind = ?", arguments: [LibraryCatalogContentKind.collectionOnly.rawValue]
        ))
        if !stored.isEmpty {
            accepted.insert(fingerprint(stored))
        }
        return accepted
    }

    /// 目录里的分组是按这份输入建的(没有做到一半的整库重建、没有没判完的文件夹标签、指纹认得)时返回 true,把旧指纹换记成
    /// 新指纹,并记下此刻的文件夹标签(下次只换标签时才比得出换了哪几处)。
    func recordGroupingIfCurrent(
        _ configuration: LibraryGroupingConfiguration, previous: LibraryGroupingConfiguration, in db: Database
    ) throws -> Bool {
        guard try Self.metaValue(MetaKey.groupingRebuildPhase, in: db) == nil,
              let stored = try Self.metaValue(MetaKey.groupingFingerprint, in: db) else { return false }
        if try !Self.acceptedGroupingFingerprints(for: configuration, in: db).contains(stored) {
            let paths = try Self.folderTagLedger(in: db)?.catalogPathSourceIDs ?? previous.classification.catalogPathSourceIDs
            guard try Self.onlyUnneededBookPathsChanged(configuration, previousIDs: paths, stored: stored, in: db)
            else { return false }
        }
        if stored != configuration.fingerprint {
            try Self.setMeta(MetaKey.groupingFingerprint, configuration.fingerprint, in: db)
        }
        try Self.noteFolderTags(of: configuration, in: db)
        return true
    }

    /// 仅歌单的歌变了:只把类别和当前输入对不上的行(该是仅歌单而不是的、不该是而是的)整行重算派生,不整库重建。
    /// 候选只有「该是仅歌单的」与「现在是仅歌单的」两小撮,按 id 和类别索引点查。有做到一半的整库重建时什么也不做
    /// (重建按当前输入重算每一行,做完再来一遍)。返回改了的行;一行也没改时为 nil。
    @discardableResult
    public func reconcileCollectionOnlyKinds() throws -> LibraryCatalogChangeSummary? {
        let configuration = groupingConfiguration
        let collectionOnly = LibraryCatalogContentKind.collectionOnly.rawValue
        let result = try pool.write { db -> (LibraryCatalogChangeSummary, LibraryCatalogWriteWork)? in
            guard try Self.metaValue(MetaKey.groupingRebuildPhase, in: db) == nil else { return nil }
            var candidates = Set(try String.fetchAll(
                db, sql: "SELECT id FROM song WHERE kind = ?", arguments: [collectionOnly]
            ))
            candidates.formUnion(configuration.classification.collectionOnlySongIDs)
            guard !candidates.isEmpty else { return nil }
            let byID = try db.cachedStatement(sql: """
                SELECT \(LibraryCatalogSongCodec.selectColumns), song.kind \(LibraryCatalogSongCodec.selectFrom) WHERE song.id = ?
                """)
            var mismatched: [Song] = []
            for id in candidates.sorted() {
                guard let row = try Row.fetchOne(byID, arguments: [id]) else { continue }
                let song = try LibraryCatalogSongCodec.decode(row)
                let storedKind: Int = row[LibraryCatalogSongCodec.Column.extra + 1]
                if storedKind != GroupingMaintenance.contentKind(of: song, configuration: configuration) {
                    mismatched.append(song)
                }
            }
            guard !mismatched.isEmpty else { return nil }
            var context = try SongWriteContext(db: db)
            var grouping = GroupingMaintenance(db: db, configuration: configuration)
            var updated = ContiguousArray<Int32>()
            for row in try context.prepare(mismatched.map(\.withoutAppliedPlaybackRange), configuration: configuration) {
                if case .updated(let rowid) = try context.upsert(row, grouping: &grouping, force: true) {
                    updated.append(try Self.rowid32(rowid))
                }
            }
            grouping.work.rowsWritten += updated.count
            try grouping.flush()
            let revision = try Self.bumpRevision(in: db, discoveryRelevant: context.discoveryInputsChanged, albumCreditRelevant: false)
            try Self.bumpSongsContentRevision(in: db)
            try Self.trimChangeFeed(in: db)
            let summary = LibraryCatalogChangeSummary(
                revision: revision, insertedRowids: [], updatedRowids: updated, deletedRowids: [], unchangedCount: 0
            )
            return (summary, grouping.work)
        }
        guard let result else { return nil }
        recordWriteWork(result.1)
        return result.0
    }
}
