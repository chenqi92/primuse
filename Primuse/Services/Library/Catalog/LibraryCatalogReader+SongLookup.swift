import Foundation
import PrimuseKit

/// 仅在目录宿主已就绪且版本可读时提供读取接口。
@MainActor
enum LibraryCatalogAccess {
    static func reader(for library: MusicLibrary) -> LibraryCatalogReader? {
        guard let host = library.catalogHost, host.revisions.isReadable else { return nil }
        return host.reader
    }
}

/// `LibraryCatalogReader.read` 在 GCD 队列上跑,看不到调用方 Task 的取消;长遍历经它转过去。
final class LibraryCatalogScanCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }

    func check() throws {
        if isCancelled { throw CancellationError() }
    }
}

extension LibraryCatalogReader {
    /// `read`,但调用方的 Task 被取消时 `body` 能看到(每批检查一次 `cancellation`)。
    func readCancellable<T: Sendable>(
        qos: DispatchQoS.QoSClass = .userInitiated,
        _ body: @escaping @Sendable (LibraryCatalog, LibraryCatalogScanCancellation) throws -> T
    ) async throws -> T {
        let cancellation = LibraryCatalogScanCancellation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await read(qos: qos) { catalog in try body(catalog, cancellation) }
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// 目录本身,给只能同步查的地方(搜索索引按 id 回查)。只在一次操作里用,不要长留。
    func catalogHandle() async throws -> LibraryCatalog {
        try await read { $0 }
    }

    // MARK: - Membership in library order

    /// 一组 id 里在 `scope` 内的歌,按库内顺序(与 `VisibleSongLookup.songs(inLibraryOrder:)` 同序)。
    /// 调用方保证 `ids` 不超过 `LibraryScale.maxMaterializedRows`。
    func songsInLibraryOrder(ids: Set<String>, scope: LibrarySongScope = .visible) async throws -> [Song] {
        guard !ids.isEmpty else { return [] }
        let requested = Array(ids)
        return try await readCancellable { catalog, cancellation in
            var ordered: [(rowid: Int32, song: Song)] = []
            ordered.reserveCapacity(requested.count)
            var start = 0
            while start < requested.count {
                try cancellation.check()
                let end = min(requested.count, start + LibraryScale.maxMaterializedRows)
                let chunk = Array(requested[start..<end])
                var rowidByID: [String: Int32] = [:]
                for (id, rowid) in zip(chunk, try catalog.rowids(forIDs: chunk)) {
                    if let rowid { rowidByID[id] = rowid }
                }
                for song in try catalog.songs(ids: chunk, scope: scope) {
                    if let rowid = rowidByID[song.id] { ordered.append((rowid, song)) }
                }
                start = end
            }
            ordered.sort { $0.rowid < $1.rowid }
            return ordered.map(\.song)
        }
    }

    /// 按 id 取,保持输入顺序;超过物化上限时分批取(调用方的结果本身有界)。
    func songsChunked(ids: [String], scope: LibrarySongScope = .everything) async throws -> [Song] {
        guard !ids.isEmpty else { return [] }
        return try await readCancellable { catalog, cancellation in
            var result: [Song] = []
            result.reserveCapacity(ids.count)
            var start = 0
            while start < ids.count {
                try cancellation.check()
                let end = min(ids.count, start + LibraryScale.maxMaterializedRows)
                result.append(contentsOf: try catalog.songs(ids: Array(ids[start..<end]), scope: scope))
                start = end
            }
            return result
        }
    }

    /// 这些 id 里目录有的(含停用源,与 `MusicLibrary.storedSong(id:)` 同口径)。只查行号,不物化。
    func existingSongIDs(_ ids: [String]) async throws -> Set<String> {
        let requested = Array(Set(ids))
        guard !requested.isEmpty else { return [] }
        return try await readCancellable { catalog, cancellation in
            var existing = Set<String>()
            var start = 0
            while start < requested.count {
                try cancellation.check()
                let end = min(requested.count, start + LibraryScale.maxMaterializedRows)
                let chunk = Array(requested[start..<end])
                for (id, rowid) in zip(chunk, try catalog.rowids(forIDs: chunk)) where rowid != nil {
                    existing.insert(id)
                }
                start = end
            }
            return existing
        }
    }

    // MARK: - External identity candidates

    /// 歌名主体(`ExternalTrackMatchPolicy.normalizedCoreTitle`)在 `coreTitles` 里的歌,库内顺序。
    /// 与 `PlaylistEntryMatcher(songs:matching:)` 先筛的候选相同:元数据匹配一定同歌名主体,
    /// 所以拿这份候选建的匹配器与拿整库建的给出同样的结果。只解出命中的行。
    func songs(matchingCoreTitles coreTitles: Set<String>, scope: LibrarySongScope = .visible) async throws -> [Song] {
        let titles = coreTitles.subtracting([""])
        guard !titles.isEmpty else { return [] }
        return try await readCancellable { catalog, cancellation in
            let found = try catalog.songs(matchingCoreTitles: titles, scope: scope, isCancelled: { cancellation.isCancelled })
            try cancellation.check()
            if let found, !found.usedMatchKeyIndex {
                plog("Catalog title lookup titles=\(found.titlesRead) wanted=\(titles.count) reason=match-keys-not-verified")
            }
            return found?.songs ?? []
        }
    }

    /// 播放记录里按当前曲库 ID 找不到的条目，从目录里只挑出可能对应的歌曲供 `ListeningSongIdentity` 核对。
    /// 路径走 `pathHash` 索引，Subsonic 规范 ID 只扫对应源的身份投影，歌名只扫 `(rowid, title)` 两列再物化命中的少量行。
    /// 物化的总行数不超过 `LibraryScale.maxMaterializedRows`:路径与规范 ID 命中的先收,歌名命中的按歌名成组、
    /// 命中少的先收,放不下的那几个歌名整组不收(「Intro」这类常见歌名)。不收的记录这一轮答不了,结果里没有它们 ——
    /// 这份候选只用来给找不到的记录多指一首能播的歌,不用来删改任何东西。
    /// 整库扫描不等人看,在低一档的队列上读。
    func historyCandidateSongs(
        for requirements: ListeningSongIdentity.CandidateFilterRequirements,
        disabledSourceIDs: Set<String> = [],
        scope: LibrarySongScope = .visible
    ) async throws -> [Song] {
        let filtered = scope.includesDisabledSources
            ? requirements
            : requirements.filteringDisabledSources(disabledSourceIDs)
        guard !filtered.isEmpty else { return [] }
        let subsonicKeysBySource = Dictionary(grouping: filtered.subsonicCanonicalKeys, by: \.sourceID)
            .mapValues(Set.init)
        let budget = LibraryScale.maxMaterializedRows
        return try await readCancellable(qos: .utility) { catalog, cancellation in
            var rowids: [Int32] = []
            var seen = Set<Int32>()
            var pathRowids = Set<Int32>()

            for target in filtered.sourcePaths {
                try cancellation.check()
                let list = try catalog.rowList(sourceID: target.sourceID, filePath: target.filePath)
                // 一个文件(CUE 分轨)的几行要么都收,要么都不收。
                guard rowids.count + list.rowids.count <= budget else { continue }
                for rowid in list.rowids {
                    if seen.insert(rowid).inserted { rowids.append(rowid) }
                    pathRowids.insert(rowid)
                }
            }

            if !subsonicKeysBySource.isEmpty {
                var visited = 0
                for (sourceID, wantedKeys) in subsonicKeysBySource {
                    let sourceScope = LibrarySongScope(
                        sourceID: sourceID,
                        includesDisabledSources: scope.includesDisabledSources
                    )
                    try catalog.forEachSongIdentity(sourceScope) { rowid, _, filePath in
                        visited += 1
                        if visited.isMultiple(of: 1_024), cancellation.isCancelled { return false }
                        if rowids.count < budget,
                           let key = ListeningSongIdentity.subsonicCanonicalKey(sourceID: sourceID, filePath: filePath),
                           wantedKeys.contains(key),
                           seen.insert(rowid).inserted {
                            rowids.append(rowid)
                        }
                        return true
                    }
                    try cancellation.check()
                }
            }

            if !filtered.coreTitles.isEmpty, rowids.count < budget {
                // 每个歌名至多记到超出预算的那一行:再多也一样放不下。
                var rowidsByTitle: [String: [Int32]] = [:]
                var visited = 0
                try catalog.forEachSongTitle(scope) { rowid, title in
                    visited += 1
                    if visited.isMultiple(of: 1_024), cancellation.isCancelled { return false }
                    let core = autoreleasepool { ExternalTrackMatchPolicy.normalizedCoreTitle(title) }
                    guard filtered.coreTitles.contains(core), !seen.contains(rowid) else { return true }
                    if (rowidsByTitle[core]?.count ?? 0) <= budget {
                        rowidsByTitle[core, default: []].append(rowid)
                    }
                    return true
                }
                try cancellation.check()
                let groups = rowidsByTitle.sorted { lhs, rhs in
                    lhs.value.count != rhs.value.count ? lhs.value.count < rhs.value.count : lhs.key < rhs.key
                }
                for (_, titleRowids) in groups {
                    guard rowids.count + titleRowids.count <= budget else { break }
                    for rowid in titleRowids where seen.insert(rowid).inserted {
                        rowids.append(rowid)
                    }
                }
            }

            guard !rowids.isEmpty else { return [] }
            rowids.sort()
            var result: [Song] = []
            result.reserveCapacity(rowids.count)
            var start = 0
            while start < rowids.count {
                try cancellation.check()
                let end = min(rowids.count, start + LibraryScale.maxMaterializedRows)
                result.append(contentsOf: try catalog.songs(rowids: rowids[start..<end]))
                start = end
            }
            if !scope.includesDisabledSources, !pathRowids.isEmpty {
                if !disabledSourceIDs.isEmpty {
                    result.removeAll { disabledSourceIDs.contains($0.sourceID) }
                    let hidden = try catalog.excludedSongIDs(among: result.map(\.id))
                    if !hidden.isEmpty { result.removeAll { hidden.contains($0.id) } }
                } else {
                    var visibleIDs = Set<String>()
                    var chunkStart = 0
                    while chunkStart < result.count {
                        try cancellation.check()
                        let chunkEnd = min(result.count, chunkStart + LibraryScale.maxMaterializedRows)
                        let ids = result[chunkStart..<chunkEnd].map(\.id)
                        for song in try catalog.songs(ids: ids, scope: scope) {
                            visibleIDs.insert(song.id)
                        }
                        chunkStart = chunkEnd
                    }
                    result.removeAll { !visibleIDs.contains($0.id) }
                }
            }
            return result
        }
    }

    /// 一批播放记录里歌曲 ID 在目录可见范围里找不到的,补上本机可见的候选(`ListeningSongIdentity.libraryCandidates`)。
    /// 先按 id 问目录哪些还在(只读 id 与所在的源两列,不物化),只给不在的挑候选;歌曲模型不在内存里时照样答。
    func resolveMissingHistorySongIDs(
        events: [HomeListeningEvent],
        disabledSourceIDs: Set<String> = []
    ) async throws -> [String: [String]] {
        let ids = Array(Set(events.map(\.songID)))
        guard !ids.isEmpty else { return [:] }
        let present: Set<String> = try await readCancellable(qos: .utility) { catalog, cancellation in
            var present = Set<String>()
            var start = 0
            while start < ids.count {
                try cancellation.check()
                let end = min(ids.count, start + LibraryScale.maxMaterializedRows)
                for (id, sourceID) in try catalog.sourceIDs(forIDs: Array(ids[start..<end]))
                where !disabledSourceIDs.contains(sourceID) {
                    present.insert(id)
                }
                start = end
            }
            // 标成「不放进资料库」的同停用的源:这里看不见,别处有同一首就认那一首。
            present.subtract(try catalog.excludedSongIDs(among: present))
            return present
        }
        let missingEvents = events.filter { !present.contains($0.songID) }
        let requirements = ListeningSongIdentity.candidateFilterRequirements(for: missingEvents)
        guard !requirements.isEmpty else { return [:] }
        let candidateSongs = try await historyCandidateSongs(
            for: requirements,
            disabledSourceIDs: disabledSourceIDs,
            scope: .visible
        )
        try Task.checkCancellation()
        return await Task.detached(priority: .utility) {
            ListeningSongIdentity.libraryCandidates(events: missingEvents, songs: candidateSongs)
        }.value
    }

    /// 某个源里按路径算出的键(服务端条目 id 等)→ 第一首这样的歌的 id,只收 `wanted` 里的;
    /// `wanted` 为 nil 时整源都收。库内顺序,先到的算数(与按 `library.songs` 走一遍的结果相同)。
    /// 只读身份投影(行号、id、路径),不物化整首歌。
    func firstSongIDs(
        sourceID: String,
        wanting wanted: Set<String>?,
        key: @escaping @Sendable (String) -> String?
    ) async throws -> [String: String] {
        if let wanted, wanted.isEmpty { return [:] }
        return try await readCancellable { catalog, cancellation in
            var result: [String: String] = [:]
            var visited = 0
            try catalog.forEachSongIdentityInPages(.source(sourceID)) { _, id, filePath in
                visited += 1
                if visited.isMultiple(of: 1_024), cancellation.isCancelled { return false }
                guard let value = key(filePath), result[value] == nil else { return true }
                if let wanted {
                    guard wanted.contains(value) else { return true }
                    result[value] = id
                    return result.count < wanted.count
                }
                result[value] = id
                return true
            }
            try cancellation.check()
            return result
        }
    }

    /// 服务端歌单曲目 id → 本地歌曲 id(`ServerPlaylistIdentity.serverItemID(fromFilePath:)`)。
    func serverItemIndex(sourceID: String, wanting wanted: Set<String>?) async throws -> [String: String] {
        try await firstSongIDs(sourceID: sourceID, wanting: wanted) {
            ServerPlaylistIdentity.serverItemID(fromFilePath: $0)
        }
    }

    /// 一轮里逐张对照的歌单共用的一份:整个源走一遍,之后每张只读它引用到的那几行(`songIDs(forServerItems:)`)。
    func serverItemRows(sourceID: String) async throws -> LibraryServerItemRows? {
        try await readCancellable { catalog, cancellation in
            try catalog.serverItemRows(sourceID: sourceID, isCancelled: { cancellation.isCancelled })
        }
    }

    func songIDs(forServerItems items: Set<String>, in rows: LibraryServerItemRows, sourceID: String) async throws -> [String: String] {
        try await readCancellable { catalog, _ in try catalog.songIDs(forServerItems: items, in: rows, sourceID: sourceID) }
    }

    // MARK: - Spotlight

    /// 目录里收进系统搜索的那些内容（可见的歌、专辑、艺人）此刻是哪一份：歌的增删改名、标题、专辑、艺人、加入时间，
    /// 或者停用、启用了源，它才变；另给可见歌曲总数。nil：目录读不了、在导入，或者分组重建做到一半。
    func spotlightContentKey() async -> (key: String, songCount: Int)? {
        guard let (key, songs) = try? await read({ (try $0.discoveryTableKey(), try $0.songCount(.gathered)) }),
              key.rebuildProgress == nil, let identity = key.identity else { return nil }
        return ("\(identity)|\(key.revision)", songs)
    }

    /// Spotlight 收录的歌（选法见 `LibraryCatalog.searchSelection`），整首取出来。结果以 `limit` 为界。
    func spotlightSongSelection(prioritySongIDs: [String], limit: Int) async throws -> LibraryCatalogSpotlightSelection {
        try await readCancellable { (catalog, cancellation) -> LibraryCatalogSpotlightSelection in
            let selection = try catalog.searchSelection(prioritySongIDs: prioritySongIDs, limit: limit, check: cancellation.check)
            var songs: [Song] = []
            songs.reserveCapacity(selection.songs.count)
            for start in stride(from: 0, to: selection.songs.count, by: LibraryScale.importBatchSize) {
                try cancellation.check()
                let page = selection.songs[start..<min(selection.songs.count, start + LibraryScale.importBatchSize)]
                songs += try catalog.songs(ids: page.map(\.id), scope: .gathered)
            }
            return LibraryCatalogSpotlightSelection(
                songs: songs, priorityCount: min(selection.priorityCount, songs.count), visibleCount: selection.visibleCount
            )
        }
    }
}

/// `LibraryCatalogReader.spotlightSongSelection` 的结果:前 `priorityCount` 首是优先的。
struct LibraryCatalogSpotlightSelection: Sendable {
    // crash-pattern: allow library-array-property Spotlight 单轮收录结果,以调用方传入的 limitCap(SpotlightIndexService.maxIndexedSongs)为上限,同步完即弃
    let songs: [Song]
    let priorityCount: Int
    let visibleCount: Int
}
