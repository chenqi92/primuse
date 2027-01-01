import Foundation
import PrimuseKit

/// Tolerant JSON decoding helpers for non-standard / online-bridge Emby and
/// Jellyfin servers that emit numeric IDs, floating-point ticks, non-ISO date
/// strings, or occasional malformed rows inside paged `Items` responses.
enum MediaServerFlexibleJSON {
    private struct IgnoredElement: Decodable {}

    static func stringID<K: CodingKey>(
        _ container: KeyedDecodingContainer<K>,
        forKey key: K
    ) -> String? {
        if let text = try? container.decodeIfPresent(String.self, forKey: key) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let signed = try? container.decodeIfPresent(Int64.self, forKey: key) {
            return String(signed)
        }
        if let unsigned = try? container.decodeIfPresent(UInt64.self, forKey: key) {
            return String(unsigned)
        }
        return nil
    }

    static func string<K: CodingKey>(
        _ container: KeyedDecodingContainer<K>,
        forKey key: K
    ) -> String? {
        if let text = try? container.decodeIfPresent(String.self, forKey: key) {
            return text
        }
        if let signed = try? container.decodeIfPresent(Int64.self, forKey: key) {
            return String(signed)
        }
        return nil
    }

    /// 超出整数范围的数字（有的服务器用无符号的 -1 表示未知）当作没有这个字段。
    static func int<K: CodingKey>(
        _ container: KeyedDecodingContainer<K>,
        forKey key: K
    ) -> Int? {
        if let exact = try? container.decodeIfPresent(Int.self, forKey: key) {
            return exact
        }
        if let wide = try? container.decodeIfPresent(Int64.self, forKey: key) {
            return Int(clamping: wide)
        }
        if let floating = try? container.decodeIfPresent(Double.self, forKey: key) {
            return Int(exactly: floating.rounded())
        }
        if let text = try? container.decodeIfPresent(String.self, forKey: key) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = Int(trimmed) { return parsed }
            if let floating = Double(trimmed) { return Int(exactly: floating.rounded()) }
        }
        return nil
    }

    static func int64<K: CodingKey>(
        _ container: KeyedDecodingContainer<K>,
        forKey key: K
    ) -> Int64? {
        if let exact = try? container.decodeIfPresent(Int64.self, forKey: key) {
            return exact
        }
        if let floating = try? container.decodeIfPresent(Double.self, forKey: key) {
            return Int64(exactly: floating.rounded())
        }
        if let text = try? container.decodeIfPresent(String.self, forKey: key) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = Int64(trimmed) { return parsed }
            if let floating = Double(trimmed) { return Int64(exactly: floating.rounded()) }
        }
        return nil
    }

    static func bool<K: CodingKey>(
        _ container: KeyedDecodingContainer<K>,
        forKey key: K
    ) -> Bool? {
        if let flag = try? container.decodeIfPresent(Bool.self, forKey: key) {
            return flag
        }
        if let number = try? container.decodeIfPresent(Int.self, forKey: key) {
            return number != 0
        }
        if let text = try? container.decodeIfPresent(String.self, forKey: key) {
            switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        }
        return nil
    }

    static func date<K: CodingKey>(
        _ container: KeyedDecodingContainer<K>,
        forKey key: K
    ) -> Date? {
        if let raw = try? container.decodeIfPresent(String.self, forKey: key) {
            return parseDate(raw)
        }
        if let timestamp = try? container.decodeIfPresent(Double.self, forKey: key),
           timestamp.isFinite, timestamp > 0 {
            let seconds = timestamp > 10_000_000_000 ? timestamp / 1_000 : timestamp
            return Date(timeIntervalSince1970: seconds)
        }
        return nil
    }

    static func parseDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = fractional.date(from: trimmed) { return parsed }

        // Emby often emits 7-digit .NET ticks (`2026-05-01T12:00:00.1234567Z`)
        // which Foundation's fractional parser may reject on some locales/lengths.
        if let normalizedISO = normalizeSubsecondISO8601(trimmed),
           let parsed = fractional.date(from: normalizedISO) {
            return parsed
        }

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let parsed = plain.date(from: trimmed) { return parsed }

        let fallback = DateFormatter()
        fallback.locale = Locale(identifier: "en_US_POSIX")
        fallback.timeZone = TimeZone(secondsFromGMT: 0)
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd"] {
            fallback.dateFormat = format
            if let parsed = fallback.date(from: trimmed) { return parsed }
        }
        if let numeric = Double(trimmed), numeric.isFinite, numeric > 0 {
            let seconds = numeric > 10_000_000_000 ? numeric / 1_000 : numeric
            return Date(timeIntervalSince1970: seconds)
        }
        return nil
    }

    static func lossyElements<Element: Decodable, K: CodingKey>(
        _ container: KeyedDecodingContainer<K>,
        forKey key: K,
        as type: Element.Type = Element.self
    ) -> [Element] {
        guard var unkeyed = try? container.nestedUnkeyedContainer(forKey: key) else {
            return []
        }
        var items: [Element] = []
        while !unkeyed.isAtEnd {
            if let decoded = try? unkeyed.decode(Element.self) {
                items.append(decoded)
            } else {
                _ = try? unkeyed.decode(IgnoredElement.self)
            }
        }
        return items
    }

    private static func normalizeSubsecondISO8601(_ value: String) -> String? {
        guard let dot = value.firstIndex(of: ".") else { return nil }
        let afterDot = value.index(after: dot)
        var fractionEnd = afterDot
        while fractionEnd < value.endIndex, value[fractionEnd].isNumber {
            fractionEnd = value.index(after: fractionEnd)
        }
        let digitCount = value.distance(from: afterDot, to: fractionEnd)
        guard digitCount > 3 else { return nil }
        let millisEnd = value.index(afterDot, offsetBy: 3)
        let timezoneSuffix = value[fractionEnd...]
        return String(value[..<millisEnd]) + (timezoneSuffix.isEmpty ? "Z" : String(timezoneSuffix))
    }

    static func itemID(from path: String) -> String? {
        if path.hasPrefix("/items/") {
            let body = String(path.dropFirst("/items/".count))
            guard !body.isEmpty else { return nil }
            if let dot = body.lastIndex(of: "."), dot > body.startIndex {
                let ext = String(body[body.index(after: dot)...]).lowercased()
                if PrimuseConstants.supportedAudioExtensions.contains(ext) || ext == "strm" {
                    return String(body[..<dot])
                }
            }
            return body
        }
        let lastComponent = (path as NSString).lastPathComponent
        guard !lastComponent.isEmpty else { return nil }
        return (lastComponent as NSString).deletingPathExtension
    }
}

struct AudioStream: Decodable {
    let type: String?
    let index: Int?
    let codec: String?
    let profile: String?
    let isTextSubtitleStream: Bool?
    let bitRate: Int?
    let sampleRate: Int?
    let bitDepth: Int?

    enum CodingKeys: String, CodingKey {
        case type = "Type"
        case index = "Index"
        case codec = "Codec"
        case profile = "Profile"
        case isTextSubtitleStream = "IsTextSubtitleStream"
        case bitRate = "BitRate"
        case sampleRate = "SampleRate"
        case bitDepth = "BitDepth"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = MediaServerFlexibleJSON.string(c, forKey: .type)
        index = MediaServerFlexibleJSON.int(c, forKey: .index)
        codec = MediaServerFlexibleJSON.string(c, forKey: .codec)
        profile = MediaServerFlexibleJSON.string(c, forKey: .profile)
        isTextSubtitleStream = MediaServerFlexibleJSON.bool(c, forKey: .isTextSubtitleStream)
        bitRate = MediaServerFlexibleJSON.int(c, forKey: .bitRate)
        sampleRate = MediaServerFlexibleJSON.int(c, forKey: .sampleRate)
        bitDepth = MediaServerFlexibleJSON.int(c, forKey: .bitDepth)
    }
}
