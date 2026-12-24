import Foundation

/// 有声书和播客的名字只在这里定:书名、作者行、每一章叫什么、正在放的是哪一章。
/// 播放页、目录、书页、锁屏、CarPlay、手表、小组件、Siri 和电视都用这一份结果,不各自去拼标签。
///
/// 入参都是普通的值,不管章节是存在曲库里,还是打开那本书时才向服务器要来的。
/// 只管显示:歌曲的 id、标题、归书和先后都不动。
public enum SpokenWordNaming {
    // MARK: - Book and author line

    /// 一本书的书名与作者行。
    ///
    /// 书名开头和作者或演播同名的【角标】拿掉,不让上下两行写同一个人。书目文件
    /// (`metadata.abs` 等)里的作者、演播比标签准,有就用它的。
    ///
    /// - Parameters:
    ///   - taggedTitles: 标签里这本书的其他写法。只用来从章节名里认出书名,不显示。
    ///   - sharedChapterTitle: 几个文件的标题全一样时的那个标题:它说不出是哪一章。
    public static func book(
        title: String,
        taggedTitles: [String] = [],
        author: String?,
        narrator: String? = nil,
        sharedChapterTitle: String? = nil,
        metadata: SpokenWordBookMetadata? = nil
    ) -> SpokenWordBookNames {
        let credits = Credits(author: author, narrator: narrator, metadata: metadata)
        return names(
            title: title, taggedTitles: taggedTitles, sharedChapterTitle: sharedChapterTitle,
            credits: credits, creditLine: credits
        )
    }

    /// 书架上的一本书的书名与作者行。书名只看整本书:作者、前几章里最常见的演播和书目文件,
    /// 和正在听哪一章无关,一本书在哪儿、听到哪一章都是同一个名字。
    ///
    /// - Parameter narrator: 正在听的这一章的艺人。只换演播那一行;缺省时写前几章里最常见的那一位。
    public static func book(
        _ book: SpokenWordBook,
        narrator: String? = nil,
        metadata: SpokenWordBookMetadata? = nil
    ) -> SpokenWordBookNames {
        let items = book.items
        let first = items.first?.title
        let shared = items.count > 1 && items.dropFirst().allSatisfy { $0.title == first } ? first : nil
        let credits = Credits(author: book.author, narrator: sampledNarrator(of: book), metadata: metadata)
        let heard = text(narrator).map { Credits(author: book.author, narrator: $0, metadata: metadata) }
        return names(
            title: fullTitle(of: book), taggedTitles: [book.title], sharedChapterTitle: shared,
            credits: credits, creditLine: heard ?? credits
        )
    }

    /// - Parameters:
    ///   - credits: 书名开头的角标和这些人同名时拿掉。
    ///   - creditLine: 作者行、演播行写这些人。
    private static func names(
        title: String,
        taggedTitles: [String],
        sharedChapterTitle: String?,
        credits: Credits,
        creditLine: Credits
    ) -> SpokenWordBookNames {
        let shown = strippingCreditBadges(title, people: credits.people)
        let authorKeys = Set(creditLine.authors.map { normalized($0) })
        let author = joined(creditLine.authors)
        let narrator = joined(creditLine.narrators.filter { !authorKeys.contains(normalized($0)) })
        let credit = [author, narrator].compactMap { $0 }.joined(separator: " \u{00B7} ")
        return SpokenWordBookNames(
            title: shown,
            author: author,
            narrator: narrator,
            credit: credit.isEmpty ? nil : credit,
            people: credits.people,
            titleForms: [shown, title] + taggedTitles,
            sharedChapterTitle: sharedChapterTitle
        )
    }

    /// 只要书名时用它,和 `book(_:narrator:metadata:)` 给的书名是同一个。书架上一次要很多本时比那个省。
    public static func title(of book: SpokenWordBook, metadata: SpokenWordBookMetadata? = nil) -> String {
        strippingCreditBadges(
            fullTitle(of: book),
            people: Credits(author: book.author, narrator: sampledNarrator(of: book), metadata: metadata).people
        )
    }

    /// 归书时书名末尾的编号会去掉(有的下载工具给每一集的专辑都编了号)。每个文件都写着同一个带编号的
    /// 书名时,那个编号是书名的一部分(「雾港 Part 2」),补回来。
    public static func fullTitle(of book: SpokenWordBook) -> String {
        guard book.items.count > 1, let tagged = text(book.items[0].albumTitle), tagged != book.title,
              tagged.hasPrefix(book.title),
              SpokenWordBookGroupingRules.strippingTrailingChapterNumber(tagged) == book.title else { return book.title }
        let raw = book.items[0].albumTitle
        return book.items.allSatisfy { $0.albumTitle == raw } ? tagged : book.title
    }

    // MARK: - Chapters

    /// 一章叫什么。谁说了算,按先后:使用者改的章节名、使用者改过标签时的标题、服务器的章节名、
    /// 盖住整个文件的章节标记、条目标题。只是把书名又写一遍的,多文件的书先看文件名,再写「第 N 章」;
    /// 书里只有这一章和书同名时(短篇集里的那一篇)那就是它的名字,照写。
    ///
    /// 一本书只有一个文件、又没有别的名字时是 nil:那一行不必再写一遍书名。
    public static func chapter(
        _ facts: SpokenWordChapterFacts,
        in book: SpokenWordBookNames? = nil
    ) -> SpokenWordChapterName? {
        chapter(facts, matcher: BookTitleMatcher(book), isTitleUnique: facts.isTitleUnique)
    }

    /// 一本书每一章的名字,和 `book.items` 一一对应。
    ///
    /// - Parameters:
    ///   - playing: 正在放的那个文件(放的是这本书时),它的章节标记能给自己定名字。
    ///   - saved: 使用者改过、已经启用的章节,按条目 id 取。
    public static func chapters(
        of book: SpokenWordBook,
        names: SpokenWordBookNames? = nil,
        playing: SpokenWordPlayingFile? = nil,
        server: SpokenWordServerChapters? = nil,
        saved: (String) -> [MediaChapter]? = { _ in nil }
    ) -> [SpokenWordChapterName] {
        let namer = SpokenWordChapterNamer(
            names ?? Self.book(book), items: book.items, playing: playing, server: server
        )
        return book.items.enumerated().map { offset, item in
            namer.name(of: item, number: offset + 1, saved: saved(item.id))
        }
    }

    /// 文件里的一个章节标记叫什么。没写名字、又不止一个时,按它是第几个叫「第 N 章」。
    public static func mark(_ title: String, number: Int, count: Int) -> String? {
        text(title) ?? (count > 1 ? numbered(number) : nil)
    }

    /// 第 `index` 个章节标记(从 0 数),名字按上面的写法;没有名字可写时为 nil。
    public static func mark(at index: Int?, in marks: [MediaChapter]) -> MediaChapter? {
        guard let index, marks.indices.contains(index),
              let name = mark(marks[index].title, number: index + 1, count: marks.count) else { return nil }
        var chapter = marks[index]
        chapter.title = name
        return chapter
    }

    /// 「第 N 章」。
    public static func numbered(_ number: Int) -> String {
        PMString("spoken_word_chapter_number_format", number)
    }

    /// 文件自带的和服务器给的章节标记都有时用哪一份。书用服务器的:在网页上改过的章节名和位置都写在那一份里,
    /// 文件自带的还是当初做文件时的。服务器把整个文件只当一章、文件里却还分着几章时照文件里的分,
    /// 目录不少列几章。播客单集用文件自带的。
    public static func marks(inFile file: [MediaChapter], server: SpokenWordServerChapters?) -> [MediaChapter] {
        guard let server, !server.chapters.isEmpty else { return file }
        guard !file.isEmpty else { return server.chapters }
        return server.isEpisode || (server.chapters.count == 1 && file.count > 1) ? file : server.chapters
    }

    // MARK: - Now playing

    /// 正在放的这一章该怎么写。`book` 是它所在的那本书;书里没有它时按单独一个文件算。
    ///
    /// 一个文件的书写正在听的那个章节标记。几个文件的书写这个文件的名字,文件里还分章时后面接着写标记
    /// (「第一卷 · 第三章 灯塔」),两个名字一个包着另一个时只写长的。
    ///
    /// - Parameters:
    ///   - currentMark: 播放位置在 `file.marks` 的第几个里。
    ///   - narrator: 正在放的这一章的艺人,只写在演播那一行;书名和章节名不看它,和目录、书架上的一样。
    public static func playing(
        _ file: SpokenWordPlayingFile,
        currentMark: Int?,
        in book: SpokenWordBook,
        narrator: String? = nil,
        metadata: SpokenWordBookMetadata? = nil,
        server: SpokenWordServerChapters? = nil,
        saved: [MediaChapter]? = nil
    ) -> SpokenWordPlayingNames {
        let names = Self.book(book, narrator: narrator, metadata: metadata)
        let namer = SpokenWordChapterNamer(names, items: book.items, playing: file, server: server)
        let matcher = namer.matcher
        let place = book.items.firstIndex { $0.id == file.itemID }
        let name: SpokenWordChapterName? = if let place {
            namer.ownName(of: book.items[place], number: place + 1, saved: saved)
        } else {
            chapter(SpokenWordChapterFacts(number: 1, count: 1, title: file.title), matcher: matcher)
        }
        var heard: String?
        if let currentMark, file.marks.indices.contains(currentMark),
           let title = mark(file.marks[currentMark].title, number: currentMark + 1, count: file.marks.count),
           !matcher.isRepeated(title) {
            heard = title
        }
        return SpokenWordPlayingNames(
            title: names.title,
            part: part(
                // 和书同名的那一篇,上面的书名已经写着它了。
                file: name.flatMap { matcher.isRepeated($0.line) ? nil : $0 },
                fileCount: place == nil ? 1 : book.items.count,
                mark: heard,
                markNamesFile: file.marks != server?.chapters
                    && wholeFileMark(file.marks, duration: file.duration) != nil
            ),
            file: name,
            author: names.author,
            narrator: names.narrator
        )
    }

    /// 正在放的播客单集:标题是这一集,署名是节目名(没有节目名才写主持人),主持人和节目名不是同一个时另外记着。
    /// 章节只在单集带章节时有。
    public static func playingEpisode(
        title: String,
        show: String?,
        host: String? = nil,
        marks: [MediaChapter] = [],
        currentMark: Int? = nil
    ) -> SpokenWordPlayingNames {
        var heard: String?
        if let currentMark, marks.indices.contains(currentMark) {
            heard = mark(marks[currentMark].title, number: currentMark + 1, count: marks.count)
        }
        let author = text(show) ?? text(host)
        return SpokenWordPlayingNames(
            title: text(title) ?? title,
            part: heard,
            author: author,
            host: text(host).flatMap { normalized($0) == normalized(author ?? "") ? nil : $0 },
            isPodcast: true
        )
    }

    /// 手边只有当时记下的一条、没有整本书时(收听记录)怎么写。
    ///
    /// 曲目号当作这一章在书里的位置,只用来认名字开头的序号。标题只是书名时看文件名;也说不出是哪一章的
    /// 就写书名:服务器给只有一个文件的书也记曲目号 1,不能当成「第 1 章」。
    ///
    /// - Parameters:
    ///   - narrator: 这一条记下的艺人。书名开头和他同名的角标拿掉。
    ///   - fileName: 文件名或路径;路径只是服务器条目 id 时不传。
    ///   - saved: 使用者改过、已经启用的章节。
    public static func recorded(
        title: String,
        bookTitle: String?,
        author: String?,
        narrator: String? = nil,
        trackNumber: Int? = nil,
        fileName: String? = nil,
        duration: TimeInterval = 0,
        saved: [MediaChapter]? = nil
    ) -> SpokenWordPlayingNames {
        guard let bookTitle = text(bookTitle) else {
            return SpokenWordPlayingNames(title: title, part: nil, author: text(author))
        }
        let names = book(title: bookTitle, author: author, narrator: narrator)
        let matcher = BookTitleMatcher(names)
        // 曲目号大于一,或者文件名自己写着第几个,才看得出这本书不止一个文件。
        let isOneOfSeveral = (trackNumber ?? 0) > 1
            || readableStem(fileName).map { SpokenWordBookGroupingRules.looksLikeChapter($0) } ?? false
        let facts = SpokenWordChapterFacts(
            number: trackNumber ?? 0,
            count: isOneOfSeveral ? 2 : 1,
            savedTitle: saved.flatMap { wholeFileMark($0, duration: duration) },
            title: title,
            fileName: fileName
        )
        let name = chapter(facts, matcher: matcher, isTitleUnique: true)
        return SpokenWordPlayingNames(
            title: names.title,
            part: name.flatMap { matcher.isRepeated($0.line) ? nil : $0.line },
            file: name,
            author: names.author,
            narrator: names.narrator
        )
    }

    static func part(file: SpokenWordChapterName?, fileCount: Int, mark: String?, markNamesFile: Bool) -> String? {
        guard let mark else { return file?.line }
        guard fileCount > 1, let file else { return mark }
        if markNamesFile || restates(file.line, mark) { return file.line }
        if restates(mark, file.title) { return mark }
        return file.line + " \u{00B7} " + mark
    }

    /// `long` 里已经写着 `short`。单个字、纯数字到处都会碰上,不算。
    private static func restates(_ long: String, _ short: String) -> Bool {
        let key = normalized(short)
        guard key.count >= 2, !key.allSatisfy(\.isNumber) else { return false }
        return normalized(long).contains(key)
    }

    /// 唯一的、从头盖到尾的那个章节标记的名字:它说的就是整个文件。
    static func wholeFileMark(_ marks: [MediaChapter], duration: TimeInterval) -> String? {
        guard marks.count == 1, let mark = marks.first, abs(mark.startTime) <= 0.5 else { return nil }
        if let end = mark.endTime, duration > 0, abs(end - duration) > 0.5 { return nil }
        return text(mark.title)
    }

    // MARK: - Cleaning one name

    /// - Parameter isTitleUnique: 书里没有别的章节也只写着书名。要翻整本书才知道,只在标题就是书名时才问。
    static func chapter(
        _ facts: SpokenWordChapterFacts,
        matcher: BookTitleMatcher,
        isTitleUnique: @autoclosure () -> Bool = false
    ) -> SpokenWordChapterName? {
        if let saved = text(facts.savedTitle) { return SpokenWordChapterName(title: saved) }
        let candidates: [String?] = facts.isTitleEdited
            ? [facts.title, facts.serverTitle, facts.markTitle]
            : [facts.serverTitle, facts.markTitle, facts.title]
        var bookTitle: SpokenWordChapterName?
        for candidate in candidates {
            guard let candidate = text(candidate),
                  let name = stripped(candidate, number: facts.number, matcher: matcher) else { continue }
            guard matcher.isRepeated(name.title) else { return name }
            // 服务器写明这一章就叫这个,书里又只有它和书同名:不再拿标签去换。
            if facts.count > 1, candidate == text(facts.serverTitle), isTitleUnique() { return name }
            bookTitle = bookTitle ?? name
        }
        guard facts.count > 1 else { return nil }
        // 文件名光秃秃的就是它的位置(「03.mp3」)时,写成「第 3 章」。
        if let stem = readableStem(facts.fileName), Int(stem) != facts.number,
           let name = cleaned(stem, number: facts.number, matcher: matcher) { return name }
        if let bookTitle, isTitleUnique() { return bookTitle }
        return SpokenWordChapterName(title: numbered(facts.number))
    }

    /// 这个标题洗过之后只剩书名,或者只剩书名和它在书里的位置,说不出是哪一章。
    fileprivate static func namesOnlyTheBook(_ title: String, number: Int, matcher: BookTitleMatcher) -> Bool {
        guard let title = text(title), matcher.mentionsWholeTitle(title) else { return false }
        return cleaned(title, number: number, matcher: matcher) == nil
    }

    /// 洗过的名字。只剩书名的不算名字,给 nil。
    static func cleaned(_ name: String, number: Int, matcher: BookTitleMatcher) -> SpokenWordChapterName? {
        stripped(name, number: number, matcher: matcher).flatMap { matcher.isRepeated($0.title) ? nil : $0 }
    }

    /// 去掉左边序号列、上面书名已经写过的部分和平台的促销尾注。只剩它在书里的位置
    /// (「雾港 03」,没有章节名时扫描就这么起名)时给 nil。
    private static func stripped(_ name: String, number: Int, matcher: BookTitleMatcher) -> SpokenWordChapterName? {
        var rest = name
        var removed: Int?
        if let index = leadingIndex(rest), index.number == number {
            rest = index.rest
            removed = number
        }
        rest = strippingTrailingPromotion(rest)
        let untitled = matcher.strippingLeadingTitle(rest)
        if untitled != rest {
            rest = untitled
            if Int(rest) == number { return nil }
            // 「雾港 - 03 - 灯塔」:书名后面才是序号。
            if let index = leadingIndex(rest), index.number == number {
                rest = index.rest
                removed = number
            }
        }
        return SpokenWordChapterName(title: rest, number: removed)
    }

    private static let indexSeparators: Set<Unicode.Scalar> = ["-", ".", "_", "\u{3001}", ":", "\u{FF1A}"]

    /// 「03-风起」「[03] - 风起」开头的序号和后面的名字。分隔符后面紧跟着数字的是小数或区间
    /// (「1.5 倍速」「1-5 合集」),不是序号。
    static func leadingIndex(_ name: String) -> (number: Int, rest: String)? {
        let scalars = name.unicodeScalars
        var position = scalars.startIndex
        if position < scalars.endIndex, scalars[position] == "[" { position = scalars.index(after: position) }
        var number = 0
        var digitCount = 0
        while position < scalars.endIndex, let value = digit(scalars[position]) {
            guard digitCount < 4 else { return nil }
            number = number * 10 + value
            digitCount += 1
            position = scalars.index(after: position)
        }
        guard digitCount > 0 else { return nil }
        if position < scalars.endIndex, scalars[position] == "]" { position = scalars.index(after: position) }
        while position < scalars.endIndex, scalars[position].properties.isWhitespace {
            position = scalars.index(after: position)
        }
        guard position < scalars.endIndex, indexSeparators.contains(scalars[position]) else { return nil }
        position = scalars.index(after: position)
        if position < scalars.endIndex, digit(scalars[position]) != nil { return nil }
        while position < scalars.endIndex, scalars[position].properties.isWhitespace {
            position = scalars.index(after: position)
        }
        guard position < scalars.endIndex else { return nil }
        return (number, String(scalars[position...]))
    }

    private static func digit(_ scalar: Unicode.Scalar) -> Int? {
        (0x30...0x39).contains(scalar.value) ? Int(scalar.value - 0x30) : nil
    }

    // 仅剥除明确的平台拉新/限免广告括号尾注（限免、礼包、免费畅听、邀请好友、“订阅”节目），保留（完结篇）（上）等正文标注。
    private static let promotionTriggers: [String] = [
        "\u{9650}\u{514D}",
        "\u{793C}\u{5305}",
        "\u{79AE}\u{5305}",
        "\u{514D}\u{8D39}\u{7545}\u{542C}",
        "\u{514D}\u{8CBB}\u{66A2}\u{807D}",
        "\u{9080}\u{8BF7}\u{597D}\u{53CB}",
        "\u{201C}\u{8BA2}\u{9605}\u{201D}\u{8282}\u{76EE}",
        "\"\u{8BA2}\u{9605}\"\u{8282}\u{76EE}",
    ]

    private static func strippingTrailingPromotion(_ name: String) -> String {
        let pairs: [(open: Character, close: Character)] = [("\u{FF08}", "\u{FF09}"), ("(", ")")]
        for pair in pairs where name.last == pair.close {
            guard let openIndex = name.lastIndex(of: pair.open), openIndex > name.startIndex else { continue }
            let inside = String(name[name.index(after: openIndex)..<name.index(before: name.endIndex)])
            guard promotionTriggers.contains(where: { inside.contains($0) }) else { continue }
            let stripped = String(name[..<openIndex]).trimmingCharacters(in: .whitespaces)
            if !stripped.isEmpty { return stripped }
        }
        return name
    }

    /// 文件自己的名字。有声书服务器的章节 id、没记下名字的网盘文件 id 读不出是哪一章。
    private static func readableStem(_ path: String?) -> String? {
        guard let path, AudiobookshelfAPIProtocol.trackReference(from: path) == nil,
              TingReaderAPIProtocol.trackReference(from: path) == nil,
              let name = path.split(separator: "/").last, !name.contains("\u{2215}"),
              let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
        let fileExtension = String(name[name.index(after: dot)...]).lowercased()
        guard AudioFormat.from(fileExtension: fileExtension) != nil
            || PrimuseConstants.supportedStreamDescriptorExtensions.contains(fileExtension) else { return nil }
        let stem = name[..<dot]
        let isIdentifier = stem.utf8.count >= 16 && stem.allSatisfy { $0.isHexDigit || $0 == "-" }
        return isIdentifier ? nil : text(String(stem))
    }

    // MARK: - People

    private struct Credits {
        let authors: [String]
        let narrators: [String]
        /// 书目文件和标签里写的每一个人。
        let people: [String]

        init(author: String?, narrator: String?, metadata: SpokenWordBookMetadata?) {
            let taggedAuthors = author.map { SpokenWordBookIntroText.splitPersonList($0) } ?? []
            let taggedNarrators = narrator.map { SpokenWordBookIntroText.splitPersonList($0) } ?? []
            let known = metadata ?? SpokenWordBookMetadata()
            authors = known.authors.isEmpty ? taggedAuthors : known.authors
            narrators = known.narrators.isEmpty ? taggedNarrators : known.narrators
            people = SpokenWordBookIntroText.deduplicatedStrings(authors + narrators + taggedAuthors + taggedNarrators)
        }
    }

    /// 一本书的演播取前几章里最常见的艺人:有的书每一章换一个人。
    private static func sampledNarrator(of book: SpokenWordBook) -> String? {
        SpokenWordBookGroupingRules.mostCommon(book.items.prefix(8).map(\.artist))
    }

    private static func joined(_ people: [String]) -> String? {
        guard !people.isEmpty else { return nil }
        let writesIdeographs = people.contains { $0.unicodeScalars.contains(where: isIdeographOrKana) }
        return people.joined(separator: writesIdeographs ? "\u{3001}" : ", ")
    }

    private static func isIdeographOrKana(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF: return true
        default: return false
        }
    }

    /// 词和词之间不写空格的文字:汉字、假名、泰文、老挝文、藏文、缅甸文、高棉文。这些文字里的空格本身就是停顿。
    fileprivate static func isWrittenWithoutSpaces(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0E00...0x0FFF, 0x1000...0x109F, 0x1780...0x17FF: return true
        default: return isIdeographOrKana(scalar)
        }
    }

    private static let badgePairs: [Character: Character] = ["\u{3010}": "\u{3011}", "[": "]"]

    /// 「【纸灯剧场】24个提姆」在演播就是纸灯剧场时写成「24个提姆」;角标是别的意思(【精校版】)时留着。
    private static func strippingCreditBadges(_ title: String, people: @autoclosure () -> [String]) -> String {
        var rest = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let opening = rest.first, badgePairs[opening] != nil else { return rest }
        let keys = Set(people().map { normalized($0) })
        while let open = rest.first, let close = badgePairs[open] {
            guard let closeIndex = rest.firstIndex(of: close),
                  keys.contains(normalized(String(rest[rest.index(after: rest.startIndex)..<closeIndex]))) else { break }
            let remainder = String(rest[rest.index(after: closeIndex)...]).trimmingCharacters(in: titleEdges)
            guard remainder.count >= 2 else { break }
            rest = remainder
        }
        return rest
    }

    fileprivate static let titleEdges = CharacterSet.whitespaces
        .union(CharacterSet(charactersIn: "-\u{2013}\u{2014}\u{00B7}:\u{FF1A}_"))

    fileprivate static func normalized(_ text: String) -> String {
        SpokenWordBookGroupingRules.normalized(text)
    }

    /// 去掉两头的空白,空的给 nil。书页一次要几千个名字,绝大多数两头没有空白:首尾两个字一望便知的不再整段去裁。
    static func text(_ value: String?) -> String? {
        guard let value else { return nil }
        let scalars = value.unicodeScalars
        if let first = scalars.first, let last = scalars.last, isVisible(first), isVisible(last) { return value }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 一定不是空白的:ASCII、拉丁和西里尔字母、汉字、假名、韩文、全角。别的都去问字符集。
    private static func isVisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x21...0x7E, 0xC0...0x52F, 0x3001...0x9FFF, 0xAC00...0xD7A3, 0xFF01...0xFFEE: return true
        default: return false
        }
    }
}

// MARK: - Results

/// 一本书写在界面上的书名与作者行。
public struct SpokenWordBookNames: Equatable, Sendable {
    public let title: String
    public let author: String?
    /// 演播。和作者是同一个人时没有这一项。
    public let narrator: String?
    /// 「作者 · 演播」;只有一个人时就是他。
    public let credit: String?
    /// 作者与演播的每一个人。
    let people: [String]
    /// 这本书的几种写法,显示的那一种在最前。
    let titleForms: [String]
    let sharedChapterTitle: String?
}

/// 一章的名字。
public struct SpokenWordChapterName: Equatable, Hashable, Sendable {
    /// 旁边有序号列的目录里用。
    public let title: String
    /// 从名字开头拿掉的序号:它就是这一章在书里的位置。
    public let number: Int?

    public init(title: String, number: Int? = nil) {
        self.title = title
        self.number = number
    }

    /// 旁边没有序号列的地方用(锁屏、CarPlay、手表、小组件、播放页):拿掉的序号写回来,
    /// 名字自己说了是第几章的不重复写。
    public var line: String {
        guard let number else { return title }
        if title.first?.isNumber != true, SpokenWordBookGroupingRules.looksLikeChapter(title) { return title }
        return "\(number). \(title)"
    }
}

/// 正在放的有声内容该怎么写。
public struct SpokenWordPlayingNames: Equatable, Sendable {
    /// 书名;播客是这一集的名字。
    public let title: String
    /// 正在听的那一章。没有,或者只会把书名再写一遍时为 nil。
    public let part: String?
    /// 正在放的这个文件在书里叫什么,不带文件里的章节标记:队列和目录里它那一行写的名字。
    public let file: SpokenWordChapterName?
    /// 作者;播客是节目名。
    public let author: String?
    /// 演播。和作者是同一个人时、播客都没有。
    public let narrator: String?
    /// 播客的主持人。和节目名是同一个时、有声书都没有。
    public let host: String?
    public let isPodcast: Bool

    public init(
        title: String,
        part: String?,
        file: SpokenWordChapterName? = nil,
        author: String?,
        narrator: String? = nil,
        host: String? = nil,
        isPodcast: Bool = false
    ) {
        self.title = title
        self.part = part
        self.file = file
        self.author = author
        self.narrator = narrator
        self.host = host
        self.isPodcast = isPodcast
    }

    /// 书名下面那一行:正在听的章节,没有章节才写作者;播客写节目名。
    public var secondLine: String? { isPodcast ? author : part ?? author }

    /// 把章节写在前面的地方用(小组件、菜单栏):正在听的章节,没有就是书名;播客是这一集。
    public var itemTitle: String { isPodcast ? title : part ?? title }

    /// 配着 `itemTitle` 的第二行:书名,上面已经是书名时换成作者;播客是节目名。
    public var itemSubtitle: String? { isPodcast || part == nil ? author : title }

    /// 再写得下一行时写的:有声书是作者(上面两行没有章节、作者已经写了时换成演播),播客是主持人。
    public var detailLine: String? { isPodcast ? host : part == nil ? narrator : author }

    /// 系统「正在播放」里专辑那一格:有声书是书名;播客是主持人,没有就空着,不把节目名写两遍。
    public var albumLine: String { isPodcast ? host ?? "" : title }
}

// MARK: - Input

/// 判断一章叫什么要看的几样东西,没有的留空。
public struct SpokenWordChapterFacts: Sendable {
    /// 第几章,从 1 数。
    public var number: Int
    /// 这本书一共几个文件。
    public var count: Int
    /// 使用者给整个文件改的章节名。
    public var savedTitle: String?
    /// 服务器给这个文件的章节名。
    public var serverTitle: String?
    /// 文件里唯一的、盖住整个文件的章节标记。
    public var markTitle: String?
    /// 条目标题:标签里的、扫描时服务器给的,或者使用者改过的。
    public var title: String
    public var isTitleEdited: Bool
    /// 文件名或路径;路径只是服务器条目 id 的留空。
    public var fileName: String?
    /// 看过整本书,没有别的章节也只写着书名。标题就是书名时要靠它分清:是短篇集里和书同名的那一篇,
    /// 还是每个文件都只写了书名。
    public var isTitleUnique: Bool

    public init(
        number: Int,
        count: Int,
        savedTitle: String? = nil,
        serverTitle: String? = nil,
        markTitle: String? = nil,
        title: String,
        isTitleEdited: Bool = false,
        fileName: String? = nil,
        isTitleUnique: Bool = false
    ) {
        self.number = number
        self.count = count
        self.savedTitle = savedTitle
        self.serverTitle = serverTitle
        self.markTitle = markTitle
        self.title = title
        self.isTitleEdited = isTitleEdited
        self.fileName = fileName
        self.isTitleUnique = isTitleUnique
    }

    /// 曲库里的一条章节。`playing` 是正在放的文件,不是这一条就不看。
    init(
        item: SpokenWordBookItem,
        number: Int,
        count: Int,
        playing: SpokenWordPlayingFile? = nil,
        server: SpokenWordServerChapters? = nil,
        saved: [MediaChapter]? = nil,
        catalogSourceIDs: Set<String> = SpokenWordBookSourcePaths.catalogSourceIDs
    ) {
        let playing = playing.flatMap { $0.itemID == item.id ? $0 : nil }
        let duration = playing.map { $0.duration > 0 ? $0.duration : item.duration } ?? item.duration
        var title = item.title
        if let heard = playing?.title, !heard.isEmpty, heard != title,
           MetadataTitleResolutionPolicy.shouldReinspectFileNameFallback(
               currentTitle: title, filePath: item.fileName,
               userEdited: item.hasUserEditedMetadata, isCueTrack: false
           ) {
            title = heard
        }
        var markTitle: String?
        // 服务端把跨文件的章也切到 0 秒，只有整书时间轴能分辨。
        if saved == nil, let marks = playing?.marks, marks != server?.chapters {
            markTitle = SpokenWordNaming.wholeFileMark(marks, duration: duration)
        }
        self.init(
            number: number,
            count: count,
            savedTitle: saved.flatMap { SpokenWordNaming.wholeFileMark($0, duration: duration) },
            serverTitle: server?.fileTitles[item.id],
            markTitle: markTitle,
            title: title,
            isTitleEdited: item.hasUserEditedMetadata,
            fileName: catalogSourceIDs.contains(item.sourceID) ? nil : item.fileName
        )
    }
}

/// 正在放的那个文件:开播后才知道的标题、时长和章节标记。
public struct SpokenWordPlayingFile: Equatable, Sendable {
    public var itemID: String
    public var title: String
    public var duration: TimeInterval
    public var marks: [MediaChapter]

    public init(itemID: String, title: String, duration: TimeInterval, marks: [MediaChapter] = []) {
        self.itemID = itemID
        self.title = title
        self.duration = duration
        self.marks = marks
    }
}

// MARK: - Working through one book

/// 给一本书的章节逐个取名。整本书共用的那些只算一次:目录一次要几百上千个名字时用它。
public struct SpokenWordChapterNamer: Sendable {
    let matcher: BookTitleMatcher
    private let bookTitle: String
    /// 每个文件都写着同一个标题。
    private let sharesOneTitle: Bool
    private let items: [SpokenWordBookItem]
    private let playing: SpokenWordPlayingFile?
    private let server: SpokenWordServerChapters?
    private let catalogSourceIDs = SpokenWordBookSourcePaths.catalogSourceIDs

    /// - Parameter items: 这本书的全部文件,按书里的先后。
    public init(
        _ names: SpokenWordBookNames,
        items: [SpokenWordBookItem],
        playing: SpokenWordPlayingFile? = nil,
        server: SpokenWordServerChapters? = nil
    ) {
        matcher = BookTitleMatcher(names)
        bookTitle = names.title
        sharesOneTitle = names.sharedChapterTitle != nil && server?.fileTitles.isEmpty != false
        self.items = items
        self.playing = playing
        self.server = server
    }

    /// 书里第 `number` 个文件(从 1 数)的名字;一本书只有一个文件、又没有别的名字时就是书名。
    public func name(of item: SpokenWordBookItem, number: Int, saved: [MediaChapter]? = nil) -> SpokenWordChapterName {
        ownName(of: item, number: number, saved: saved)
            ?? SpokenWordChapterName(title: bookTitle.isEmpty ? item.title : bookTitle)
    }

    /// 同上;一本书只有一个文件、又没有别的名字时为 nil。
    func ownName(of item: SpokenWordBookItem, number: Int, saved: [MediaChapter]?) -> SpokenWordChapterName? {
        let facts = SpokenWordChapterFacts(
            item: item, number: number, count: items.count, playing: playing, server: server, saved: saved,
            catalogSourceIDs: catalogSourceIDs
        )
        return SpokenWordNaming.chapter(facts, matcher: matcher, isTitleUnique: !sharesBookTitle(at: number - 1))
    }

    /// 书里还有别的章节也只写着书名。从挨着的往两头找:这样的往往一连好多章,头一个就碰上。
    private func sharesBookTitle(at place: Int) -> Bool {
        guard items.count > 1 else { return false }
        if sharesOneTitle { return true }
        return (1..<items.count).contains { distance in
            [place - distance, place + distance].contains { namesOnlyTheBook(at: $0) }
        }
    }

    private func namesOnlyTheBook(at index: Int) -> Bool {
        guard items.indices.contains(index) else { return false }
        let title = server?.fileTitles[items[index].id] ?? items[index].title
        return SpokenWordNaming.namesOnlyTheBook(title, number: index + 1, matcher: matcher)
    }
}

/// 从章节名里认出又写了一遍的书名。
struct BookTitleMatcher: Sendable {
    private struct Stem: Sendable {
        let text: String
        /// 首字折叠大小写、全半角后的样子:先比它,对不上就不必找整段。
        let head: Character?
        /// 西文、俄文、韩文这些用空格分词的文字写的。后面只隔一个空格时多半是同一句话接着说
        /// (《Emma》里的「Emma Returns Home」),不算把书名又写了一遍。
        let usesSpaces: Bool
    }

    private let stems: [Stem]
    private let wholeTitles: Set<String>
    private let wholeHeads: Set<Character?>

    init(_ names: SpokenWordBookNames?) {
        guard let names else {
            stems = []
            wholeTitles = []
            wholeHeads = []
            return
        }
        stems = Self.candidates(names.titleForms).map { form in
            Stem(
                text: form, head: Self.head(of: form),
                usesSpaces: !form.unicodeScalars.contains(where: SpokenWordNaming.isWrittenWithoutSpaces)
            )
        }
        var titles: Set<String> = []
        for title in names.titleForms + [names.sharedChapterTitle].compactMap({ $0 }) {
            let key = SpokenWordNaming.normalized(title)
            guard !key.isEmpty else { continue }
            titles.formUnion([key, "\u{300A}\(key)\u{300B}"])
        }
        wholeTitles = titles
        wholeHeads = Set(titles.map { Self.head(of: $0) })
    }

    /// 这个名字整个就是书名(或几个文件共用的同一个标题)。
    func isRepeated(_ name: String) -> Bool {
        guard !wholeTitles.isEmpty else { return false }
        // 首字就对不上的占绝大多数,不必把整个名字折叠一遍。
        let head = Self.head(of: name)
        guard head == nil || wholeHeads.contains(head) else { return false }
        return wholeTitles.contains(SpokenWordNaming.normalized(name))
    }

    /// 名字里有没有整个书名。先用它筛掉绝大多数章节名,剩下的再细看。
    func mentionsWholeTitle(_ name: String) -> Bool {
        guard !wholeTitles.isEmpty else { return false }
        let key = SpokenWordNaming.normalized(name)
        return wholeTitles.contains { key.contains($0) }
    }

    func strippingLeadingTitle(_ name: String) -> String {
        guard !stems.isEmpty, let first = name.first else { return name }
        let head = Self.head(of: name)
        for stem in stems {
            if first == "\u{300A}",
               let range = name.range(of: "\u{300A}\(stem.text)\u{300B}", options: Self.matchOptions),
               let rest = Self.remainder(name[range.upperBound...]) {
                return rest
            }
            guard stem.head == head, let range = name.range(of: stem.text, options: Self.matchOptions) else { continue }
            let tail = name[range.upperBound...]
            let gap = tail.prefix(while: { $0.isWhitespace || Self.separators.contains($0) })
            guard !gap.isEmpty, let rest = Self.remainder(tail),
                  !stem.usesSpaces || Self.separates(gap, before: rest) else { continue }
            return rest
        }
        return name
    }

    private static let matchOptions: String.CompareOptions = [.anchored, .caseInsensitive, .widthInsensitive]
    private static let separators: Set<Character> = [
        "-", "\u{2013}", "\u{2014}", "\u{00B7}", ":", "\u{FF1A}", "_",
    ]

    /// 书名后面剩下的部分;只剩括号里的说明(「《雾港》（完结篇）」)时书名不拿掉。
    private static func remainder(_ tail: Substring) -> String? {
        let rest = String(tail).trimmingCharacters(in: SpokenWordNaming.titleEdges)
        guard let first = rest.first, first != "\u{FF08}", first != "(" else { return nil }
        return rest
    }

    /// 首字折叠以后的样子;空白开头的说不准,给 nil。汉字、书名号和 ASCII 字母数字折叠成什么一望便知,不去问 Foundation。
    private static func head(of text: String) -> Character? {
        guard let first = text.first else { return nil }
        let scalars = first.unicodeScalars
        if scalars.count == 1, let value = scalars.first?.value {
            switch value {
            case 0x30...0x39, 0x61...0x7A, 0x300A, 0x3400...0x4DBF, 0x4E00...0x9FFF: return first
            case 0x41...0x5A: return Character(first.lowercased())
            default: break
            }
        }
        return SpokenWordNaming.normalized(String(first)).first
    }

    // MARK: Titles in a script that writes spaces between words

    /// 冒号、间隔号和破折号一定是隔开的;连字符旁边要有空格(「Emma - The Ball」,不是「Emma-Jane」);
    /// 只有空格或下划线时,后面得是序号或「Chapter 3」这样的章号。
    private static func separates(_ gap: Substring, before rest: String) -> Bool {
        if gap.contains(where: { !$0.isWhitespace && !joiners.contains($0) }) { return true }
        if gap.contains(where: { hyphens.contains($0) }), gap.contains(where: \.isWhitespace) { return true }
        return startsWithChapterMark(rest)
    }

    private static let hyphens: Set<Character> = ["-", "\u{2013}"]
    /// 可能只是把两个词连在一起的。
    private static let joiners: Set<Character> = ["-", "\u{2013}", "_"]

    private static func startsWithChapterMark(_ text: String) -> Bool {
        let body = text.drop(while: { "[#\u{2116}\u{3010}".contains($0) })
        guard let first = body.first else { return false }
        if first.isNumber || first == "\u{7B2C}" { return true }
        let word = body.prefix(while: \.isLetter)
        let key = word.lowercased()
        guard countedWords.contains(key) else { return chapterWords.contains(key) }
        let number = body.dropFirst(word.count).drop(while: { $0.isWhitespace || $0 == "." })
        if number.first?.isNumber == true { return true }
        let numeral = number.prefix(while: \.isLetter)
        return !numeral.isEmpty && numeral.allSatisfy { "IVXLC".contains($0) }
    }

    /// 各语言里的「章」,和单独就是一章名字的词(序幕、尾声、前言……),小写。
    private static let chapterWords: Set<String> = [
        "chapter", "prologue", "epilogue", "preface", "foreword", "introduction", "afterword", "appendix",
        "kapitel", "prolog", "epilog", "vorwort", "nachwort",
        "chapitre", "épilogue", "préface",
        "capítulo", "capitulo", "prólogo", "prologo", "epílogo", "epilogo", "prefacio", "prefácio",
        "capitolo", "hoofdstuk",
        "rozdział", "rozdzial", "przedmowa",
        "глава", "пролог", "эпилог", "предисловие", "послесловие", "розділ", "епілог", "передмова",
        "bölüm", "bolum", "önsöz", "sonsöz",
        "الفصل", "अध्याय", "프롤로그", "에필로그",
    ]

    /// 后面跟着数字才是章号的词:单独看是「部分」「集」「碟」,或者碰巧和别的词一样
    /// (法文的 vol、韩文的「제」)。
    private static let countedWords: Set<String> = [
        "chap", "ch", "part", "pt", "episode", "ep", "track", "disc", "cd", "volume", "vol", "book",
        "teil", "folge", "partie", "épisode", "parte", "episodio", "episódio", "deel",
        "część", "odcinek", "часть", "серия", "эпизод", "частина", "епізод", "kısım",
        "فصل", "الجزء", "جزء", "الحلقة", "حلقة", "भाग", "\u{C81C}", "บทที่", "ตอนที่",
    ]

    /// 整个书名,去掉书名号的,以及用分隔符隔开的每一段,长的在前。
    private static func candidates(_ titles: [String]) -> [String] {
        var candidates: [String] = []
        for title in titles {
            let whole = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let bare = whole.trimmingCharacters(in: CharacterSet(charactersIn: "\u{300A}\u{300B}"))
            for form in [whole, bare] where form.count >= 2 { candidates.append(form) }
            for piece in pieces(of: whole) where piece.count >= 3 { candidates.append(piece) }
        }
        return SpokenWordBookIntroText.deduplicatedStrings(candidates).sorted { $0.count > $1.count }
    }

    /// 书名里用分隔符隔开的每一段。「Spider-Man」「Catch-22」的连字符是词的一部分,不从那里拆。
    private static func pieces(of title: String) -> [String] {
        let characters = Array(title)
        var pieces = [""]
        for (index, character) in characters.enumerated() {
            let splits = hyphens.contains(character)
                ? !isInsideWord(characters, at: index)
                : "\u{00B7}:\u{FF1A}\u{2014}/".contains(character)
            if splits {
                pieces.append("")
            } else {
                pieces[pieces.count - 1].append(character)
            }
        }
        return pieces.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// 两边紧挨着用空格分词的文字或数字。
    private static func isInsideWord(_ characters: [Character], at index: Int) -> Bool {
        [index - 1, index + 1].allSatisfy { neighbor in
            guard characters.indices.contains(neighbor) else { return false }
            let character = characters[neighbor]
            return (character.isLetter || character.isNumber)
                && !character.unicodeScalars.contains(where: SpokenWordNaming.isWrittenWithoutSpaces)
        }
    }
}
