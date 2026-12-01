import Foundation

/// 听歌统计页和首页排行卡「数据来源」的选择。
///
/// 存下来的是一个字符串（两处各一个键）：空串或没存过 = 全部（本机加所有支持统计的服务端，
/// 每次播放只算一次）；`deviceStorageValue` = 只看本机；其他值是一个服务端来源的 ID。
/// 早先的版本里空串表示「本机」，所以没有显式选过的人和选过本机的人读到的是同一个值，
/// 两者都按「全部」看：本机的历史在「全部」里一条不少。
public enum ListeningStatsSourceChoice: Equatable, Sendable {
    case all
    case device
    case server(String)

    /// 「只看本机」存的值。不会是任何来源 ID（来源 ID 是 UUID）。
    public static let deviceStorageValue = "device"

    /// - Parameters:
    ///   - storedValue: 存下来的字符串。
    ///   - serverSourceIDs: 现在启用、支持服务端统计的来源。
    /// 选过的服务端已经不在（删了、停用了）时回到「全部」，不留在一个看不到的来源上；
    /// 没有任何可用服务端时「全部」就是本机（选择器也不显示），所以统一落在 `.device`。
    /// `forcesDevice`：从别处点进来「只看本机」（统计页的 `initiallyShowsLocalHistory`）时带的，压过存下来的选择。
    public static func resolve(
        storedValue: String, serverSourceIDs: [String], forcesDevice: Bool = false
    ) -> ListeningStatsSourceChoice {
        if forcesDevice || serverSourceIDs.isEmpty { return .device }
        if storedValue == deviceStorageValue { return .device }
        if storedValue.isEmpty { return .all }
        return serverSourceIDs.contains(storedValue) ? .server(storedValue) : .all
    }

    /// 写回存储的值。
    public var storageValue: String {
        switch self {
        case .all: return ""
        case .device: return Self.deviceStorageValue
        case .server(let id): return id
        }
    }

    /// 本机和服务端合在一起看。
    public var isMerged: Bool { self == .all }
}
