import Foundation

/// Navidrome 网页端那套原生接口(`/api/song`)里能看出「哪些歌变了」:按 `updated_at` 倒序翻页,翻到水位为止。
///
/// `updatedAt` 是文件的修改时间:改标签、换文件都会让它变新;文件丢了(被删、目录没挂载)时服务端把它标成
/// `missing` 并把 `updatedAt` 改成标记的那一刻。所以这份变化源同时报得出改动和删除 —— 标准 Subsonic 接口
/// 两样都给不了(专辑的曲目数把丢失的文件也算进去,删了专辑里几首,专辑列表看不出来)。
///
/// 这不是公开接口(Navidrome 说随时可能改),只拿来加速:任何一步不对就整个放弃,交回按专辑比对的做法。
public enum NavidromeCatalogChangeFeed {
    public struct Row: Equatable, Sendable {
        public let id: String
        public let albumID: String?
        public let isMissing: Bool
        public let updatedAt: Date
        public let libraryID: String?

        public init(id: String, albumID: String?, isMissing: Bool, updatedAt: Date, libraryID: String?) {
            self.id = id
            self.albumID = albumID
            self.isMissing = isMissing
            self.updatedAt = updatedAt
            self.libraryID = libraryID
        }
    }

    public struct Changes: Equatable, Sendable {
        /// 有歌改过、新进来的专辑(服务端 id)。
        public var changedAlbumIDs: Set<String>
        /// 服务端标成丢失的歌(服务端 id)。
        // crash-pattern: allow song-id-collection-property 一轮最多 maximumRows(5,000)行变化,用完即丢
        public var missingSongIDs: Set<String>
        /// 这一轮看到的最新时间,下一轮的水位。
        public var newestChange: Date?
        /// 变化太多,没翻完就停了:这一轮该整库走查。
        public var isTruncated: Bool

        public init(changedAlbumIDs: Set<String> = [], missingSongIDs: Set<String> = [],
                    newestChange: Date? = nil, isTruncated: Bool = false) {
            self.changedAlbumIDs = changedAlbumIDs
            self.missingSongIDs = missingSongIDs
            self.newestChange = newestChange
            self.isTruncated = isTruncated
        }
    }

    public enum Failure: Error, Equatable {
        /// 响应不是按 `updated_at` 倒序排的(服务端不认这个排序),这份变化源不能用。
        case notSortedByUpdate
        case invalidResponse
    }

    public static let pageSize = 500
    public static let maximumRows = 5_000

    /// 水位之后(不含)变过的歌。
    /// - Parameter libraryIDs: 只看这几个库;nil 是全部。
    public static func changes(
        since watermark: Date,
        libraryIDs: Set<String>?,
        baseURL: URL,
        session: inout NavidromeAdmin.Session,
        load: NavidromeAdmin.RequestDataLoader,
        pageSize: Int = NavidromeCatalogChangeFeed.pageSize,
        maximumRows: Int = NavidromeCatalogChangeFeed.maximumRows
    ) async throws -> Changes {
        var changes = Changes()
        var start = 0
        var previous: Date?
        while true {
            try Task.checkCancellation()
            let data = try await NavidromeAdmin.send(
                baseURL: baseURL, path: "api/song", method: "GET",
                query: ["_sort": "updated_at", "_order": "DESC", "_start": String(start), "_end": String(start + pageSize)],
                session: &session, load: load
            )
            let rows = try rows(from: data)
            for row in rows {
                if let previous, row.updatedAt > previous { throw Failure.notSortedByUpdate }
                previous = row.updatedAt
                guard row.updatedAt > watermark else { return changes }
                changes.newestChange = max(changes.newestChange ?? row.updatedAt, row.updatedAt)
                if let libraryIDs, let libraryID = row.libraryID, !libraryIDs.contains(libraryID) { continue }
                if row.isMissing {
                    changes.missingSongIDs.insert(row.id)
                } else if let albumID = row.albumID {
                    changes.changedAlbumIDs.insert(albumID)
                }
            }
            start += rows.count
            if rows.count < pageSize { return changes }
            if start >= maximumRows {
                changes.isTruncated = true
                return changes
            }
        }
    }

    /// 一页 `/api/song` 的行。Go 的空切片会写成 `null`。
    public static func rows(from data: Data) throws -> [Row] {
        let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        if object is NSNull { return [] }
        guard let array = object as? [[String: Any]] else { throw Failure.invalidResponse }
        return try array.map { item in
            guard let id = item["id"] as? String, !id.isEmpty,
                  let stamp = item["updatedAt"] as? String,
                  let updatedAt = SubsonicCatalogDateParser.shared.date(from: stamp) else {
                throw Failure.invalidResponse
            }
            let libraryID: String? = (item["libraryId"] as? Int).map { String($0) }
                ?? (item["libraryId"] as? String)
            let albumID = (item["albumId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return Row(id: id, albumID: albumID, isMissing: item["missing"] as? Bool ?? false,
                       updatedAt: updatedAt, libraryID: libraryID)
        }
    }
}
