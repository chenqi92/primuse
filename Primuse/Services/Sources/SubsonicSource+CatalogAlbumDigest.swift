import Foundation
import PrimuseKit

/// 能给出整库专辑指纹的连接器(Subsonic 系), 见 `SubsonicAlbumCatalogDigest`。
protocol CatalogAlbumDigestConnector: MusicSourceConnector {
    /// 服务器列不出专辑、或者列到一半不可信时返回 nil, 调用方照常整库走查。
    func catalogAlbumDigest() async throws -> SubsonicAlbumCatalogDigest?
}

extension SubsonicSource: CatalogAlbumDigestConnector {
    func catalogAlbumDigest() async throws -> SubsonicAlbumCatalogDigest? {
        try await connect()
        if organizesByLibrary, !excludedLibraryIDs.isEmpty, libraryScope == nil {
            try await prepareLibraryScope(refreshing: false)
        }
        // 只看这个源扫的那几个库; 没限定就是整台服务器。每次都按同一个范围算, 指纹才能比。
        let scopes = libraryScope?.includedLibraryIDs.map { $0.sorted() } ?? [""]
        let wide = SubsonicSearch3Policy.supportsWideAlbumSearch(isOpenSubsonic: isOpenSubsonic, serverType: serverType)
        var builder = SubsonicAlbumCatalogDigestBuilder()
        for scope in scopes {
            var offset = 0
            var usesSearch = wide
            var previousFirstID: String?
            while true {
                try Task.checkCancellation()
                guard let page = try await albumDigestPage(offset: offset, scope: scope, search: usesSearch) else {
                    // search3 不回专辑的老服务器: 这个范围改用 getAlbumList2 从头列。
                    guard usesSearch, offset == 0 else { return nil }
                    usesSearch = false
                    continue
                }
                if page.isEmpty { break }
                // 不认偏移的服务器会一直回同一页; 列不完的指纹不能拿来比。
                guard page.first?.id != previousFirstID,
                      SubsonicCatalogPagingPolicy.isWithinAlbumLimit(builder.albumCount + page.count) else { return nil }
                previousFirstID = page.first?.id
                for album in page { builder.add(scope: scope, fields: album.fields) }
                offset += page.count
            }
        }
        return builder.digest
    }

    /// 一页专辑; search3 的结果里压根没有 album 时返回 nil(由调用方换 getAlbumList2)。
    private func albumDigestPage(offset: Int, scope: String, search: Bool) async throws -> [SubsonicAlbumDigestEntry]? {
        let folder = scope.isEmpty ? [] : [URLQueryItem(name: "musicFolderId", value: scope)]
        if search {
            let container: SubsonicAlbumDigestSearchContainer = try await requestJSON("search3", query: [
                URLQueryItem(name: "query", value: ""), URLQueryItem(name: "artistCount", value: "0"),
                URLQueryItem(name: "songCount", value: "0"), URLQueryItem(name: "albumCount", value: "2000"),
                URLQueryItem(name: "albumOffset", value: String(offset)),
            ] + folder)
            guard let result = container.searchResult3 else { return nil }
            return result.album?.values ?? (offset == 0 ? nil : [])
        }
        let container: SubsonicAlbumDigestListContainer = try await requestJSON("getAlbumList2", query: [
            URLQueryItem(name: "type", value: "alphabeticalByName"), URLQueryItem(name: "size", value: "500"),
            URLQueryItem(name: "offset", value: String(offset)),
        ] + folder)
        guard let result = container.albumList2 else { return nil }
        return result.album?.values ?? []
    }
}

extension RoutedSubsonicConnector: CatalogAlbumDigestConnector {
    func catalogAlbumDigest() async throws -> SubsonicAlbumCatalogDigest? {
        try await routing.withRead { connector in
            guard let provider = connector as? any CatalogAlbumDigestConnector else { return nil }
            return try await provider.catalogAlbumDigest()
        }
    }
}

extension SourceManager {
    /// Subsonic 系的整库专辑指纹; 不支持、连不上或列不完整时为 nil。
    func catalogAlbumDigest(for source: MusicSource) async -> SubsonicAlbumCatalogDigest? {
        guard let provider = connector(for: source) as? any CatalogAlbumDigestConnector else { return nil }
        do {
            return try await provider.catalogAlbumDigest()
        } catch {
            if !OperationCancellationPolicy.isCancellation(error) {
                plog("⚠️ Album digest unavailable for \(source.name): \(error.localizedDescription)")
            }
            return nil
        }
    }
}

/// 参与比较的字段: id、名称、艺人、曲目数、时长、创建时间、年份、封面。播放次数、评分、收藏不算。
private struct SubsonicAlbumDigestEntry: Decodable, Sendable {
    let id: String
    let fields: [String?]

    private enum CodingKeys: String, CodingKey {
        case id, name, artist, songCount, duration, created, year, coverArt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try SubsonicFlexibleValue.requiredString(container, forKey: .id)
        fields = [Optional(id)] + [CodingKeys.name, .artist, .songCount, .duration, .created, .year, .coverArt].map {
            SubsonicFlexibleValue.optionalString(container, forKey: $0)
        }
    }
}

private struct SubsonicAlbumDigestSearchContainer: SubsonicResponseContainer {
    struct Result: Decodable { let album: SubsonicStrictList<SubsonicAlbumDigestEntry>? }
    let status: String
    let error: SubsonicError?
    let searchResult3: Result?
}

private struct SubsonicAlbumDigestListContainer: SubsonicResponseContainer {
    struct Result: Decodable { let album: SubsonicStrictList<SubsonicAlbumDigestEntry>? }
    let status: String
    let error: SubsonicError?
    let albumList2: Result?
}
