import CryptoKit
import Foundation

/// Subsonic 系(Navidrome、Airsonic、Gonic…)整库专辑列表的指纹。
///
/// 这一族没有「自某时以来改了哪些歌」的接口, 唯一的信号是 `getScanStatus.lastScan`: 服务器每扫
/// 一次(文件监视、重启、定时、App 请求的完整扫描)它都会变, 不管曲库有没有变, 而每变一次 App 就要
/// 把每一首歌重新拉一遍。专辑列表只有几页(每页两千张), 增删歌、换文件、改专辑信息都会改到某张专辑的
/// 曲目数、时长、名称或封面; 指纹没变就不必整库走查。
public struct SubsonicAlbumCatalogDigest: Codable, Equatable, Sendable {
    public var value: String
    public var albumCount: Int

    public init(value: String, albumCount: Int) {
        self.value = value
        self.albumCount = albumCount
    }
}

/// 逐张累加专辑指纹。与顺序无关(各张专辑的哈希按 64 位分段相加), 同一张专辑出现两次就算两次。
public struct SubsonicAlbumCatalogDigestBuilder: Sendable {
    private var lanes: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
    public private(set) var albumCount = 0

    public init() {}

    /// - Parameter fields: 一张专辑参与比较的字段(id、名称、艺人、曲目数、时长、创建时间、年份、封面)。
    ///   播放次数、评分、收藏这类跟着用户操作变的不要放进来。
    public mutating func add(scope: String, fields: [String?]) {
        let joined = ([scope] + fields.map { $0 ?? "\u{0}" }).joined(separator: "\u{1F}")
        let digest = Array(SHA256.hash(data: Data(joined.utf8)))
        func lane(_ index: Int) -> UInt64 {
            digest[index * 8 ..< index * 8 + 8].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        }
        lanes = (lanes.0 &+ lane(0), lanes.1 &+ lane(1), lanes.2 &+ lane(2), lanes.3 &+ lane(3))
        albumCount += 1
    }

    public var digest: SubsonicAlbumCatalogDigest {
        let value = [lanes.0, lanes.1, lanes.2, lanes.3]
            .map { String($0, radix: 16) }
            .joined(separator: ".")
        return SubsonicAlbumCatalogDigest(value: "v1:\(albumCount):" + value, albumCount: albumCount)
    }
}

public enum SubsonicAlbumDigestRefreshPolicy {
    /// 专辑指纹没变也隔这么久走一次完整走查: 只改单曲标签(标题、曲号、单曲艺人)改不到专辑,
    /// 只有完整走查看得见。
    public static let fullWalkInterval: TimeInterval = 72 * 60 * 60

    /// 服务器报扫描过(lastScan 变了), 但整库专辑与上次完整走查时一模一样、那次走查也不算久: 这一轮不走查。
    /// 手动下拉刷新不走这条捷径, 由调用方决定。
    public static func skipsWalk(
        recorded: SubsonicAlbumCatalogDigest?,
        recordedAt: Date?,
        current: SubsonicAlbumCatalogDigest?,
        now: Date
    ) -> Bool {
        guard let recorded, let recordedAt, let current, recorded == current else { return false }
        let age = now.timeIntervalSince(recordedAt)
        return age >= 0 && age < fullWalkInterval
    }
}
