import Foundation

/// 音箱的音量从几到几(UPnP RenderingControl 里 `Volume` 的允许范围)。多数是 0…100,也有 0…30、0…64 这样按自己的格数算的:
/// 照百分比发过去,滑到三分之一就已经是它的最大音量。
public struct DLNAVolumeRange: Equatable, Sendable {
    public let minimum: Int
    public let maximum: Int

    /// 音箱没说明时按这个算。
    public static let percent = DLNAVolumeRange(from: 0, through: 100)

    private init(from minimum: Int, through maximum: Int) {
        self.minimum = minimum
        self.maximum = maximum
    }

    /// 从 RenderingControl 的服务说明(SCPD)里读。没写 `Volume` 的范围、写得不通时是 nil。
    public init?(serviceDescription xml: String) {
        guard let volume = Self.blocks("stateVariable", in: xml)
            .first(where: { DLNADIDLLiteBuilder.extractTag("name", from: $0) == "Volume" }),
              let maximum = DLNADIDLLiteBuilder.extractTag("maximum", from: volume).flatMap({ Int($0) }) else { return nil }
        let minimum = DLNADIDLLiteBuilder.extractTag("minimum", from: volume).flatMap { Int($0) } ?? 0
        guard minimum >= 0, maximum > minimum else { return nil }
        self.init(from: minimum, through: maximum)
    }

    /// 设备说明里,RenderingControl 那个服务自己的说明放在哪。
    public static func serviceDescriptionURL(inDeviceDescription xml: String, baseURL: URL) -> URL? {
        blocks("service", in: xml).lazy
            .filter { DLNADIDLLiteBuilder.extractTag("serviceType", from: $0)?.lowercased().contains("renderingcontrol") == true }
            .compactMap { DLNADIDLLiteBuilder.extractTag("SCPDURL", from: $0) }
            .first { !$0.isEmpty }
            .flatMap { URL(string: $0, relativeTo: baseURL)?.absoluteURL }
    }

    /// 音箱报的刻度在 0…1 里是多少。
    public func level(of value: Int) -> Float {
        Float(min(max(value, minimum), maximum) - minimum) / Float(maximum - minimum)
    }

    /// 0…1 对应音箱的哪一格。
    public func value(at level: Float) -> Int {
        guard level > 0 else { return minimum }
        guard level < 1 else { return maximum }
        let span = maximum - minimum
        // 保留常用音量刻度的舍入；超出 Float 能逐格表示的范围时再用 Double 换算。
        if span <= 1 << 24 { return minimum + Int((level * Float(span)).rounded()) }
        let offset = (Double(level) * Double(span)).rounded()
        guard offset < Double(span) else { return maximum }
        return minimum + Int(offset)
    }

    private static func blocks(_ tag: String, in xml: String) -> [String] {
        xml.components(separatedBy: "</\(tag)>").dropLast().compactMap { part in
            part.range(of: "<\(tag)(?=[\\s>])", options: .regularExpression).map { String(part[$0.lowerBound...]) }
        }
    }
}
