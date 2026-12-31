import Foundation
import GRDB
import os

// MARK: - 只有文件夹标签变了时,只重判那些文件夹里的歌

/// 给文件夹打标签(音乐、有声书、播客、环境音、不放进资料库)换的是分组输入,以前每换一次都把整库的分组重建一遍:81 万首的
/// 库上半个多小时,其间列表冻着不动、扫描等着、预写日志涨到十几 GB。标签只决定一首歌的类别,专辑归属、艺人署名、流派都不看
/// 类别 —— 所以只把标签变了的文件夹里的歌重判一遍,对不上的换掉类别,跟着类别走的几样统计照 `apply` 的增量路重算。
///
/// 目录里另记一份「此刻的类别是按哪些标签判的」(`FolderTagLedger`),重开之后靠它比出改了哪几个文件夹。没有这份记录、标签
/// 之外的输入也变了、整库重建做到一半时,照旧整库重建。
struct FolderTagLedger: Codable, Equatable, Sendable {
    /// 要重判的一处:整个源,或源里的一个文件夹(连同子文件夹)。
    struct Scope: Codable, Hashable, Sendable {
        let sourceID: String
        /// `LibraryFolderScanRoot.identityPath`;nil 是整个源。
        let folder: String?
        let usesNativePaths: Bool
    }

    /// 记下这一份时 `grouping.fingerprint` 里的值。对不上就是别处(旧版本、整库重建)又动过分组,这一份作废。
    var stored: String
    /// 类别按哪一份输入判(`pending` 里的还没判完)。
    var target: String
    /// 标签之外的输入。
    var rest: String
    /// 旧目录没有单列这项，只能用内存里的上一份输入与指纹核对。
    var catalogPathSourceIDs: Set<String>?
    var tags: [String: SpokenWordFolderRules.SourceTags]
    /// 还没判完的几处;空的就是都判完了。
    var pending: [Scope]

    /// 没判完时 `grouping.fingerprint` 里记的值:不是任何一份输入的指纹,旧版本打开这个目录会当作分组过时、整库重建。
    static func unfinishedMark(target: String) -> String { "folderTags:" + target }

    /// 标签从 `old` 换到 `new`,要重判的几处。
    static func scopes(
        from old: [String: SpokenWordFolderRules.SourceTags], to new: [String: SpokenWordFolderRules.SourceTags]
    ) -> [Scope] {
        var result: [Scope] = []
        for sourceID in Set(old.keys).union(new.keys) {
            let before = old[sourceID] ?? .untagged, after = new[sourceID] ?? .untagged
            guard before != after else { continue }
            let comparesPathsAlike = before.folders.isEmpty || after.folders.isEmpty
                || before.usesNativePaths == after.usesNativePaths
            guard before.wide == after.wide, before.files == after.files, comparesPathsAlike else {
                result.append(Scope(sourceID: sourceID, folder: nil, usesNativePaths: false))
                continue
            }
            let nativePaths = after.folders.isEmpty ? before.usesNativePaths : after.usesNativePaths
            for folder in Set(before.folders.keys).union(after.folders.keys) where before.folders[folder] != after.folders[folder] {
                result.append(Scope(sourceID: sourceID, folder: folder, usesNativePaths: nativePaths))
            }
        }
        return merged(result)
    }

    /// 同一个源的几处并起来:外层文件夹已经在里面的,里面的不另列;有一处是整个源就只留整个源。先后固定。
    static func merged(_ scopes: [Scope]) -> [Scope] {
        var result: [Scope] = []
        for (sourceID, group) in Dictionary(grouping: scopes, by: \.sourceID).sorted(by: { $0.key < $1.key }) {
            let folders = group.compactMap(\.folder)
            let nativePaths = group[0].usesNativePaths
            guard folders.count == group.count, !folders.contains("/"),
                  group.allSatisfy({ $0.usesNativePaths == nativePaths }) else {
                result.append(Scope(sourceID: sourceID, folder: nil, usesNativePaths: false))
                continue
            }
            var kept: [String] = []
            for folder in Set(folders).sorted(by: { ($0.utf8.count, $0) < ($1.utf8.count, $1) })
            where !kept.contains(where: { isInside(folder, $0) }) {
                kept.append(folder)
            }
            result.append(contentsOf: kept.map { Scope(sourceID: sourceID, folder: $0, usesNativePaths: nativePaths) })
        }
        return result
    }

    /// `path` 就是 `folder`,或在它里面。两边都是 `identityPath`,各级的写法已经统一过,按字节比。
    static func isInside(_ path: String, _ folder: String) -> Bool {
        if folder == "/" { return true }
        let inner = Array(path.utf8), outer = Array(folder.utf8)
        guard inner.starts(with: outer) else { return false }
        return inner.count == outer.count || inner[outer.count] == UInt8(ascii: "/")
    }
}

/// 重判到哪儿了。只在内存里:App 被杀之后从那一处的开头再看一遍,判过的行类别已经对了,不会再写。
struct FolderTagProgress: Sendable {
    struct Step: Sendable {
        let scope: FolderTagLedger.Scope
        /// 按文件编号寻址的网盘:只有这些文件的标签变了。nil:说不出是哪些,把整个源看一遍。
        var files: [String]?
        /// 文件夹那一处里要看的各个文件夹(键从小到大),开始时找一次。之后新来的歌写入时就按新标签判,不用再看。
        var folderKeys: [Int64]?
        /// 看到第几个文件、第几个文件夹。
        var position = 0
        var rowid: Int64 = 0

        init(scope: FolderTagLedger.Scope, files: [String]? = nil) {
            self.scope = scope
            self.files = files
        }
    }

    let target: String
    var steps: [Step]
    /// 从开始到现在(中间停下过几次、换过标签都算)改了几首的类别。
    var changed = 0
}

extension LibraryCatalog.MetaKey {
    static let folderTags = "grouping.folderTags"
}

extension LibraryGroupingConfiguration {
    /// 文件夹标签之外的输入:两份输入这一项相同,就只差标签。
    var fingerprintWithoutFolderTags: String {
        var copy = self
        copy.classification.overrides = classification.overrides.filter { !SpokenWordFolderTag.isFolderKey($0.key) }
        copy.classification.folderRules = .empty
        return copy.fingerprint
    }
}

extension LibraryCatalog {
    /// 一个写事务里最多看这么多行。
    static let folderTagBatchSize = 1_000

    // MARK: - What the kinds were worked out from

    static func folderTagLedger(in db: Database) throws -> FolderTagLedger? {
        guard try metaValue(MetaKey.groupingRebuildPhase, in: db) == nil,
              let raw = try metaValue(MetaKey.folderTags, in: db),
              let ledger = try? JSONDecoder().decode(FolderTagLedger.self, from: Data(raw.utf8)),
              try metaValue(MetaKey.groupingFingerprint, in: db) == ledger.stored else { return nil }
        return ledger
    }

    private static func setFolderTagLedger(_ ledger: FolderTagLedger, in db: Database) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try setMeta(MetaKey.folderTags, String(decoding: try encoder.encode(ledger), as: UTF8.self), in: db)
    }

    /// 目录里的分组正是按 `configuration` 建好的:记下它的标签。已经记着同一份时不写。
    static func noteFolderTags(of configuration: LibraryGroupingConfiguration, in db: Database) throws {
        let fingerprint = configuration.fingerprint
        let paths = configuration.classification.catalogPathSourceIDs
        if let ledger = try folderTagLedger(in: db), ledger.target == fingerprint, ledger.pending.isEmpty,
           ledger.catalogPathSourceIDs == paths { return }
        try setFolderTagLedger(FolderTagLedger(
            stored: fingerprint, target: fingerprint, rest: configuration.fingerprintWithoutFolderTags,
            catalogPathSourceIDs: paths, tags: configuration.classification.folderRules.sourceTags, pending: []
        ), in: db)
    }

    /// 条目路径是否代表文件夹只影响归书。增删服务器时，先用旧来源集合还原指纹，再查变动来源，
    /// 连停用的来源也要查；已有有声书或播客时保留完整的归书流程。
    static func onlyUnneededBookPathsChanged(
        _ configuration: LibraryGroupingConfiguration, previousIDs: Set<String>,
        stored: String, ignoringFolderTags: Bool = false, in db: Database
    ) throws -> Bool {
        let changed = previousIDs.symmetricDifference(configuration.classification.catalogPathSourceIDs)
        guard !changed.isEmpty else { return false }
        var before = configuration
        before.classification.catalogPathSourceIDs = previousIDs
        guard (ignoringFolderTags ? before.fingerprintWithoutFolderTags : before.fingerprint) == stored else { return false }
        let kinds = GroupingMaintenance.spokenKinds
        let query = try db.cachedStatement(sql: """
            SELECT 1 FROM song WHERE sourceKey = (SELECT key FROM source WHERE id = ?)
                AND kind IN (\(placeholders(kinds.count))) LIMIT 1
            """)
        for id in changed {
            if try Int.fetchOne(query, arguments: [id] + StatementArguments(kinds)) != nil {
                return false
            }
        }
        return true
    }

    // MARK: - Reclassifying

    private static func matchingFolderTagLedger(
        for configuration: LibraryGroupingConfiguration, previous: LibraryGroupingConfiguration, in db: Database
    ) throws -> FolderTagLedger? {
        guard let ledger = try folderTagLedger(in: db),
              try ledger.rest == configuration.fingerprintWithoutFolderTags || onlyUnneededBookPathsChanged(
                configuration, previousIDs: ledger.catalogPathSourceIDs ?? previous.classification.catalogPathSourceIDs,
                stored: ledger.rest, ignoringFolderTags: true, in: db
              ) else { return nil }
        return ledger
    }

    /// 新输入与目录里的分组是不是只差需要重判的文件夹标签。
    public func differsOnlyInFolderTags(from configuration: LibraryGroupingConfiguration) throws -> Bool {
        let previous = groupingConfiguration
        return try pool.read { db in try Self.matchingFolderTagLedger(for: configuration, previous: previous, in: db) != nil }
    }

    /// 新输入与目录里的分组只差文件夹标签时,只重判标签变了的地方,返回一共改了几首的类别(停下过的几次合起来算);
    /// 不是这种情况时返回 nil、什么都不动,调用方照旧整库重建(`setGroupingConfiguration`)。
    ///
    /// 一批一个写事务,批间问 `isCancelled`(取消时抛 `cancelled`,下次同样的输入接着上次停下的地方)、调 `restBetweenBatches`。
    /// 每一批提交之后目录都是一致的(专辑、艺人的统计跟着这一批改完),读者不用冻着。
    @discardableResult
    public func reclassifyTaggedFolders(
        to configuration: LibraryGroupingConfiguration,
        isCancelled: () -> Bool = { false },
        restBetweenBatches: () -> Void = {}
    ) throws -> Int? {
        try reclassifyTaggedFolders(
            to: configuration, previous: groupingConfiguration, isCancelled: isCancelled, restBetweenBatches: restBetweenBatches
        )
    }

    /// `previous`:目录对象此刻手上的输入。目录就是按它分的时,网盘里变了的文件一个个都比得出来。
    func reclassifyTaggedFolders(
        to configuration: LibraryGroupingConfiguration,
        previous: LibraryGroupingConfiguration,
        isCancelled: () -> Bool,
        restBetweenBatches: () -> Void
    ) throws -> Int? {
        guard var progress = try beginFolderTagPass(to: configuration, previous: previous) else { return nil }
        // 从这里起写进来的歌按新标签判:重判只管已经在目录里的。
        replaceGroupingConfiguration(configuration)
        while var step = progress.steps.first {
            restBetweenBatches()
            if isCancelled() { throw LibraryCatalogError.cancelled }
            let batch = try autoreleasepool { try reclassifyBatch(&step, configuration: configuration) }
            progress.changed += batch.changed
            if batch.isLast {
                try finishFolderTagScope(step.scope, target: progress.target)
                progress.steps.removeFirst()
            } else {
                progress.steps[0] = step
            }
            let reached = progress
            folderTagProgress.withLock { $0 = reached.steps.isEmpty ? nil : reached }
        }
        return progress.changed
    }

    /// 比出要重判的几处并记进目录(没判完被杀,下次打开接着判)。只差标签才有;一处都不用重判时顺手换记指纹。
    private func beginFolderTagPass(
        to configuration: LibraryGroupingConfiguration, previous: LibraryGroupingConfiguration
    ) throws -> FolderTagProgress? {
        let target = configuration.fingerprint
        let rules = configuration.classification.folderRules
        let tags = rules.sourceTags
        let previousTarget = previous.fingerprint
        let unfinished = folderTagProgress.withLock { $0 }
        let progress = try pool.write { db -> FolderTagProgress? in
            guard var ledger = try Self.matchingFolderTagLedger(for: configuration, previous: previous, in: db) else { return nil }
            let known = unfinished?.target == ledger.target ? unfinished?.steps ?? [] : []
            let changedSoFar = unfinished?.changed ?? 0
            if ledger.target == target {
                return FolderTagProgress(target: target, steps: ledger.pending.map { scope in
                    known.first { $0.scope == scope } ?? FolderTagProgress.Step(scope: scope)
                }, changed: changedSoFar)
            }
            let isBuiltFromPrevious = previousTarget == ledger.target
            // 整个源那一处:此前没判完的与这次变了的,两样都说得出是哪些文件时只看那些。
            func changedFiles(sourceID: String) -> [String]? {
                var files = Set<String>()
                if ledger.pending.contains(where: { $0.sourceID == sourceID }) {
                    guard let waiting = known.first(where: { $0.scope.sourceID == sourceID })?.files else { return nil }
                    files.formUnion(waiting)
                }
                let before = ledger.tags[sourceID] ?? .untagged, after = tags[sourceID] ?? .untagged
                if before != after {
                    guard isBuiltFromPrevious, before.wide == after.wide, before.folders == after.folders else { return nil }
                    files.formUnion(SpokenWordFolderRules.changedFiles(
                        sourceID: sourceID, from: previous.classification.folderRules, to: rules
                    ))
                }
                return Array(files)
            }
            let scopes = FolderTagLedger.merged(ledger.pending + FolderTagLedger.scopes(from: ledger.tags, to: tags))
            let steps = scopes.map { scope in
                FolderTagProgress.Step(scope: scope, files: scope.folder == nil ? changedFiles(sourceID: scope.sourceID) : nil)
            }
            ledger.tags = tags
            ledger.rest = configuration.fingerprintWithoutFolderTags
            ledger.catalogPathSourceIDs = configuration.classification.catalogPathSourceIDs
            ledger.target = target
            ledger.pending = scopes
            ledger.stored = scopes.isEmpty ? target : FolderTagLedger.unfinishedMark(target: target)
            try Self.setMeta(MetaKey.groupingFingerprint, ledger.stored, in: db)
            try Self.setFolderTagLedger(ledger, in: db)
            return FolderTagProgress(target: target, steps: steps, changed: changedSoFar)
        }
        guard let progress else { return nil }
        folderTagProgress.withLock { $0 = progress.steps.isEmpty ? nil : progress }
        return progress
    }

    /// 一处判完了;最后一处判完时目录就是按新输入分的。
    private func finishFolderTagScope(_ scope: FolderTagLedger.Scope, target: String) throws {
        try pool.write { db in
            guard var ledger = try Self.folderTagLedger(in: db), ledger.target == target else { return }
            ledger.pending.removeAll { $0 == scope }
            if ledger.pending.isEmpty {
                ledger.stored = target
                try Self.setMeta(MetaKey.groupingFingerprint, target, in: db)
            }
            try Self.setFolderTagLedger(ledger, in: db)
        }
    }

    private func reclassifyBatch(
        _ step: inout FolderTagProgress.Step, configuration: LibraryGroupingConfiguration
    ) throws -> (changed: Int, isLast: Bool) {
        var next = step
        let result = try pool.write { db -> (changed: Int, isLast: Bool) in
            guard let sourceKey = try Int64.fetchOne(
                db, sql: "SELECT key FROM source WHERE id = ?", arguments: [next.scope.sourceID]
            ) else { return (0, true) }
            let (rows, isLast) = try Self.nextRows(of: &next, sourceKey: sourceKey, in: db)
            var grouping = GroupingMaintenance(db: db, configuration: configuration)
            var verdicts: [String: ListeningContentKind] = [:]
            var changed = 0
            let base = LibraryCatalogSongCodec.Column.extra + 1
            for row in rows {
                let song = try LibraryCatalogSongCodec.decode(row)
                let stored: Int = row[base]
                let kind = GroupingMaintenance.contentKind(of: song, configuration: configuration, genreVerdicts: &verdicts)
                guard kind != stored else { continue }
                let rowid: Int64 = row[LibraryCatalogSongCodec.Column.rowid]
                try grouping.changeKind(
                    of: song, rowid: rowid, sourceKey: sourceKey, albumKey: row[base + 1], from: stored, to: kind
                )
                // 跟着流水走的索引(系统搜索、App 内搜索)只补这几首。歌曲内容没变,内容修订号不动。
                try db.cachedStatement(sql: "INSERT INTO catalogChange (kind, songRowid, songID) VALUES (?, ?, ?)")
                    .execute(arguments: [LibraryCatalogChangeKind.updated.rawValue, rowid, song.id])
                changed += 1
            }
            if changed > 0 {
                try grouping.flush()
                try Self.bumpRevision(in: db, albumCreditRelevant: false)
                try Self.trimChangeFeed(in: db)
            }
            return (changed, isLast)
        }
        step = next
        return result
    }

    /// 接着看的至多 `folderTagBatchSize` 行:整首歌的列,后面是类别与专辑键。
    private static func nextRows(
        of step: inout FolderTagProgress.Step, sourceKey: Int64, in db: Database
    ) throws -> (rows: [Row], isLast: Bool) {
        let select: String = """
            SELECT \(LibraryCatalogSongCodec.selectColumns), song.kind, song.effectiveAlbumRef \(LibraryCatalogSongCodec.selectFrom)
            """
        if let files = step.files {
            let paths = files[step.position..<min(files.count, step.position + kindPointReadChunk)]
            guard !paths.isEmpty else { return ([], true) }
            step.position += paths.count
            let hashes = Array(Set(paths.map(LibraryCatalogDerivedFields.pathHash)))
            var arguments = StatementArguments(hashes)
            arguments += [sourceKey]
            // 哈希撞上的别的文件也会进来:重判一遍,类别没变就不写。
            let rows = try Row.fetchAll(
                db, sql: "\(select) WHERE song.pathHash IN (\(placeholders(hashes.count))) AND +song.sourceKey = ?",
                arguments: arguments
            )
            return (rows, step.position >= files.count)
        }
        guard let folder = step.scope.folder else {
            let rows = try Row.fetchAll(
                db.cachedStatement(sql: "\(select) WHERE song.sourceKey = ? AND song.rowid > ? ORDER BY song.rowid LIMIT ?"),
                arguments: [sourceKey, step.rowid, folderTagBatchSize]
            )
            if let last = rows.last { step.rowid = last[LibraryCatalogSongCodec.Column.rowid] }
            return (rows, rows.count < folderTagBatchSize)
        }
        let keys = try step.folderKeys ?? folderKeys(
            inside: folder, nativePaths: step.scope.usesNativePaths, sourceKey: sourceKey, in: db
        )
        step.folderKeys = keys
        let inFolder = try db.cachedStatement(
            sql: "\(select) WHERE song.folderKey = ? AND song.rowid > ? ORDER BY song.rowid LIMIT ?"
        )
        var rows: [Row] = []
        while step.position < keys.count, rows.count < folderTagBatchSize {
            let wanted = folderTagBatchSize - rows.count
            let found = try Row.fetchAll(inFolder, arguments: [keys[step.position], step.rowid, wanted])
            rows.append(contentsOf: found)
            if found.count == wanted, let last = found.last {
                step.rowid = last[LibraryCatalogSongCodec.Column.rowid]
            } else {
                step.position += 1
                step.rowid = 0
            }
        }
        return (rows, step.position >= keys.count)
    }

    /// 这个源里就是 `folder` 或在它里面的文件夹,键从小到大。沿文件夹树往下找,只走通往那里的几级和它下面的。
    static func folderKeys(inside folder: String, nativePaths: Bool, sourceKey: Int64, in db: Database) throws -> [Int64] {
        let children = try db.cachedStatement(sql: "SELECT key, name, oddPath FROM folder WHERE sourceKey = ? AND parentKey = ?")
        func identity(_ path: String) -> String? {
            LibraryFolderPathPolicy(scanRoots: [path], encoding: nativePaths ? .native : .legacyNormalized)
                .scanRoots.first?.identityPath
        }
        var found: [Int64] = []
        var frontier: [(key: Int64, path: String?)] = [(0, nil)]
        while let parent = frontier.popLast() {
            for row in try Row.fetchAll(children, arguments: [sourceKey, parent.key]) {
                let key: Int64 = row[0], name: String = row[1], oddPath: String = row[2]
                let path = !oddPath.isEmpty ? oddPath : parent.path.map { GroupingMaintenance.joinFolder($0, name) } ?? name
                let place = identity(path)
                let isInside = place.map { FolderTagLedger.isInside($0, folder) } ?? false
                let leadsThere = place.map { FolderTagLedger.isInside(folder, $0) } ?? false
                if isInside { found.append(key) }
                // 带百分号的路径,这一级解得开、连着下一级就解不开的都有:多往下看,认宽了只是多重判几首。
                if isInside || leadsThere || path.utf8.contains(UInt8(ascii: "%")) { frontier.append((key, path)) }
            }
        }
        return found.sorted()
    }
}

extension GroupingMaintenance {
    /// 只换一行的类别。署名、流派、文件夹、归哪张专辑都不看类别,原样留着;要重算的是按类别记的几样:它那张专辑的首数与时长、
    /// 署名艺人的首数、书和节目怎么分。调用之前这一行的类别还是 `old`,这一批换完由 `flush` 一起重算。
    mutating func changeKind(
        of song: Song, rowid: Int64, sourceKey: Int64, albumKey: Int64?, from old: Int, to new: Int
    ) throws {
        try db.cachedStatement(sql: "UPDATE song SET kind = ? WHERE rowid = ?").execute(arguments: [new, rowid])
        work.rowsWritten += 1
        if let albumKey { dirty.albums.insert(albumKey) }
        for ref in try Int64.fetchAll(
            db.cachedStatement(sql: "SELECT artistRef FROM songArtistLookup WHERE songRowid = ?"), arguments: [rowid]
        ) {
            work.rowsRead += 1
            dirty.lookupDeltas[GroupingStatKey(artistRef: ref, sourceKey: sourceKey, kind: old), default: 0] -= 1
            dirty.lookupDeltas[GroupingStatKey(artistRef: ref, sourceKey: sourceKey, kind: new), default: 0] += 1
        }
        if Self.spokenKinds.contains(old) { try removeFromBook(rowid: rowid) }
        if Self.spokenKinds.contains(new) { try addToBook(song, rowid: rowid, kind: new) }
    }

    /// 同 `noteExisting` 里书的那一段:它原来相连的条目要重新分书,只剩它的那本书要去掉。
    private mutating func removeFromBook(rowid: Int64) throws {
        guard let row = try Row.fetchOne(
            db.cachedStatement(sql: "SELECT kind, folderLink, albumLink, bookID FROM songBook WHERE songRowid = ?"),
            arguments: [rowid]
        ) else { return }
        let kind: Int = row[0]
        let folderLink: String? = row[1], albumLink: String? = row[2], bookID: String? = row[3]
        if let bookID { dirty.candidateEmptyBooks.insert(GroupingBookKey(id: bookID, kind: kind)) }
        if let folderLink { dirty.bookFolderLinks.insert("\(kind)\u{1}\(folderLink)") }
        if let albumLink { dirty.bookAlbumLinks.insert("\(kind)\u{1}\(albumLink)") }
        try db.cachedStatement(sql: "DELETE FROM songBook WHERE songRowid = ?").execute(arguments: [rowid])
        work.rowsWritten += 1
    }

    /// 同 `writeRow` 里书的那一段。
    private mutating func addToBook(_ song: Song, rowid: Int64, kind: Int) throws {
        let links = SpokenWordBookGroupingRules.linkKeys(of: SpokenWordBookItem(song: song))
        let folderLink = links.folder.map(LibraryCatalogDerivedFields.columnText)
        let albumLink = links.album.map(LibraryCatalogDerivedFields.columnText)
        try db.cachedStatement(sql: "INSERT INTO songBook (songRowid, kind, folderLink, albumLink) VALUES (?, ?, ?, ?)")
            .execute(arguments: [rowid, kind, folderLink, albumLink])
        if let folderLink { dirty.bookFolderLinks.insert("\(kind)\u{1}\(folderLink)") }
        if let albumLink { dirty.bookAlbumLinks.insert("\(kind)\u{1}\(albumLink)") }
        if folderLink == nil, albumLink == nil { dirty.orphanBookRows.insert(rowid) }
        work.rowsWritten += 1
    }
}
