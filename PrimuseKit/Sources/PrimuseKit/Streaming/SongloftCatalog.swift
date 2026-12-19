import Foundation

extension SongloftTrack {
    /// 服务端更新时间精确到秒。连续改标题或调整书中顺序时，同一秒内也要让合并识别出变化。
    func catalogRevision(book: (id: Int64, name: String, ordinal: Int)? = nil) -> String {
        let fields: [String?] = [
            String(id), updatedAt, fileModifiedAt, addedAt, fileSize.map(String.init), type, title, artist,
            album, genre, track, filePath, format, coverUrl, year.map(String.init), duration.map { String($0) },
            bitRate.map(String.init), sampleRate.map(String.init), cueSourcePath, cueTrackIndex.map(String.init),
            isVideo.map(String.init), isLive.map(String.init), book.map { String($0.id) }, book?.name,
            book.map { String($0.ordinal) }
        ]
        let encoded = fields.map { $0.map { "\($0.utf8.count):\($0)" } ?? "-" }.joined()
        return "songloft:" + SongloftAPIProtocol.digest(encoded)
    }
}

extension SongloftTrackPage {
    func validate(offset requestedOffset: Int, limit requestedLimit: Int) throws {
        guard requestedOffset >= 0, requestedOffset <= 10_000_000, requestedLimit > 0, requestedLimit <= 100_000,
              total >= 0, total <= 10_000_000, offset == requestedOffset, limit == requestedLimit,
              tracks.count <= requestedLimit, songs != nil || offset >= total,
              tracks.allSatisfy({ $0.id > 0 && ($0.type == "local" || $0.type == "remote" || $0.type == "radio") })
        else { throw SongloftServiceError.invalidResponse }
    }
}

public struct SongloftCatalogSnapshot: Equatable, Sendable {
    public let total: Int
    public let newestID: Int64
    public let newestUpdate: Date?
    private let bookDigest: String
    private let sampleDigest: String

    public var revision: String {
        let stamp = newestUpdate.map { String($0.timeIntervalSince1970) } ?? "-"
        return "sl1|\(total)|\(newestID)|\(stamp)|\(bookDigest)|\(sampleDigest)"
    }

    init(total: Int, newestID: Int64, newestUpdate: Date?, books: String, sampleDigest: String) {
        self.total = total
        self.newestID = newestID
        self.newestUpdate = newestUpdate
        bookDigest = SongloftAPIProtocol.digest(books)
        self.sampleDigest = sampleDigest
    }

    public init?(revision: String) {
        let fields = revision.split(separator: "|")
        guard fields.count == 6, fields[0] == "sl1", let count = Int(fields[1]), count >= 0,
              let id = Int64(fields[2]), id >= 0, fields[4].count == 64, fields[5].count == 64 else { return nil }
        total = count
        newestID = id
        if fields[3] == "-" {
            newestUpdate = nil
        } else {
            guard let seconds = Double(fields[3]), seconds.isFinite else { return nil }
            newestUpdate = Date(timeIntervalSince1970: seconds)
        }
        bookDigest = String(fields[4])
        sampleDigest = String(fields[5])
    }

    func permitsWindow(since old: Self) -> Bool {
        guard let now = newestUpdate, let then = old.newestUpdate else { return false }
        return bookDigest == old.bookDigest && total >= old.total && newestID >= old.newestID
            && now.timeIntervalSinceReferenceDate >= then.timeIntervalSinceReferenceDate
            && (total > old.total || newestID == old.newestID)
    }
}

extension SongloftServiceClient {
    private func descendingSongs(
        by field: String, offset: Int = 0, limit: Int, type: String? = nil
    ) async throws -> SongloftTrackPage {
        var query = [
            URLQueryItem(name: "sort", value: field), URLQueryItem(name: "order", value: "desc"),
            URLQueryItem(name: "exclude_playlist_labels", value: "none"),
            URLQueryItem(name: "limit", value: String(limit)), URLQueryItem(name: "offset", value: String(offset))
        ]
        if let type { query.append(URLQueryItem(name: "type", value: type)) }
        let page: SongloftTrackPage = try await json(path: "/songs", query: query)
        try page.validate(offset: offset, limit: limit)
        guard page.tracks.count == min(limit, max(0, page.total - offset)) else {
            throw SongloftServiceError.invalidResponse
        }
        return page
    }

    /// 两个固定宽度的窗口分开观察新增和旧歌改动，避免向 /songs/ids 请求没有分页的整库 ID。
    public func catalogSnapshot(books: String, type: String? = nil) async throws -> SongloftCatalogSnapshot {
        let last = try await descendingSongs(by: "id", limit: 1, type: type)
        let recent = try await descendingSongs(by: "updated_at", limit: 8, type: type)
        guard last.total == recent.total else { throw SongloftServiceError.invalidResponse }
        let signatures = recent.tracks.map { $0.catalogRevision() }
        return SongloftCatalogSnapshot(
            total: last.total, newestID: last.tracks.first?.id ?? 0,
            newestUpdate: SongloftAPIProtocol.date(recent.tracks.first?.updatedAt), books: books,
            sampleDigest: SongloftAPIProtocol.digest(signatures.sorted().joined(separator: "\u{1e}"))
        )
    }

    /// 服务端能按修改时间倒序，不能按时间过滤。多读边界同秒的全部记录。
    /// 没有删除事件，新增 ID 数量与曲库净增长对不上时交回分页走查，绝不靠窗口判删。
    public func changedTracks(
        since old: SongloftCatalogSnapshot, through current: SongloftCatalogSnapshot,
        books: String
    ) async throws -> [SongloftTrack]? {
        if old == current && current.total == 0 { return [] }
        guard current.permitsWindow(since: old), let watermark = old.newestUpdate else { return nil }
        let limit = 200, maxChanges = 2_000
        let cutoff = watermark.addingTimeInterval(-1)
        var changes = [SongloftTrack]()
        var seen = Set<Int64>()
        var additions = 0
        var previous = Date.distantFuture
        var offset = 0
        pages: while offset < current.total {
            try Task.checkCancellation()
            let page = try await descendingSongs(by: "updated_at", offset: offset, limit: limit)
            guard page.total == current.total else { return nil }
            for row in page.tracks {
                guard let date = SongloftAPIProtocol.date(row.updatedAt),
                      date.timeIntervalSinceReferenceDate <= previous.timeIntervalSinceReferenceDate else { return nil }
                previous = date
                if date < cutoff { break pages }
                guard changes.count < maxChanges, seen.insert(row.id).inserted else { return nil }
                if row.id > old.newestID { additions += 1 }
                changes.append(row)
            }
            offset += page.tracks.count
        }
        guard current.total - old.total == additions,
              current.newestID == old.newestID || seen.contains(current.newestID),
              try await catalogSnapshot(books: books) == current else { return nil }
        return changes
    }

    func orderedPlaylistTracks(playlistID: Int64, ids: [Int64]) async throws -> [ExternalPlaylistTrack] {
        guard playlistID > 0 else { throw SongloftServiceError.invalidResponse }
        var result = [ExternalPlaylistTrack]()
        let limit = SongloftAPIProtocol.pageSize
        while result.count < ids.count {
            try Task.checkCancellation()
            let offset = result.count
            let page: SongloftTrackPage = try await json(path: "/playlists/\(playlistID)/songs", query: [
                URLQueryItem(name: "sort", value: "position"), URLQueryItem(name: "order", value: "asc"),
                URLQueryItem(name: "limit", value: String(limit)), URLQueryItem(name: "offset", value: String(offset))
            ])
            try page.validate(offset: offset, limit: limit)
            guard page.total == ids.count, !page.tracks.isEmpty,
                  page.tracks.count <= ids.count - offset else { throw SongloftServiceError.invalidResponse }
            for track in page.tracks {
                guard ids[result.count] == track.id else { throw SongloftServiceError.invalidResponse }
                result.append(track.playlistTrack)
            }
        }
        return result
    }
}

/// 兼容读目录和电台。按需拉下一页，避免后台生产者跑完整个远端目录后滞留在 stream 的缓冲区。
actor SongloftCatalogCursor {
    private let client: SongloftServiceClient
    private let type: String?
    private var start: SongloftCatalogSnapshot?
    private var pagination = SongloftCatalogPagination()
    private var rows = ArraySlice<SongloftTrack>()
    private var finished = false

    init(client: SongloftServiceClient, type: String?) {
        self.client = client
        self.type = type
    }

    func next() async throws -> SongloftTrack? {
        try Task.checkCancellation()
        if let row = rows.popFirst() { return row }
        guard !finished else { return nil }
        if start == nil { start = try await client.catalogSnapshot(books: "", type: type) }
        let page = try await client.trackPage(offset: pagination.offset, type: type)
        let result = try pagination.accept(page, requestedLimit: SongloftAPIProtocol.pageSize)
        rows = result.tracks[...]
        finished = result.finished
        if finished, type == nil {
            let end = try await client.catalogSnapshot(books: "", type: type)
            if start != end || pagination.driftObserved || pagination.offset != end.total {
                await client.recordCatalogDrift()
            }
        }
        return rows.popFirst()
    }
}
