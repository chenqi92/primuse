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
    public func expandedCatalogItems(for rows: [AudiobookshelfCatalogItem]) async throws -> AudiobookshelfExpansion {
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

    struct ExpansionOutcome {
        var items: [String: AudiobookshelfCatalogItem] = [:]
        /// 头一个错误说明请求当时怎么样了;后面的可能只是服务端还没回来。
        var firstError: Error?
        var lastError: Error?

        mutating func note(_ error: Error) {
            firstError = firstError ?? error
            lastError = error
        }
    }

    /// 精简行换成完整形态(批量接口每批 50 个,不支持时逐条)。没取回来的列在 `unreadIDs` 里。
    /// 一条都没取回来时先看服务端还在不在:不在就抛出那个错误;还在,就是这几本自己的问题,当成没读到。
    public func expandedCatalogItems(ids: [String], expectedEpisodes: [String: Int] = [:]) async throws -> AudiobookshelfExpansion {
        try await expandedCatalogItems(ids: ids, expected: expectedEpisodes.mapValues { (.podcast, $0) })
    }

    private func expandedCatalogItems(ids: [String], expected: [String: ExpectedMedia]) async throws -> AudiobookshelfExpansion {
        guard !ids.isEmpty else { return AudiobookshelfExpansion(items: [:], unreadIDs: [], unreadError: nil) }
        var outcome = try await expandedItems(ids: ids, expected: expected)
        var unread = ids.filter { outcome.items[$0] == nil }
        var pending = outcome.firstError
        var stopping = Set<String>()
        var askedAgain = false
        // 大书一页一本:这一本取不回来,不能让整个库停在这一页。服务端真断了才停。
        while !unread.isEmpty, let error = pending {
            pending = nil
            let state = try await condition(after: error)
            if state == .gone {
                if outcome.items.isEmpty { throw error }
            } else if Self.isAnswerAboutItem(error) {
                // 明确答复了给不出来的,再取一次也一样。
            } else if state == .answering, !askedAgain {
                // 超时、断线可能只是网络抖了一下,服务端既然还在,单独再取一次。
                askedAgain = true
                let second = try await expandedItems(ids: unread, expected: expected, usesBatch: false)
                outcome.items.merge(second.items) { _, new in new }
                (pending, outcome.lastError) = (second.firstError, second.lastError)
            } else {
                // 一问就断,过一会儿又好了:有一本让服务端整个退出(它碰到坏数据就这样)。一本一本地问,找出是哪本,
                // 同一页里别的书不受牵连。
                for id in unread {
                    let one = try await expandedItems(ids: [id], expected: expected)
                    outcome.items.merge(one.items) { _, new in new }
                    guard one.items.isEmpty, let again = one.firstError else { continue }
                    outcome.lastError = again
                    if try await condition(after: again) == .gone { throw again }
                    if !Self.isAnswerAboutItem(again), (again as? URLError)?.code != .timedOut { stopping.insert(id) }
                }
            }
            unread = unread.filter { outcome.items[$0] == nil }
        }
        return AudiobookshelfExpansion(items: outcome.items, unreadIDs: unread, unreadError: outcome.lastError, stoppingIDs: stopping)
    }

    private enum ServerCondition { case answering, cameBack, gone }

    /// 出错以后服务端怎么样了。请求断在半路或者连不上了,可能是它正在重启:等它一会儿。明摆着没有网络的不等。
    private func condition(after error: any Error) async throws -> ServerCondition {
        guard Self.mayConcernOnlyTheseItems(error) else { return .gone }
        if try await answersOtherRequests() { return .answering }
        guard !Self.meansNoNetwork(error) else { return .gone }
        for pause in transport.restartPatience {
            try await Task.sleep(for: pause)
            if try await answersOtherRequests() { return .cameBack }
        }
        return .gone
    }

    private static func meansNoNetwork(_ error: any Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        return [.notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive, .cannotFindHost, .dnsLookupFailed].contains(code)
    }

    /// 上一次给不出来的书,现在哪几本读得出来了。每本只问一次。
    public func readableItemIDs(among ids: [String]) async -> Set<String> {
        await withTaskGroup(of: String?.self) { group in
            var pending = ids.makeIterator()
            for _ in 0..<Self.expandedFetchConcurrency {
                guard let id = pending.next() else { break }
                group.addTask { await self.isReadable(id) ? id : nil }
            }
            var readable = Set<String>()
            while let answer = await group.next() {
                if let answer { readable.insert(answer) }
                if let id = pending.next() { group.addTask { await self.isReadable(id) ? id : nil } }
            }
            return readable
        }
    }

    private func isReadable(_ id: String) async -> Bool {
        guard let item = try? await item(id: id) else { return false }
        return item.id == id && !item.needsExpandedFetch
    }

    /// 拿一个很小的请求问服务端还在不在。取消照旧往外抛。
    private func answersOtherRequests() async throws -> Bool {
        do {
            _ = try await libraries()
            return true
        } catch {
            try Task.checkCancellation()
            return false
        }
    }

    /// 限流和「暂时不可用」说的是整个服务端,跳过会漏掉好好的书;地址、登录的问题也轮不到某一本。
    private static func mayConcernOnlyTheseItems(_ error: any Error) -> Bool {
        switch error as? AudiobookshelfServiceError {
        case .badServerResponse(let status)?: return status != 429 && status != 503
        case .invalidResponse?: return true
        case .missingCredential?, .invalidURL?, .authenticationFailed?: return false
        case nil: return true // 传输层的错误:内网明文连接由 App 自己收发,抛的不是 `URLError`。
        }
    }

    /// 服务端明确答复了这一条给不出来,再取一次也一样。网关的 502、504 和 408 是没等到答复,不算。
    static func isAnswerAboutItem(_ error: any Error) -> Bool {
        switch error as? AudiobookshelfServiceError {
        case .badServerResponse(let status)?: return ![408, 502, 504].contains(status)
        case .invalidResponse?: return true
        default: return false
        }
    }
}

/// 一批条目换成完整形态的结果。
public struct AudiobookshelfExpansion: Sendable {
    public let items: [String: AudiobookshelfCatalogItem]
    /// 服务端连得上、却没给出完整内容的条目。走查跳过它们、保留原有的行,不让一本书挡住整个库。
    public let unreadIDs: [String]
    public let unreadError: (any Error)?
    /// 其中一问就让服务端整个退出的。那本书在服务端没变之前不能再去问。
    public var stoppingIDs: Set<String> = []

    public var missingCount: Int { unreadIDs.count }

    /// 记进 `AudiobookshelfUnreadBooks` 的样子:会让服务端退出的带上当时的书单签名。
    public func unreadBooks(among rows: [AudiobookshelfCatalogItem], in library: AudiobookshelfLibrary) -> [AudiobookshelfUnreadBooks.Book] {
        guard !unreadIDs.isEmpty else { return [] }
        let unread = Set(unreadIDs)
        return rows.filter { unread.contains($0.id) }.map { row in
            .init(id: row.id, title: row.title, avoidedSignature: stoppingIDs.contains(row.id) ? row.catalogSignature(in: library) : nil)
        }
    }

    /// 写日志用的错误种类:不带地址、书名。
    public var unreadReason: String {
        if !stoppingIDs.isEmpty { return "server stopped" }
        guard let unreadError else { return "incomplete" }
        switch unreadError {
        case AudiobookshelfServiceError.badServerResponse(let status): return "http \(status)"
        case AudiobookshelfServiceError.invalidResponse: return "answer not readable"
        case let error as URLError: return "network \(error.code.rawValue)"
        default: return "other"
        }
    }
}

/// 连着很多批一本都读不出来,是服务端自己出了问题:停下来报错,不把整个库当成没读到走完。
public struct AudiobookshelfUnreadRun: Sendable {
    public static let limit = 25
    private var length = 0

    public init() {}

    public mutating func note(_ expansion: AudiobookshelfExpansion) throws {
        guard expansion.items.isEmpty, !expansion.unreadIDs.isEmpty else {
            length = 0
            return
        }
        length += 1
        guard length >= Self.limit else { return }
        // 不清零:再要同一页照样停在这里。最后那一本的超时、504 也不能原样抛出去,那会被当成隔一会儿再要就好,
        // 这一页就当没读到收下,整个库还是一页页等到底。
        guard let error = expansion.unreadError, AudiobookshelfServiceClient.isAnswerAboutItem(error),
              !ScanTemporaryFailurePolicy.isTemporary(error) else {
            throw AudiobookshelfNoBookReadableError(reason: expansion.unreadReason)
        }
        throw error
    }
}

extension AudiobookshelfRequestTransport {
    /// 服务端退出后由 Docker 或系统拉起来,一般几秒;库很大时启动慢一些。总共等不到一分钟。
    public static let usualRestart: [Duration] = [2, 3, 5, 5, 10, 10, 10, 10].map { .seconds($0) }
}

/// 服务端连得上,却连着 `AudiobookshelfUnreadRun.limit` 批一本书都给不出来。要人去看服务端,过一会儿自己再试没有用。
public struct AudiobookshelfNoBookReadableError: Error, LocalizedError, Sendable, Equatable {
    /// 最后那一批为什么没读出来(见 `AudiobookshelfExpansion.unreadReason`),只进日志。
    public let reason: String

    public init(reason: String) { self.reason = reason }

    public var errorDescription: String? { PMString("error.audiobookshelf.noBookReadable") }
}
