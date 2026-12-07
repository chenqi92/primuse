import Foundation

/// 写这份音乐源的版本认不认识 `MusicSource.palveniConnect`。
///
/// 还不认识绑定的旧版本读 iCloud 里的源时把这个字段丢掉,改完存回去的记录就没有绑定了;新版本拉到这样一份,
/// 不能当成「绑定删掉了」。所以新版本写源时总带着这个标记(JSON 里的 `palveniConnectWriter`),解码时没见到
/// 标记就说明是旧版本写的,它的 nil 只是没写。合并见 `MusicSource.mergingPalveniConnect(fromLocal:)`。
///
/// 只是来历,不是内容:不参与相等与哈希,两份源只差这个标记时仍然相同。
public struct PalveniConnectWriterMark: Codable, Hashable, Sendable {
    /// 写这份源的版本认识绑定:绑定是 nil 就是真的没有(在那台设备上删掉了)。
    public var knowsBinding: Bool

    public init(knowsBinding: Bool = true) {
        self.knowsBinding = knowsBinding
    }

    public init(from decoder: Decoder) throws {
        knowsBinding = try decoder.singleValueContainer().decode(Bool.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(knowsBinding)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { true }

    public func hash(into hasher: inout Hasher) {}

    /// 解码时这个标记不在:写的是还没有绑定字段的旧版本。
    static let olderWriter = PalveniConnectWriterMark(knowsBinding: false)

    private enum SourceKeys: String, CodingKey {
        case palveniConnectWriter
    }

    /// 从整份音乐源的 JSON 里读标记(`MusicSource.init(from:)` 用);没有或读不出时按旧版本写的算。
    init(decodedFrom decoder: Decoder) {
        guard let container = try? decoder.container(keyedBy: SourceKeys.self),
              let mark = (try? container.decodeIfPresent(Self.self, forKey: .palveniConnectWriter)) ?? nil else {
            self = .olderWriter
            return
        }
        self = mark
    }
}

public extension MusicSource {
    /// 远端这份并进本机时,绑定用哪份。写远端那份的版本不认识绑定(更早的版本存回来的)就留本机的,
    /// 连同本机的标记 —— 本机那份要是也是旧版本写的,标记仍是「不认识」,传出去也不会盖掉别处的绑定。
    /// 写远端那份的版本认识绑定时以远端为准,在别的设备上删掉的绑定这里也跟着删。
    func mergingPalveniConnect(fromLocal local: MusicSource) -> MusicSource {
        guard !palveniConnectWriter.knowsBinding else { return self }
        var merged = self
        merged.palveniConnect = local.palveniConnect
        merged.palveniConnectWriter = local.palveniConnectWriter
        return merged
    }

    /// 编辑页存回时写绑定。绑定没动就照原来的带上,连同来历标记:旧版本写来的源在这里改个名字存回去,
    /// 不能把「不知道有没有」写成「没有」。动过才按这次选的写,证书主机名按这份源的地址补上。
    func applyingPalveniConnectEdit(_ edited: PalveniConnectBinding?, original: MusicSource?) -> MusicSource {
        var source = self
        if let original, original.palveniConnect == edited {
            source.palveniConnect = original.palveniConnect
            source.palveniConnectWriter = original.palveniConnectWriter
        } else {
            source.palveniConnect = edited.map { $0.fillingCertificateHost(from: self) }
        }
        return source
    }
}
