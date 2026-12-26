import Foundation
import GRDB
import SQLite3

/// 一首歌对它所在专辑的贡献(专辑聚合的输入,按库内顺序)。
struct AlbumMember {
    let rowid: Int64
    let year: Int?
    let sourceKey: Int64
    let kind: Int
    /// `durationKey`:非有限值记 0、负数记 0,与参照实现的 `groupingSanitizedDuration` 一致。
    let duration: Double
    let dateAdded: Double
    /// 这首歌的署名里有专辑艺人(参照实现里这张专辑才算进专辑艺人的专辑数)。标成「不放进资料库」「其他」的不作数。
    let credited: Bool
    /// 已校验过未被推断覆盖的原生多专辑艺人列表。
    let sourceAlbumArtistNames: [String]?
    /// 这首歌的发行类型标签认出的类别(`AlbumReleaseCategoryRule.explicitFlags`)。
    var releaseFlags: AlbumReleaseCategoryRule.Flags = []
}

/// 一张专辑的聚合,与参照实现 `computeAlbumsAndArtists` 逐项同一口径:首首歌按库内顺序,
/// 年份取第一个大于 0 的,时长按库内顺序逐首累加(浮点结果逐位相同)。
struct AlbumAggregate {
    struct StatKey: Hashable {
        let sourceKey: Int64
        let kind: Int
    }

    struct Stat {
        var count = 0
        var duration = 0.0
        var maxDateAdded = -Double.infinity
        /// 这个源、这一类里各首的发行类型标签认出的类别的并集(可见集按启用的源再合)。
        var releaseFlags: AlbumReleaseCategoryRule.Flags = []
    }

    let firstRowid: Int64
    let year: Int?
    let songCount: Int
    let duration: Double
    let ownerCredited: Bool
    let sourceArtistNames: [String]?
    let stats: [(key: StatKey, stat: Stat)]

    init?(members: some Sequence<AlbumMember>) {
        var first: Int64?
        var year: Int?
        var count = 0
        var duration = 0.0
        var credited = false
        var sourceArtistNames: [String]?
        var order: [StatKey] = []
        var stats: [StatKey: Stat] = [:]
        for member in members {
            if first == nil { first = member.rowid }
            if year == nil, let value = member.year, value > 0 { year = value }
            if sourceArtistNames == nil, let names = member.sourceAlbumArtistNames {
                sourceArtistNames = names
            }
            count += 1
            duration += member.duration
            if member.credited, LibraryCatalogContentKind.isListedInCollections(member.kind) { credited = true }
            let key = StatKey(sourceKey: member.sourceKey, kind: member.kind)
            var stat = stats[key] ?? {
                order.append(key)
                return Stat()
            }()
            stat.count += 1
            stat.duration += member.duration
            stat.maxDateAdded = max(stat.maxDateAdded, member.dateAdded)
            stat.releaseFlags.formUnion(member.releaseFlags)
            stats[key] = stat
        }
        guard let first else { return nil }
        firstRowid = first
        self.year = year
        songCount = count
        self.duration = duration
        ownerCredited = credited
        self.sourceArtistNames = sourceArtistNames
        self.stats = order.map { ($0, stats[$0]!) }
    }
}

extension GroupingMaintenance {
    // MARK: - Album artist inference over dirty scopes

    /// 专辑艺人推断只在推断范围之内互相影响:有文件夹的源按(源、目录、标题),没有文件夹的、
    /// 服务器专辑里的按(源、标题),打开合并开关时按标题。只取脏范围里的行(只读推断要的几列),
    /// 一次交给 `AlbumArtistInferencePolicy`,回写 `effectiveAlbumRef`;新旧专辑都记脏。
    mutating func regroupDirtyScopes() throws {
        guard !dirty.scopeSeeds.isEmpty || !dirty.sourceTitles.isEmpty else { return }
        let sources = try allSources()
        let merges = configuration.mergesAcrossFolders
        var titleUnits = Set<Int64>()
        var sourceTitleUnits = Set<GroupingSourceTitle>()
        var unfolderedUnits = Set<GroupingSourceTitle>()
        var folderUnits = Set<GroupingScopeSeed>()
        for unit in dirty.sourceTitles {
            if merges { titleUnits.insert(unit.titleHash) } else { sourceTitleUnits.insert(unit) }
        }
        for (seed, mayBeInServerAlbum) in dirty.scopeSeeds {
            if merges {
                titleUnits.insert(seed.titleHash)
                continue
            }
            let unit = GroupingSourceTitle(sourceKey: seed.sourceKey, titleHash: seed.titleHash)
            guard !sourceTitleUnits.contains(unit) else { continue }
            let authoritative = sources[seed.sourceKey]?.hasDirectoryAuthority ?? false
            if authoritative, seed.directory != nil { folderUnits.insert(seed) }
            if !authoritative || seed.directory == nil || mayBeInServerAlbum { unfolderedUnits.insert(unit) }
        }

        func isFoldered(_ row: LibraryCatalogSongCodec.GroupingFields) -> Bool {
            guard let source = sources[row.sourceKey] else { return false }
            return row.isOutsideServerAlbum && source.hasDirectoryAuthority
                && Self.directory(of: row, source: source) != nil
        }

        if merges {
            try regroupWholeTitles(titleUnits, sources: sources)
            return
        }

        var rows: [LibraryCatalogSongCodec.GroupingFields] = []
        var seen = Set<Int64>()
        for unit in sourceTitleUnits {
            for row in try fetchGroupingRows(where: "s.titleHash = ? AND s.sourceKey = ?", arguments: [unit.titleHash, unit.sourceKey])
            where seen.insert(row.rowid).inserted {
                rows.append(row)
            }
        }
        for unit in unfolderedUnits where !sourceTitleUnits.contains(unit) {
            for row in try fetchGroupingRows(where: "s.titleHash = ? AND s.sourceKey = ?", arguments: [unit.titleHash, unit.sourceKey])
            where !isFoldered(row) && seen.insert(row.rowid).inserted {
                rows.append(row)
            }
        }
        for seed in folderUnits {
            guard let directory = seed.directory,
                  !sourceTitleUnits.contains(GroupingSourceTitle(sourceKey: seed.sourceKey, titleHash: seed.titleHash)) else { continue }
            let fetched: [LibraryCatalogSongCodec.GroupingFields]
            switch directory {
            case .folder(let key):
                let keys = try scopeFolderKeys(for: key, sourceKey: seed.sourceKey, sourceID: sources[seed.sourceKey]?.id)
                if keys.count == 1 {
                    fetched = try fetchGroupingRows(where: "s.folderKey = ? AND s.titleHash = ?", arguments: [keys[0], seed.titleHash])
                } else {
                    var arguments = StatementArguments(keys)
                    arguments += StatementArguments([seed.titleHash])
                    fetched = try fetchGroupingRows(
                        where: "s.folderKey IN (\(LibraryCatalog.placeholders(keys.count))) AND s.titleHash = ?",
                        arguments: arguments
                    )
                }
            case .parent(let parent):
                if parent.contains("/") {
                    fetched = try fetchGroupingRows(
                        where: "s.sourceKey = ? AND s.titleHash = ?",
                        arguments: [seed.sourceKey, seed.titleHash]
                    )
                } else {
                    fetched = try fetchGroupingRows(
                        where: "s.sourceKey = ? AND s.inferenceDirectory = ? AND s.titleHash = ?",
                        arguments: [seed.sourceKey, parent, seed.titleHash]
                    )
                }
            }
            for row in fetched where isFoldered(row) && seen.insert(row.rowid).inserted {
                rows.append(row)
            }
        }
        try applyAlbumIdentities(to: rows, sources: sources)
    }

    /// 打开了跨文件夹、跨源的合并时,一个标题的推断要看全库同名的所有行。推断不跨标题(各范围都在同一个裁过空白的
    /// 专辑名之内,`titleHash` 正是它的散列),所以按整个标题分批:攒到一批的行数就推断、回写,内存里只留这一批。
    /// 以前把这一次写入涉及的所有标题的行一次读进来,大曲库上一批几百首的写入要读、解码上万行同名歌。
    mutating func regroupWholeTitles(_ titleHashes: Set<Int64>, sources: [Int64: SourceInfo]) throws {
        var batch: [LibraryCatalogSongCodec.GroupingFields] = []
        for titleHash in titleHashes.sorted() {
            batch.append(contentsOf: try fetchGroupingRows(where: "s.titleHash = ?", arguments: [titleHash]))
            guard batch.count >= Self.wholeTitleBatchRows else { continue }
            try applyAlbumIdentities(to: batch, sources: sources)
            batch.removeAll(keepingCapacity: true)
        }
        try applyAlbumIdentities(to: batch, sources: sources)
    }

    /// 一批整范围的行(各范围的行都齐)推断专辑身份,改了的回写 `effectiveAlbumRef`,新旧专辑都记脏。
    mutating func applyAlbumIdentities(
        to rows: [LibraryCatalogSongCodec.GroupingFields], sources: [Int64: SourceInfo], upgradingSingles: Bool = false
    ) throws {
        guard !rows.isEmpty else { return }
        let folderPaths = try resolveFolderPaths(for: rows)
        let assignments = Self.albumIdentities(for: rows, sources: sources, folderPaths: folderPaths, configuration: configuration)
        // 升级时只跟着换掉已经写回歌曲的旧派生 id，来源自己的 id 保持原样。
        let update = try db.cachedStatement(sql: upgradingSingles ? """
            UPDATE song SET effectiveAlbumRef = ?1,
                albumID = CASE WHEN albumID = (SELECT id FROM album WHERE key = song.effectiveAlbumRef)
                               THEN (SELECT id FROM album WHERE key = ?1) ELSE albumID END
              WHERE rowid = ?2
            """ : "UPDATE song SET effectiveAlbumRef = ? WHERE rowid = ?")
        for (row, identity) in zip(rows, assignments) {
            var albumKey: Int64?
            if let identity { albumKey = try self.albumKey(for: identity) }
            if upgradingSingles, row.effectiveAlbumRef == albumKey { continue }
            if let albumKey { dirty.albums.insert(albumKey) }
            guard row.effectiveAlbumRef != albumKey else { continue }
            try update.execute(arguments: [albumKey, row.rowid])
            work.rowsWritten += 1
            if let old = row.effectiveAlbumRef { dirty.albums.insert(old) }
        }
    }

    /// 合并模式下一批推断的行数:到这么多就先落地(单个标题再大也整个放进一批,推断不能拆开一个标题)。
    static let wholeTitleBatchRows = LibraryScale.importBatchSize

    /// 专辑目录与它底下的分碟子文件夹(`CD1`、`Disc 2`)在文件夹表里的全部键。
    func scopeFolderKeys(for key: Int64, sourceKey: Int64, sourceID: String?) throws -> [Int64] {
        guard let path = try refs.folderPath(key: key, in: db) else { return [key] }
        let scopePath = DiscFolderPolicy.albumScopeDirectory(ofFolder: path)
        var baseKey = key
        if scopePath != path, let sourceID,
           let resolved = try LibraryCatalog.folderKey(sourceID: sourceID, path: scopePath, in: db) {
            baseKey = resolved
        }
        var keys: Set<Int64> = [key, baseKey]
        for childKey in try Int64.fetchAll(
            db.cachedStatement(sql: "SELECT key FROM folder WHERE sourceKey = ? AND parentKey = ?"),
            arguments: [sourceKey, baseKey]
        ) {
            if let childPath = try refs.folderPath(key: childKey, in: db),
               DiscFolderPolicy.albumScopeDirectory(ofFolder: childPath) == scopePath {
                keys.insert(childKey)
            }
        }
        return keys.sorted()
    }

    func resolveFolderPaths(
        for rows: some Sequence<LibraryCatalogSongCodec.GroupingFields>
    ) throws -> [Int64: String] {
        var resolved: [Int64: String] = [:]
        for row in rows {
            guard let key = row.folderKey, resolved[key] == nil else { continue }
            resolved[key] = try refs.folderPath(key: key, in: db)
        }
        return resolved
    }

    /// 一组完整推断范围里的行(范围内按库内顺序)的专辑身份。纯函数,可以多核分片跑(片按范围切)。
    static func albumIdentities(
        for rows: some Collection<LibraryCatalogSongCodec.GroupingFields>,
        sources: [Int64: SourceInfo],
        folderPaths: [Int64: String],
        configuration: LibraryGroupingConfiguration
    ) -> [AlbumGroupingIdentity?] {
        let authoritative = Set(sources.values.filter(\.hasDirectoryAuthority).map(\.id))
        let tracks = rows.map { row in
            row.track(
                sourceID: sources[row.sourceKey]?.id ?? "",
                directory: trackDirectory(of: row, source: sources[row.sourceKey], folderPaths: folderPaths)
            )
        }
        let inferred = AlbumArtistInferencePolicy.inferredAlbumArtists(
            for: tracks, directoryAuthoritativeSourceIDs: authoritative, configuration: configuration.artistNames
        )
        return rows.map { row in
            AlbumGroupingPolicy.identity(
                albumTitle: row.albumTitle,
                albumVersion: row.albumVersion,
                albumArtistName: inferred[String(row.rowid)] ?? row.albumArtistName,
                trackArtistName: row.artistName,
                unknownArtistName: configuration.unknownArtist
            )
        }
    }

    static func trackDirectory(
        of row: LibraryCatalogSongCodec.GroupingFields,
        source: SourceInfo?,
        folderPaths: [Int64: String]
    ) -> String? {
        guard let source else { return nil }
        if source.usesFolderParents { return row.inferenceDirectory }
        return row.folderKey.flatMap { folderPaths[$0] }
    }

    static func directory(of row: LibraryCatalogSongCodec.GroupingFields, source: SourceInfo?) -> String? {
        guard let source else { return nil }
        return GroupingDirectory(
            usesFolderParents: source.usesFolderParents, folderKey: row.folderKey, inferenceDirectory: row.inferenceDirectory
        )?.text
    }

    func allSources() throws -> [Int64: SourceInfo] {
        var sources: [Int64: SourceInfo] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT key, id, usesFolderParents, hasDirectoryAuthority FROM source") {
            sources[row[0]] = SourceInfo(id: row[1], usesFolderParents: (row[2] as Int) != 0, hasDirectoryAuthority: (row[3] as Int) != 0)
        }
        return sources
    }

    mutating func fetchGroupingRows(where condition: String, arguments: StatementArguments) throws -> [LibraryCatalogSongCodec.GroupingFields] {
        let rows = try Row.fetchAll(
            db.cachedStatement(sql: """
                SELECT \(LibraryCatalogSongCodec.groupingColumns) FROM song s WHERE \(condition) ORDER BY s.rowid
                """),
            arguments: arguments
        )
        work.rowsRead += rows.count
        return try rows.map(LibraryCatalogSongCodec.decodeGroupingFields)
    }

    // MARK: - Albums

    /// 专辑身份 → 专辑键。新的专辑先插一行身份(标题、艺人、署名),聚合随后由 `refreshAlbum` 填。
    mutating func albumKey(for identity: AlbumGroupingIdentity) throws -> Int64 {
        try albumKeyAndArtistRef(for: identity).albumKey
    }

    mutating func albumKeyAndArtistRef(for identity: AlbumGroupingIdentity) throws -> (albumKey: Int64, artistRef: Int64) {
        let albumID = identity.albumID
        if let cached = refs.album(id: albumID) { return cached }
        if let row = try Row.fetchOne(db.cachedStatement(sql: "SELECT key, artistRef FROM album WHERE id = ?"), arguments: [albumID]) {
            let entry: (albumKey: Int64, artistRef: Int64) = (row[0], row[1])
            refs.remember(albumKey: entry.albumKey, artistRef: entry.artistRef, id: albumID)
            return entry
        }
        let artistID = LibraryGroupingReference.hashID(ArtistIdentityPolicy.groupingKey(identity.artistName))
        let artistRef = try refs.artistRef(artistID, in: db)
        try db.cachedStatement(sql: """
            INSERT INTO album (id, title, titleKey, titleSortKey, artistRef, artistID, artistName, artistKey)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """).execute(arguments: [
                albumID, identity.albumTitle,
                LibraryCatalogDerivedFields.keyData(LibraryCollationPolicy.key(for: identity.albumTitle)),
                LibrarySortKey.nameKey(for: identity.albumTitle),
                artistRef, artistID, identity.artistName,
                LibraryCatalogDerivedFields.keyData(LibraryCollationPolicy.key(for: identity.artistName)),
            ])
        let key = db.lastInsertedRowID
        let album = Album(id: albumID, title: identity.albumTitle, artistID: artistID, artistName: identity.artistName)
        let insertCredit = try db.cachedStatement(sql: """
            INSERT INTO albumArtistCredit (albumKey, ordinal, artistRef, name) VALUES (?, ?, ?, ?)
            """)
        for (ordinal, credit) in Self.parsedCredits(for: album, configuration: configuration.artistNames).enumerated() {
            try insertCredit.execute(arguments: [key, ordinal, try refs.artistRef(credit.id, in: db), credit.name])
        }
        refs.remember(albumKey: key, artistRef: artistRef, id: albumID)
        work.rowsWritten += 1
        return (key, artistRef)
    }

    /// `AlbumArtistIndexBuilder` 里专辑艺人不是可见曲目艺人时的那一支(优先用原生多值,否则按名字拆)。
    /// 是可见曲目艺人时只用专辑自己的艺人 id,那一支在查询时判断。
    static func parsedCredits(for album: Album, configuration: ArtistNameConfiguration) -> [(id: String, name: String?)] {
        guard let originalID = album.artistID, !originalID.isEmpty else { return [] }
        let native = AlbumArtistCreditPolicy.distinctNormalizedNames(album.sourceArtistNames)
        if native.count > 1 {
            return native.map { (LibraryGroupingReference.hashID(ArtistIdentityPolicy.groupingKey($0)), $0) }
        }
        let names = ArtistNameParser.names(rawName: album.artistName, configuration: configuration.normalized())
        if names.isEmpty { return [(originalID, nil)] }
        if names.count == 1,
           ArtistIdentityPolicy.groupingKey(names[0]) == ArtistIdentityPolicy.groupingKey(album.artistName ?? "") {
            return [(originalID, names[0])]
        }
        return names.map { (LibraryGroupingReference.hashID(ArtistIdentityPolicy.groupingKey($0)), $0) }
    }

    mutating func replaceAlbumArtistCredits(albumKey: Int64, album: Album) throws {
        try db.cachedStatement(sql: "DELETE FROM albumArtistCredit WHERE albumKey = ?").execute(arguments: [albumKey])
        let insertCredit = try db.cachedStatement(sql: """
            INSERT INTO albumArtistCredit (albumKey, ordinal, artistRef, name) VALUES (?, ?, ?, ?)
            """)
        let credits = Self.parsedCredits(for: album, configuration: configuration.artistNames)
        for (ordinal, credit) in credits.enumerated() {
            try insertCredit.execute(arguments: [albumKey, ordinal, try refs.artistRef(credit.id, in: db), credit.name])
        }
        work.rowsWritten += 1 + credits.count
    }

    static func encodeSourceArtistNames(_ names: [String]?) -> String? {
        guard let names, names.count > 1,
              let data = try? JSONEncoder().encode(names),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    static func decodeSourceArtistNames(_ raw: String?) -> [String]? {
        guard let raw, !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let names = try? JSONDecoder().decode([String].self, from: data),
              names.count > 1 else { return nil }
        return names
    }

    mutating func refreshDirtyAlbums() throws {
        guard !dirty.albums.isEmpty else { return }
        for key in dirty.albums.sorted() { try refreshAlbum(key: key) }
    }

    /// 从专辑自己的歌(专辑键索引,按库内顺序)重算它的行与按源统计;没有歌了就删掉。
    /// 「署名里有专辑艺人」变了,专辑艺人的专辑数跟着变。
    mutating func refreshAlbum(key: Int64) throws {
        guard let album = try Row.fetchOne(
            db.cachedStatement(sql: """
                SELECT artistRef, ownerCredited, id, title, artistID, artistName, sourceArtistNames FROM album WHERE key = ?
                """), arguments: [key]
        ) else { return }
        let artistRef: Int64 = album[0]
        let wasCredited = (album[1] as Int) != 0
        let albumID: String = album[2]
        let albumTitle: String = album[3]
        let albumArtistID: String = album[4]
        let albumArtistName: String = album[5]
        let previousSourceArtists = Self.decodeSourceArtistNames(album[6])
        let rows = try Row.fetchAll(db.cachedStatement(sql: """
            SELECT s.rowid, s.year, s.sourceKey, s.kind, s.durationKey, s.dateAdded,
                   EXISTS (SELECT 1 FROM songArtist sa WHERE sa.songRowid = s.rowid AND sa.artistRef = ?),
                   s.albumArtistName, s.extra
            FROM song s WHERE s.effectiveAlbumRef = ? ORDER BY s.rowid
            """), arguments: [artistRef, key])
        work.rowsRead += rows.count
        try db.cachedStatement(sql: "DELETE FROM albumSourceStat WHERE albumKey = ?").execute(arguments: [key])
        var members: [AlbumMember] = []
        members.reserveCapacity(rows.count)
        for row in rows {
            let albumArtistFields = try LibraryCatalogSongCodec.decodeAlbumArtistFields(
                albumArtistColumn: row[7],
                extraBlob: row.dataNoCopy(atIndex: 8)
            )
            let validatedSourceArtists = AlbumArtistCreditPolicy.validatedSourceArtistNames(
                songAlbumArtistName: albumArtistFields.albumArtistName,
                candidate: albumArtistFields.sourceAlbumArtistNames,
                effectiveAlbumArtistName: albumArtistName
            )
            members.append(AlbumMember(
                rowid: row[0], year: row[1], sourceKey: row[2], kind: row[3], duration: row[4],
                dateAdded: row[5], credited: row[6], sourceAlbumArtistNames: validatedSourceArtists,
                releaseFlags: releaseFlags(releaseType: albumArtistFields.releaseType)
            ))
        }
        guard let aggregate = AlbumAggregate(members: members) else {
            try db.cachedStatement(sql: "DELETE FROM album WHERE key = ?").execute(arguments: [key])
            try db.cachedStatement(sql: "DELETE FROM albumArtistCredit WHERE albumKey = ?").execute(arguments: [key])
            work.rowsWritten += 1
            refs.forgetAlbums()
            if wasCredited { dirty.artists.insert(artistRef) }
            return
        }
        guard let firstRow = try Row.fetchOne(
            db.cachedStatement(sql: "SELECT \(LibraryCatalogSongCodec.groupingColumns) FROM song s WHERE s.rowid = ?"),
            arguments: [aggregate.firstRowid]
        ) else { throw LibraryCatalogError.corruptRow }
        let first = try LibraryCatalogSongCodec.decodeGroupingFields(firstRow)
        let sourceID = try sourceInfo(first.sourceKey).id
        try writeAlbumAggregate(
            key: key, aggregate: aggregate, genre: first.genre, sourceID: sourceID, title: albumTitle, version: first.albumVersion
        )
        if aggregate.sourceArtistNames != previousSourceArtists {
            let updatedAlbum = Album(
                id: albumID,
                title: albumTitle,
                artistID: albumArtistID,
                artistName: albumArtistName,
                sourceArtistNames: aggregate.sourceArtistNames
            )
            try replaceAlbumArtistCredits(albumKey: key, album: updatedAlbum)
        }
        if aggregate.ownerCredited != wasCredited { dirty.artists.insert(artistRef) }
    }

    /// 只补一张专辑的发行类别(升级后补算,`backfillReleaseCategories`):各源、各类里各首标签认出的类别,与标题
    /// 那一条。与 `refreshAlbum` 写的同一份值,不碰别的聚合列。
    mutating func refreshReleaseCategories(albumKey key: Int64, title: String) throws {
        var flagsByStat: [AlbumAggregate.StatKey: AlbumReleaseCategoryRule.Flags] = [:]
        let rows = try Row.fetchAll(
            db.cachedStatement(sql: "SELECT sourceKey, kind, extra FROM song WHERE effectiveAlbumRef = ?"), arguments: [key]
        )
        work.rowsRead += rows.count
        for row in rows {
            let releaseType = try LibraryCatalogSongCodec.decodeReleaseType(extraBlob: row.dataNoCopy(atIndex: 2))
            let statKey = AlbumAggregate.StatKey(sourceKey: row[0], kind: row[1])
            flagsByStat[statKey, default: []].formUnion(releaseFlags(releaseType: releaseType))
        }
        let update = try db.cachedStatement(sql: """
            UPDATE albumSourceStat SET releaseFlags = ? WHERE albumKey = ? AND sourceKey = ? AND kind = ?
            """)
        // 每一行都记上「写过了」(没有认得出的标签的也是,见 `releaseFlagsWritten`),再写认出的类别。
        try db.cachedStatement(sql: "UPDATE albumSourceStat SET releaseFlags = ? WHERE albumKey = ?")
            .execute(arguments: [Self.releaseFlagsWritten, key])
        for (statKey, flags) in flagsByStat where !flags.isEmpty {
            try update.execute(arguments: [flags.rawValue | Self.releaseFlagsWritten, key, statKey.sourceKey, statKey.kind])
        }
        try db.cachedStatement(sql: "UPDATE album SET releaseTitleFlags = ? WHERE key = ?")
            .execute(arguments: [AlbumReleaseCategoryRule.titleFlags(title).rawValue, key])
        work.rowsWritten += 1 + flagsByStat.count
    }

    /// 专辑行的聚合列与按源、按类别的统计(调用方已清掉旧统计)。`title`:专辑标题,发行类别的标题那一条按它算
    /// (`album.releaseTitleFlags`;各源统计里记标签认出的类别 `releaseFlags`)。`version`:显示的专辑版本,与流派
    /// 一样取库内顺序的第一首(同一张专辑各首的版本只差大小写与空白)。
    mutating func writeAlbumAggregate(
        key: Int64, aggregate: AlbumAggregate, genre: String?, sourceID: String, title: String, version: String?
    ) throws {
        try db.cachedStatement(sql: """
            UPDATE album SET year = ?, genre = ?, sourceID = ?, firstRowid = ?, songCount = ?, duration = ?,
                             ownerCredited = ?, sourceArtistNames = ?, releaseTitleFlags = ?, version = ? WHERE key = ?
            """).execute(arguments: [
                aggregate.year, genre, sourceID, aggregate.firstRowid, aggregate.songCount, aggregate.duration,
                aggregate.ownerCredited ? 1 : 0, Self.encodeSourceArtistNames(aggregate.sourceArtistNames),
                AlbumReleaseCategoryRule.titleFlags(title).rawValue, version.map(LibraryCatalogDerivedFields.columnText), key,
            ])
        let insert = try db.cachedStatement(sql: """
            INSERT INTO albumSourceStat (albumKey, sourceKey, kind, songCount, duration, maxDateAdded, releaseFlags)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """)
        for (statKey, stat) in aggregate.stats {
            try insert.execute(arguments: [
                key, statKey.sourceKey, statKey.kind, stat.count, stat.duration, stat.maxDateAdded,
                stat.releaseFlags.rawValue | Self.releaseFlagsWritten,
            ])
        }
        work.rowsWritten += 1 + aggregate.stats.count
    }

    // MARK: - Artists

    mutating func refreshDirtyArtists() throws {
        var keys = dirty.artists
        keys.formUnion(dirty.artistDeltas.keys)
        guard !keys.isEmpty else { return }
        for ref in keys.sorted() { try refreshArtist(ref: ref, delta: dirty.artistDeltas[ref] ?? 0) }
    }

    /// 一个艺人:歌曲数 = 原值 + 增量;名字取首次署名(库内顺序、署名次序)的那个写法;专辑数数
    /// 「专辑艺人是它且署名里有它」的专辑;缩略图从带艺人图的署名里按顺序找第一个合格的。
    /// 都是带索引的查询,与艺人的歌曲数无关。
    mutating func refreshArtist(ref: Int64, delta: Int) throws {
        let existing = try Int.fetchOne(db.cachedStatement(sql: "SELECT songCount FROM artist WHERE key = ?"), arguments: [ref])
        let count = (existing ?? 0) + delta
        let first = count > 0
            ? try Row.fetchOne(db.cachedStatement(sql: """
                SELECT songRowid, ordinal FROM songArtist WHERE artistRef = ? ORDER BY songRowid, ordinal LIMIT 1
                """), arguments: [ref])
            : nil
        guard let first else {
            if existing != nil {
                try db.cachedStatement(sql: "DELETE FROM artist WHERE key = ?").execute(arguments: [ref])
                work.rowsWritten += 1
            }
            return
        }
        let firstRowid: Int64 = first[0]
        let firstOrdinal: Int = first[1]
        let name = try creditName(songRowid: firstRowid, ordinal: firstOrdinal)
        let albumCount = try Int.fetchOne(
            db.cachedStatement(sql: "SELECT count(*) FROM album WHERE artistRef = ? AND ownerCredited = 1"), arguments: [ref]
        ) ?? 0
        let thumbnail = try thumbnailPath(artistRef: ref, name: name)
        try upsertArtist(ref: ref, name: name, firstRowid: firstRowid, firstOrdinal: firstOrdinal,
                         songCount: count, albumCount: albumCount, thumbnailPath: thumbnail)
    }

    mutating func upsertArtist(
        ref: Int64, name: String, firstRowid: Int64, firstOrdinal: Int, songCount: Int, albumCount: Int, thumbnailPath: String?
    ) throws {
        guard let id = try String.fetchOne(db.cachedStatement(sql: "SELECT id FROM artistRef WHERE ref = ?"), arguments: [ref]) else {
            throw LibraryCatalogError.corruptRow
        }
        let sortKey = LibrarySortKey.nameKey(for: name)
        try db.cachedStatement(sql: """
            INSERT INTO artist (key, id, name, nameKey, nameSortKey, firstRowid, firstOrdinal, songCount, albumCount, thumbnailPath)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(key) DO UPDATE SET id = excluded.id, name = excluded.name, nameKey = excluded.nameKey,
                nameSortKey = excluded.nameSortKey,
                firstRowid = excluded.firstRowid, firstOrdinal = excluded.firstOrdinal, songCount = excluded.songCount,
                albumCount = excluded.albumCount, thumbnailPath = excluded.thumbnailPath
            """).execute(arguments: [
                ref, id, name, LibraryCatalogDerivedFields.keyData(LibraryCollationPolicy.key(for: name)),
                sortKey,
                firstRowid, firstOrdinal, songCount, albumCount, thumbnailPath,
            ])
        // 名字换成键相同的另一种写法(全角、组合字符的两种写法……)时,`artist_k_stale` 触发器分不出「新版写了同一个键」和
        // 「旧版只改了名字」,会把键清成 NULL(NULL 排在最前)。新版在同一个事务里立刻补回;只改键列不会再触发它。
        try db.cachedStatement(sql: "UPDATE artist SET nameSortKey = ? WHERE key = ? AND nameSortKey IS NULL")
            .execute(arguments: [sortKey, ref])
        work.rowsWritten += 1
    }

    mutating func decodeSong(rowid: Int64) throws -> Song {
        guard let row = try Row.fetchOne(
            db.cachedStatement(sql: """
                SELECT \(LibraryCatalogSongCodec.selectColumns) \(LibraryCatalogSongCodec.selectFrom) WHERE song.rowid = ?
                """),
            arguments: [rowid]
        ) else { throw LibraryCatalogError.corruptRow }
        work.rowsRead += 1
        return try LibraryCatalogSongCodec.decode(row)
    }

    /// 一行署名的写法:按当前配置重新解析那首歌的艺人名,取第 `ordinal` 个(署名行就是这样写进去的)。
    mutating func creditName(songRowid: Int64, ordinal: Int) throws -> String {
        let song = try decodeSong(rowid: songRowid)
        let names = LibraryGroupingReference.resolvedArtistNames(
            for: song, configuration: configuration.artistNames, unknownArtist: configuration.unknownArtist
        )
        guard names.indices.contains(ordinal) else { throw LibraryCatalogError.corruptRow }
        return names[ordinal]
    }

    /// 参照实现的缩略图规则:按(库内顺序、署名次序)看每一条署名,第一首满足其一的歌给出缩略图——
    /// 它的自动艺人图里有这个艺人名,或者它的第一个署名就是这个艺人。只有带艺人图的歌可能满足,
    /// 只扫这些(部分索引 `songArtist_artwork`)。同一首歌的后几条署名结果相同,跳过。
    mutating func thumbnailPath(artistRef: Int64, name: String) throws -> String? {
        let entries = try Row.fetchAll(db.cachedStatement(sql: """
            SELECT songRowid, ordinal FROM songArtist WHERE artistRef = ? AND artwork = 1 ORDER BY songRowid, ordinal
            """), arguments: [artistRef])
        var previous: Int64?
        for entry in entries {
            let songRowid: Int64 = entry[0]
            let ordinal: Int = entry[1]
            guard songRowid != previous else { continue }
            previous = songRowid
            let song = try decodeSong(rowid: songRowid)
            if let automatic = AutomaticArtistArtworkReference.resolve(song.artistArtworkFileName),
               let artwork = automatic.entry(forArtistName: name) {
                return SourceOwnedArtworkReference.make(
                    sourceID: song.sourceID, reference: artwork.reference, cacheDiscriminator: artwork.cacheDiscriminator
                )
            }
            if ordinal == 0, let reference = song.artistArtworkFileName {
                return SourceOwnedArtworkReference.make(sourceID: song.sourceID, reference: reference)
            }
        }
        return nil
    }

    /// 整库:按艺人键顺序扫一遍署名行(覆盖索引),逐个艺人写行。只占一个艺人的状态。
    mutating func rebuildAllArtists() throws {
        try db.execute(sql: "DELETE FROM artist")
        var albumCounts: [Int64: Int] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT artistRef, count(*) FROM album WHERE ownerCredited = 1 GROUP BY artistRef") {
            albumCounts[row[0]] = row[1]
        }
        let withArtwork = Set(try Int64.fetchAll(db, sql: "SELECT DISTINCT artistRef FROM songArtist WHERE artwork = 1"))
        var current: (ref: Int64, firstRowid: Int64, firstOrdinal: Int, count: Int)?
        func finish(_ entry: (ref: Int64, firstRowid: Int64, firstOrdinal: Int, count: Int), _ maintenance: inout GroupingMaintenance) throws {
            let name = try maintenance.creditName(songRowid: entry.firstRowid, ordinal: entry.firstOrdinal)
            let thumbnail = withArtwork.contains(entry.ref) ? try maintenance.thumbnailPath(artistRef: entry.ref, name: name) : nil
            try maintenance.upsertArtist(
                ref: entry.ref, name: name, firstRowid: entry.firstRowid, firstOrdinal: entry.firstOrdinal,
                songCount: entry.count, albumCount: albumCounts[entry.ref] ?? 0, thumbnailPath: thumbnail
            )
        }
        let cursor = try Row.fetchCursor(db, sql: "SELECT artistRef, songRowid, ordinal FROM songArtist ORDER BY artistRef, songRowid, ordinal")
        while let row = try cursor.next() {
            let ref: Int64 = row[0]
            if let entry = current, entry.ref == ref {
                current!.count += 1
                continue
            }
            if let entry = current { try finish(entry, &self) }
            current = (ref, row[1], row[2], 1)
        }
        if let entry = current { try finish(entry, &self) }
    }

    // MARK: - Per-source artist stats

    mutating func applyLookupDeltas() throws {
        guard !dirty.lookupDeltas.isEmpty else { return }
        let upsert = try db.cachedStatement(sql: """
            INSERT INTO artistSourceStat (artistRef, sourceKey, kind, songCount) VALUES (?, ?, ?, ?)
            ON CONFLICT(artistRef, sourceKey, kind) DO UPDATE SET songCount = songCount + excluded.songCount
            """)
        let prune = try db.cachedStatement(sql: """
            DELETE FROM artistSourceStat WHERE artistRef = ? AND sourceKey = ? AND kind = ? AND songCount <= 0
            """)
        for (key, delta) in dirty.lookupDeltas where delta != 0 {
            try upsert.execute(arguments: [key.artistRef, key.sourceKey, key.kind, delta])
            try prune.execute(arguments: [key.artistRef, key.sourceKey, key.kind])
            work.rowsWritten += 1
        }
    }

    /// 整库重建:先顺扫覆盖索引记下每行的 (sourceKey, kind)(50 万首 4 MiB,用完即放),再顺扫
    /// `songArtistLookup_artist` 按主键升序写入,避开 55 万次随机回表与临时排序。
    func rebuildAllArtistStats() throws {
        try db.execute(sql: "DELETE FROM artistSourceStat")
        let maxRowid = try Int64.fetchOne(db, sql: "SELECT max(rowid) FROM song") ?? 0
        guard maxRowid > 0 else { return }
        guard maxRowid <= 10_000_000 else {
            return try rebuildAllArtistStatsBySQL()
        }
        var packedByRowid = ContiguousArray<Int64>(repeating: -1, count: Int(maxRowid) + 1)
        var overflowed = false
        let songStmt = try db.makeStatement(sql: "SELECT rowid, sourceKey, kind FROM song")
        try packedByRowid.withUnsafeMutableBufferPointer { buffer in
            try LibraryCatalogRawRows.forEach(songStmt, in: db) { handle in
                let rowid = sqlite3_column_int64(handle, 0)
                let sourceKey = sqlite3_column_int64(handle, 1)
                let kind = sqlite3_column_int64(handle, 2)
                guard rowid > 0, rowid <= maxRowid else { return }
                guard sourceKey >= 0, sourceKey <= (Int64.max >> 8), kind >= 0, kind < 256 else {
                    overflowed = true
                    return
                }
                buffer[Int(rowid)] = (sourceKey << 8) | kind
            }
        }
        if overflowed { return try rebuildAllArtistStatsBySQL() }

        let insert = try db.cachedStatement(
            sql: "INSERT INTO artistSourceStat (artistRef, sourceKey, kind, songCount) VALUES (?, ?, ?, ?)"
        )
        let insertHandle = insert.readyHandle
        var currentRef: Int64 = -1
        var counts: [Int64: Int] = [:]
        func flushArtist(_ ref: Int64) throws {
            guard ref >= 0, !counts.isEmpty else { return }
            if counts.count == 1, let (packed, count) = counts.first {
                CatalogStatement.bindInt(ref, handle: insertHandle, index: 1)
                CatalogStatement.bindInt(packed >> 8, handle: insertHandle, index: 2)
                CatalogStatement.bindInt(packed & 0xff, handle: insertHandle, index: 3)
                CatalogStatement.bindInt(Int64(count), handle: insertHandle, index: 4)
                try CatalogStatement.execute(insert, in: db)
            } else {
                for packed in counts.keys.sorted() {
                    CatalogStatement.bindInt(ref, handle: insertHandle, index: 1)
                    CatalogStatement.bindInt(packed >> 8, handle: insertHandle, index: 2)
                    CatalogStatement.bindInt(packed & 0xff, handle: insertHandle, index: 3)
                    CatalogStatement.bindInt(Int64(counts[packed]!), handle: insertHandle, index: 4)
                    try CatalogStatement.execute(insert, in: db)
                }
            }
            counts.removeAll(keepingCapacity: true)
        }
        let lookupStmt = try db.makeStatement(sql: "SELECT artistRef, songRowid FROM songArtistLookup ORDER BY artistRef")
        try packedByRowid.withUnsafeBufferPointer { buffer in
            try LibraryCatalogRawRows.forEach(lookupStmt, in: db) { handle in
                let ref = sqlite3_column_int64(handle, 0)
                let songRowid = sqlite3_column_int64(handle, 1)
                guard songRowid > 0, songRowid <= maxRowid else { return }
                let packed = buffer[Int(songRowid)]
                guard packed >= 0 else { return }
                if ref != currentRef {
                    try flushArtist(currentRef)
                    currentRef = ref
                }
                counts[packed, default: 0] += 1
            }
        }
        try flushArtist(currentRef)
    }

    private func rebuildAllArtistStatsBySQL() throws {
        try db.execute(sql: """
            INSERT INTO artistSourceStat (artistRef, sourceKey, kind, songCount)
            SELECT l.artistRef, s.sourceKey, s.kind, count(*) FROM songArtistLookup l
            JOIN song s ON s.rowid = l.songRowid GROUP BY l.artistRef, s.sourceKey, s.kind
            """)
    }
}
