import Foundation

/// 有声书简介的文字：从几处候选里挑一份，把 HTML 洗成纯文字。读文件、找候选在 App 里
/// （`SpokenWordBookIntroLoader`），这里只管挑和洗。
public enum SpokenWordBookIntroText {
    /// 书所在文件夹里当简介读的文件，按先后试。`metadata.opf`（Calibre、Audiobookshelf 的书目文件）
    /// 只取 `<dc:description>`。
    public static let sidecarFileNames = ["desc.txt", "description.txt", "简介.txt", "metadata.opf"]
    /// 简介文件比这大就不当简介读。
    public static let maximumSidecarBytes = 256 * 1024
    /// 挑各章注释时最多看这么多章：整本书共用的那段在前几章里就重复出现了。
    public static let maximumChapterComments = 64
    /// 简介最多留这么多字，再长的截掉。
    static let maximumCharacters = 20_000

    /// 各章文件的注释里挑出整本书的简介：几章写着同一段的，取出现最多的那段（一样多取长的）；
    /// 各章都不一样（每章写的是自己的事）时取第一章的。
    public static func fromChapterComments(_ comments: [String?]) -> String? {
        let texts = comments.prefix(maximumChapterComments).compactMap { $0.flatMap(cleaned) }
        guard let first = texts.first else { return nil }
        var counts: [String: Int] = [:]
        for text in texts { counts[text, default: 0] += 1 }
        let best = counts.max { lhs, rhs in
            lhs.value != rhs.value ? lhs.value < rhs.value : lhs.key.count < rhs.key.count
        }
        guard let best, best.value > 1 else { return first }
        return best.key
    }

    /// 简介文件的内容：`.opf` 取 `<dc:description>`，其余当纯文字。认得 UTF-8、UTF-16 和 GB18030 这些
    /// 歌词文件也认的编码；二进制文件、太大的文件不算。
    public static func sidecarText(_ data: Data, fileName: String) -> String? {
        guard data.count <= maximumSidecarBytes,
              let text = try? LyricsFileConverter.decodeText(from: data) else { return nil }
        if fileName.lowercased().hasSuffix(".opf") { return opfDescription(text) }
        return cleaned(text)
    }

    /// OPF 书目里的 `<dc:description>`（也认不带前缀的 `<description>`）。
    public static func opfDescription(_ xml: String) -> String? {
        for tag in ["dc:description", "description"] {
            guard let open = xml.range(of: "<\(tag)", options: .caseInsensitive),
                  let openEnd = xml.range(of: ">", range: open.upperBound..<xml.endIndex) else { continue }
            // `<dc:description/>`：写了标签没写内容。
            if xml[xml.index(before: openEnd.lowerBound)] == "/" { continue }
            guard let close = xml.range(of: "</\(tag)>", options: .caseInsensitive,
                                        range: openEnd.upperBound..<xml.endIndex) else { continue }
            var body = String(xml[openEnd.upperBound..<close.lowerBound])
            body = body.replacingOccurrences(of: "<![CDATA[", with: "").replacingOccurrences(of: "]]>", with: "")
            // 书目里的 HTML 一般转义过一层（`&lt;p&gt;`）：`cleaned` 先解开实体再洗标签。
            return cleaned(body)
        }
        return nil
    }

    /// 洗成纯文字：先解开常见实体（转义过一层的 HTML 也就露出来了），`<br>`、段落结尾换行，其余标签
    /// 去掉；每行去掉首尾空白，连着的空行并成一行。洗完是空的返回 nil。
    public static func cleaned(_ raw: String) -> String? {
        var text = LyricTextEntityPolicy.decoded(raw)
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if text.contains("<") { text = strippedHTML(text) }
        var lines: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\u{3000}\u{FEFF}")))
            if trimmed.isEmpty, lines.last?.isEmpty ?? true { continue }
            lines.append(Substring(trimmed))
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        let result = lines.joined(separator: "\n")
        guard !result.isEmpty else { return nil }
        return result.count > maximumCharacters ? String(result.prefix(maximumCharacters)) + "…" : result
    }

    /// 只认 ASCII 字母开头的标签：「<三体>」这类书名号写法照原样留着。
    private static func strippedHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "</(p|div|li|h[1-6])\\s*>", with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "</?[A-Za-z][^<>]*>", with: "", options: .regularExpression)
    }
}
