import Foundation

/// 记在本机上的「这个音乐源的服务器是谁」。只在本机，不进源的 JSON，也不随 iCloud 同步：
/// 每台设备各自在自己连得上的线路上认识这台服务器。
///
/// 解码一律宽松：缺字段给默认值，认不出的把握程度按最弱的算，坏掉的一条丢掉不连累其余。
public struct ServerIdentityPin: Codable, Equatable, Sendable {
    /// 记下这个身份时有多大把握。只升不降，见 `ServerIdentityPinPolicy.pinAfterLearning`。
    public enum Strength: Int, Codable, Comparable, Sendable {
        /// 第一次在没有认证服务器的线路上登录成功时记下的（首次信任）。
        case firstUse = 1
        /// 在认证服务器的线路上登录成功时记下的：系统或用户信任过的 HTTPS、覆盖网。
        case authenticatedTransport = 2
        /// 用户看过提示后明确选了「信任这台服务器」。
        case userConfirmed = 3

        public init(from decoder: Decoder) throws {
            let raw = (try? decoder.singleValueContainer().decode(Int.self)) ?? Self.firstUse.rawValue
            self = Strength(rawValue: raw) ?? .firstUse
        }

        public static func < (lhs: Strength, rhs: Strength) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// 身份所在的协议家族（`ServerIdentityProbe.family(for:)`）。不同家族的身份不拿来比。
    public var family: String
    /// 规整过的身份（`ServerIdentityProbe.normalized`）。
    public var identity: String
    public var strength: Strength
    public var learnedAt: Date
    /// 记下它时走的地址，只用于排查。
    public var learnedAddress: String?

    public init(family: String, identity: String, strength: Strength, learnedAt: Date, learnedAddress: String? = nil) {
        self.family = family
        self.identity = identity
        self.strength = strength
        self.learnedAt = learnedAt
        self.learnedAddress = learnedAddress
    }

    private enum CodingKeys: String, CodingKey {
        case family, identity, strength, learnedAt, learnedAddress
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        family = try container.decode(String.self, forKey: .family)
        identity = try container.decode(String.self, forKey: .identity)
        strength = (try? container.decodeIfPresent(Strength.self, forKey: .strength)) ?? .firstUse
        learnedAt = (try? container.decodeIfPresent(Date.self, forKey: .learnedAt)) ?? .distantPast
        learnedAddress = try? container.decodeIfPresent(String.self, forKey: .learnedAddress)
    }
}

/// 一次「这个地址上的不是之前那台服务器」。界面在源上提示它，给「信任这台服务器」与
/// 「保持不连接」两个选择。
public struct ServerIdentityNotice: Codable, Equatable, Sendable, Identifiable {
    public var sourceID: String
    /// 展示用的地址（`主机:端口`）。
    public var address: String
    public var family: String
    /// 这次读到的身份；对面应答了却给不出身份时为 nil。
    public var observedIdentity: String?
    /// 当时钉住的身份。
    public var pinnedIdentity: String
    public var firstDetectedAt: Date
    public var lastDetectedAt: Date
    /// 用户选了「保持不连接」：不再提示，照旧不连。
    public var keepsNotConnecting: Bool

    public var id: String { "\(sourceID)|\(address)|\(observedIdentity ?? "-")" }

    public init(
        sourceID: String,
        address: String,
        family: String,
        observedIdentity: String?,
        pinnedIdentity: String,
        firstDetectedAt: Date,
        lastDetectedAt: Date,
        keepsNotConnecting: Bool = false
    ) {
        self.sourceID = sourceID
        self.address = address
        self.family = family
        self.observedIdentity = observedIdentity
        self.pinnedIdentity = pinnedIdentity
        self.firstDetectedAt = firstDetectedAt
        self.lastDetectedAt = lastDetectedAt
        self.keepsNotConnecting = keepsNotConnecting
    }

    private enum CodingKeys: String, CodingKey {
        case sourceID, address, family, observedIdentity, pinnedIdentity
        case firstDetectedAt, lastDetectedAt, keepsNotConnecting
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sourceID = try container.decode(String.self, forKey: .sourceID)
        address = try container.decode(String.self, forKey: .address)
        family = (try? container.decodeIfPresent(String.self, forKey: .family)) ?? ""
        observedIdentity = try? container.decodeIfPresent(String.self, forKey: .observedIdentity)
        pinnedIdentity = (try? container.decodeIfPresent(String.self, forKey: .pinnedIdentity)) ?? ""
        let detected = (try? container.decodeIfPresent(Date.self, forKey: .firstDetectedAt)) ?? .distantPast
        firstDetectedAt = detected
        lastDetectedAt = (try? container.decodeIfPresent(Date.self, forKey: .lastDetectedAt)) ?? detected
        keepsNotConnecting = (try? container.decodeIfPresent(Bool.self, forKey: .keepsNotConnecting)) ?? false
    }
}

/// 存盘的整份内容。条目坏了只丢那一条。
struct ServerIdentityStoreSnapshot: Codable, Equatable, Sendable {
    var pins: [String: ServerIdentityPin]
    var notices: [ServerIdentityNotice]

    init(pins: [String: ServerIdentityPin] = [:], notices: [ServerIdentityNotice] = []) {
        self.pins = pins
        self.notices = notices
    }

    private enum CodingKeys: String, CodingKey { case pins, notices }

    private struct Lenient<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawPins = try? container.decodeIfPresent([String: Lenient<ServerIdentityPin>].self, forKey: .pins)
        pins = (rawPins ?? [:]).compactMapValues(\.value)
        let rawNotices = try? container.decodeIfPresent([Lenient<ServerIdentityNotice>].self, forKey: .notices)
        notices = (rawNotices ?? []).compactMap(\.value)
    }
}
