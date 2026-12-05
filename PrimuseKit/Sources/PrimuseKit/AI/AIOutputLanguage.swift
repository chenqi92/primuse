import Foundation

/// AI 写给人看的文字(推荐语、简介、意图标题、章节标题……)用哪种语言写,以及写回来的文字
/// 对不对得上这种语言。
///
/// 语言一律取 App 界面实际显示的那种(`Bundle.main.preferredLocalizations`),不取系统首选语言:
/// 系统设置里可以单独给 Primuse 选界面语言。提示词结尾写出语言的英文名和 BCP 47 代码,
/// 只在数据里放一个代码时,模型会跟着提示词里举例的语言或歌名的语言写。
public enum AIOutputLanguage {
    /// 界面语言的代码:中文带字形(`zh-Hans`、`zh-Hant`),其他语言只留语言本身(`es-MX` → `es`)。
    public static func code(preferredLocalizations: [String]) -> String {
        let first = preferredLocalizations.first {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && trimmed.lowercased() != "base"
        }
        return LyricTranslationGroupingPolicy.languageIdentity(first ?? "en")
    }

    /// 这次运行的界面语言。
    public static var current: String {
        code(preferredLocalizations: Bundle.main.preferredLocalizations)
    }

    /// 存下来的 AI 结果还能不能照用:只认用同一种界面语言生成的(中文分简繁)。
    /// 没记语言的老结果传 `legacyLanguage`(当初实际用的语言),仍不知道时算不能用,按需重新生成。
    public static func cachedResultMatches(
        storedLanguage: String?,
        legacyLanguage: String? = nil,
        current: String
    ) -> Bool {
        guard let stored = meaningfulCode(storedLanguage) ?? meaningfulCode(legacyLanguage) else {
            return false
        }
        return LyricTranslationGroupingPolicy.languageIdentity(stored)
            == LyricTranslationGroupingPolicy.languageIdentity(current)
    }

    /// 写进提示词的语言名:「Spanish (es)」「Simplified Chinese (zh-Hans), written in …」。
    /// 用固定的表而不是系统的语言名,每台设备发出的提示词一样。
    public static func promptName(for languageCode: String) -> String {
        let identity = LyricTranslationGroupingPolicy.languageIdentity(languageCode)
        let lower = identity.lowercased()
        if lower.hasPrefix("zh-hant") {
            return "Traditional Chinese (\(identity)), written in Traditional Chinese characters"
        }
        if lower == "zh" || lower.hasPrefix("zh-") {
            return "Simplified Chinese (\(identity)), written in Simplified Chinese characters"
        }
        let primary = lower.split(separator: "-").first.map(String.init) ?? lower
        guard let name = englishNames[primary] else { return "the language \(identity)" }
        return "\(name) (\(identity))"
    }

    /// 放在提示词最后的语言要求;没给语言(nil、空、`auto`)时为 nil。
    /// `fields` 写清哪些字段是给人看的文字,例如 "the summary and every reason"。
    public static func requirement(for languageCode: String?, fields: String) -> String? {
        guard let languageCode = meaningfulCode(languageCode) else { return nil }
        let name = promptName(for: languageCode)
        return "Output language: write \(fields) only in \(name). "
            + "This holds whatever language these instructions, their examples or the supplied "
            + "titles, artists, albums, genres, folder names and lyrics are in. "
            + "Never translate titles, artists, albums or other names."
    }

    /// 提示词接上语言要求;没给语言时原样返回。
    public static func instructions(_ base: String, languageCode: String?, fields: String) -> String {
        guard let requirement = requirement(for: languageCode, fields: fields) else { return base }
        return base + "\n\n" + requirement
    }

    /// 写回来的文字是不是用别的文字系统写的:要的语言不用的那种非拉丁文字占了大头时为 false
    /// (西班牙语界面拿到一句中文推荐语、中文界面拿到一句日文或韩文)。
    ///
    /// 只看文字系统,不猜具体语言:同是拉丁字母的英语和西班牙语分不开,汉字写的中文和日文
    /// 也分不开,这些都放行,交给提示词。夹在句子里的歌名、人名占少数时照样放行;
    /// 汉字、假名、谚文一个字顶两个字母算。没给语言、认不出语言或只有数字符号时放行。
    public static func accepts(_ text: String, languageCode: String?) -> Bool {
        guard let languageCode = meaningfulCode(languageCode),
              let expected = expectedScripts(for: languageCode) else { return true }
        var foreign = 0
        var native = 0
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            guard let script = script(of: scalar.value) else { continue }
            let weight = script.isDense ? 2 : 1
            if script == .latin || expected.contains(script) {
                native += weight
            } else {
                foreign += weight
            }
        }
        return foreign <= native
    }

    /// 对不上时给空串,调用方据此不显示这句(歌照样留着)。
    public static func filtered(_ text: String, languageCode: String?) -> String {
        accepts(text, languageCode: languageCode) ? text : ""
    }

    // MARK: Private

    private static func meaningfulCode(_ languageCode: String?) -> String? {
        guard let trimmed = languageCode?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed.lowercased() != "auto" else { return nil }
        return trimmed
    }

    /// 与内置智能服务的语言名表一致,每台设备、两条路径给模型的名字一样。
    private static let englishNames: [String: String] = [
        "ar": "Arabic", "de": "German", "en": "English", "es": "Spanish",
        "fr": "French", "hi": "Hindi", "id": "Indonesian", "it": "Italian",
        "ja": "Japanese", "ko": "Korean", "nl": "Dutch", "pl": "Polish",
        "pt": "Portuguese", "ru": "Russian", "th": "Thai", "tr": "Turkish",
        "uk": "Ukrainian", "vi": "Vietnamese",
    ]

    private enum Script: Hashable {
        case latin, han, kana, hangul, cyrillic, arabic, devanagari, thai, greek, hebrew

        var isDense: Bool { self == .han || self == .kana || self == .hangul }
    }

    /// 这种语言平常用的非拉丁文字;拉丁字母总算自己人(歌名、人名、外来词)。
    /// 认不出的语言返回 nil,不拦。
    private static func expectedScripts(for languageCode: String) -> Set<Script>? {
        let identity = LyricTranslationGroupingPolicy.languageIdentity(languageCode).lowercased()
        let primary = identity.split(separator: "-").first.map(String.init) ?? identity
        switch primary {
        case "zh": return [.han]
        case "ja": return [.kana, .han]
        case "ko": return [.hangul]
        case "ru", "uk", "be", "bg", "mk", "sr", "kk": return [.cyrillic]
        case "ar", "fa", "ur": return [.arabic]
        case "hi", "mr", "ne": return [.devanagari]
        case "th": return [.thai]
        case "el": return [.greek]
        case "he", "yi": return [.hebrew]
        case "en", "es", "fr", "de", "it", "pt", "pl", "tr", "nl", "id", "vi", "ms",
             "sv", "da", "nb", "no", "fi", "cs", "sk", "ro", "hu", "ca", "hr", "sl":
            return []
        default: return nil
        }
    }

    private static func script(of value: UInt32) -> Script? {
        switch value {
        case 0x0041...0x005A, 0x0061...0x007A, 0x00C0...0x024F, 0x1E00...0x1EFF,
             0xFF21...0xFF3A, 0xFF41...0xFF5A:
            return .latin
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3134F:
            return .han
        case 0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9D:
            return .kana
        case 0x1100...0x11FF, 0x3130...0x318F, 0xA960...0xA97F, 0xAC00...0xD7FF:
            return .hangul
        case 0x0400...0x052F:
            return .cyrillic
        case 0x0600...0x06FF, 0x0750...0x077F, 0x08A0...0x08FF, 0xFB50...0xFDFF, 0xFE70...0xFEFF:
            return .arabic
        case 0x0900...0x097F:
            return .devanagari
        case 0x0E00...0x0E7F:
            return .thai
        case 0x0370...0x03FF, 0x1F00...0x1FFF:
            return .greek
        case 0x0590...0x05FF:
            return .hebrew
        default:
            return nil
        }
    }
}
