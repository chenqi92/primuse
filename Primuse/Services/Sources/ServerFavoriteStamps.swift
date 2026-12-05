import Foundation
import PrimuseKit

// 服务器收藏清单里一首歌的 id 和两个时间,用来把一次同步进来的收藏按收藏的先后交给「我喜欢」
// (`ServerFavoriteOrderPolicy`)。逐字段宽松读:时间缺了或写怪了只当没有,不让这一首、更不让整份收藏读不出来。

/// Plex 收藏(评分不低于阈值的曲目)里的一首。Plex 的「喜欢」就是评 10 分,`lastRatedAt` 是最后一次评分的时间;
/// 老版本的服务器、或很早以前评的分可能没有,那就用 `addedAt`(进 Plex 曲库的时间)。两个都是秒数,数字或数字字符串。
struct PlexFavoriteTrack: Decodable {
    let ratingKey: String?
    let lastRatedAt: Date?
    let addedAt: Date?

    private enum CodingKeys: String, CodingKey { case ratingKey, lastRatedAt, addedAt }

    init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        ratingKey = container.flatMap { ServerFavoriteStampValue.identifier($0, .ratingKey) }
        lastRatedAt = container.flatMap { ServerFavoriteStampValue.epochDate($0, .lastRatedAt) }
        addedAt = container.flatMap { ServerFavoriteStampValue.epochDate($0, .addedAt) }
    }

    func entry(id: String) -> ServerFavoriteOrderPolicy.Entry {
        ServerFavoriteOrderPolicy.Entry(id: id, favoritedAt: lastRatedAt, addedAt: addedAt)
    }
}

/// Subsonic `getStarred2` 里的一首:`starred` 是加星的时间,`created` 是进服务器曲库的时间(ISO 8601)。
/// Navidrome 这类服务器按加星时间从新到旧给,交给「我喜欢」前要倒成早的在前。
struct SubsonicStarredStamp: Decodable {
    let id: String?
    let starred: Date?
    let created: Date?

    private enum CodingKeys: String, CodingKey { case id, starred, created }

    init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        id = container.flatMap { ServerFavoriteStampValue.identifier($0, .id) }
        starred = container.flatMap { ServerFavoriteStampValue.isoDate($0, .starred) }
        created = container.flatMap { ServerFavoriteStampValue.isoDate($0, .created) }
    }

    /// 收藏清单(服务器给的先后)按加星的先后排,早的在前;对不上时间的当作最早(`ServerFavoriteOrderPolicy`)。
    static func oldestFirst(_ ids: [String], stamps: [SubsonicStarredStamp]) -> [String] {
        var byID: [String: SubsonicStarredStamp] = [:]
        for stamp in stamps {
            guard let id = stamp.id, byID[id] == nil else { continue }
            byID[id] = stamp
        }
        guard !byID.isEmpty else { return ids }
        return ServerFavoriteOrderPolicy.oldestFirst(ids.map { id in
            ServerFavoriteOrderPolicy.Entry(id: id, favoritedAt: byID[id]?.starred, addedAt: byID[id]?.created)
        })
    }
}

private enum ServerFavoriteStampValue {
    /// 同两种服务器读 id 的规则:去掉首尾空白的非空字符串,或整数。
    static func identifier<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key) -> String? {
        if let text = try? container.decode(String.self, forKey: key) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = try? container.decode(Int64.self, forKey: key) { return String(number) }
        return nil
    }

    static func epochDate<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key) -> Date? {
        let seconds = (try? container.decode(Double.self, forKey: key))
            ?? (try? container.decode(String.self, forKey: key)).flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        return ServerFavoriteOrderPolicy.date(epochSeconds: seconds)
    }

    static func isoDate<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key) -> Date? {
        (try? container.decode(String.self, forKey: key)).flatMap { SubsonicCatalogDateParser.shared.date(from: $0) }
    }
}
