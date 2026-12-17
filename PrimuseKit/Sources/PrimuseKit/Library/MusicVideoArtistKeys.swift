import Foundation

/// 艺人名归一之后的写法,用来认出曲库里写法不同的同一位艺人:大小写、全半角、变音符、繁简、空格和标点都不论
/// (「陳試聲」「T.S.T」)。逐字转换并记住转过的字 —— 曲库里可能有几万位艺人,整串地转繁简太慢。
struct MusicVideoArtistKeys {
    private var folded: [Unicode.Scalar: String] = [:]

    /// 曲库里的一位艺人能对上哪些写法。`parts` 是中外文并写、几个人合写时各自的一截:「陈试声 (Sean Tester)」的「陈试声」
    /// 「seantester」,「陈试声&林小测」的两位。全是外文的名字不拆(「Cup, Plate & Fork」)。
    mutating func keys(of name: String) -> (whole: String, parts: [String]) {
        var whole = ""
        var foreign = ""
        var run = ""
        var parts: [String] = []
        var foreignBlocks = 0
        var followsForeign = false
        for scalar in name.unicodeScalars {
            let text = fold(scalar)
            let isNative = MusicVideoScript.isWrittenWithoutSpaces(scalar)
            if !isNative || text.isEmpty {
                if run.unicodeScalars.count >= 2 { parts.append(run) }
                run = ""
            }
            guard !text.isEmpty else { continue }
            whole += text
            if isNative {
                run += text
            } else {
                if !followsForeign { foreignBlocks += 1 }
                foreign += text
            }
            followsForeign = !isNative
        }
        if run.unicodeScalars.count >= 2 { parts.append(run) }
        // 「Official試奏dism」的外文是两截,不单算。
        if foreignBlocks == 1, foreign.utf8.count >= 2, foreign != whole { parts.append(foreign) }
        parts.removeAll { $0 == whole }
        return (whole, parts)
    }

    /// 拿文件名里的一个名字去找时用的写法。三个字母以内的要全是大写才找:「TEA」是 T.E.A,「Tea」多半是歌名。
    mutating func searchKey(for name: String) -> String? {
        let key = keys(of: name.precomposedStringWithCanonicalMapping).whole
        guard key.unicodeScalars.count >= 2 else { return nil }
        if key.utf8.count <= 3, name.contains(where: \.isLowercase) { return nil }
        return key
    }

    private mutating func fold(_ scalar: Unicode.Scalar) -> String {
        if scalar.isASCII {
            switch scalar.value {
            case 0x30...0x39, 0x61...0x7A: return String(scalar)
            case 0x41...0x5A: return String(Unicode.Scalar(UInt8(scalar.value + 0x20)))
            default: return ""
            }
        }
        if let known = folded[scalar] { return known }
        let text: String
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: text = ""
        default: text = ExternalTrackMatchPolicy.normalize(String(scalar))
        }
        folded[scalar] = text
        return text
    }
}
