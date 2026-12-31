import Foundation
import GRDB
import os
import SQLite3

extension LibraryCatalog {
    /// 换分组输入。与上次重建时的指纹相同(仅歌单的歌不算,见 `reconcileCollectionOnlyKinds`)就只改仅歌单那几行;只换了
    /// 文件夹标签时只重判那些文件夹里的歌(`reclassifyTaggedFolders`);否则整库重建(可取消、可续;`restBetweenBatches`
    /// 见 `rebuildGrouping`)。
    public func setGroupingConfiguration(
        _ configuration: LibraryGroupingConfiguration,
        isCancelled: @Sendable () -> Bool = { false },
        restBetweenBatches: () -> Void = {}
    ) throws {
        let previous = groupingConfiguration
        replaceGroupingConfiguration(configuration)
        if try pool.write({ db in
            try recordGroupingIfCurrent(configuration, previous: previous, in: db)
                || upgradeSingleGrouping(configuration, in: db, isCancelled: isCancelled)
        }) {
            try reconcileCollectionOnlyKinds()
            return
        }
        if try reclassifyTaggedFolders(
            to: configuration, previous: previous, isCancelled: isCancelled, restBetweenBatches: restBetweenBatches
        ) != nil {
            try reconcileCollectionOnlyKinds()
            return
        }
        try rebuildGrouping(isCancelled: isCancelled, restBetweenBatches: restBetweenBatches)
    }

    /// 只有专辑推断从 v2 变到 v3 时，按行号分批找出可能误合并的标题。不同歌手被
    /// 归到同一张专辑，至少有一首歌的署名与专辑不同。整组重判，保留真正的合辑。
    private func upgradeSingleGrouping(
        _ configuration: LibraryGroupingConfiguration, in db: Database, isCancelled: () -> Bool
    ) throws -> Bool {
        guard configuration.artistNames.albumGroupingVersion == 3,
              try Self.metaValue(MetaKey.groupingRebuildPhase, in: db) == nil,
              let stored = try Self.metaValue(MetaKey.groupingFingerprint, in: db),
              try Self.acceptedGroupingFingerprints(for: configuration, in: db, albumGroupingVersion: 2)
                .contains(stored) else { return false }

        var grouping = GroupingMaintenance(db: db, configuration: configuration)
        let sources = try grouping.allSources()
        let candidates = try db.cachedStatement(sql: """
            SELECT s.rowid, s.titleHash, s.title, s.albumTitle
              FROM song s JOIN album a ON a.key = s.effectiveAlbumRef
             WHERE s.rowid > ? AND s.titleHash IS NOT NULL AND s.artistName IS NOT a.artistName
             ORDER BY s.rowid LIMIT ?
            """)
        var after: Int64 = 0
        while true {
            if isCancelled() { throw LibraryCatalogError.cancelled }
            let rows = try Row.fetchAll(candidates, arguments: [after, LibraryScale.importBatchSize])
            guard let last = rows.last else { break }
            after = last[0]
            var titles = Set<Int64>()
            for row in rows where AlbumArtistInferencePolicy.matchesSingleTitle(row[2], albumTitle: row[3]) {
                titles.insert(row[1])
            }
            for hash in titles.sorted() {
                if isCancelled() { throw LibraryCatalogError.cancelled }
                let tracks = try grouping.fetchGroupingRows(where: "s.titleHash = ?", arguments: [hash])
                try grouping.applyAlbumIdentities(to: tracks, sources: sources, upgradingSingles: true)
            }
            try grouping.flush()
        }
        try Self.setMeta(MetaKey.groupingFingerprint, configuration.fingerprint, in: db)
        try Self.noteFolderTags(of: configuration, in: db)
        if grouping.work.rowsWritten > 0 { try Self.bumpRevision(in: db, albumCreditRelevant: false) }
        return true
    }

    /// 目录里的分组正是按这份输入建的(指纹认得、没有做到一半的整库重建)时,把它记成当前输入并返回 true;
    /// 只可能写 meta(旧指纹换记成新指纹、头一次记下文件夹标签)。仅歌单那几行的类别不在这里改,接着调
    /// `reconcileCollectionOnlyKinds`。不是时什么都不动、返回 false(之后要用 `setGroupingConfiguration`)。
    /// 曲库还没发布、手上只有预估的输入时用:预估与目录里的一致才敢照着它写派生。
    public func adoptGroupingConfigurationIfCurrent(_ configuration: LibraryGroupingConfiguration) throws -> Bool {
        let previous = groupingConfiguration
        guard try pool.write({ db in try recordGroupingIfCurrent(configuration, previous: previous, in: db) }) else { return false }
        replaceGroupingConfiguration(configuration)
        return true
    }

    /// 按需续上没做完的整库重建;没有就直接返回。
    public var groupingNeedsRebuild: Bool {
        get throws {
            try pool.read { db in
                guard try Self.metaValue(MetaKey.groupingRebuildPhase, in: db) == nil,
                      let stored = try Self.metaValue(MetaKey.groupingFingerprint, in: db) else { return true }
                return try !Self.acceptedGroupingFingerprints(for: groupingConfiguration, in: db).contains(stored)
            }
        }
    }

    /// 整库分组重建完成的代数(`grouping.generation`),未整库重建过时为 0。
    public func groupingGeneration() throws -> Int64 {
        try reader.read { db in
            try Self.metaValue(MetaKey.groupingGeneration, in: db).flatMap(Int64.init) ?? 0
        }
    }

    enum RebuildPhase: String {
        case rows, authority, titles, assign, artists, finish
    }

    /// 整库重建时专辑归属先记在这张表里,最后按行号顺序一次回写歌曲表(按标题顺序直接回写
    /// 会把歌曲表的页反复写很多遍)。
    static let albumAssignmentTable = "groupingAlbumAssignment"

    /// 整库重建分组派生:逐行派生 → 文件夹计数与目录权威 → 按标题推断并聚合专辑 → 回写专辑归属
    /// → 艺人 → 统计/书。每批一个写事务,批间检查取消;进度记在 meta,被杀或取消后下次从断点继续。
    /// 每批按标题边界切,内存以一批(约 `LibraryScale.importBatchSize` 行,或最大的单个标题)为界。
    /// `isCancelled` 会在按标题多核分片时从工作线程上调用(经 `checkCancelled` 串行化),所以是 `@Sendable` 的。
    /// `restBetweenBatches` 只在两批之间、没有开着的写事务时在调用方的线程上调用:要歇一歇就歇在这里。`isCancelled`
    /// 里不能歇,按标题那一步在写事务里也会问它,歇着的时候别的写入进不来,App 被挂起时还占着写锁。
    public func rebuildGrouping(
        isCancelled: @Sendable () -> Bool = { false },
        restBetweenBatches: () -> Void = {}
    ) throws {
        let configuration = groupingConfiguration
        let fingerprint = configuration.fingerprint
        var (phase, cursor): (RebuildPhase, String) = try pool.write { db in
            // 1.15.1 及以前开始的重建标的是旧指纹:其余输入一样就接着做,做完再改仅歌单那几行。
            let accepted = try Self.acceptedGroupingFingerprints(for: configuration, in: db)
            let rebuildingFor = try Self.metaValue(MetaKey.groupingRebuildPhase, in: db)
                .flatMap { value -> (RebuildPhase, String)? in
                    let parts = value.split(separator: "\u{1}", maxSplits: 1).map(String.init)
                    guard parts.count == 2, accepted.contains(parts[1]), let phase = RebuildPhase(rawValue: parts[0]) else { return nil }
                    return (phase, try Self.metaValue(MetaKey.groupingRebuildCursor, in: db) ?? "")
                }
            if let rebuildingFor { return rebuildingFor }
            try Self.clearGrouping(in: db)
            for index in LibraryCatalogSchema.groupingIndexes {
                try db.execute(sql: "DROP INDEX IF EXISTS \(index.name)")
            }
            try Self.setMeta(MetaKey.groupingRebuildPhase, "\(RebuildPhase.rows.rawValue)\u{1}\(fingerprint)", in: db)
            try Self.setMeta(MetaKey.groupingRebuildCursor, "", in: db)
            return (.rows, "")
        }

        func advance(to next: RebuildPhase, in db: Database) throws {
            try Self.setMeta(MetaKey.groupingRebuildPhase, "\(next.rawValue)\u{1}\(fingerprint)", in: db)
            try Self.setMeta(MetaKey.groupingRebuildCursor, "", in: db)
            phase = next
            cursor = ""
        }

        let refs = CatalogRefCache()
        let memo = GroupingMaintenance.RowValueMemo()
        // 多核分片的各片都会来问;锁里串行调 `isCancelled`,问到一次取消就记住。
        let cancelledLatch = OSAllocatedUnfairLock(initialState: false)
        @Sendable func checkCancelled() -> Bool {
            cancelledLatch.withLock { latched in
                if latched { return true }
                if isCancelled() {
                    latched = true
                    return true
                }
                return false
            }
        }
        typealias Profile = LibraryCatalogImportProfile
        while true {
            restBetweenBatches()
            if checkCancelled() { throw LibraryCatalogError.cancelled }
            switch phase {
            case .rows:
                try Profile.measure("grouping.rows") { try pool.write { db in
                    let lastRowid = Int64(cursor) ?? 0
                    let rows = try Row.fetchAll(db, sql: """
                        SELECT \(LibraryCatalogSongCodec.selectColumns), song.sourceKey, song.kind, song.folderKey
                        \(LibraryCatalogSongCodec.selectFrom) WHERE song.rowid > ? ORDER BY song.rowid LIMIT ?
                        """, arguments: [lastRowid, LibraryScale.importBatchSize])
                    guard let last = rows.last else {
                        for index in LibraryCatalogSchema.linkIndexes { try LibraryCatalogWalks.createIndex(index.sql, in: db) }
                        return try advance(to: .authority, in: db)
                    }
                    let lastRowidValue: Int64 = last[LibraryCatalogSongCodec.Column.rowid]
                    // 重建中途 `apply` 写过的行:先清掉,这一批统一重写。
                    for table in ["songArtist", "songArtistLookup", "songGenre", "songBook"] {
                        try db.execute(sql: "DELETE FROM \(table) WHERE songRowid > ? AND songRowid <= ?",
                                       arguments: [lastRowid, lastRowidValue])
                    }
                    let songs = try rows.map(LibraryCatalogSongCodec.decode)
                    let values = GroupingMaintenance.rowValues(for: songs, configuration: configuration, memo: memo)
                    var grouping = GroupingMaintenance(db: db, configuration: configuration, refs: refs)
                    grouping.tracksDirty = false
                    let base = LibraryCatalogSongCodec.Column.extra + 1
                    let update = try db.cachedStatement(sql: "UPDATE song SET kind = ?, folderKey = ? WHERE rowid = ?")
                    for (index, row) in rows.enumerated() {
                        let rowid: Int64 = row[LibraryCatalogSongCodec.Column.rowid]
                        let sourceKey: Int64 = row[base]
                        let folderKey = try grouping.folderKey(sourceKey: sourceKey, path: values[index].folderPath)
                        if (row[base + 1] as Int) != values[index].kind || (row[base + 2] as Int64?) != folderKey {
                            try update.execute(arguments: [values[index].kind, folderKey, rowid])
                        }
                        try grouping.writeRow(
                            rowid: rowid, sourceKey: sourceKey, kind: values[index].kind, folderKey: folderKey,
                            directory: nil, titleHash: nil, mayBeInServerAlbum: false, values: values[index]
                        )
                    }
                    cursor = String(lastRowidValue)
                    try Self.setMeta(MetaKey.groupingRebuildCursor, cursor, in: db)
                } }
            case .authority:
                try Profile.measure("grouping.authority") { try pool.write { db in
                    let grouping = GroupingMaintenance(db: db, configuration: configuration, refs: refs)
                    try grouping.recountAllFolders()
                    for row in try Row.fetchAll(db, sql: "SELECT key, usesFolderParents FROM source") {
                        let key: Int64 = row[0]
                        let authority = try GroupingMaintenance.hasDirectoryAuthority(
                            sourceKey: key, usesFolderParents: (row[1] as Int) != 0, in: db
                        )
                        try db.execute(sql: "UPDATE source SET hasDirectoryAuthority = ? WHERE key = ?", arguments: [authority ? 1 : 0, key])
                    }
                    for index in LibraryCatalogSchema.linkIndexes { try LibraryCatalogWalks.createIndex(index.sql, in: db) }
                    try db.execute(sql: """
                        DELETE FROM album; DELETE FROM albumSourceStat; DELETE FROM albumArtistCredit;
                        DROP TABLE IF EXISTS \(Self.albumAssignmentTable);
                        CREATE TABLE \(Self.albumAssignmentTable) (songRowid INTEGER PRIMARY KEY, albumRef INTEGER NOT NULL);
                        """)
                    refs.forgetAlbums()
                    try advance(to: .titles, in: db)
                } }
            case .titles:
                try Profile.measure("grouping.titles") { try pool.write { db in
                    var grouping = GroupingMaintenance(db: db, configuration: configuration, refs: refs)
                    grouping.tracksDirty = false
                    guard try rebuildTitleBatch(
                        after: Int64(cursor), grouping: &grouping, cursor: &cursor, isCancelled: checkCancelled
                    ) else {
                        return try advance(to: .assign, in: db)
                    }
                    try Self.setMeta(MetaKey.groupingRebuildCursor, cursor, in: db)
                } }
            case .assign:
                try Profile.measure("grouping.assign") { try pool.write { db in
                    let lastRowid = Int64(cursor) ?? 0
                    if cursor.isEmpty { try db.execute(sql: "DROP INDEX IF EXISTS \(LibraryCatalogSchema.albumIndex.name)") }
                    let maximum = try Int64.fetchOne(db, sql: "SELECT max(rowid) FROM song") ?? 0
                    guard lastRowid < maximum else {
                        try LibraryCatalogWalks.createIndex(LibraryCatalogSchema.albumIndex.sql, in: db)
                        try db.execute(sql: "DROP TABLE IF EXISTS \(Self.albumAssignmentTable)")
                        return try advance(to: .artists, in: db)
                    }
                    let end = lastRowid + Int64(Self.assignmentBatchSize)
                    try db.execute(sql: """
                        UPDATE song SET effectiveAlbumRef = (
                            SELECT albumRef FROM \(Self.albumAssignmentTable) a WHERE a.songRowid = song.rowid)
                        WHERE rowid > ? AND rowid <= ? AND effectiveAlbumRef IS NOT (
                            SELECT albumRef FROM \(Self.albumAssignmentTable) a WHERE a.songRowid = song.rowid)
                        """, arguments: [lastRowid, end])
                    cursor = String(end)
                    try Self.setMeta(MetaKey.groupingRebuildCursor, cursor, in: db)
                } }
            case .artists:
                try Profile.measure("grouping.artists") { try pool.write { db in
                    var grouping = GroupingMaintenance(db: db, configuration: configuration, refs: refs)
                    try grouping.rebuildAllArtists()
                    try advance(to: .finish, in: db)
                } }
            case .finish:
                try Profile.measure("grouping.finish") { try pool.write { db in
                    var grouping = GroupingMaintenance(db: db, configuration: configuration, refs: refs)
                    try grouping.rebuildAllArtistStats()
                    grouping.dirty.allBooks = true
                    try grouping.rebuildBooks(isCancelled: checkCancelled)
                    try Self.setMeta(MetaKey.groupingFingerprint, fingerprint, in: db)
                    // 整库重建把每张专辑连同发行类别重新写了一遍:不再欠补算。
                    try Self.setMeta(MetaKey.releaseCategories, ReleaseCategoryState.complete.metaValue, in: db)
                    try Self.removeMeta(MetaKey.groupingRebuildPhase, in: db)
                    try Self.removeMeta(MetaKey.groupingRebuildCursor, in: db)
                    try Self.noteFolderTags(of: configuration, in: db)
                    let generation = (try Self.metaValue(MetaKey.groupingGeneration, in: db).flatMap(Int64.init) ?? 0) + 1
                    try Self.setMeta(MetaKey.groupingGeneration, String(generation), in: db)
                    try Self.bumpRevision(in: db, albumCreditRelevant: false)
                } }
                // 接着做的重建前半段可能是按别的仅歌单 id 算的类别。
                try reconcileCollectionOnlyKinds()
                return
            }
        }
    }

    static let assignmentBatchSize = 50_000
    static let titleBatchSize = LibraryScale.importBatchSize

    /// 一批完整的标题(按标题哈希,批尾那个标题整个带上):推断专辑艺人(按标题多核分片)、建专辑行、
    /// 从这批的行直接聚合专辑(一张专辑的歌必在同一个标题里)、记下每首的专辑。没有更多标题时返回 false。
    private func rebuildTitleBatch(
        after previous: Int64?,
        grouping: inout GroupingMaintenance,
        cursor: inout String,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws -> Bool {
        typealias Profile = LibraryCatalogImportProfile
        let db = grouping.db
        let lower = previous == nil ? "s.titleHash IS NOT NULL" : "s.titleHash > ?"
        let lowerArguments = previous.map { StatementArguments([$0]) } ?? StatementArguments()
        // 用游标边读边解码:不先把整批行复制成 `Row`(未优化的编译里逐行复制是这一步的大头)。
        var fields: [LibraryCatalogSongCodec.GroupingFields] = []
        fields.reserveCapacity(Self.titleBatchSize)
        try Profile.measure("titles.read") {
            let end = try Int64.fetchOne(db, sql: """
                SELECT s.titleHash FROM song s WHERE \(lower) ORDER BY s.titleHash LIMIT 1 OFFSET ?
                """, arguments: lowerArguments + StatementArguments([Self.titleBatchSize]))
            let upper = end == nil ? "" : " AND s.titleHash <= ?"
            let batchRows = try Row.fetchCursor(db, sql: """
                SELECT \(LibraryCatalogSongCodec.groupingColumns)
                FROM song s WHERE \(lower)\(upper) ORDER BY s.titleHash, s.rowid
                """, arguments: lowerArguments + (end.map { StatementArguments([$0]) } ?? StatementArguments()))
            while let row = try batchRows.next() {
                fields.append(try LibraryCatalogSongCodec.decodeGroupingFields(row))
            }
        }
        guard !fields.isEmpty else { return false }
        // 按标题哈希切片(标题之间互不影响),多核推断。
        var boundaries: [Int] = [0]
        for index in 1..<fields.count where fields[index].titleHash != fields[index - 1].titleHash {
            boundaries.append(index)
        }
        boundaries.append(fields.count)
        let sources = try grouping.allSources()
        let folderPaths = try grouping.resolveFolderPaths(for: fields)
        let configuration = grouping.configuration
        let targetSlice = max(64, (fields.count + max(1, ProcessInfo.processInfo.activeProcessorCount * 4) - 1)
            / max(1, ProcessInfo.processInfo.activeProcessorCount * 4))
        var chunks: [Range<Int>] = []
        var chunkStart = 0
        for boundary in boundaries.dropFirst() where boundary - chunkStart >= targetSlice || boundary == fields.count {
            chunks.append(chunkStart..<boundary)
            chunkStart = boundary
        }
        let identities = Profile.measure("titles.identities") {
            ParallelSlots<[AlbumGroupingIdentity?]>.map(count: chunks.count, minimumSlice: 1) { [fields, chunks] range, out in
                for chunk in range {
                    if isCancelled() {
                        out.set(chunk, [])
                        continue
                    }
                    out.set(chunk, GroupingMaintenance.albumIdentities(
                        for: fields[chunks[chunk]], sources: sources, folderPaths: folderPaths, configuration: configuration
                    ))
                }
            }.flatMap { $0 }
        }
        if isCancelled() { throw LibraryCatalogError.cancelled }

        let assign = try db.cachedStatement(sql: "INSERT INTO \(Self.albumAssignmentTable) (songRowid, albumRef) VALUES (?, ?)")
        let assignHandle = assign.readyHandle
        let hasCredit = try db.cachedStatement(
            sql: "SELECT 1 FROM songArtist WHERE songRowid = ? AND artistRef = ? LIMIT 1"
        )
        let creditHandle = hasCredit.readyHandle
        var albumOrder: [Int64] = []
        var albumIdentitiesByKey: [Int64: AlbumGroupingIdentity] = [:]
        var members: [Int64: [AlbumMember]] = [:]
        var firstFields: [Int64: LibraryCatalogSongCodec.GroupingFields] = [:]
        var creditedAlbums = Set<Int64>()
        // 一张专辑的歌共用同一个身份:专辑键与专辑艺人引用每个身份只算一次(各要一次 SHA-256)。
        // 键按 UTF-8 字节比,不用 `AlbumGroupingIdentity` 的 `==`(Swift 字符串按规范等价比,
        // 而专辑 id 哈希的是字节:NFC/NFD 两种写法是两张专辑)。首次出现时的写入与原来同序。
        var resolvedIdentities: [AlbumIdentityBytes: (albumKey: Int64, artistRef: Int64)] = [:]
        try Profile.measure("titles.assign") {
            for (index, row) in fields.enumerated() {
                guard let identity = identities[index] else { continue }
                let identityKey = AlbumIdentityBytes(identity)
                let albumKey: Int64
                let artistRef: Int64
                if let resolved = resolvedIdentities[identityKey] {
                    (albumKey, artistRef) = resolved
                } else {
                    let created = try grouping.albumKeyAndArtistRef(for: identity)
                    (albumKey, artistRef) = created
                    resolvedIdentities[identityKey] = created
                }
                CatalogStatement.bindInt(row.rowid, handle: assignHandle, index: 1)
                CatalogStatement.bindInt(albumKey, handle: assignHandle, index: 2)
                try CatalogStatement.execute(assign, in: db)
                if members[albumKey] == nil {
                    albumOrder.append(albumKey)
                    albumIdentitiesByKey[albumKey] = identity
                    firstFields[albumKey] = row
                }
                let isCredited: Bool
                if creditedAlbums.contains(albumKey) {
                    isCredited = true
                } else {
                    sqlite3_bind_int64(creditHandle, 1, row.rowid)
                    sqlite3_bind_int64(creditHandle, 2, artistRef)
                    let code = sqlite3_step(creditHandle)
                    sqlite3_reset(creditHandle)
                    guard code == SQLITE_ROW || code == SQLITE_DONE else {
                        throw DatabaseError(
                            resultCode: ResultCode(rawValue: code),
                            message: String(cString: sqlite3_errmsg(db.sqliteConnection)),
                            sql: hasCredit.sql
                        )
                    }
                    isCredited = code == SQLITE_ROW
                    if isCredited, LibraryCatalogContentKind.isListedInCollections(row.kind) { creditedAlbums.insert(albumKey) }
                }
                let validatedSourceAlbumArtists = AlbumArtistCreditPolicy.validatedSourceArtistNames(
                    songAlbumArtistName: row.albumArtistName,
                    candidate: row.sourceAlbumArtistNames,
                    effectiveAlbumArtistName: identity.artistName
                )
                members[albumKey, default: []].append(AlbumMember(
                    rowid: row.rowid, year: row.year, sourceKey: row.sourceKey, kind: row.kind, duration: row.durationKey,
                    dateAdded: row.dateAdded, credited: isCredited,
                    sourceAlbumArtistNames: validatedSourceAlbumArtists,
                    releaseFlags: grouping.releaseFlags(releaseType: row.releaseType)
                ))
            }
        }
        try Profile.measure("titles.aggregate") {
            for albumKey in albumOrder {
                // 同一标题内按 (标题哈希, 行号) 读出,专辑成员已是库内顺序。
                guard let aggregate = AlbumAggregate(members: members[albumKey] ?? []), let first = firstFields[albumKey] else { continue }
                try grouping.writeAlbumAggregate(
                    key: albumKey, aggregate: aggregate, genre: first.genre, sourceID: sources[first.sourceKey]?.id ?? "",
                    title: albumIdentitiesByKey[albumKey]?.albumTitle ?? "", version: first.albumVersion
                )
                if let sourceArtistNames = aggregate.sourceArtistNames,
                   let identity = albumIdentitiesByKey[albumKey] {
                    let albumID = identity.albumID
                    let artistID = LibraryGroupingReference.hashID(ArtistIdentityPolicy.groupingKey(identity.artistName))
                    let album = Album(
                        id: albumID,
                        title: identity.albumTitle,
                        artistID: artistID,
                        artistName: identity.artistName,
                        sourceArtistNames: sourceArtistNames
                    )
                    try grouping.replaceAlbumArtistCredits(albumKey: albumKey, album: album)
                }
            }
        }
        cursor = String(fields[fields.count - 1].titleHash ?? 0)
        return true
    }

    /// 重建还没做完时有写入:跨行的分组从「目录权威」重来(逐行派生已随写入做好;
    /// 还在逐行阶段时,游标之后的行会被那个阶段重写)。
    static func restartRebuildAfterWrite(in db: Database) throws {
        guard let value = try metaValue(MetaKey.groupingRebuildPhase, in: db) else { return }
        let parts = value.split(separator: "\u{1}", maxSplits: 1).map(String.init)
        guard parts.count == 2, let phase = RebuildPhase(rawValue: parts[0]), phase != .rows else { return }
        try setMeta(MetaKey.groupingRebuildPhase, "\(RebuildPhase.authority.rawValue)\u{1}\(parts[1])", in: db)
        try setMeta(MetaKey.groupingRebuildCursor, "", in: db)
    }

    /// 清空全部分组派生(整库重建从逐行阶段开始时)。
    static func clearGrouping(in db: Database) throws {
        try db.execute(sql: """
            DELETE FROM songArtist; DELETE FROM songArtistLookup; DELETE FROM songGenre;
            DELETE FROM songBook; DELETE FROM book;
            DELETE FROM album; DELETE FROM albumSourceStat; DELETE FROM albumArtistCredit;
            DELETE FROM artist; DELETE FROM artistSourceStat; DELETE FROM artistRef; DELETE FROM genreName;
            UPDATE song SET effectiveAlbumRef = NULL WHERE effectiveAlbumRef IS NOT NULL;
            DROP TABLE IF EXISTS \(albumAssignmentTable);
            """)
    }

    /// 网盘这类按条目 id 寻址的源:文件所在的文件夹不在路径里,由扫描索引给出
    /// (`AlbumArtistFolderIndex`)。传 nil 恢复按路径取目录。只重推断这个源的标题。
    public func setFolderParents(sourceID: String, parents: [String: String]?) throws {
        let configuration = groupingConfiguration
        try pool.write { db in
            var context = try SongWriteContext(db: db)
            let key = try context.sourceKey(for: sourceID)
            try db.execute(sql: "DELETE FROM fileParent WHERE sourceKey = ?", arguments: [key])
            try db.execute(
                sql: "UPDATE source SET usesFolderParents = ? WHERE key = ?",
                arguments: [parents == nil ? 0 : 1, key]
            )
            if let parents {
                let insert = try db.makeStatement(sql: "INSERT INTO fileParent (sourceKey, filePath, parent) VALUES (?, ?, ?)")
                for (path, parent) in parents {
                    try insert.execute(arguments: [
                        key, LibraryCatalogDerivedFields.columnText(path), LibraryCatalogDerivedFields.columnText(parent),
                    ])
                }
                try db.execute(sql: """
                    UPDATE song SET inferenceDirectory = (
                        SELECT parent FROM fileParent WHERE fileParent.sourceKey = song.sourceKey AND fileParent.filePath = song.filePath)
                    WHERE sourceKey = ?
                    """, arguments: [key])
            } else {
                try db.execute(sql: "UPDATE song SET inferenceDirectory = NULL WHERE sourceKey = ?", arguments: [key])
            }
            if try Self.metaValue(MetaKey.groupingRebuildPhase, in: db) != nil {
                try Self.restartRebuildAfterWrite(in: db)
            } else {
                var grouping = GroupingMaintenance(db: db, configuration: configuration)
                grouping.dirty.sources.insert(key)
                for titleHash in try Int64.fetchAll(db, sql: """
                    SELECT DISTINCT titleHash FROM song WHERE sourceKey = ? AND titleHash IS NOT NULL
                    """, arguments: [key]) {
                    grouping.dirty.sourceTitles.insert(GroupingSourceTitle(sourceKey: key, titleHash: titleHash))
                }
                try grouping.flush()
            }
            // 只动推断专辑艺人用的目录列与分组表,歌曲行读进推荐特征表的那几项与类别都不变(R2)。
            try Self.bumpRevision(in: db, discoveryRelevant: false, albumCreditRelevant: false)
        }
    }
}

/// 专辑身份按 UTF-8 字节比较的字典键(专辑 id、艺人 id 都哈希字节)。
private struct AlbumIdentityBytes: Hashable {
    let albumTitle: Data
    let artistName: Data
    let albumVersionKey: Data?

    init(_ identity: AlbumGroupingIdentity) {
        albumTitle = Data(identity.albumTitle.utf8)
        artistName = Data(identity.artistName.utf8)
        albumVersionKey = identity.albumVersionKey.map { Data($0.utf8) }
    }
}
