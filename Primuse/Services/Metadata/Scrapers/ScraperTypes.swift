import SwiftUI

/// Represents a scraper source type — either a built-in scraper or a user-imported custom config.
enum MusicScraperType: Sendable, Identifiable, Hashable {
    case musicBrainz
    case lrclib
    /// AMLL TTML DB 社区逐字歌词库（api.amll.dev）
    case amll
    case itunes
    /// 用户自填的歌词 API 服务器（地址列表存在 LyricsAPIServerSettings）
    case lyricsServer
    /// OpenSubsonic / Navidrome 服务（自动复用已启用的 Subsonic 族音乐源或独立配置地址）
    case openSubsonic
    case custom(String)  // config ID

    var id: String {
        switch self {
        case .musicBrainz: "musicBrainz"
        case .lrclib: "lrclib"
        case .amll: "amll"
        case .itunes: "itunes"
        case .lyricsServer: "lyricsServer"
        case .openSubsonic: "openSubsonic"
        case .custom(let configId): "custom_\(configId)"
        }
    }

    /// Raw string for Codable compatibility
    var rawValue: String {
        switch self {
        case .musicBrainz: "musicBrainz"
        case .lrclib: "lrclib"
        case .amll: "amll"
        case .itunes: "itunes"
        case .lyricsServer: "lyricsServer"
        case .openSubsonic: "openSubsonic"
        case .custom(let configId): "custom:\(configId)"
        }
    }

    init(rawValue: String) {
        switch rawValue {
        case "musicBrainz": self = .musicBrainz
        case "lrclib": self = .lrclib
        case "amll": self = .amll
        case "itunes": self = .itunes
        case "lyricsServer": self = .lyricsServer
        case "openSubsonic": self = .openSubsonic
        default:
            if rawValue.hasPrefix("custom:") {
                self = .custom(String(rawValue.dropFirst(7)))
            } else {
                // Legacy migration: old hardcoded types → custom
                self = .custom(rawValue)
            }
        }
    }

    var displayName: String {
        switch self {
        case .musicBrainz: "MusicBrainz"
        case .lrclib: "LRCLIB"
        case .amll: "AMLL TTML DB"
        case .itunes: "Apple Music"
        case .lyricsServer: String(localized: "scraper_lyrics_server_name")
        case .openSubsonic: "OpenSubsonic / Navidrome"
        case .custom(let configId):
            Self.localizedCustomDisplayName(ScraperConfigStore.shared.config(for: configId)?.name ?? configId)
        }
    }

    private static func localizedCustomDisplayName(_ name: String) -> String {
        guard Locale.preferredLanguages.first?.hasPrefix("zh") != true else {
            return name
        }
        switch name.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "酷狗音乐", "酷狗":
            return "KuGou Music"
        case "网易云音乐", "网易云":
            return "NetEase Cloud Music"
        case "QQ音乐", "QQ 音乐":
            return "QQ Music"
        case "咪咕音乐", "咪咕":
            return "Migu Music"
        case "千千音乐", "千千":
            return "Qianqian Music"
        default:
            return name
        }
    }

    var iconName: String {
        switch self {
        case .musicBrainz: "globe"
        case .lrclib: "text.quote"
        case .amll: "quote.bubble"
        case .itunes: "applelogo"
        case .lyricsServer: "server.rack"
        case .openSubsonic: "music.note.house"
        case .custom(let configId):
            ScraperConfigStore.shared.config(for: configId)?.icon ?? "puzzlepiece"
        }
    }

    var themeColor: Color {
        switch self {
        case .musicBrainz: Color(red: 0.73, green: 0.28, blue: 0.56)
        case .lrclib: Color(red: 0.39, green: 0.4, blue: 0.95)
        case .amll: Color(red: 0.93, green: 0.45, blue: 0.24)
        case .itunes: Color(red: 0.98, green: 0.18, blue: 0.36)
        case .lyricsServer: Color(red: 0.16, green: 0.62, blue: 0.56)
        case .openSubsonic: Color(red: 0.21, green: 0.52, blue: 0.88)
        case .custom(let configId):
            if let hex = ScraperConfigStore.shared.config(for: configId)?.color {
                Color(hex: hex)
            } else {
                .accentColor
            }
        }
    }

    var localizedDescription: String {
        switch self {
        case .musicBrainz: return String(localized: "scraper_musicbrainz_desc")
        case .lrclib: return String(localized: "scraper_lrclib_desc")
        case .amll: return String(localized: "scraper_amll_desc")
        case .itunes: return String(localized: "scraper_itunes_desc")
        case .lyricsServer: return String(localized: "scraper_lyrics_server_desc")
        case .openSubsonic: return String(localized: "scraper_opensubsonic_desc")
        case .custom(let configId):
            let caps = ScraperConfigStore.shared.config(for: configId)?.capabilities.joined(separator: ", ") ?? ""
            return String(localized: "custom_scraper_desc") + " (\(caps))"
        }
    }

    var supportsMetadata: Bool {
        switch self {
        case .musicBrainz, .itunes, .openSubsonic: true
        case .lrclib, .amll, .lyricsServer: false
        case .custom(let id): ScraperConfigStore.shared.config(for: id)?.supportsMetadata ?? false
        }
    }

    var supportsCover: Bool {
        switch self {
        case .musicBrainz, .itunes, .openSubsonic: true
        case .lrclib, .amll, .lyricsServer: false
        case .custom(let id): ScraperConfigStore.shared.config(for: id)?.supportsCover ?? false
        }
    }

    var supportsLyrics: Bool {
        switch self {
        case .musicBrainz, .itunes: false
        case .lrclib, .amll, .lyricsServer, .openSubsonic: true
        case .custom(let id): ScraperConfigStore.shared.config(for: id)?.supportsLyrics ?? false
        }
    }

    /// 是否支持逐字（word-level / karaoke）歌词。
    /// 内置源里 AMLL 全是逐字，OpenSubsonic 支持 enhanced cue 逐字；lrclib 默认按行级处理；自定义源由 capabilities 声明。
    var supportsWordLevelLyrics: Bool {
        switch self {
        case .amll, .openSubsonic: true
        case .musicBrainz, .lrclib, .itunes, .lyricsServer: false
        case .custom(let id): ScraperConfigStore.shared.config(for: id)?.supportsWordLevelLyrics ?? false
        }
    }

    var supportsDynamicCover: Bool {
        guard case .custom(let id) = self else { return false }
        return ScraperConfigStore.shared.config(for: id)?.dynamicCover != nil
    }

    var supportsCookie: Bool {
        switch self {
        case .musicBrainz, .lrclib, .amll, .itunes, .lyricsServer, .openSubsonic: false
        case .custom(let id): ScraperConfigStore.shared.config(for: id)?.supportsCookie ?? false
        }
    }

    var isBuiltIn: Bool {
        switch self {
        case .musicBrainz, .lrclib, .amll, .itunes, .lyricsServer, .openSubsonic: true
        case .custom(let id): ScraperConfig.builtInConfigs.contains { $0.id == id }
        }
    }

    /// 默认开启的来源；常规刮削入口另按能力及 `ScraperSourceGatePolicy` 筛选。
    var isEnabledByDefault: Bool {
        isBuiltIn && ScraperSourceConfig.defaultEnabled(for: self)
    }

    /// 刮削歌词时不走「搜索 → 取歌词」，直接按歌名、歌手取（实例实现 `DirectLyricsLookup`）。
    var usesDirectLyricsLookup: Bool {
        switch self {
        case .lrclib, .amll, .lyricsServer: true
        case .musicBrainz, .itunes, .openSubsonic, .custom: false
        }
    }

    var supportsManualLyricsCandidates: Bool {
        self == .amll || self == .lrclib || self == .lyricsServer || self == .openSubsonic
    }

    /// Built-in scrapers in default order. AMLL 排在 LRCLIB 前面：歌词按顺序问，先拿到
    /// 逐字的就不再往后问；不是逐字时最多再问后面两个源（`OnlineLyricsTimingPick`）。
    static var builtInOrder: [MusicScraperType] {
        [.itunes, .musicBrainz, .amll, .lrclib, .lyricsServer, .openSubsonic] + ScraperConfig.builtInConfigs.map { .custom($0.id) }
    }
}

// MARK: - Codable

extension MusicScraperType: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self.init(rawValue: raw)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// MARK: - Color hex init

#if !os(tvOS)
extension Color {
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let r, g, b: Double
        if hex.count == 6 {
            r = Double((int >> 16) & 0xFF) / 255.0
            g = Double((int >> 8) & 0xFF) / 255.0
            b = Double(int & 0xFF) / 255.0
        } else {
            r = 0.5; g = 0.5; b = 0.5
        }
        self.init(red: r, green: g, blue: b)
    }
}
#endif
