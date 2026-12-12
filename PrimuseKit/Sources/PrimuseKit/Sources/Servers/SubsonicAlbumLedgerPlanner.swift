import CryptoKit
import Foundation

/// 专辑列表里的一个 JSON 值,原样解出来算指纹用(Subsonic 系各家给的专辑字段不一样,写死字段会漏)。
public indirect enum SubsonicLedgerJSON: Decodable, Sendable, Hashable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([SubsonicLedgerJSON])
    case object([String: SubsonicLedgerJSON])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Int64.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([SubsonicLedgerJSON].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: SubsonicLedgerJSON].self))
        }
    }

    /// 对象里的一项。
    public subscript(key: String) -> SubsonicLedgerJSON? {
        if case .object(let fields) = self { return fields[key] }
        return nil
    }

    /// 字符串或数字写成的 id(有的服务端把 id 写成数字)。
    public var identifier: String? {
        switch self {
        case .string(let value): value.isEmpty ? nil : value
        case .integer(let value): String(value)
        default: nil
        }
    }

    /// 与键的顺序无关、类型带标记的写法:同一份内容两次请求得到同一串字。
    func appendCanonical(to output: inout String) {
        switch self {
        case .null: output += "n"
        case .bool(let value): output += value ? "t" : "f"
        case .integer(let value): output += "i\(value);"
        case .number(let value): output += "d\(value);"
        case .string(let value): output += "s\(value.utf8.count):\(value)"
        case .array(let values):
            output += "[\(values.count):"
            for value in values { value.appendCanonical(to: &output) }
            output += "]"
        case .object(let fields):
            output += "{\(fields.count):"
            for key in fields.keys.sorted() {
                output += "\(key.utf8.count):\(key)"
                fields[key]?.appendCanonical(to: &output)
            }
            output += "}"
        }
    }
}

/// 一张专辑在专辑列表里的指纹。
///
/// 服务端给的整条专辑记录(曲目数、时长、名称、艺人、年份、封面、类型、厂牌、风格……)都算进去,只去掉跟着
/// 用户操作变的几项(播放次数、最近播放、评分、收藏)。指纹变了这张专辑才重拉;没变的专辑一首歌都不读。
public enum SubsonicAlbumSignature {
    public static let userStateKeys: Set<String> = ["playCount", "played", "starred", "userRating", "averageRating"]

    public static func signature(scope: String, album: SubsonicLedgerJSON) -> String {
        var canonical = "v1|\(scope.utf8.count):\(scope)|"
        if case .object(let fields) = album {
            SubsonicLedgerJSON.object(fields.filter { !userStateKeys.contains($0.key) }).appendCanonical(to: &canonical)
        } else {
            album.appendCanonical(to: &canonical)
        }
        return SHA256.hash(data: Data(canonical.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

/// 按专辑增量同步的取舍,不碰网络与数据库,两端都能测。
public enum SubsonicAlbumLedgerPlanner {
    /// 一轮最多重拉这么多张专辑;再多就整库分页走一遍(批量 search3 每页两千首,比逐张 getAlbum 省)。
    public static func refetchBudget(albumCount: Int) -> Int {
        max(300, albumCount / 4)
    }

    public struct AlbumDiff: Equatable, Sendable {
        /// 新出现、指纹变了、或者变化源点名的专辑。
        public var changed: [String]
        /// 账本里有、列表里没有的专辑:要么删了,要么列表漂移,逐张问一次。
        public var vanished: [String]

        public init(changed: [String], vanished: [String]) {
            self.changed = changed
            self.vanished = vanished
        }

        public var count: Int { changed.count + vanished.count }
    }

    public static func diff(
        committed: [String: String],
        listed: [String: String],
        alsoChanged: Set<String> = []
    ) -> AlbumDiff {
        var changed = Set<String>()
        for (albumID, signature) in listed where committed[albumID] != signature {
            changed.insert(albumID)
        }
        for albumID in alsoChanged where listed[albumID] != nil {
            changed.insert(albumID)
        }
        var vanished = Set<String>()
        for albumID in committed.keys where listed[albumID] == nil {
            vanished.insert(albumID)
        }
        // 变化源点了名、列表里却没有的专辑:和消失的一样逐张问。
        for albumID in alsoChanged where listed[albumID] == nil && committed[albumID] == nil {
            vanished.insert(albumID)
        }
        return AlbumDiff(changed: changed.sorted(), vanished: vanished.sorted())
    }

    /// 逐张问过的一张专辑:`songIDs` 为 nil 表示服务端说它没了(找不到,或者一首歌都没剩)。
    public struct FetchedAlbum: Equatable, Sendable {
        public var albumID: String
        // crash-pattern: allow song-id-collection-property 一张专辑的曲目(getAlbum 一次返回的歌),用完即丢
        public var songIDs: [String]?

        public init(albumID: String, songIDs: [String]?) {
            self.albumID = albumID
            self.songIDs = songIDs
        }
    }

    public struct Outcome: Equatable, Sendable {
        /// 账本里要改的歌:新的所在专辑,nil 是移出账本。
        public var memberUpdates: [String: String?]
        /// 账本里要改的专辑:新指纹,nil 是移出账本(没了,或者这一轮列表里没它、下轮再认)。
        public var albumUpdates: [String: String?]
        /// 服务端确认没了的歌(服务端 id)。
        // crash-pattern: allow song-id-collection-property 一轮增量里逐张重拉的专辑的成员,受 refetchBudget 限制,用完即丢
        public var removedSongIDs: Set<String>
        /// 账本里原来没有的歌(服务端 id)。
        // crash-pattern: allow song-id-collection-property 一轮增量里逐张重拉的专辑的成员,受 refetchBudget 限制,用完即丢
        public var addedSongIDs: Set<String>
        /// 提交之后账本里的歌数。
        public var songCount: Int
    }

    /// - Parameters:
    ///   - previousMembers: 账本里这些歌原来在哪张专辑(服务端 id):要包含受影响专辑的全部成员、这一轮读到的歌、
    ///     变化源报告丢失的歌。
    ///   - affectedAlbumIDs: 这一轮逐张问过的专辑(变了的与消失的)。
    ///   - missingSongIDs: 变化源直接报告丢失的歌。
    public static func outcome(
        committedSongCount: Int,
        previousMembers: [String: String],
        affectedAlbumIDs: Set<String>,
        fetched: [FetchedAlbum],
        listedSignatures: [String: String],
        missingSongIDs: Set<String>
    ) -> Outcome {
        var seen: [String: String] = [:]
        for album in fetched {
            for songID in album.songIDs ?? [] { seen[songID] = album.albumID }
        }
        var removed = Set<String>()
        for (songID, albumID) in previousMembers where seen[songID] == nil {
            if affectedAlbumIDs.contains(albumID) || missingSongIDs.contains(songID) {
                removed.insert(songID)
            }
        }
        let added = Set(seen.keys.filter { previousMembers[$0] == nil })
        var memberUpdates: [String: String?] = [:]
        for (songID, albumID) in seen where previousMembers[songID] != albumID {
            memberUpdates[songID] = .some(albumID)
        }
        for songID in removed { memberUpdates[songID] = .some(nil) }
        var albumUpdates: [String: String?] = [:]
        for album in fetched {
            if album.songIDs != nil, let signature = listedSignatures[album.albumID] {
                albumUpdates[album.albumID] = .some(signature)
            } else {
                albumUpdates[album.albumID] = .some(nil)
            }
        }
        return Outcome(
            memberUpdates: memberUpdates,
            albumUpdates: albumUpdates,
            removedSongIDs: removed,
            addedSongIDs: added,
            songCount: max(0, committedSongCount - removed.count + added.count)
        )
    }

    /// 账本记得的歌数应当等于服务端报的歌数(完整走查时两边对得上才比):对不上说明有指纹看不出的改动 ——
    /// 典型的是专辑还在、删了其中几首(Navidrome 的专辑曲目数把已丢失的文件也算进去)—— 这一轮改走完整走查。
    public static func countDisagrees(countComparable: Bool, ledgerSongCount: Int, serverItemCount: Int?) -> Bool {
        guard countComparable, let serverItemCount else { return false }
        return ledgerSongCount != serverItemCount
    }

    /// `getScanStatus` 拼的修订(`lastScan|count`)里的歌曲数。
    public static func itemCount(fromRevision revision: String?) -> Int? {
        guard let revision, let separator = revision.lastIndex(of: "|") else { return nil }
        return Int(revision[revision.index(after: separator)...])
    }
}
