import Foundation

/// 艺人页按艺人自选的整页底色(#613)。存成一个 JSON 字典「艺人 id → RRGGBB」，随 iCloud 键值同步；
/// 没设的艺人跟随头图取色(或设置里详情页统一的自选色)。
public enum ArtistPageColorPreferences {
    public static let storageKey = "primuse.artist.pageColors.v1"

    public static func colors(in raw: String) -> [String: String] {
        guard !raw.isEmpty, let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return decoded.compactMapValues(normalized)
    }

    public static func hex(for artistID: String, in raw: String) -> String? {
        colors(in: raw)[artistID]
    }

    /// 设上(`hex` 非空)或去掉这位艺人的颜色；一个都不剩时存空串。键按字母排，
    /// 同样的设置每次编出同一个字符串，同步那边不会误以为变了。
    public static func setting(_ hex: String?, for artistID: String, in raw: String) -> String {
        var all = colors(in: raw)
        all[artistID] = hex.flatMap(normalized)
        guard !all.isEmpty else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(all) else { return raw }
        return String(decoding: data, as: UTF8.self)
    }

    /// 六位十六进制，去掉 `#`、统一大写；别的写法不认。
    public static func normalized(_ hex: String) -> String? {
        var digits = hex.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if digits.hasPrefix("#") { digits.removeFirst() }
        guard digits.count == 6, digits.allSatisfy(\.isHexDigit) else { return nil }
        return digits
    }
}
