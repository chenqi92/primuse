import Foundation

/// 音质标签写成什么:档位的文字、图标加文字,或者只画图标。
///
/// 图标都是系统自带、没有使用限制的通用波形(`NowPlayingAudioTagBadgePolicy.symbolName`),不用杜比或别家的标志,
/// 也不仿它们。只画图标时读屏照样念档位。
///
/// 三处标签各存各的,没选过时就是那一处一直以来的样子:Apple TV 播放页是图标加文字,iPhone、iPad 歌曲行只有
/// 文字,Mac 播放页不标。iPhone、iPad 播放页进度条下的那一枚由「显示档位文字」「显示音质图标」两个开关管,不读这个。
public enum AudioQualityBadgeContent: String, CaseIterable, Sendable {
    case words
    case symbolAndWords
    case symbolOnly

    /// Apple TV 播放页,只存在这台电视上。键名不带点号(见 #344:带点号的 `@AppStorage` 键会引起设置项通知风暴)。
    public static let televisionStorageKey = "tvPlayerQualityBadge"
    public static let televisionDefault = AudioQualityBadgeContent.symbolAndWords
    /// Mac 播放页。没存过、存着空字符串时不标。
    public static let macStorageKey = "playerMacQualityBadge"

    public var showsWords: Bool { self != .symbolOnly }
    public var showsSymbol: Bool { self != .words }

    /// 没存过,或者存着以后版本才有的值时用 `fallback`。
    public static func resolved(rawValue: String?, fallback: AudioQualityBadgeContent) -> AudioQualityBadgeContent {
        rawValue.flatMap(AudioQualityBadgeContent.init(rawValue:)) ?? fallback
    }

    /// 设置里这一档的名字(本地化键)。
    public var titleKey: String {
        switch self {
        case .words: "audio_quality_badge_words"
        case .symbolAndWords: "audio_quality_badge_symbol_words"
        case .symbolOnly: "audio_quality_badge_symbol"
        }
    }
}

extension NowPlayingAudioTagBadgePolicy {
    /// 一枚只写档位、不带规格的标签。
    public struct TierBadge: Equatable, Identifiable, Sendable {
        public let symbol: String?
        public let words: String?
        /// 读屏念的档位,只画图标时也有。
        public let spokenName: String

        public var id: String { spokenName }
    }

    /// 标签上写的档位:带了 Apple Music 音质版本的曲目标它提供的档位,其余按音质等级。有损的、服务端转码流不写。
    public static func tierName(for song: Song, isTranscoded: Bool) -> String? {
        if isTranscoded { return nil }
        if let variants = song.audioVariants, !variants.isEmpty {
            return variants.bestLosslessTier.map { PMString($0.localizationKey) }
        }
        return song.audioQuality == .standard ? nil : song.audioQuality.displayName
    }

    /// 某一档写成标签的样子。
    public static func tierBadge(for quality: AudioQuality, content: AudioQualityBadgeContent) -> TierBadge {
        badge(symbol: symbolName(for: quality, isTranscoded: false), name: quality.displayName, content: content)
    }

    /// 这首歌该有的几枚:无损、Hi-Res、DSD 一枚,Apple Music 目录里带杜比全景声的再加一枚(判定见
    /// `showsDolbyAtmos`)。有损的歌和转码流一枚也没有。
    public static func tierBadges(
        for song: Song, isTranscoded: Bool, content: AudioQualityBadgeContent
    ) -> [TierBadge] {
        var badges: [TierBadge] = []
        if let name = tierName(for: song, isTranscoded: isTranscoded) {
            let symbol = symbolName(for: displayQuality(for: song), isTranscoded: isTranscoded)
            badges.append(badge(symbol: symbol, name: name, content: content))
        }
        if showsDolbyAtmos(sourceID: song.sourceID, audioVariants: song.audioVariants, isTranscoded: isTranscoded) {
            let name = PMString(AudioVariant.dolbyAtmos.localizationKey)
            badges.append(badge(symbol: spatialAudioSymbolName, name: name, content: content))
        }
        return badges
    }

    private static func badge(symbol: String, name: String, content: AudioQualityBadgeContent) -> TierBadge {
        TierBadge(
            symbol: content.showsSymbol ? symbol : nil, words: content.showsWords ? name : nil, spokenName: name
        )
    }
}
