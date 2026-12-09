import Foundation

/// 有声书简介的文字：从几处候选里挑一份，把 HTML 洗成纯文字。读文件、找候选在 App 里
/// （`SpokenWordBookIntroLoader`），这里只管挑和洗。
public enum SpokenWordBookIntroText {
    /// 书所在文件夹里当简介读的文件，按先后试。`metadata.abs`、`metadata.json`（Audiobookshelf 的书目文件）
    /// 与 `metadata.opf`（Calibre、EPUB 的书目文件）只取其中的简介字段。
    public static let sidecarFileNames = ["desc.txt", "description.txt", "简介.txt", "metadata.abs", "metadata.json", "metadata.opf"]
    /// 带有作者、演播者、副标题、年份、流派等结构化书目字段的旁路文件。
    public static let structuredMetadataFileNames = ["metadata.abs", "metadata.json", "metadata.opf"]
    /// 单独记录演播者的旁路文本文件（Audiobookshelf / 有声书目录常见）。
    public static let narratorFileNames = ["reader.txt"]
    /// 简介文件比这大就不当简介读。
    public static let maximumSidecarBytes = 256 * 1024
    /// 挑各章注释时最多看这么多章：整本书共用的那段在前几章里就重复出现了。
    public static let maximumChapterComments = 64
    /// 简介最多留这么多字，再长的截掉。
    static let maximumCharacters = 20_000

    /// 目录文件清单里能当简介读的文件下标，按 `sidecarFileNames` 的先后排；同一种文件名先认原样大小写的，
    /// 再认大小写不同的，这样前一份为空或没写简介时还能接着试下一份。
    public static func orderedSidecarIndices<S: StringProtocol>(in fileNames: [S]) -> [Int] {
        orderedIndices(matching: sidecarFileNames, in: fileNames)
    }

    public static func orderedStructuredMetadataIndices<S: StringProtocol>(in fileNames: [S]) -> [Int] {
        orderedIndices(matching: structuredMetadataFileNames, in: fileNames)
    }

    public static func orderedNarratorIndices<S: StringProtocol>(in fileNames: [S]) -> [Int] {
        orderedIndices(matching: narratorFileNames, in: fileNames)
    }

    private static func orderedIndices<S: StringProtocol>(matching candidates: [String], in fileNames: [S]) -> [Int] {
        guard !fileNames.isEmpty else { return [] }
        var seen: Set<Int> = []
        var result: [Int] = []
        for candidate in candidates {
            for (index, name) in fileNames.enumerated() where name == candidate && seen.insert(index).inserted {
                result.append(index)
            }
            for (index, name) in fileNames.enumerated()
                where String(name).caseInsensitiveCompare(candidate) == .orderedSame && seen.insert(index).inserted {
                result.append(index)
            }
        }
        return result
    }

    /// 各章文件的注释里挑出整本书的简介：几章写着同一段的，取出现最多的那段（一样多取长的）；
    /// 各章都不一样（每章写的是自己的事）时取第一章的。只写着「第1集」「Chapter 1」这类纯章号的注释不算简介。
    public static func fromChapterComments(_ comments: [String?]) -> String? {
        let texts = comments.prefix(maximumChapterComments).compactMap { raw -> String? in
            guard let text = raw.flatMap(cleaned), !isBareChapterLabel(text) else { return nil }
            return text
        }
        guard let first = texts.first else { return nil }
        var counts: [String: Int] = [:]
        for text in texts { counts[text, default: 0] += 1 }
        let best = counts.max { lhs, rhs in
            lhs.value != rhs.value ? lhs.value < rhs.value : lhs.key.count < rhs.key.count
        }
        guard let best, best.value > 1 else { return first }
        return best.key
    }

    /// 简介文件的内容：`.opf`、`.abs`、`.json` 只取各自的简介段落，其余当纯文字。认得 UTF-8、UTF-16 和
    /// GB18030 这些歌词文件也认的编码；二进制文件、太大的文件不算。
    public static func sidecarText(_ data: Data, fileName: String) -> String? {
        guard data.count <= maximumSidecarBytes,
              let text = try? LyricsFileConverter.decodeText(from: data) else { return nil }
        let lower = fileName.lowercased()
        if lower.hasSuffix(".opf") { return opfDescription(text) }
        if lower.hasSuffix(".abs") { return absDescription(text) }
        if lower.hasSuffix(".json") { return jsonDescription(text) }
        return cleaned(text)
    }

    /// Audiobookshelf `metadata.abs`（`;ABMETADATA1` / `;ABMETADATA2`）里的 `[DESCRIPTION]` 段落；
    /// 旧格式把 `description=` 写在头部键值里时也认。
    public static func absDescription(_ raw: String) -> String? {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        var inDescription = false
        var descriptionLines: [Substring] = []
        var headerDescription: String?

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if isABMetadataSectionHeader(trimmed) {
                if inDescription { break }
                if trimmed.caseInsensitiveCompare("[DESCRIPTION]") == .orderedSame {
                    inDescription = true
                }
                continue
            }
            if inDescription {
                descriptionLines.append(line)
            } else if headerDescription == nil, !trimmed.hasPrefix(";"), !trimmed.hasPrefix("#"),
                      let equals = line.firstIndex(of: "=") {
                let key = line[..<equals].trimmingCharacters(in: .whitespaces)
                if key.caseInsensitiveCompare("description") == .orderedSame {
                    let value = String(line[line.index(after: equals)...])
                        .replacingOccurrences(of: "\\n", with: "\n")
                        .replacingOccurrences(of: "\\r", with: "")
                        .replacingOccurrences(of: "\\=", with: "=")
                    headerDescription = value
                }
            }
        }

        if inDescription, let text = cleaned(descriptionLines.joined(separator: "\n")) {
            return text
        }
        return headerDescription.flatMap(cleaned)
    }

    /// Audiobookshelf `metadata.json` 里的 `description` 字段。
    public static func jsonDescription(_ raw: String) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else {
            return nil
        }
        let value = (object["description"] as? String)
            ?? ((object["metadata"] as? [String: Any])?["description"] as? String)
            ?? (((object["media"] as? [String: Any])?["metadata"] as? [String: Any])?["description"] as? String)
        return value.flatMap(cleaned)
    }

    private static func isABMetadataSectionHeader(_ trimmedLine: String) -> Bool {
        guard trimmedLine.count >= 3, trimmedLine.first == "[", trimmedLine.last == "]" else { return false }
        let name = trimmedLine.dropFirst().dropLast()
        if name.caseInsensitiveCompare("CHAPTER") == .orderedSame
            || name.caseInsensitiveCompare("DESCRIPTION") == .orderedSame {
            return true
        }
        guard let first = name.unicodeScalars.first,
              ("A"..."Z").contains(first) else { return false }
        return name.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" }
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

    /// 洗成纯文字：先解开常见实体（转义过一层的 HTML 也就露出来了），`<br>`、段落结尾换行，其余标签、
    /// 图片标记与独占一行的海报图片直链去掉；每行去掉首尾空白，连着的空行并成一行。洗完是空的返回 nil。
    public static func cleaned(_ raw: String) -> String? {
        var text = LyricTextEntityPolicy.decoded(raw)
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if text.contains("<") { text = strippedHTML(text) }
        if text.contains("[") || text.contains("![") { text = strippedImageMarkup(text) }
        var lines: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var trimmed = line.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\u{3000}\u{FEFF}")))
            if isStandaloneImageURL(trimmed) { trimmed = "" }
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

    private static func strippedImageMarkup(_ text: String) -> String {
        text.replacingOccurrences(of: "\\[img\\][^\\[]*\\[/img\\]", with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "!\\[[^\\]\\n]*\\]\\(https?://[^)\\s]+\\)", with: "", options: [.regularExpression, .caseInsensitive])
    }

    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "gif", "bmp", "avif", "svg",
    ]

    private static func isStandaloneImageURL(_ line: String) -> Bool {
        let lower = line.lowercased()
        guard (lower.hasPrefix("https://") || lower.hasPrefix("http://")),
              !line.contains(where: \.isWhitespace) else { return false }
        let pathPart = lower.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? lower
        guard let dot = pathPart.lastIndex(of: "."), dot < pathPart.index(before: pathPart.endIndex) else {
            return false
        }
        let ext = String(pathPart[pathPart.index(after: dot)...])
        return imageExtensions.contains(ext)
    }

    // 汉字用 \u{…}：零〇一二三四五六七八九十百千万两，以及第、集回章讲講期节節话話部卷篇幕季册冊。
    private static let bareChapterPattern: NSRegularExpression = {
        let numerals = "[0-9\u{FF10}-\u{FF19}\u{96F6}\u{3007}\u{4E00}\u{4E8C}\u{4E09}\u{56DB}\u{4E94}\u{516D}\u{4E03}\u{516B}\u{4E5D}\u{5341}\u{767E}\u{5343}\u{4E07}\u{4E24}]+"
        let counters = "[\u{96C6}\u{56DE}\u{7AE0}\u{8BB2}\u{8B1B}\u{671F}\u{8282}\u{7BC0}\u{8BDD}\u{8A71}\u{90E8}\u{5377}\u{7BC7}\u{5E55}\u{5B63}\u{518C}\u{518A}]"
        let chinese = "(?:\u{7B2C}\\s*" + numerals + "\\s*" + counters + "\\s*){1,2}"
        let latin = "(?:ep|episode|chapter|chap|ch|part|pt|track|disc|cd)\\.?\\s*[0-9ivxlcdm]+"
        let digits = "[0-9]{1,4}(?:\\s*/\\s*[0-9]{1,4})?"
        return try! NSRegularExpression(
            pattern: "^(?:" + chinese + "|" + latin + "|" + digits + ")[.。!！]?$",
            options: [.caseInsensitive]
        )
    }()

    private static func isBareChapterLabel(_ text: String) -> Bool {
        guard text.count <= 32, !text.contains("\n") else { return false }
        return bareChapterPattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    // MARK: - 结构化旁路书目解析

    /// 单个旁路文件的结构化书目提取（含简介与作者、演播者、副标题、年份、流派、标签）。
    public static func sidecarMetadata(_ data: Data, fileName: String) -> SpokenWordBookMetadata? {
        guard data.count <= maximumSidecarBytes,
              let text = try? LyricsFileConverter.decodeText(from: data) else { return nil }
        let lower = fileName.lowercased()
        if lower == "reader.txt" {
            let narrators = splitPersonList(text)
            return narrators.isEmpty ? nil : SpokenWordBookMetadata(narrators: narrators)
        }
        if lower.hasSuffix(".abs") { return absMetadata(text) }
        if lower.hasSuffix(".json") { return jsonMetadata(text) }
        if lower.hasSuffix(".opf") { return opfMetadata(text) }
        guard let intro = cleaned(text) else { return nil }
        return SpokenWordBookMetadata(intro: intro)
    }

    public static func absMetadata(_ raw: String) -> SpokenWordBookMetadata? {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        var title: String?
        var subtitle: String?
        var authors: [String] = []
        var narrators: [String] = []
        var publishedYear: Int?
        var genres: [String] = []
        var tags: [String] = []

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if isABMetadataSectionHeader(trimmed) { break }
            guard !trimmed.isEmpty, !trimmed.hasPrefix(";"), !trimmed.hasPrefix("#"),
                  let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { continue }
            switch key {
            case "title":
                title = title ?? value
            case "subtitle":
                subtitle = subtitle ?? value
            case "authors", "author":
                if authors.isEmpty { authors = parseListOrJSONStrings(value) }
            case "narrators", "narrator":
                if narrators.isEmpty { narrators = parseListOrJSONStrings(value) }
            case "publishedyear", "year":
                if publishedYear == nil, let year = Int(value.prefix(4)), (1000...2999).contains(year) {
                    publishedYear = year
                }
            case "genres", "genre":
                if genres.isEmpty { genres = parseListOrJSONStrings(value) }
            case "tags":
                if tags.isEmpty { tags = parseListOrJSONStrings(value) }
            default:
                break
            }
        }

        let intro = absDescription(raw)
        let metadata = SpokenWordBookMetadata(
            title: title,
            subtitle: subtitle,
            authors: authors,
            narrators: narrators,
            publishedYear: publishedYear,
            genres: genres,
            tags: tags,
            intro: intro
        )
        return metadata.isEmpty ? nil : metadata
    }

    public static func jsonMetadata(_ raw: String) -> SpokenWordBookMetadata? {
        guard let root = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else {
            return nil
        }
        let media = root["media"] as? [String: Any]
        let dict = (media?["metadata"] as? [String: Any]) ?? (root["metadata"] as? [String: Any]) ?? root

        let title = nonemptyText(dict["title"])
        let subtitle = nonemptyText(dict["subtitle"])
        var authors = stringList(from: dict["authors"])
        if authors.isEmpty, let name = nonemptyText(dict["authorName"]) ?? nonemptyText(dict["author"]) {
            authors = splitPersonList(name)
        }
        var narrators = stringList(from: dict["narrators"])
        if narrators.isEmpty, let name = nonemptyText(dict["narratorName"]) ?? nonemptyText(dict["narrator"]) {
            narrators = splitPersonList(name)
        }
        let year: Int? = if let num = dict["publishedYear"] as? Int, (1000...2999).contains(num) {
            num
        } else if let text = nonemptyText(dict["publishedYear"]) ?? nonemptyText(dict["releaseDate"]),
                  let num = Int(text.prefix(4)), (1000...2999).contains(num) {
            num
        } else {
            nil
        }
        let genres = stringList(from: dict["genres"])
        let tags = stringList(from: root["tags"] ?? media?["tags"] ?? dict["tags"])
        let intro = (nonemptyText(dict["description"]) ?? nonemptyText(root["description"])).flatMap(cleaned)

        let metadata = SpokenWordBookMetadata(
            title: title,
            subtitle: subtitle,
            authors: authors,
            narrators: narrators,
            publishedYear: year,
            genres: genres,
            tags: tags,
            intro: intro
        )
        return metadata.isEmpty ? nil : metadata
    }

    public static func opfMetadata(_ xml: String) -> SpokenWordBookMetadata? {
        let title = firstXMLTagBody("dc:title", in: xml) ?? firstXMLTagBody("title", in: xml)
        let creators = allXMLTags("dc:creator", in: xml)
        var authors: [String] = []
        var narrators: [String] = []
        for creator in creators {
            let lowerAttrs = creator.attributes.lowercased()
            if lowerAttrs.contains("nrt") {
                narrators.append(contentsOf: splitPersonList(creator.body))
            } else {
                authors.append(contentsOf: splitPersonList(creator.body))
            }
        }
        let dateText = firstXMLTagBody("dc:date", in: xml)
        let year = dateText.flatMap { Int($0.prefix(4)) }.flatMap { (1000...2999).contains($0) ? $0 : nil }
        let genres = allXMLTags("dc:subject", in: xml).map(\.body).flatMap(splitPersonList)
        let intro = opfDescription(xml)
        let metadata = SpokenWordBookMetadata(
            title: title,
            authors: deduplicatedStrings(authors),
            narrators: deduplicatedStrings(narrators),
            publishedYear: year,
            genres: deduplicatedStrings(genres),
            intro: intro
        )
        return metadata.isEmpty ? nil : metadata
    }

    // MARK: - 简介排版分段与两行摘要

    public enum IntroBlock: Equatable, Sendable {
        case sectionHeading(String)
        case itemHeading(String)
        case paragraph(String)
    }

    /// 把纯文本简介拆成「小节标题 / 编号条目头 / 正文段落」，方便导读面板按出版物层级排版。
    public static func blocks(from intro: String) -> [IntroBlock] {
        let rawParagraphs = intro
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !rawParagraphs.isEmpty else { return [] }

        var flat: [String] = []
        for chunk in rawParagraphs {
            let lines = chunk.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            if lines.count == 1 {
                flat.append(lines[0])
            } else {
                for line in lines {
                    if sectionHeadingText(of: line) != nil {
                        flat.append(line)
                    } else if let last = flat.last, sectionHeadingText(of: last) == nil {
                        flat[flat.count - 1] = last + "\n" + line
                    } else {
                        flat.append(line)
                    }
                }
            }
        }

        var result: [IntroBlock] = []
        for (index, entry) in flat.enumerated() {
            let hasFollowing = index + 1 < flat.count
            let nextCouldBeItemHeading = (index + 2 < flat.count) && isNumberedItemHeading(flat[index + 1])
            if hasFollowing, let section = sectionHeadingText(of: entry) {
                result.append(.sectionHeading(section))
            } else if hasFollowing, isNumberedItemHeading(entry),
                      sectionHeadingText(of: flat[index + 1]) == nil,
                      !nextCouldBeItemHeading {
                result.append(.itemHeading(entry))
            } else {
                result.append(.paragraph(entry))
            }
        }
        return result
    }

    /// 书籍详情页头部下方露出的两行正文摘要：跳过「内容简介」这类短节头，直接取正文开篇句子。
    public static func teaser(from intro: String?) -> String? {
        guard let intro, !intro.isEmpty else { return nil }
        var pieces: [String] = []
        var length = 0
        for block in blocks(from: intro) {
            guard case .paragraph(let text) = block else { continue }
            let singleLine = text
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !singleLine.isEmpty else { continue }
            pieces.append(singleLine)
            length += singleLine.count
            if length >= 140 || pieces.count >= 2 { break }
        }
        let joined = pieces.joined(separator: " ")
        return joined.isEmpty ? nil : joined
    }

    private static func sectionHeadingText(of line: String) -> String? {
        guard !line.contains("\n") else { return nil }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        var candidate: String?
        if trimmed.hasSuffix("\u{FF1A}") || trimmed.hasSuffix(":") {
            candidate = String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces)
        } else if trimmed.hasPrefix("\u{3010}"), trimmed.hasSuffix("\u{3011}"),
                  !trimmed.dropFirst().dropLast().contains("\u{3011}") {
            candidate = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        guard let candidate, (2...14).contains(candidate.count) else { return nil }
        let disallowed = CharacterSet(charactersIn: "\u{3002}\u{FF01}\u{FF1F}.!?\u{FF0C},\u{FF1B};")
        guard candidate.rangeOfCharacter(from: disallowed) == nil else { return nil }
        return candidate
    }

    private static let numberedItemPattern = try! NSRegularExpression(
        pattern: "^[0-9]{1,2}(?:[.\u{3001}]\\s*|\\s+)\\S+"
    )

    // 排除「23 个自我……」「10 年后……」这类纯数量短语（无点号/顿号且紧接常见量词）。
    private static let leadingQuantityClassifierPattern = try! NSRegularExpression(
        pattern: "^[0-9]{1,2}\\s*[\u{4E2A}\u{500B}\u{79CD}\u{7A2E}\u{5C81}\u{6B72}\u{5E74}\u{6708}\u{65E5}\u{5929}\u{6B21}\u{4F4D}\u{540D}\u{4EBA}\u{672C}\u{90E8}\u{7BC7}\u{7AE0}\u{96C6}]"
    )

    private static func isNumberedItemHeading(_ line: String) -> Bool {
        guard !line.contains("\n") else { return false }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let hasParens = trimmed.contains("\u{FF08}") || trimmed.contains("(")
        let limit = hasParens ? 56 : 34
        guard trimmed.count <= limit else { return false }
        let disallowed = CharacterSet(charactersIn: "\u{FF1A}:\u{FF1B};\u{FF1F}?\u{FF01}!")
        guard trimmed.rangeOfCharacter(from: disallowed) == nil else { return false }
        let body = trimmed.hasSuffix("\u{3002}") || trimmed.hasSuffix(".")
            ? String(trimmed.dropLast())
            : trimmed
        guard !body.contains("\u{3002}") else { return false }
        let fullRange = NSRange(trimmed.startIndex..., in: trimmed)
        guard leadingQuantityClassifierPattern.firstMatch(in: trimmed, range: fullRange) == nil else { return false }
        return numberedItemPattern.firstMatch(in: trimmed, range: fullRange) != nil
    }

    // MARK: - XML / List Helpers

    private static func nonemptyText(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func parseListOrJSONStrings(_ raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["),
           let array = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [Any] {
            return stringList(from: array)
        }
        return splitPersonList(trimmed)
    }

    private static func stringList(from raw: Any?) -> [String] {
        if let strings = raw as? [String] {
            return deduplicatedStrings(strings.flatMap(splitPersonList))
        }
        if let dicts = raw as? [[String: Any]] {
            return deduplicatedStrings(dicts.compactMap { nonemptyText($0["name"]) })
        }
        if let single = nonemptyText(raw) {
            return splitPersonList(single)
        }
        return []
    }

    fileprivate static func splitPersonList(_ raw: String) -> [String] {
        let separators = CharacterSet(charactersIn: ",\u{FF0C};\u{FF1B}\n")
        return deduplicatedStrings(
            raw.components(separatedBy: separators)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
    }

    fileprivate static func deduplicatedStrings(_ items: [String]) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for item in items {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            if seen.insert(key).inserted { out.append(trimmed) }
        }
        return out
    }

    private static func firstXMLTagBody(_ tag: String, in xml: String) -> String? {
        allXMLTags(tag, in: xml).first?.body
    }

    private static func allXMLTags(_ tag: String, in xml: String) -> [(attributes: String, body: String)] {
        var results: [(String, String)] = []
        var cursor = xml.startIndex
        while let open = xml.range(of: "<\(tag)", options: .caseInsensitive, range: cursor..<xml.endIndex),
              let openEnd = xml.range(of: ">", range: open.upperBound..<xml.endIndex) {
            if xml[xml.index(before: openEnd.lowerBound)] == "/" {
                cursor = openEnd.upperBound
                continue
            }
            let attrs = String(xml[open.upperBound..<openEnd.lowerBound])
            guard attrs.isEmpty || attrs.first?.isWhitespace == true else {
                cursor = openEnd.upperBound
                continue
            }
            guard let close = xml.range(of: "</\(tag)>", options: .caseInsensitive, range: openEnd.upperBound..<xml.endIndex) else {
                break
            }
            var body = String(xml[openEnd.upperBound..<close.lowerBound])
            body = body.replacingOccurrences(of: "<![CDATA[", with: "").replacingOccurrences(of: "]]>", with: "")
            let decoded = LyricTextEntityPolicy.decoded(body).trimmingCharacters(in: .whitespacesAndNewlines)
            if !decoded.isEmpty { results.append((attrs, decoded)) }
            cursor = close.upperBound
        }
        return results
    }
}

// MARK: - 有声书旁路结构化元数据与版式展示策略

public struct SpokenWordBookMetadata: Equatable, Sendable {
    public var title: String?
    public var subtitle: String?
    public var authors: [String]
    public var narrators: [String]
    public var publishedYear: Int?
    public var genres: [String]
    public var tags: [String]
    public var intro: String?

    public init(
        title: String? = nil,
        subtitle: String? = nil,
        authors: [String] = [],
        narrators: [String] = [],
        publishedYear: Int? = nil,
        genres: [String] = [],
        tags: [String] = [],
        intro: String? = nil
    ) {
        self.title = title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.subtitle = subtitle?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.authors = SpokenWordBookIntroText.deduplicatedStrings(authors)
        self.narrators = SpokenWordBookIntroText.deduplicatedStrings(narrators)
        self.publishedYear = publishedYear
        self.genres = SpokenWordBookIntroText.deduplicatedStrings(genres)
        self.tags = SpokenWordBookIntroText.deduplicatedStrings(tags)
        self.intro = intro?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    public var isEmpty: Bool {
        title == nil && subtitle == nil && authors.isEmpty && narrators.isEmpty
            && publishedYear == nil && genres.isEmpty && tags.isEmpty && intro == nil
    }

    /// 合并另一份旁路书目：已有非空字段优先保留，空缺字段由 `other` 补齐。
    public func merging(_ other: SpokenWordBookMetadata?) -> SpokenWordBookMetadata {
        guard let other else { return self }
        return SpokenWordBookMetadata(
            title: title ?? other.title,
            subtitle: subtitle ?? other.subtitle,
            authors: authors.isEmpty ? other.authors : authors,
            narrators: narrators.isEmpty ? other.narrators : narrators,
            publishedYear: publishedYear ?? other.publishedYear,
            genres: genres.isEmpty ? other.genres : genres,
            tags: tags.isEmpty ? other.tags : tags,
            intro: intro ?? other.intro
        )
    }
}

/// 书籍详情页与简介面板头部的排版展示数据：无冗余次级字段名，靠位置与字重自解释。
public struct SpokenWordBookHeaderPresentation: Equatable, Sendable {
    public let displayTitle: String
    public let subtitle: String?
    public let creditLine: String?
    public let yearText: String?
    public let genreText: String?
    public let cleanTags: [String]

    public func factLine(bookSummary: String) -> String {
        [yearText, genreText, bookSummary.nilIfEmpty]
            .compactMap { $0 }
            .joined(separator: " \u{00B7} ")
    }

    public static func make(
        bookTitle: String,
        bookAuthor: String?,
        songArtists: [String?] = [],
        songYears: [Int?] = [],
        songGenres: [String?] = [],
        metadata: SpokenWordBookMetadata?
    ) -> SpokenWordBookHeaderPresentation {
        let authors = metadata?.authors.isEmpty == false
            ? metadata!.authors
            : (bookAuthor.map(SpokenWordBookIntroText.splitPersonList) ?? [])
        var narrators = metadata?.narrators ?? []
        if narrators.isEmpty {
            let fallbackArtist = SpokenWordBookGroupingRules.mostCommon(songArtists)
            if let fallbackArtist { narrators = SpokenWordBookIntroText.splitPersonList(fallbackArtist) }
        }

        let knownCredits = SpokenWordBookIntroText.deduplicatedStrings(authors + narrators)
        let displayTitle = strippedRedundantLeadingCreditBadge(from: bookTitle, credits: knownCredits)

        let rawSubtitle = metadata?.subtitle
        let subtitle: String? = if let rawSubtitle,
                                   normalizedKey(rawSubtitle) != normalizedKey(displayTitle),
                                   normalizedKey(rawSubtitle) != normalizedKey(bookTitle) {
            rawSubtitle
        } else {
            nil
        }

        let authorPart = authors.isEmpty ? nil : authors.joined(separator: "\u{3001}")
        let authorKeys = Set(authors.map(normalizedKey))
        let distinctNarrators = narrators.filter { !authorKeys.contains(normalizedKey($0)) }
        let narratorPart = distinctNarrators.isEmpty ? nil : distinctNarrators.joined(separator: "\u{3001}")
        let creditLine = [authorPart, narratorPart].compactMap { $0 }.joined(separator: " \u{00B7} ").nilIfEmpty

        let year = metadata?.publishedYear ?? songYears.lazy.compactMap { $0 }.first { (1000...2999).contains($0) }
        let yearText = year.map(String.init)

        var candidateGenres = metadata?.genres ?? []
        if candidateGenres.isEmpty {
            for raw in songGenres.prefix(8) {
                candidateGenres.append(contentsOf: GenreTagValues.names(in: raw))
            }
        }
        let meaningfulGenres = SpokenWordBookIntroText.deduplicatedStrings(candidateGenres).filter { genre in
            let kind = SpokenWordContentPolicy.genreKind(genre)
            return kind != .spokenWord && kind != .podcast
        }
        let genreText = meaningfulGenres.isEmpty ? nil : Array(meaningfulGenres.prefix(2)).joined(separator: " / ")

        var excludedKeys = Set(knownCredits.map(normalizedKey))
        excludedKeys.formUnion(meaningfulGenres.map(normalizedKey))
        excludedKeys.insert(normalizedKey(displayTitle))
        let cleanTags = filterDisplayTags(metadata?.tags ?? [], excluding: excludedKeys)

        return SpokenWordBookHeaderPresentation(
            displayTitle: displayTitle,
            subtitle: subtitle,
            creditLine: creditLine,
            yearText: yearText,
            genreText: genreText,
            cleanTags: cleanTags
        )
    }

    /// 书名前缀 `【白夜剧场】24个比利·比利战争` 与演播者/作者重名时剥掉前缀，不让上下两行重复出现同一名字。
    private static func strippedRedundantLeadingCreditBadge(from title: String, credits: [String]) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !credits.isEmpty else { return trimmed }
        let creditKeys = Set(credits.map(normalizedKey))
        let pairs: [(Character, Character)] = [("\u{3010}", "\u{3011}"), ("[", "]")]
        for (open, close) in pairs where trimmed.first == open {
            let afterOpen = trimmed.index(after: trimmed.startIndex)
            guard let closeIndex = trimmed[afterOpen...].firstIndex(of: close) else { continue }
            let badge = String(trimmed[afterOpen..<closeIndex]).trimmingCharacters(in: .whitespaces)
            guard creditKeys.contains(normalizedKey(badge)) else { continue }
            let rest = String(trimmed[trimmed.index(after: closeIndex)...])
                .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-\u{00B7}:\u{FF1A}")))
            if rest.count >= 2 { return rest }
        }
        return trimmed
    }

    // 促销词与泛分类词：限免、新品、免费、福利、订阅、礼包、畅听、有声图书、有聲圖書、其他、其它。
    private static let noisyTagSubstrings: [String] = [
        "\u{9650}\u{514D}", "\u{65B0}\u{54C1}", "\u{514D}\u{8D39}", "\u{798F}\u{5229}",
        "\u{8BA2}\u{9605}", "\u{793C}\u{5305}", "\u{7545}\u{542C}",
        "\u{6709}\u{58F0}\u{56FE}\u{4E66}", "\u{6709}\u{8072}\u{5716}\u{66F8}",
        "\u{5176}\u{4ED6}", "\u{5176}\u{5B83}",
    ]

    private static let bareCountTagPattern = try! NSRegularExpression(
        pattern: "^[0-9\u{FF10}-\u{FF19}]+\\s*[\u{4E2A}\u{7BC7}\u{96C6}\u{7AE0}\u{90E8}]?$"
    )

    private static func filterDisplayTags(_ tags: [String], excluding excludedKeys: Set<String>) -> [String] {
        var result: [String] = []
        for tag in SpokenWordBookIntroText.deduplicatedStrings(tags) {
            guard (2...8).contains(tag.count) else { continue }
            let key = normalizedKey(tag)
            guard !excludedKeys.contains(key) else { continue }
            let kind = SpokenWordContentPolicy.genreKind(tag)
            guard kind != .spokenWord && kind != .podcast else { continue }
            guard !noisyTagSubstrings.contains(where: { tag.contains($0) }) else { continue }
            guard bareCountTagPattern.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) == nil else {
                continue
            }
            result.append(tag)
            if result.count >= 6 { break }
        }
        return result
    }

    fileprivate static func normalizedKey(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}

/// 有声书章节列表的展示投影：剥掉与左侧序号重复的前导数字、与当前书名重复的前缀及平台促销尾注，
/// 并将连续多章共享的「第一部」「第二部」提炼为轻量分卷组头，不改动底层曲目标签。
public enum SpokenWordChapterPresentation {
    public struct Chapter: Equatable, Sendable {
        public let displayTitle: String
        public let volumeHeader: String?

        public init(displayTitle: String, volumeHeader: String? = nil) {
            self.displayTitle = displayTitle
            self.volumeHeader = volumeHeader
        }
    }

    public static func present(
        titles: [String],
        displayBookTitle: String,
        rawBookTitle: String? = nil
    ) -> [Chapter] {
        guard !titles.isEmpty else { return [] }
        let bookStems = candidateBookStems(displayBookTitle: displayBookTitle, rawBookTitle: rawBookTitle)

        let cleanedTitles: [String] = titles.enumerated().map { index, raw in
            var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            text = strippingLeadingIndex(text, expectedNumber: index + 1)
            text = strippingTrailingPromoParenthetical(text)
            text = strippingLeadingBookTitle(text, stems: bookStems)
            return text.isEmpty ? raw : text
        }

        let volumeSplits = cleanedTitles.map(splittingLeadingVolume)
        let nonNilVolumes = volumeSplits.compactMap { $0?.volume }
        var distinctOrder: [String] = []
        var runLengths: [(volume: String, count: Int)] = []
        for split in volumeSplits {
            if let vol = split?.volume {
                if !distinctOrder.contains(vol) { distinctOrder.append(vol) }
                if runLengths.last?.volume == vol {
                    runLengths[runLengths.count - 1].count += 1
                } else {
                    runLengths.append((vol, 1))
                }
            }
        }
        let qualifiesForSections = !nonNilVolumes.isEmpty
            && (distinctOrder.count >= 2 || (nonNilVolumes.count >= 3 && nonNilVolumes.count < titles.count))
            && runLengths.allSatisfy { $0.count >= 2 }

        guard qualifiesForSections else {
            return cleanedTitles.map { Chapter(displayTitle: $0, volumeHeader: nil) }
        }

        var currentVolume: String?
        return cleanedTitles.indices.map { index in
            guard let split = volumeSplits[index] else {
                currentVolume = nil
                return Chapter(displayTitle: cleanedTitles[index], volumeHeader: nil)
            }
            let header: String? = if split.volume != currentVolume {
                split.volume
            } else {
                nil
            }
            currentVolume = split.volume
            return Chapter(displayTitle: split.remainder, volumeHeader: header)
        }
    }

    private static let leadingIndexPattern = try! NSRegularExpression(
        pattern: "^\\[?([0-9]{1,4})\\]?\\s*[-._\u{3001}:\u{FF1A}]\\s*(.+)$"
    )

    private static func strippingLeadingIndex(_ text: String, expectedNumber: Int) -> String {
        guard let match = leadingIndexPattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let numRange = Range(match.range(at: 1), in: text),
              let restRange = Range(match.range(at: 2), in: text),
              let parsed = Int(text[numRange]),
              parsed == expectedNumber else {
            return text
        }
        let rest = String(text[restRange]).trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? text : rest
    }

    private static func candidateBookStems(displayBookTitle: String, rawBookTitle: String?) -> [String] {
        var candidates: [String] = []
        for source in [displayBookTitle, rawBookTitle].compactMap({ $0 }) {
            let clean = source.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.count >= 2 { candidates.append(clean) }
            for piece in clean.components(separatedBy: CharacterSet(charactersIn: "\u{00B7}:\u{FF1A}\u{2014}-/")) {
                let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.count >= 3 { candidates.append(trimmed) }
            }
        }
        return SpokenWordBookIntroText.deduplicatedStrings(candidates)
            .sorted { $0.count > $1.count }
    }

    private static func strippingLeadingBookTitle(_ text: String, stems: [String]) -> String {
        guard !stems.isEmpty else { return text }
        for stem in stems {
            let quoted = "\u{300A}\(stem)\u{300B}"
            if let range = text.range(of: quoted, options: [.anchored, .caseInsensitive, .widthInsensitive]) {
                let rest = String(text[range.upperBound...])
                    .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-\u{00B7}:\u{FF1A}_")))
                if !rest.isEmpty, rest.first != "\u{FF08}", rest.first != "(" {
                    return rest
                }
            }
            if let range = text.range(of: stem, options: [.anchored, .caseInsensitive, .widthInsensitive]) {
                let tail = text[range.upperBound...]
                guard let first = tail.first,
                      first.isWhitespace || ["-", "\u{00B7}", ":", "\u{FF1A}", "_"].contains(first) else {
                    continue
                }
                let rest = String(tail)
                    .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-\u{00B7}:\u{FF1A}_")))
                if !rest.isEmpty, rest.first != "\u{FF08}", rest.first != "(" {
                    return rest
                }
            }
        }
        return text
    }

    // 仅剥除明确的平台拉新/限免广告括号尾注（限免、礼包、免费畅听、邀请好友、“订阅”节目），保留（完结篇）（上）等正文标注。
    private static let promoTriggers: [String] = [
        "\u{9650}\u{514D}",
        "\u{793C}\u{5305}",
        "\u{79AE}\u{5305}",
        "\u{514D}\u{8D39}\u{7545}\u{542C}",
        "\u{514D}\u{8CBB}\u{66A2}\u{807D}",
        "\u{9080}\u{8BF7}\u{597D}\u{53CB}",
        "\u{201C}\u{8BA2}\u{9605}\u{201D}\u{8282}\u{76EE}",
        "\"\u{8BA2}\u{9605}\"\u{8282}\u{76EE}",
    ]

    private static func strippingTrailingPromoParenthetical(_ text: String) -> String {
        let pairs: [(Character, Character)] = [("\u{FF08}", "\u{FF09}"), ("(", ")")]
        for (open, close) in pairs where text.last == close {
            guard let openIndex = text.lastIndex(of: open), openIndex > text.startIndex else { continue }
            let inside = String(text[text.index(after: openIndex)..<text.index(before: text.endIndex)])
            guard promoTriggers.contains(where: { inside.contains($0) }) else { continue }
            let stripped = String(text[..<openIndex]).trimmingCharacters(in: .whitespaces)
            if !stripped.isEmpty { return stripped }
        }
        return text
    }

    private static let leadingVolumePattern: NSRegularExpression = {
        let numerals = "[0-9\u{FF10}-\u{FF19}\u{4E00}\u{4E8C}\u{4E09}\u{56DB}\u{4E94}\u{516D}\u{4E03}\u{516B}\u{4E5D}\u{5341}\u{767E}\u{4E24}]+"
        let cnNumbered = "\u{7B2C}\\s*" + numerals + "\\s*[\u{90E8}\u{5377}\u{5B63}\u{7BC7}\u{518C}\u{518A}]"
        let cnPositional = "[\u{4E0A}\u{4E2D}\u{4E0B}]\\s*[\u{90E8}\u{5377}\u{7BC7}\u{518C}\u{518A}]"
        let cnPrefixed = "\u{5377}\\s*" + numerals
        let enVolume = "(?:book|volume|vol\\.|part)\\s+(?:[0-9]+|[ivxlcdm]+)"
        return try! NSRegularExpression(
            pattern: "^(" + [cnNumbered, cnPositional, cnPrefixed, enVolume].joined(separator: "|")
                + ")(?:\\s+|\\s*[:\u{FF1A}\u{00B7}\\-\u{2014}]\\s*)(.+)$",
            options: [.caseInsensitive]
        )
    }()

    private static func splittingLeadingVolume(_ text: String) -> (volume: String, remainder: String)? {
        guard let match = leadingVolumePattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let volRange = Range(match.range(at: 1), in: text),
              let remRange = Range(match.range(at: 2), in: text) else {
            return nil
        }
        let volume = String(text[volRange]).trimmingCharacters(in: .whitespaces)
        let remainder = String(text[remRange]).trimmingCharacters(in: .whitespaces)
        guard !volume.isEmpty, !remainder.isEmpty else { return nil }
        return (volume, remainder)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
