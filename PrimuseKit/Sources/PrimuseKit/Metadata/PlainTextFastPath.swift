import Foundation

/// 服务器目录一行有几十个文字字段,整库几十万行都要过「去首尾空白」「像不像真实路径」这类判断。
/// 通用写法每次都要经 Foundation 查字符集、逐个字素找子串,一首歌的真实路径要查十几遍。
///
/// 这里只回答「这段文字平常得不可能触发那些判断吗」:每个字符都在下面列出的常见范围里
/// (ASCII、拉丁、希腊、西里尔、中日韩文字与标点、全角字符),里面没有空白以外的空白、没有控制与格式字符,
/// 也没有会和前一个字符合成一个字素的组合符号。答不上来的一律交回原来的写法,所以结果一字不差。
enum PlainTextFastPath {
    /// 与 `trimmingCharacters(in: .whitespacesAndNewlines)` 同一结果。
    static func trimmed(_ raw: String) -> String {
        var text = raw
        let isAlreadyTrimmed = text.withUTF8 { bytes in
            guard let first = bytes.first, let last = bytes.last else { return true }
            guard first != 0x20, last != 0x20, scalarLength(bytes, at: 0) > 0 else { return false }
            var start = bytes.count - 1
            while start > 0, bytes[start] & 0xC0 == 0x80 { start -= 1 }
            return scalarLength(bytes, at: start) > 0
        }
        return isAlreadyTrimmed ? text : raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 已经去过首尾空白的路径:用正斜杠分段、末段有名字,不含冒号、等号、百分号与反斜杠。
    /// 这样的路径不会是网址、不会带凭据参数、不需要解码,也不用换斜杠。
    static func isOrdinaryPath(_ path: String) -> Bool {
        guard let slash = lastSlash(inOrdinary: path) else { return false }
        return slash >= 0
    }

    /// 平常路径(或文件名)的最后一段;答不上来返回 nil。
    static func lastPathComponent(_ path: String) -> String? {
        var text = path
        guard let slash = lastSlash(inOrdinary: text) else { return nil }
        guard slash >= 0 else { return text }
        return text.withUTF8 { bytes in
            let name = UnsafeBufferPointer(rebasing: bytes[(slash + 1)...])
            // 「.」「..」与点开头的名字交回原来的写法。
            return name.first == UInt8(ascii: ".") ? nil : String(decoding: name, as: UTF8.self)
        }
    }

    /// 最后一个斜杠的位置,没有斜杠是 -1,不是平常的路径是 nil。
    private static func lastSlash(inOrdinary path: String) -> Int? {
        var text = path
        return text.withUTF8 { bytes -> Int? in
            guard let last = bytes.last, last != UInt8(ascii: "/") else { return nil }
            if bytes.count > 1, bytes[0] == UInt8(ascii: "/"), bytes[1] == UInt8(ascii: "/") { return nil }
            var slash = -1
            var index = 0
            while index < bytes.count {
                switch bytes[index] {
                case UInt8(ascii: "/"): slash = index
                case UInt8(ascii: ":"), UInt8(ascii: "="), UInt8(ascii: "%"), UInt8(ascii: "\\"): return nil
                default: break
                }
                let length = scalarLength(bytes, at: index)
                guard length > 0 else { return nil }
                index += length
            }
            return slash
        }
    }

    /// `index` 处那个字符占几个字节;不在常见范围里返回 0。空格算平常字符,首尾要另判。
    @inline(__always)
    private static func scalarLength(_ bytes: UnsafeBufferPointer<UInt8>, at index: Int) -> Int {
        let lead = bytes[index]
        if lead < 0x80 { return lead >= 0x20 && lead < 0x7F ? 1 : 0 }
        guard index + 1 < bytes.count else { return 0 }
        let second = bytes[index + 1]
        switch lead {
        case 0xC2: return second >= 0xA1 && second != 0xAD ? 2 : 0      // U+00A1–U+00BF,去掉软连字符
        case 0xC3...0xCB, 0xCE...0xD1: return 2                          // U+00C0–U+02FF、U+0380–U+047F
        default: break
        }
        guard index + 2 < bytes.count else { return 0 }
        let third = bytes[index + 2]
        switch lead {
        case 0xE2: return second == 0x80 && (0x90...0xA7).contains(third) ? 3 : 0   // U+2010–U+2027
        case 0xE3:
            switch second {
            case 0x80: return third >= 0x81 && !(0xAA...0xAF).contains(third) ? 3 : 0 // U+3001–U+303F,去掉声调组合符号
            case 0x82: return third != 0x99 && third != 0x9A ? 3 : 0                  // 去掉浊音、半浊音组合符号
            case 0x81, 0x83: return 3
            default: return 0
            }
        case 0xE4...0xE9, 0xEB, 0xEC: return 3                           // U+4000–U+9FFF、U+B000–U+CFFF
        case 0xEA: return second >= 0xB0 ? 3 : 0                         // U+AC00–U+AFFF
        case 0xED: return second <= 0x9D ? 3 : 0                         // U+D000–U+D77F
        case 0xEF:                                                       // U+FF01–U+FF5E
            return (second == 0xBC && third >= 0x81) || (second == 0xBD && third <= 0x9E) ? 3 : 0
        default: return 0
        }
    }
}
