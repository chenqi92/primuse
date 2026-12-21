import Foundation
import GRDB

/// 暂存行从 0 连续编号。已比对的行里既有无需改动的行，也有已经等到曲库确认的写入。
public struct PagedCatalogCommitProgress: Codable, Equatable, Sendable {
    public let comparedCount: Int
    public let changedCount: Int
    public let catalogCursor: LibraryCatalogChangeCursor
    private let albumDigest: SubsonicAlbumCatalogDigest?

    public init(comparedCount: Int, changedCount: Int, catalogCursor: LibraryCatalogChangeCursor, albumDigest: SubsonicAlbumCatalogDigest?) {
        self.comparedCount = comparedCount
        self.changedCount = changedCount
        self.catalogCursor = catalogCursor
        self.albumDigest = albumDigest
    }

    public func matches(stagedCount: Int, albumDigest: SubsonicAlbumCatalogDigest?) -> Bool {
        comparedCount > 0 && comparedCount <= stagedCount && (0...comparedCount).contains(changedCount)
            && self.albumDigest == albumDigest && catalogCursor.seq >= 0 && catalogCursor.seq < Int64.max
    }

    /// 同样多的专辑也可能换过版本或艺人。每次收尾只算一次，逐张累加，不排序、不复制整份专辑表。
    public static func digest(for enrichment: ServerCatalogEnrichment?) throws -> SubsonicAlbumCatalogDigest? {
        guard let enrichment, !enrichment.albums.isEmpty else { return nil }
        var builder = SubsonicAlbumCatalogDigestBuilder()
        let scope = enrichment.hasOverlappingLibraries ? "overlapping" : "distinct"
        for (key, album) in enrichment.albums {
            if builder.albumCount.isMultiple(of: 500) { try Task.checkCancellation() }
            builder.add(scope: scope, fields: [
                key, album.artist, album.artists?.joined(separator: "\u{1E}"),
                album.created.map { String($0.timeIntervalSinceReferenceDate.bitPattern) },
                album.libraryID, album.releaseType, album.version
            ])
        }
        return builder.digest
    }
}

/// 分页收尾提交里的一批「有变化的行」:最多 `limit` 首,连同下一批从哪里接着读的游标。
/// 整份暂存表不再一次读成 `[Song]`:收尾提交按这个游标一批一批读、一批一批落地。
public struct PagedSongCatalogChangedBatch: Sendable {
    // crash-pattern: allow library-array-property 至多 limit(调用方给,收尾提交用 LibraryScale.importBatchSize)首,落地完就丢
    public let upserts: [Song]
    /// 已经比对到的最后一行的 `orderKey`;下一批从它之后读。
    public let lastOrderKey: Int
    /// 这一批一共比对了多少行(含没变的)。
    public let scannedRowCount: Int
    /// 暂存表已经读完:这一批之后没有更多行了。
    public let reachedEnd: Bool
}

/// 调试用:收尾比对里「一行在库里的样子」与「暂存行合并后的样子」差在哪些字段,只记个数,不记标题与路径。
/// 同时分开记「不套专辑补全就已经不同」与「套了补全才不同」的行数,用来判断差异来自补全还是来自别处。
public final class PagedSongCatalogFieldDifferences: @unchecked Sendable {
    private let lock = NSLock()
    private var fieldCounts: [String: Int] = [:]
    private var comparedRows = 0
    private var newRows = 0
    private var changedBeforeEnrichment = 0
    private var changedAfterEnrichment = 0
    private var sampledRows = 0
    /// 逐字段比对只做前这么多行有变化的:够回答「差在哪些字段」,又不让十几万行的提交多出十几秒的编码。
    static let fieldSampleLimit = 2_000

    public init() {}

    /// 分页扫描途中合并发布的预览页用:交来的行(已按库里的样子补好派生 id)与库里那一行直接比,没有补全这一步。
    public func recordPreview(existing: Song, incoming: Song) {
        record(existing: existing, beforeEnrichment: incoming, afterEnrichment: incoming)
    }

    func record(existing: Song?, beforeEnrichment: Song, afterEnrichment: Song) {
        lock.withLock {
            comparedRows += 1
            guard let existing else {
                newRows += 1
                return
            }
            if existing != beforeEnrichment { changedBeforeEnrichment += 1 }
            guard existing != afterEnrichment else { return }
            changedAfterEnrichment += 1
            guard sampledRows < Self.fieldSampleLimit else { return }
            sampledRows += 1
            let names = Self.differingFields(existing, afterEnrichment)
            // 算「有变化」却没有一个落盘字段不同:差在不落盘的东西上,单独记一栏。
            if names.isEmpty { fieldCounts["(nothing persisted)", default: 0] += 1 }
            for name in names { fieldCounts[name, default: 0] += 1 }
            // 标题不同的再分一下类(只计数,不记内容):真机上每轮都有同样几百首「标题不同」,写入时却判成没变。
            if names.contains("title") {
                fieldCounts["title~" + Self.titleDifferenceKind(existing.title, afterEnrichment.title), default: 0] += 1
            }
            if existing.userMetadataEditedAt != nil { fieldCounts["(user edited)", default: 0] += 1 }
        }
    }

    /// 两个标题差在哪:规范等价(Swift 判等,字节不同)、只差大小写、只差首尾空白、别的。
    static func titleDifferenceKind(_ left: String, _ right: String) -> String {
        if left == right { return "canonical" }
        if left.lowercased() == right.lowercased() { return "case" }
        let trimmed = { (text: String) in text.trimmingCharacters(in: .whitespacesAndNewlines) }
        if trimmed(left) == trimmed(right) { return "space" }
        return "other"
    }

    /// 两首歌按落盘的字段(`Codable` 的键)逐个比,返回不同的字段名。歌的存储是打包过的(公共字段、少见字段各一个盒子),
    /// 反射只看得到盒子,所以走编码。每首歌编码一次,只在调试计数里用,而且只对前 `fieldSampleLimit` 行做。
    static func differingFields(_ left: Song, _ right: Song) -> [String] {
        guard let leftValues = fieldValues(left), let rightValues = fieldValues(right) else { return ["(unreadable)"] }
        var names: [String] = []
        for key in Set(leftValues.keys).union(rightValues.keys) where leftValues[key] != rightValues[key] {
            names.append(key)
            // 装在盒子里的字段(内容信息等)再分一层:真机上整页都是「contentMetadata 不同」时,
            // 要知道差在署名、发行类型、版本还是别的,才分得清是哪一路写进来的。
            let leftBox = leftValues[key] as? [String: NSObject]
            let rightBox = rightValues[key] as? [String: NSObject]
            guard leftBox != nil || rightBox != nil else { continue }
            for subKey in Set((leftBox ?? [:]).keys).union((rightBox ?? [:]).keys)
            where leftBox?[subKey] != rightBox?[subKey] {
                names.append("\(key).\(subKey)")
            }
        }
        return names.sorted()
    }

    private static func fieldValues(_ song: Song) -> [String: NSObject]? {
        guard let data = try? JSONEncoder().encode(song),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object.compactMapValues { $0 as? NSObject }
    }

    /// 一行摘要:比对行数、新行数、补全前后各有多少行不同,以及最多的几个字段。
    public func summary(topFields limit: Int = 8) -> String {
        lock.withLock {
            let top = fieldCounts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
                .prefix(limit)
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: " ")
            return "compared=\(comparedRows) new=\(newRows) changedBeforeEnrichment=\(changedBeforeEnrichment) "
                + "changedAfterEnrichment=\(changedAfterEnrichment) fieldsOfFirst=\(sampledRows): \(top)"
        }
    }

    public var changedAfterEnrichmentCount: Int { lock.withLock { changedAfterEnrichment } }
    public var changedBeforeEnrichmentCount: Int { lock.withLock { changedBeforeEnrichment } }
}

extension PagedSongCatalogStagingStore {
    static func encodeSongPayloads(_ songs: [Song]) throws -> [(String, Data)] {
        guard !songs.isEmpty else { return [] }
        if songs.count < 64 {
            let encoder = JSONEncoder()
            return try songs.map { ($0.id, try Self.encodedPayload($0, encoder: encoder)) }
        }
        let results = ParallelSlots<Result<(String, Data), Error>>.map(count: songs.count, minimumSlice: 64) { range, out in
            let encoder = JSONEncoder()
            for index in range {
                let song = songs[index]
                out.set(index, Result { (song.id, try Self.encodedPayload(song, encoder: encoder)) })
            }
        }
        return try results.map { try $0.get() }
    }

    static func decodeSongPayloads(_ rows: [Row]) throws -> [(orderKey: Int, staged: Song)] {
        guard !rows.isEmpty else { return [] }
        try Task.checkCancellation()
        let inputs: [(orderKey: Int, payload: Data)] = rows.map { ($0["orderKey"], $0["payload"]) }
        if inputs.count < 64 {
            let decoder = JSONDecoder()
            return try inputs.map { input in
                try Task.checkCancellation()
                return (input.orderKey, try Self.decodedPayload(Song.self, from: input.payload, decoder: decoder))
            }
        }
        let results = ParallelSlots<Result<(orderKey: Int, staged: Song), Error>>.map(
            count: inputs.count,
            minimumSlice: 64
        ) { range, out in
            let decoder = JSONDecoder()
            for index in range {
                let input = inputs[index]
                out.set(index, Result {
                    (input.orderKey, try Self.decodedPayload(Song.self, from: input.payload, decoder: decoder))
                })
            }
        }
        try Task.checkCancellation()
        return try results.map { try $0.get() }
    }

    static func decodeStagedSongRows(
        _ rows: [Row],
        enrichment: ServerCatalogEnrichment?
    ) throws -> [(orderKey: Int, song: Song, inspected: Bool)] {
        let inspectedFlags: [Bool] = rows.map { $0["metadataInspected"] }
        let decoded = try decodeSongPayloads(rows)
        return zip(decoded, inspectedFlags).map { entry, inspected in
            let song = enrichment?.applying(to: entry.staged) ?? entry.staged
            return (entry.orderKey, song, inspected)
        }
    }

    /// 取消时，已经交给曲库的一批可能在断点落盘之后才写完。只有改动全在接下来要重读的
    /// 这一批里，才继续沿用之前确认的位置。按 orderKey 只读一批 id，不扫描整个暂存表。
    public func nextComparisonContainsAllChanges(
        sourceID: String, startingAt orderKey: Int, changedIDs: [String]
    ) throws -> Bool {
        guard !changedIDs.isEmpty else { return true }
        guard changedIDs.count <= LibraryScale.maxMaterializedRows else { return false }
        return try database.read { db in
            var remaining = Set(changedIDs)
            let rows = try String.fetchCursor(db, sql: """
                SELECT songID FROM pagedCatalogSongs
                WHERE sourceID = ? AND orderKey >= ? ORDER BY orderKey ASC LIMIT ?
                """, arguments: [sourceID, orderKey, LibraryScale.maxMaterializedRows])
            while let id = try rows.next() {
                remaining.remove(id)
                if remaining.isEmpty { return true }
            }
            return false
        }
    }

    /// 与 `delta` 同一套比对(套补全、与库里已有的行合并、不同才算改),但只往前读到攒够 `limit` 首有变化的行为止,
    /// 返回这一批和游标,调用方落地之后再要下一批。每次调用是一次短读事务,不跨主线程的等待持有。
    ///
    /// `existingSongsByID` 与 `delta` 的同名参数一样:按 id 取库里这个源已有的行。
    /// 一次最多读 `readBatchSize`(上限 1,000)行解码,攒够 `limit` 就停在那一行,不会多出来。
    public func nextChangedBatch(
        sourceID: String,
        afterOrderKey: Int,
        limit: Int,
        enrichment: ServerCatalogEnrichment? = nil,
        readBatchSize: Int = 500,
        comparisonLimit: Int = .max,
        differences: PagedSongCatalogFieldDifferences? = nil,
        existingSongsByID: ([String]) throws -> [String: Song]
    ) throws -> PagedSongCatalogChangedBatch {
        let safeLimit = max(1, limit)
        let readSize = max(1, min(readBatchSize, 1_000))
        return try database.read { db in
            guard try Self.snapshot(sourceID: sourceID, in: db) != nil else {
                throw PagedSongCatalogStagingError.missingStage
            }
            var interner = SongStringInterner()
            // crash-pattern: allow library-array-property 至多 limit 首的一批
            var upserts: [Song] = []
            var lastOrderKey = afterOrderKey
            var scanned = 0
            var reachedEnd = false
            // 没有变化的几十万行也要定期交回游标，避免每次中断都重读整个前缀。
            let maxRows = max(1, comparisonLimit)
            while upserts.count < safeLimit, scanned < maxRows {
                try Task.checkCancellation()
                // 每读一段就放掉这一段留下的自动释放对象(解码暂存的 JSON、按 id 取库里那一行、合并):变化很少时一次调用要
                // 走完整个暂存区(真机 34 万行),不放就一直攒到调用结束 —— 真机 d10 在这七十多秒里涨了约 480 MB,提交一完
                // 就落回去。整源比对的那一版(`SubsonicCatalogPagingPolicy` 的 `delta`)同样逐段放。
                let stop: Bool = try autoreleasepool {
                    let rows = try Row.fetchAll(
                        db,
                        sql: """
                            SELECT orderKey, payload FROM pagedCatalogSongs
                            WHERE sourceID = ? AND orderKey > ? ORDER BY orderKey ASC LIMIT ?
                            """,
                        arguments: [sourceID, lastOrderKey, min(readSize, maxRows - scanned)]
                    )
                    guard !rows.isEmpty else {
                        reachedEnd = true
                        return true
                    }
                    let decoded = try Self.decodeSongPayloads(rows)
                    let existingMap = try existingSongsByID(decoded.map(\.staged.id))
                    var processedAll = true
                    for entry in decoded {
                        if upserts.count >= safeLimit {
                            processedAll = false
                            break
                        }
                        let existing = existingMap[entry.staged.id]
                        var song = enrichment?.applying(to: entry.staged) ?? entry.staged
                        var plain = entry.staged
                        if let existing {
                            song = ServerSongCatalogMergePolicy.merged(existing: existing, incoming: song)
                            if differences != nil {
                                plain = ServerSongCatalogMergePolicy.merged(existing: existing, incoming: entry.staged)
                            }
                        }
                        differences?.record(existing: existing, beforeEnrichment: plain, afterEnrichment: song)
                        scanned += 1
                        lastOrderKey = entry.orderKey
                        if existing != song {
                            song.id = existing?.id ?? song.id
                            interner.intern(&song)
                            upserts.append(song)
                        }
                    }
                    if processedAll, rows.count < readSize, scanned < maxRows {
                        reachedEnd = true
                        return true
                    }
                    return false
                }
                if stop { break }
            }
            return PagedSongCatalogChangedBatch(
                upserts: upserts, lastOrderKey: lastOrderKey, scannedRowCount: scanned, reachedEnd: reachedEnd
            )
        }
    }

    /// 服务端检查过元数据的歌的 id,按 `orderKey` 分块读,一块最多 `limit` 个;`afterOrderKey` 之后没有了返回空数组。
    /// 提交落地之后一块一块交给元数据补全,不再另外握一份整源的 id 集合。
    public func nextInspectedSongIDs(
        sourceID: String, afterOrderKey: Int, limit: Int
    ) throws -> (ids: [String], lastOrderKey: Int) {
        try database.read { db in
            // crash-pattern: allow song-id-collection-property 至多 limit 个 id 的一块
            var ids: [String] = []
            var last = afterOrderKey
            let cursor = try Row.fetchCursor(
                db,
                sql: """
                    SELECT songID, orderKey FROM pagedCatalogSongs
                    WHERE sourceID = ? AND metadataInspected = 1 AND orderKey > ?
                    ORDER BY orderKey ASC LIMIT ?
                    """,
                arguments: [sourceID, afterOrderKey, max(1, limit)]
            )
            while let row = try cursor.next() {
                ids.append(row["songID"])
                last = row["orderKey"]
            }
            return (ids, last)
        }
    }
}
