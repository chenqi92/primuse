import Foundation

/// 歌词行开头的「说话人：」标记，以及同一时间戳上的几行是不是同一个人在说。
///
/// 同一时间戳上几行各写着说话人，多半是对唱：「男：…」「B: …」各唱各的，
/// 把后一行当成前一行的译文吞掉会真的丢内容。但双语的台词、广播剧文件会给
/// 原文和译文都写上角色名，译文里的名字是同一个人，只是换成了译文的字形
/// （日文「焔」、中文「焰」）。这种情况仍然是一句加译文（#546）。
enum LyricSpeakerLabelPolicy {
    /// 原文和附属行能不能是「一句 + 它的译文」：两行都没写说话人，或者写的是同一个人。
    /// 只有一行写了说话人时照旧不配对。
    static func allowsPairing(sourceText: String, companionText: String) -> Bool {
        switch (label(in: sourceText), label(in: companionText)) {
        case (nil, nil):
            return true
        case let (source?, companion?):
            return comparisonKey(source) == comparisonKey(companion)
        default:
            return false
        }
    }

    /// 冒号前像说话人标记的部分：单个字（「男」「A」「焔」），或者常见的声部名。
    /// 多字的人名不当标记，那样的行本来就按普通歌词配对。
    static func label(in text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let separator = trimmed.firstIndex(where: { $0 == ":" || $0 == "：" }) else {
            return nil
        }
        let prefix = trimmed[..<separator]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !prefix.isEmpty, prefix.count <= 16 else { return nil }
        if prefix.count == 1 { return prefix }

        let compact = prefix.filter { $0.isLetter || $0.isNumber }
        return isKnownLabel(compact) ? compact : nil
    }

    static func isKnownLabel(_ label: String) -> Bool {
        speakerLabels.contains(label)
    }

    private static let speakerLabels: Set<String> = [
        "male", "female", "man", "woman", "boy", "girl", "singer",
        "lead", "backing", "chorus", "duet", "vocal", "voice",
        "男", "女", "主唱", "副唱", "合唱", "和声", "独唱", "对唱",
    ]

    /// 全角半角、大小写不算不同；汉字按读音比，日文字形、繁体和简体
    /// （焔／焰、鳥／鸟）读音相同，「男」和「B」、「男」和「女」仍然不同。
    private static func comparisonKey(_ label: String) -> String {
        let folded = label.precomposedStringWithCompatibilityMapping.lowercased()
        guard folded.unicodeScalars.contains(where: isHan) else { return folded }
        return folded.applyingTransform(.toLatin, reverse: false) ?? folded
    }

    private static func isHan(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3134F:
            return true
        default:
            return false
        }
    }
}
