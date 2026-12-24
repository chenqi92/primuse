import CoreFoundation
import CryptoKit
import Foundation

private protocol FnMusicLibraryItem: Sendable { var id: String { get } }

public struct FnMusicLibraryRequest: Sendable {
    public let method: String
    public let path: String
    public let queryItems: [URLQueryItem]
    public let body: [String: String]?
}

public struct FnMusicPlaylist: Sendable {
    public let id: String
    public let name: String
    public let coverReference: String?
    public let trackIDs: [String]
    public let tracks: [ExternalPlaylistTrack]
    /// 服务端列出的条数，读不出而跳过的也算在内：只要它大于 0，一首都没认出来也不能当成歌单被清空。
    public let reportedTrackCount: Int
    /// 明细里每首的完整曲目行，键是 `trackIDs` 里的 id。
    public let catalogTracks: [String: FnMusicCatalogTrack]

    /// 能按曲目 id 直接播的歌，和曲库扫描建出来的同一形态。曲库走查（`/track/list`）里没有的曲目
    /// 靠它也能播：飞牛音乐扩展这类插件只把在线歌曲塞进歌单、收藏，不进曲库，播放仍走 `/track/stream`。
    public func playableSongs(sourceID: String) -> [String: Song] {
        FnMusicCueTrackGroups.resolveInMemory(catalogTracks)
            .compactMapValues { $0.makeSong(sourceID: sourceID) }
    }
}

extension FnMusicPlaylist {
    fileprivate init(summary: FnMusicLibraryClient.Summary, tracks: FnMusicLibraryClient.PlaylistTracks) {
        self.init(id: summary.id, name: summary.name, coverReference: summary.coverReference,
                  trackIDs: tracks.ids, tracks: tracks.metadata, reportedTrackCount: tracks.listed,
                  catalogTracks: tracks.catalog)
    }
}

/// `isComplete == false` 表示有条目认不出被跳过了，这份清单不能证明哪首歌被取消了收藏。
public struct FnMusicFavoriteSnapshot: Sendable {
    public let trackIDs: [String]
    public let isComplete: Bool
    /// 清单里每首的完整曲目行，键是 `trackIDs` 里的 id；用法同 `FnMusicPlaylist.catalogTracks`。
    public let catalogTracks: [String: FnMusicCatalogTrack]

    public func playableSongs(sourceID: String) -> [String: Song] {
        FnMusicCueTrackGroups.resolveInMemory(catalogTracks)
            .compactMapValues { $0.makeSong(sourceID: sourceID) }
    }
}

/// 一个歌单在 `/playlist/list` 里的那一行：一次请求就全有，不用读明细。
public struct FnMusicPlaylistIndexEntry: Equatable, Sendable {
    public let id: String
    public let name: String
    public let trackCount: Int?
    /// 封面与更新时间照服务端给的原样留着，只用来比相等。
    public let coverID: String?
    public let updatedAt: String?

    /// 两次相同就当这个歌单没变过。曲目数和更新时间都没有时给 nil：换了歌也看不出来，不能拿它省掉一次读取。
    ///
    /// 飞牛在歌单里换歌、调顺序时更新时间动不动没有证实过，所以调用方还要给「没变」定一个期限。
    public var fingerprint: String? {
        guard trackCount != nil || updatedAt != nil else { return nil }
        let fields: [String?] = [id, name, trackCount.map(String.init), coverID, updatedAt]
        let joined = fields.map { field in field.map { "\($0.utf8.count):\($0)" } ?? "-" }.joined(separator: "|")
        return SHA256.hash(data: Data("1|\(joined)".utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public struct FnMusicPlaylistSnapshot: Sendable {
    public let playlists: [FnMusicPlaylist]
    public let failedPlaylistIDs: Set<String>
    /// 清单里还在、调用方说没变过的歌单：没读明细，既不是失败也不是被删。
    public let unchangedPlaylistIDs: Set<String>
    /// 每个歌单这次在清单里的样子（`FnMusicPlaylistIndexEntry.fingerprint`）；凭清单看不出变没变的不在里面。
    public let indexFingerprints: [String: String]
    /// An unreadable index entry cannot prove that any existing playlist was deleted.
    public let isIndexComplete: Bool
}

/// Uses each platform's existing authenticated session. Only complete pages
/// may become authoritative mirrors or replace a user's favorite state.
public struct FnMusicLibraryClient: Sendable {
    private let load: @Sendable (FnMusicLibraryRequest) async throws -> Data
    /// 没有 `total` 时靠短页判尾，这条上限只防"服务端不分页、每页都满"的死循环。
    private static let pageLimit = 1_000

    public init(load: @escaping @Sendable (FnMusicLibraryRequest) async throws -> Data) {
        self.load = load
    }

    /// `onPlaylist` 每读全一个歌单就交出一个，调用方可以先显示，不必等整轮读完：
    /// 中继慢、App 半路被挂起时，已经读到的歌单不会跟着最慢的那个一起等。
    ///
    /// 一个歌单的明细一首歌一整行，几十个歌单读一遍是几万行。`isUnchanged` 拿歌单 id 与它此刻在清单里的
    /// 指纹来问，答 true 的不读明细，只记在 `unchangedPlaylistIDs` 里。
    public func playlists(
        diagnosticLogger: (@Sendable (String) -> Void)? = nil,
        isUnchanged: (@Sendable (_ id: String, _ indexFingerprint: String) -> Bool)? = nil,
        onPlaylist: (@Sendable (FnMusicPlaylist) async -> Void)? = nil
    ) async throws -> FnMusicPlaylistSnapshot {
        let runID = String(UUID().uuidString.prefix(8))
        let startedAt = Date()
        let log: @Sendable (String) -> Void = { diagnosticLogger?("FN playlists run=\(runID) \($0)") }
        var stage = "index"
        log("stage=index result=started")
        do {
            if diagnosticLogger != nil { try await logServerVersion(log) }
            let index = try await playlistIndex(diagnosticLogger: log)
            let summaries = index.summaries
            let result = index.isComplete ? "complete" : "partial"
            log("stage=index result=\(result) listed=\(index.listedCount) usable=\(summaries.count) invalid=\(index.invalidCount)")
            stage = "detail"
            var trackIDs: [String: PlaylistTracks] = [:]
            var exhaustedRequests = Set<String>()
            let fingerprints = Dictionary(summaries.compactMap { summary in
                summary.indexEntry.fingerprint.map { (summary.id, $0) }
            }, uniquingKeysWith: { first, _ in first })
            let unchanged = Set(summaries.map(\.id).filter { id in
                fingerprints[id].map { isUnchanged?(id, $0) == true } ?? false
            })
            if !unchanged.isEmpty { log("stage=detail result=unchanged skipped=\(unchanged.count)") }
            for attempt in 1...2 {
                for summary in summaries where trackIDs[summary.id] == nil && !unchanged.contains(summary.id)
                    && !exhaustedRequests.contains(summary.id) {
                    try Task.checkCancellation()
                    let context = "playlist=\(LogRedactionPolicy.digest(summary.id)) attempt=\(attempt) expected=\(summary.trackCount.map(String.init) ?? "unknown")"
                    let tracks: PlaylistTracks
                    do {
                        tracks = try await playlistTracks(summary, diagnosticLogger: { log("stage=detail-page \(context) \($0)") })
                    } catch {
                        if OperationCancellationPolicy.isCancellation(error) { throw CancellationError() }
                        if error is HTTPResponseFailure { exhaustedRequests.insert(summary.id) }
                        log("stage=detail result=failed \(context) \(LogRedactionPolicy.errorSummary(error))")
                        continue
                    }
                    trackIDs[summary.id] = tracks
                    log("stage=detail result=complete \(context) received=\(tracks.ids.count) id_shape=\(Self.identifierShape(tracks.ids.first))")
                    await onPlaylist?(FnMusicPlaylist(summary: summary, tracks: tracks))
                }
            }
            let playlists = summaries.compactMap { s in trackIDs[s.id].map { FnMusicPlaylist(summary: s, tracks: $0) } }
            let failed = Set(summaries.map(\.id).filter { trackIDs[$0] == nil }).subtracting(unchanged).union(index.failedIDs)
            log("stage=fetch result=\(result) listed=\(index.listedCount) detailed=\(playlists.count) failed=\(failed.count) index_complete=\(index.isComplete) invalid=\(index.invalidCount) unchanged=\(unchanged.count) elapsed_ms=\(Int(Date().timeIntervalSince(startedAt) * 1_000))")
            return FnMusicPlaylistSnapshot(
                playlists: playlists, failedPlaylistIDs: failed, unchangedPlaylistIDs: unchanged,
                indexFingerprints: fingerprints, isIndexComplete: index.isComplete
            )
        } catch {
            let result = OperationCancellationPolicy.isCancellation(error) ? "cancelled" : "failed"
            log("stage=\(stage) result=\(result) \(LogRedactionPolicy.errorSummary(error))")
            throw error
        }
    }

    /// 按 GUID 读一个歌单(名字、封面与曲目),往歌单里加歌前后各读一次。歌单清单不分页,
    /// 一次请求就能找到它;不在清单里就是被删了。
    public func playlist(id: String) async throws -> FnMusicPlaylist {
        let index = try await playlistIndex(diagnosticLogger: nil)
        guard let summary = index.summaries.first(where: { $0.id == id }) else {
            throw Self.invalidResponse("/playlist/list does not contain playlist \(id)")
        }
        return FnMusicPlaylist(summary: summary, tracks: try await playlistTracks(summary))
    }

    fileprivate struct PlaylistTracks {
        var ids: [String]
        var metadata: [ExternalPlaylistTrack]
        var listed: Int
        var catalog: [String: FnMusicCatalogTrack]
    }

    private func playlistTracks(
        _ summary: Summary,
        diagnosticLogger: (@Sendable (String) -> Void)? = nil
    ) async throws -> PlaylistTracks {
        let rows: Rows<Track> = try await pages(
            path: "/track/playlist-detail/list",
            query: [URLQueryItem(name: "playlistGUID", value: summary.id)],
            allowsDuplicates: true,
            diagnosticLogger: diagnosticLogger,
            parse: Track.init
        )
        let catalog = await resolvedCueCatalog(Self.catalogTracks(rows.items))
        return PlaylistTracks(ids: rows.items.map(\.id), metadata: rows.items.map(\.metadata), listed: rows.listed,
                              catalog: catalog)
    }

    private func resolvedCueCatalog(_ catalog: [String: FnMusicCatalogTrack]) async -> [String: FnMusicCatalogTrack] {
        let inMemory = FnMusicCueTrackGroups.resolveInMemory(catalog)
        guard inMemory.values.contains(where: { $0.isCue && $0.cueStartTime == nil }) else { return inMemory }
        guard let resolved = try? await FnMusicCueTrackGroups.resolveSubset(Array(inMemory.values), using: self) else {
            return inMemory
        }
        var updated = inMemory
        for track in resolved where updated[track.guid] != nil {
            updated[track.guid] = track
        }
        return updated
    }

    private static func catalogTracks(_ items: [Track]) -> [String: FnMusicCatalogTrack] {
        var catalog: [String: FnMusicCatalogTrack] = [:]
        for item in items where catalog[item.id] == nil {
            catalog[item.id] = item.catalog
        }
        return catalog
    }

    /// 单首未定位 CUE 分轨起播前按需查曲目元数据与所属专辑详情，返回同一整轨镜像全部已定位分轨。
    public func resolvedCueTracks(forTrackGUID trackGUID: String) async throws -> [FnMusicCatalogTrack] {
        let data = try await load(FnMusicLibraryRequest(
            method: "GET", path: "/track/metadata",
            queryItems: [URLQueryItem(name: "guid", value: trackGUID)], body: nil
        ))
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        var trackJSON = (payload["track"] as? [String: Any]) ?? payload
        if trackJSON["audioSpec"] == nil, let topAudioSpec = payload["audioSpec"] {
            trackJSON["audioSpec"] = topAudioSpec
        }
        if trackJSON["isCue"] == nil { trackJSON["isCue"] = true }
        guard let seed = FnMusicCatalogTrack(json: trackJSON), seed.guid == trackGUID, seed.isCue else { return [] }
        if seed.cueStartTime != nil { return [seed] }
        var groups = FnMusicCueTrackGroups()
        guard groups.buffer(seed) else { return [] }
        return try await groups.resolvedCatalog(using: self).tracks.filter { $0.cueStartTime != nil }
    }

    func albumTracks(id: String) async throws -> [FnMusicCatalogTrack] {
        let rows: Rows<Track> = try await pages(
            path: "/track/album-detail/list",
            query: [URLQueryItem(name: "albumGUID", value: id), URLQueryItem(name: "sort", value: "trackNo,asc")],
            parse: Track.init
        )
        guard rows.listed == rows.items.count else { throw Self.invalidResponse("Incomplete album track list") }
        return rows.items.compactMap(\.catalog)
    }

    public func favorites(diagnosticLogger: (@Sendable (String) -> Void)? = nil) async throws -> [String] {
        try await favoriteSnapshot(diagnosticLogger: diagnosticLogger).trackIDs
    }

    public func favoriteSnapshot(diagnosticLogger: (@Sendable (String) -> Void)? = nil) async throws -> FnMusicFavoriteSnapshot {
        let runID = String(UUID().uuidString.prefix(8))
        let log: @Sendable (String) -> Void = { message in
            diagnosticLogger?("FN favorites run=\(runID) \(message)")
        }
        log("stage=fetch result=started")
        do {
            let rows: Rows<Track> = try await pages(path: "/favorite-track/list", diagnosticLogger: log, parse: Track.init)
            log("stage=fetch result=complete received=\(rows.items.count) id_shape=\(Self.identifierShape(rows.items.first?.id))")
            let catalog = await resolvedCueCatalog(Self.catalogTracks(rows.items))
            return FnMusicFavoriteSnapshot(trackIDs: rows.items.map(\.id), isComplete: rows.items.count == rows.listed,
                                           catalogTracks: catalog)
        } catch {
            let result = OperationCancellationPolicy.isCancellation(error) ? "cancelled" : "failed"
            log("stage=fetch result=\(result) \(LogRedactionPolicy.errorSummary(error))")
            throw error
        }
    }

    private func logServerVersion(_ log: @Sendable (String) -> Void) async throws {
        do {
            try Task.checkCancellation()
            let data = try await load(FnMusicLibraryRequest(method: "GET", path: "/sys/config", queryItems: [], body: nil))
            try Task.checkCancellation()
            let config = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            log("stage=server api=v1 server_version=\(Self.versionLabel(config?["serverVersion"])) media_version=\(Self.versionLabel(config?["mediasrvVersion"]))")
        } catch {
            if OperationCancellationPolicy.isCancellation(error) { throw error }
            log("stage=server result=unavailable \(LogRedactionPolicy.errorSummary(error))")
        }
    }

    private static func versionLabel(_ value: Any?) -> String {
        guard let value = value as? String, value.count <= 32 else { return "unknown" }
        let components = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...4).contains(components.count), components.allSatisfy({
            !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) }
        }) else { return "unknown" }
        return value
    }

    /// 曲目 id 只放进请求正文、不拼路径，认法和曲库扫描、收藏清单一样：去首尾空白、非空就收。
    /// 原先另套文件名规则，清单里认得出的歌到写收藏时反被本地拦下，点收藏只报「不是曲目 id」（#330）。
    public func setFavorite(trackID rawTrackID: String, isFavorite: Bool) async throws -> FnMusicFavoriteSnapshot {
        let trackID = rawTrackID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trackID.isEmpty else { throw Self.invalidResponse("favorite id is empty") }
        let existing = try await favorites()
        if existing.contains(trackID) != isFavorite {
            try Task.checkCancellation()
            _ = try await load(FnMusicLibraryRequest(
                method: "POST",
                path: isFavorite ? "/favorite-track/create" : "/favorite-track/delete",
                queryItems: [], body: ["trackGUID": trackID]
            ))
        }
        let confirmed = try await favoriteSnapshot()
        guard confirmed.trackIDs.contains(trackID) == isFavorite else {
            throw Self.invalidResponse("favorite-track/list does not reflect the write to \(trackID) id_shape=\(Self.identifierShape(trackID))")
        }
        return confirmed
    }

    /// 歌单清单不分页：网页端不带 page/size 调 `/playlist/list`，只读 `list`。带着分页
    /// 参数去请求，服务端照单全给时条数正好是页大小整数倍就会多翻一页、拿到重复项报错。
    /// `total` 若给了仍要和条数对得上，免得截断的清单被当成权威镜像把本地歌单清空。
    private struct PlaylistIndex {
        var summaries: [Summary] = []
        var failedIDs: Set<String> = []
        var listedCount = 0
        var invalidCount = 0
        var isComplete: Bool { invalidCount == 0 }
    }

    private func playlistIndex(
        diagnosticLogger: (@Sendable (String) -> Void)?
    ) async throws -> PlaylistIndex {
        let path = "/playlist/list"
        try Task.checkCancellation()
        let data = try await load(FnMusicLibraryRequest(method: "GET", path: path, queryItems: [], body: nil))
        try Task.checkCancellation()
        let current = try Self.page(path: path, data: data)
        diagnosticLogger?("stage=index result=received received=\(current.list.count) reported_total=\(current.total.map(String.init) ?? "unknown")")
        if let total = current.total, total != current.list.count {
            throw Self.invalidResponse("\(path): \(current.list.count) items but total \(total)")
        }
        var seen: Set<String> = []
        var result = PlaylistIndex(listedCount: current.list.count)
        for (row, raw) in current.list.enumerated() {
            guard let json = raw as? [String: Any] else {
                result.invalidCount += 1
                diagnosticLogger?("stage=index result=invalid-item row=\(row + 1) item=\(Self.fieldState(raw))")
                continue
            }
            let item: Summary
            do {
                item = try Summary(json)
            } catch {
                result.invalidCount += 1
                if let id = Self.playlistIdentifier(json["guid"]) { result.failedIDs.insert(id) }
                diagnosticLogger?("stage=index result=invalid-item row=\(row + 1) \(Self.playlistFieldStates(json))")
                continue
            }
            guard seen.insert(item.id).inserted else {
                result.invalidCount += 1
                result.failedIDs.insert(item.id)
                diagnosticLogger?("stage=index result=invalid-item row=\(row + 1) reason=duplicate-id")
                continue
            }
            if item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                diagnosticLogger?("stage=index result=name-fallback row=\(row + 1) name=\(Self.fieldState(json["name"]))")
            }
            result.summaries.append(item)
        }
        let failedIDs = result.failedIDs
        result.summaries.removeAll { failedIDs.contains($0.id) }
        return result
    }

    private func pages<Item: FnMusicLibraryItem>(
        path: String,
        query: [URLQueryItem] = [],
        allowsDuplicates: Bool = false,
        diagnosticLogger: (@Sendable (String) -> Void)? = nil,
        parse: (FnMusicJSONObject) throws -> Item
    ) async throws -> Rows<Item> {
        var page = 1
        var pageSize = FnMusicPagingPolicy.pageSize
        // 歌单清单的 trackCount 与明细 total 可能不同；分页只以明细自身的总数为准。
        var total: Int?
        var result: [Item] = []
        var seen: Set<String> = []
        // 翻页与 total 按服务端给出的行数算；认不出的单行只跳过它自己。那一行本来就对不上
        // 本地曲库，拿整份歌单或收藏去陪葬反而让读得出的歌也同步不了。
        var received = 0
        var skipped = 0
        while true {
            try Task.checkCancellation()
            let data = try await load(FnMusicLibraryRequest(
                method: "GET", path: path,
                queryItems: query + [
                    URLQueryItem(name: "page", value: String(page)),
                    URLQueryItem(name: "size", value: String(pageSize)),
                ], body: nil
            ))
            try Task.checkCancellation()
            let current = try Self.page(path: path, data: data)
            if page == 1 {
                pageSize = FnMusicPagingPolicy.pageSize(firstPageCount: current.list.count, total: current.total)
            }
            diagnosticLogger?("page=\(page) received=\(current.list.count) accumulated=\(received) reported_total=\(current.total.map(String.init) ?? "unknown")")
            if let pageTotal = current.total {
                guard total == nil || total == pageTotal else {
                    throw Self.invalidResponse("\(path): total changed from \(total ?? -1) to \(pageTotal)")
                }
                total = pageTotal
            }
            received += current.list.count
            for (row, raw) in current.list.enumerated() {
                guard let json = FnMusicJSONObject(value: raw) else {
                    skipped += 1
                    diagnosticLogger?("page=\(page) result=invalid-item row=\(row + 1) item=\(Self.fieldState(raw)) action=skip")
                    continue
                }
                let item: Item
                do {
                    item = try parse(json)
                } catch {
                    skipped += 1
                    diagnosticLogger?("page=\(page) result=invalid-item row=\(row + 1) guid=\(Self.fieldState(json["guid"])) trackGUID=\(Self.fieldState(json["trackGUID"])) id=\(Self.fieldState(json["id"])) access=\(Self.accessState(json["accessStatus"])) action=skip")
                    continue
                }
                guard allowsDuplicates || seen.insert(item.id).inserted else {
                    throw Self.invalidResponse("\(path): repeated item \(item.id)")
                }
                result.append(item)
            }
            let finished: Bool
            if let total {
                guard received <= total else {
                    throw Self.invalidResponse("\(path): \(received) items exceed total \(total)")
                }
                finished = received == total
                guard finished || current.list.count == pageSize else {
                    throw Self.invalidResponse("\(path): page \(page) is short (\(current.list.count)) with total \(total)")
                }
            } else {
                // 没有 total 时短页就是末页；不分页、一次全给的清单也从这里返回。
                finished = current.list.count != pageSize
            }
            if finished {
                if skipped > 0 { diagnosticLogger?("result=skipped-items skipped=\(skipped) kept=\(result.count)") }
                return Rows(items: result, listed: received)
            }
            page += 1
            guard page <= Self.pageLimit else {
                throw Self.invalidResponse("\(path): more than \(Self.pageLimit) pages")
            }
        }
    }

    private struct Rows<Item> { var items: [Item]; var listed: Int }
    private struct Page { var list: [Any]; var total: Int? }

    private static func playlistFieldStates(_ json: [String: Any]) -> String {
        "guid=\(fieldState(json["guid"], playlistIdentifier: true)) name=\(fieldState(json["name"])) "
            + "id=\(fieldState(json["id"], identifier: true)) playlistGUID=\(fieldState(json["playlistGUID"], identifier: true)) "
            + "title=\(fieldState(json["title"])) trackCount=\(fieldState(json["trackCount"]))"
    }

    private static func fieldState(_ value: Any?, identifier: Bool = false, playlistIdentifier: Bool = false) -> String {
        guard let value else { return "missing" }
        if value is NSNull { return "null" }
        if let string = value as? String {
            if string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "empty-string" }
            if playlistIdentifier { return Self.playlistIdentifier(string) == nil ? "invalid-string" : "string" }
            return identifier && !validID(string) ? "invalid-string" : "string"
        }
        if let number = value as? NSNumber {
            return CFGetTypeID(number) == CFBooleanGetTypeID() ? "boolean" : "number"
        }
        if value is [Any] { return "array" }
        if value is [String: Any] { return "object" }
        return "other"
    }

    /// 只描述 id 的形状、不带内容（`hex32`、`len=40 chars=alnum,slash`），
    /// 歌单读出来却对不上曲库时，靠它认出服务端是不是换了 id 格式。
    private static func identifierShape(_ id: String?) -> String {
        guard let id, !id.isEmpty else { return "none" }
        let scalars = id.unicodeScalars
        if scalars.allSatisfy({ $0.properties.isASCIIHexDigit }) { return "hex\(scalars.count)" }
        let classes: [(String, (Unicode.Scalar) -> Bool)] = [
            ("alnum", { $0.isASCII && ($0.properties.isAlphabetic || $0.properties.isASCIIHexDigit) }),
            ("dash", { $0 == "-" || $0 == "_" }),
            ("dot", { $0 == "." || $0 == ":" }),
            ("slash", { $0 == "/" || $0 == "\\" }),
            ("space", { $0.properties.isWhitespace }),
            ("control", { CharacterSet.controlCharacters.contains($0) }),
        ]
        var present = classes.filter { scalars.contains(where: $0.1) }.map(\.0)
        if scalars.contains(where: { scalar in !classes.contains { $0.1(scalar) } }) { present.append("other") }
        return "len=\(scalars.count) chars=\(present.joined(separator: ","))"
    }

    private static func accessState(_ value: Any?) -> String {
        switch integer(value) {
        case 0: "available"
        case 1, 3: "missing"
        case 2, 4: "permission-denied"
        default: "unknown"
        }
    }

    /// 飞牛的分页对象是 `{list, total}`；空集合时 `list` 为 `null`，不分页清单可省略 `total`。
    private static func page(path: String, data: Data) throws -> Page {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw invalidResponse("\(path): page is not an object")
        }
        var page = Page(list: [], total: nil)
        if let raw = object["list"], !(raw is NSNull) {
            guard let list = raw as? [Any] else { throw invalidResponse("\(path): list is not an array") }
            page.list = list
        }
        if let raw = object["total"], !(raw is NSNull) {
            guard let total = integer(raw), total >= 0 else { throw invalidResponse("\(path): total is not a count") }
            page.total = total
        }
        return page
    }

    /// 曲目 id 只拿去对本地曲库、不拼路径，取法要和曲库扫描（`FnMusicCatalogTrack`）一致：
    /// 去首尾空白、非空就收。原先另套文件名规则，飞牛 1.0.10 上曲库照收的 guid 到了歌单明细、
    /// 收藏里被判无效，一首不过整份歌单作废，歌单和收藏一个都同步不下来。
    private struct Track: FnMusicLibraryItem {
        let id: String
        let metadata: ExternalPlaylistTrack
        let catalog: FnMusicCatalogTrack?
        init(_ json: FnMusicJSONObject) throws {
            guard let id = fnMusicFirstNonemptyString(json, keys: ["guid", "trackGUID", "id"]) else {
                throw FnMusicLibraryClient.invalidResponse("track without a usable guid")
            }
            self.id = id
            let track = FnMusicCatalogTrack(row: json)
            catalog = track
            metadata = ExternalPlaylistTrack(
                title: fnMusicFirstNonemptyString(json, keys: ["title", "trackTitle", "name", "filename"]) ?? "",
                artists: track?.artistNames ?? [],
                album: track?.albumName,
                duration: track?.durationMilliseconds.flatMap { $0 > 0 ? Double($0) / 1_000 : nil },
                externalID: id
            )
        }
    }

    fileprivate struct Summary: FnMusicLibraryItem {
        let id: String
        let name: String
        let coverReference: String?
        let trackCount: Int?
        let indexEntry: FnMusicPlaylistIndexEntry

        init(_ json: [String: Any]) throws {
            guard let id = FnMusicLibraryClient.playlistIdentifier(json["guid"]) else {
                throw FnMusicLibraryClient.invalidResponse("playlist without guid or name")
            }
            self.id = id
            self.name = json["name"] as? String ?? ""
            trackCount = FnMusicLibraryClient.integer(json["trackCount"])
            if let trackCount, trackCount < 0 { throw FnMusicLibraryClient.invalidResponse("negative trackCount") }
            if let rawCount = json["trackCount"], !(rawCount is NSNull), trackCount == nil {
                throw FnMusicLibraryClient.invalidResponse("trackCount is not a count")
            }
            coverReference = FnMusicLibraryClient.identifier(json["coverId"]).map {
                FnMusicAPIProtocol.coverReference(coverID: $0, revision: FnMusicLibraryClient.integer(json["updatedAt"]))
            }
            indexEntry = FnMusicPlaylistIndexEntry(
                id: id, name: name, trackCount: trackCount,
                coverID: FnMusicLibraryClient.scalarText(json["coverId"]),
                updatedAt: FnMusicLibraryClient.scalarText(json["updatedAt"])
            )
        }
    }

    /// 字符串或数字的原样文字；别的（空、布尔、对象）为 nil。
    private static func scalarText(_ value: Any?) -> String? {
        if let text = value as? String { return text.isEmpty ? nil : text }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.stringValue
    }

    private static func identifier(_ value: Any?) -> String? {
        guard let value = value as? String, validID(value) else { return nil }
        return value
    }

    /// Playlist IDs are opaque query values, never filesystem components.
    /// Preserve whitespace, separators and Unicode format characters exactly.
    private static func playlistIdentifier(_ value: Any?) -> String? {
        guard let value = value as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !value.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return nil }
        return value
    }

    private static func validID(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".."
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && !value.contains("/")
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func integer(_ value: Any?) -> Int? {
        if let value = value as? String { return Int(value) }
        if let value = value as? NSNumber,
           CFGetTypeID(value) != CFBooleanGetTypeID(),
           value.doubleValue == Double(value.intValue) { return value.intValue }
        return nil
    }

    /// `reason` 是给日志看的英文技术说明，跟在本地化文案后面：同一句「响应不是有效的
    /// 飞牛音乐 JSON」曾经把"空列表是 null"和"真的坏了"混在一起，三天都没人看得出来。
    private static func invalidResponse(_ reason: String) -> FnMusicServiceError {
        .invalidResponse(PMString("error.catalog.invalidFnMusicJSON") + " [\(reason)]")
    }
}
