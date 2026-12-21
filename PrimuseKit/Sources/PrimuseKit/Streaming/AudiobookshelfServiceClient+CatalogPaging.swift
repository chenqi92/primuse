import Foundation

/// 一个库现在有几条、最新入库的是哪一条(`sort=addedAt&desc=1&limit=1`,一个请求)。
public struct AudiobookshelfLibraryProbe: Sendable, Equatable {
    /// 服务端没报总数(很老的版本)时为 nil:这种服务端没法按偏移续扫。
    public let total: Int?
    public let newestItemID: String?
    public let newestAddedAt: Date?

    public init(total: Int?, newestItemID: String?, newestAddedAt: Date?) {
        self.total = total
        self.newestItemID = newestItemID
        self.newestAddedAt = newestAddedAt
    }
}

/// 精简清单的一块(`minified=1`,按入库时间升序)。行里有条目 id 和报的单集数 / 文件数,没有单集与文件本身。
public struct AudiobookshelfCatalogBlock: Sendable {
    public let rows: [AudiobookshelfCatalogItem]
    public let total: Int?

    public init(rows: [AudiobookshelfCatalogItem], total: Int?) {
        self.rows = rows
        self.total = total
    }
}

extension AudiobookshelfCatalogItem {
    /// 书按文件 ino、播客按单集 id 生成歌曲。缺一轨会改变后续章节的起点，重复键也无法唯一映射进度。
    static func catalogMedia(_ media: [String: Any], type: MediaType, expected: Int?) -> (
        files: [AudiobookshelfAudioFile], episodes: [AudiobookshelfEpisode], complete: Bool, reported: Int?
    ) {
        let raw = media[type == .book ? "audioFiles" : "episodes"]
        let reported = expected ?? (type == .book ? absInt(media["numAudioFiles"]) : nil)
        // 精简行的零首可以直接跳过；实际给了坏行时，不能让零首绕过详情补取。
        let incomplete = (files: [AudiobookshelfAudioFile](), episodes: [AudiobookshelfEpisode](),
                          complete: false, reported: raw is [Any] && reported == 0 ? nil : reported)
        guard let rows = raw as? [[String: Any]] else { return incomplete }
        var seen = Set<String>()
        switch type {
        case .book:
            var files: [AudiobookshelfAudioFile] = []
            for row in rows where row["exclude"] as? Bool != true {
                guard let file = AudiobookshelfAudioFile(json: row), seen.insert(file.ino).inserted else { return incomplete }
                files.append(file)
            }
            guard files.count >= (expected ?? 0) else { return incomplete }
            return (AudiobookshelfTrackOrder.ordered(files), [], true, reported)
        case .podcast:
            // 单集的时间轴彼此独立。清单不完整也要允许已入库的其他单集按 ID 找到音频。
            var episodes: [AudiobookshelfEpisode] = []
            var ambiguous = Set<String>()
            for row in rows {
                guard let episode = AudiobookshelfEpisode(json: row) else { continue }
                guard seen.insert(episode.id).inserted else { ambiguous.insert(episode.id); continue }
                episodes.append(episode)
            }
            if !ambiguous.isEmpty { episodes.removeAll { ambiguous.contains($0.id) } }
            episodes.sort { lhs, rhs in
                if let l = lhs.publishedAt, let r = rhs.publishedAt, l != r { return l < r }
                return lhs.index < rhs.index
            }
            let complete = episodes.count == rows.count && episodes.count >= (expected ?? 0)
            return ([], episodes, complete, complete ? reported : incomplete.reported)
        }
    }

    public func episodeIndex(forProgressCount count: Int) -> [String: Int]? {
        guard mediaType == .podcast, count > 1 else { return nil }
        return Dictionary(episodes.indices.lazy.map { (episodes[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// 精简清单里报的「这一条会展开出几首」:播客是单集数,书是不含被排除文件的文件数(`numTracks`,
    /// 老版本只有全部文件数);已经是完整形态的直接数。报不出来为 nil。
    public var reportedSongCount: Int? {
        guard !mediaIsComplete else { return mediaType == .podcast ? episodes.count : audioFiles.count }
        return reportedAudioFileCount
    }
}

extension AudiobookshelfServiceClient {
    /// 一次交付一个批次。只支持逐本读取的服务器每三轮就能显示一次进度。
    public var catalogExpansionPageLimit: Int {
        batchExpandUnavailable ? Self.expandedFetchConcurrency * 3 : Self.expandedBatchSize
    }

    public func libraryProbe(libraryID: String) async throws -> AudiobookshelfLibraryProbe {
        let payload = try await authorizedJSON(
            path: "/api/libraries/\(AudiobookshelfAPIProtocol.encodedPathComponent(libraryID))/items",
            queryItems: [
                URLQueryItem(name: "limit", value: "1"),
                URLQueryItem(name: "page", value: "0"),
                URLQueryItem(name: "sort", value: "addedAt"),
                URLQueryItem(name: "desc", value: "1"),
                URLQueryItem(name: "minified", value: "1"),
            ]
        )
        guard let dictionary = payload as? [String: Any],
              let results = dictionary["results"] as? [[String: Any]] else {
            throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.responseNotJSON"))
        }
        let newest = results.first
        return AudiobookshelfLibraryProbe(
            total: absInt(dictionary["total"]),
            newestItemID: newest.flatMap { absNonemptyString($0["id"]) },
            newestAddedAt: newest.flatMap { absDate($0["addedAt"]) }
        )
    }

    /// 第 `blockIndex` 块精简清单(服务端的偏移是 `page × limit`)。
    public func libraryItemBlock(libraryID: String, blockIndex: Int, blockSize: Int) async throws -> AudiobookshelfCatalogBlock {
        guard blockIndex >= 0, blockSize > 0, blockSize <= Self.pageSize else {
            throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.invalidPagination"))
        }
        let payload = try await authorizedJSON(
            path: "/api/libraries/\(AudiobookshelfAPIProtocol.encodedPathComponent(libraryID))/items",
            queryItems: [
                URLQueryItem(name: "limit", value: String(blockSize)),
                URLQueryItem(name: "page", value: String(blockIndex)),
                URLQueryItem(name: "sort", value: "addedAt"),
                URLQueryItem(name: "minified", value: "1"),
            ]
        )
        guard let dictionary = payload as? [String: Any],
              let results = dictionary["results"] as? [[String: Any]] else {
            throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.responseNotJSON"))
        }
        guard results.count <= blockSize else {
            throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.invalidPageCount"))
        }
        let rows = results.compactMap(AudiobookshelfCatalogItem.init(json:))
        guard rows.count == results.count else {
            throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.invalidPageCount"))
        }
        return AudiobookshelfCatalogBlock(rows: rows, total: absInt(dictionary["total"]))
    }

    /// 这个库一共多少个音频(`/stats` 的 `numAudioTracks`)。拿不到(老版本没有这个接口、没权限、回的不对)
    /// 为 nil,不往外抛:它只用来显示进度。
    public func libraryAudioTrackCount(libraryID: String) async -> Int? {
        let path = "/api/libraries/\(AudiobookshelfAPIProtocol.encodedPathComponent(libraryID))/stats"
        guard let payload = try? await authorizedJSON(path: path),
              let stats = payload as? [String: Any],
              let count = absInt(stats["numAudioTracks"]), count >= 0 else { return nil }
        return count
    }

    typealias ExpectedMedia = (type: AudiobookshelfCatalogItem.MediaType, minimum: Int)

    /// 展开结果有时不再带 numTracks 或 numEpisodes。旧版的 numAudioFiles 包含排除项，不能当作可播放轨数。
    public func expandedCatalogItems(for rows: [AudiobookshelfCatalogItem]) async throws
        -> (items: [String: AudiobookshelfCatalogItem], missingCount: Int) {
        var ids: [String] = []
        var seen = Set<String>()
        var expected: [String: ExpectedMedia] = [:]
        for item in rows where item.needsExpandedFetch {
            if seen.insert(item.id).inserted { ids.append(item.id) }
            if item.mediaType == .podcast || item.reportedPlayableCount != nil {
                let minimum = max(item.reportedPlayableCount ?? 0, item.episodes.count, expected[item.id]?.minimum ?? 0)
                expected[item.id] = (item.mediaType, minimum)
            }
        }
        return try await expandedCatalogItems(ids: ids, expected: expected)
    }

    /// 精简行换成完整形态(批量接口每批 50 个,不支持时逐条)。一条都没取回来、又有错误时抛那个错误;
    /// 部分没取回来时 `missingCount` 是没取回来的条数。
    public func expandedCatalogItems(ids: [String], expectedEpisodes: [String: Int] = [:]) async throws
        -> (items: [String: AudiobookshelfCatalogItem], missingCount: Int) {
        try await expandedCatalogItems(ids: ids, expected: expectedEpisodes.mapValues { (.podcast, $0) })
    }

    private func expandedCatalogItems(ids: [String], expected: [String: ExpectedMedia]) async throws
        -> (items: [String: AudiobookshelfCatalogItem], missingCount: Int) {
        guard !ids.isEmpty else { return ([:], 0) }
        let outcome = try await expandedItems(ids: ids, expected: expected)
        if outcome.items.isEmpty, let error = outcome.lastError { throw error }
        let missing = ids.reduce(into: 0) { count, id in
            if outcome.items[id] == nil { count += 1 }
        }
        return (outcome.items, missing)
    }
}
