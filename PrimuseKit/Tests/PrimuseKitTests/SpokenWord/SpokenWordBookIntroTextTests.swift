import Foundation
import Testing
@testable import PrimuseKit

@Suite("有声书简介的挑选与清洗")
struct SpokenWordBookIntroTextTests {
    @Test("各章重复的那段注释是整本书的简介，出现最多的胜出")
    func repeatedChapterCommentWins() {
        let intro = "一部关于宇宙文明的长篇科幻。"
        let comments: [String?] = ["第一集：开篇", intro, nil, intro, "第四集：转折", intro]
        #expect(SpokenWordBookIntroText.fromChapterComments(comments) == intro)
    }

    @Test("各章注释都不一样时取第一章的，空白注释和纯集号不算")
    func distinctCommentsFallBackToFirstChapter() {
        #expect(SpokenWordBookIntroText.fromChapterComments(["  ", "第一章说明", "第二章说明"]) == "第一章说明")
        #expect(SpokenWordBookIntroText.fromChapterComments(["第1集", "第2集", "第92集"]) == nil)
        #expect(SpokenWordBookIntroText.fromChapterComments(["Episode 1", "Chapter 2", "03", "1/92"]) == nil)
        #expect(SpokenWordBookIntroText.fromChapterComments(["第1集", "第一章说明"]) == "第一章说明")
        #expect(SpokenWordBookIntroText.fromChapterComments([nil, " \n "]) == nil)
        #expect(SpokenWordBookIntroText.fromChapterComments([]) == nil)
    }

    @Test("独占一行的海报图片直链、BBCode 和 Markdown 图片标记会被洗掉")
    func stripsStandalonePosterImageURLs() {
        let raw = """
        《24个提姆》是美国作家艾达·示例创作的长篇小说。

        https://fra.pts.red/assets/2024/06/23/667709a95e704.jpg

        [img]https://example.com/poster.png[/img]
        ![封面](https://example.com/cover.webp?size=large)

        内容简介：

        1983年，北湾市连续失窃案嫌犯被警方逮捕。
        """
        let expected = "《24个提姆》是美国作家艾达·示例创作的长篇小说。\n\n内容简介：\n\n1983年，北湾市连续失窃案嫌犯被警方逮捕。"
        #expect(SpokenWordBookIntroText.cleaned(raw) == expected)
    }

    @Test("包含发刊词、彩蛋、第一部与第二部重新计集的 92 章有声书合并为同一本并严格按 1..92 排序")
    func groupsMultiPart92EpisodeAudiobookIntoSingleOrderedBook() {
        var titles = [
            "01-【发刊词】《24个提姆》（悬疑经典新品上线，“订阅”节目领取限免礼包）",
            "02-【彩蛋】一人分饰24重人格（比《纸镜疑案》更真实，预告抢先听）",
        ]
        for ep in 1...41 {
            titles.append(String(format: "%02d-《24个提姆》第一部 第%d集 章节%02d", ep + 2, ep, ep))
        }
        for ep in 1...49 {
            titles.append(String(format: "%02d-《24个提姆》第二部 第%d集 章节%02d", ep + 43, ep, ep))
        }
        let items = titles.enumerated().map { idx, title in
            SpokenWordBookItem(
                id: "s-\(idx + 1)",
                title: title,
                albumTitle: "【纸灯剧场】24个提姆·提姆战争",
                albumArtist: "纸灯剧场",
                artist: "纸灯剧场",
                discNumber: 1,
                trackNumber: idx + 1,
                duration: 600,
                fileName: "/Books/24个提姆·提姆战争.艾达·示例.演播/\(title).m4a",
                sourceID: "nas"
            )
        }
        let books = SpokenWordBookGrouping.books(from: items.shuffled())
        #expect(books.count == 1)
        #expect(books.first?.title == "【纸灯剧场】24个提姆·提姆战争")
        #expect(books.first?.chapterCount == 92)
        #expect(books.first?.items.map(\.trackNumber) == Array(1...92))
    }

    @Test("HTML 洗成分段的纯文字，书名号照原样留着")
    func cleansHTMLKeepingBookTitleBrackets() {
        let html = "<p>第一段 &amp; 介绍<br/>换行</p>\r\n<p>  </p><p>第二段 <b>重点</b> 说的是<雾港></p>"
        #expect(SpokenWordBookIntroText.cleaned(html) == "第一段 & 介绍\n换行\n\n第二段 重点 说的是<雾港>")
    }

    @Test("连着的空行并成一行，首尾空白和全角空格去掉")
    func collapsesBlankLines() {
        let text = "\n\n\u{3000}\u{3000}开头一段。\n\n\n\n下一段。  \n\n"
        #expect(SpokenWordBookIntroText.cleaned(text) == "开头一段。\n\n下一段。")
        #expect(SpokenWordBookIntroText.cleaned(" \n\t ") == nil)
    }

    @Test("OPF 书目取 dc:description，转义过一层的 HTML 也能洗干净")
    func readsOPFDescription() {
        let opf = """
        <?xml version="1.0"?>
        <package><metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        <dc:title>示例</dc:title>
        <dc:description>&lt;p&gt;这是简介。&lt;/p&gt;&lt;p&gt;第二段。&lt;/p&gt;</dc:description>
        </metadata></package>
        """
        #expect(SpokenWordBookIntroText.opfDescription(opf) == "这是简介。\n第二段。")
        #expect(SpokenWordBookIntroText.opfDescription("<metadata><dc:description/></metadata>") == nil)
        #expect(SpokenWordBookIntroText.opfDescription("<metadata><dc:title>无简介</dc:title></metadata>") == nil)
    }

    @Test("简介文件认 GB18030，二进制和太大的文件不算")
    func decodesSidecarFiles() throws {
        // 和歌词文件同一套编码判断：太短的几个字分不清 GB18030 和 EUC-KR，用一段正常长度的简介。
        let intro = "这是一部关于宇宙文明的长篇科幻小说，讲述了人类第一次接触外星文明之后，几代人在危机中做出的选择。"
        let gb18030 = try #require(intro.data(using: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        ))))
        #expect(SpokenWordBookIntroText.sidecarText(gb18030, fileName: "desc.txt") == intro)
        #expect(SpokenWordBookIntroText.sidecarText(Data(("\u{FEFF}" + intro + "\r\n").utf8), fileName: "简介.txt") == intro)
        #expect(SpokenWordBookIntroText.sidecarText(Data([0x49, 0x44, 0x33, 4, 0, 0]), fileName: "desc.txt") == nil)
        let huge = Data(repeating: 0x41, count: SpokenWordBookIntroText.maximumSidecarBytes + 1)
        #expect(SpokenWordBookIntroText.sidecarText(huge, fileName: "desc.txt") == nil)
        let opf = Data("<package><dc:description>OPF 简介</dc:description></package>".utf8)
        #expect(SpokenWordBookIntroText.sidecarText(opf, fileName: "metadata.OPF") == "OPF 简介")
    }

    @Test("Audiobookshelf metadata.abs 取 [DESCRIPTION] 段落，遇到 [CHAPTER] 结束且不误把正文方括号截断")
    func readsABMetadataDescription() {
        let abs = [
            ";ABMETADATA2",
            "#audiobookshelf v2.2.18",
            "",
            "media=book",
            "title=【纸灯剧场】24个提姆·提姆战争",
            "authors=艾达·示例",
            "",
            "[DESCRIPTION]",
            "《24个提姆》是美国作家艾达·示例创作的长篇小说。",
            "",
            "[注] 正文里的注释不应截断简介。",
            "24 “抄写员”（The Scribe），26 岁。",
            "",
            "[CHAPTER]",
            "start=0",
            "end=211.544",
            "title=01-【发刊词】《24个提姆》",
        ].joined(separator: "\r\n")
        let expected = "《24个提姆》是美国作家艾达·示例创作的长篇小说。\n\n[注] 正文里的注释不应截断简介。\n24 “抄写员”（The Scribe），26 岁。"
        #expect(SpokenWordBookIntroText.sidecarText(Data(abs.utf8), fileName: "metadata.abs") == expected)

        let legacyHeader = ";ABMETADATA1\ndescription=第一段\\n\\n<p>第二段</p>\n[CHAPTER]\nstart=0\n"
        #expect(SpokenWordBookIntroText.sidecarText(Data(legacyHeader.utf8), fileName: "METADATA.ABS") == "第一段\n\n第二段")

        let noDescription = ";ABMETADATA2\ntitle=无简介\n[CHAPTER]\nstart=0\ntitle=第一章\n"
        #expect(SpokenWordBookIntroText.sidecarText(Data(noDescription.utf8), fileName: "metadata.abs") == nil)
    }

    @Test("Audiobookshelf metadata.json 取 description 字段，没有简介返回 nil")
    func readsMetadataJSONDescription() {
        let json = #"{"title":"24个提姆","chapters":[{"id":0,"start":0,"end":10,"title":"01"}],"description":"<p>第一段</p>\n\n第二段"}"#
        #expect(SpokenWordBookIntroText.sidecarText(Data(json.utf8), fileName: "metadata.json") == "第一段\n\n第二段")
        #expect(SpokenWordBookIntroText.sidecarText(Data(#"{"title":"无简介","description":"  "}"#.utf8), fileName: "metadata.json") == nil)
    }

    @Test("目录候选按优先级排序，原样大小写优先于不同大小写")
    func ordersSidecarCandidatesByPriorityAndCase() {
        let names = ["01.m4a", "metadata.opf", "METADATA.ABS", "Desc.txt", "metadata.json", "desc.txt"]
        let ordered = SpokenWordBookIntroText.orderedSidecarIndices(in: names).map { names[$0] }
        #expect(ordered == ["desc.txt", "Desc.txt", "METADATA.ABS", "metadata.json", "metadata.opf"])
    }

    @Test("太长的简介截断并加省略号")
    func truncatesVeryLongIntro() throws {
        let long = String(repeating: "长", count: SpokenWordBookIntroText.maximumCharacters + 10)
        let cleaned = try #require(SpokenWordBookIntroText.cleaned(long))
        #expect(cleaned.count == SpokenWordBookIntroText.maximumCharacters + 1)
        #expect(cleaned.hasSuffix("…"))
    }

    @Test("解析并合并 metadata.abs、metadata.json、metadata.opf 与 reader.txt 的结构化书目")
    func parsesAndMergesStructuredSidecarMetadata() throws {
        let abs = [
            ";ABMETADATA2",
            "title=【纸灯剧场】24个提姆·提姆战争",
            "subtitle=风靡多年的悬疑经典，一人千面的另类体验",
            "authors=艾达·示例",
            "publishedYear=2022",
            "genres=Audiobook, 灵异悬疑",
            "tags=人格分裂, 影视原著, 心理, 新品限免, 24个, 悬疑, 谋杀, 犯罪, 有声图书其他, 影视",
            "",
            "[DESCRIPTION]",
            "来自 metadata.abs 的简介。",
            "[CHAPTER]",
            "start=0",
        ].joined(separator: "\r\n")

        let descOnly = try #require(SpokenWordBookIntroText.sidecarMetadata(
            Data("来自 desc.txt 的简介。".utf8),
            fileName: "desc.txt"
        ))
        let absMeta = try #require(SpokenWordBookIntroText.sidecarMetadata(Data(abs.utf8), fileName: "metadata.abs"))
        let readerMeta = try #require(SpokenWordBookIntroText.sidecarMetadata(Data("纸灯剧场\r\n".utf8), fileName: "reader.txt"))

        let merged = descOnly.merging(absMeta).merging(readerMeta)
        #expect(merged.intro == "来自 desc.txt 的简介。")
        #expect(merged.title == "【纸灯剧场】24个提姆·提姆战争")
        #expect(merged.subtitle == "风靡多年的悬疑经典，一人千面的另类体验")
        #expect(merged.authors == ["艾达·示例"])
        #expect(merged.narrators == ["纸灯剧场"])
        #expect(merged.publishedYear == 2022)
        #expect(merged.genres == ["Audiobook", "灵异悬疑"])
        #expect(merged.tags.contains("人格分裂"))

        let json = #"""
        {
          "title": "【纸灯剧场】24个提姆·提姆战争",
          "subtitle": "风靡多年的悬疑经典，一人千面的另类体验",
          "authors": ["艾达·示例"],
          "narrators": ["纸灯剧场"],
          "publishedYear": "2022",
          "genres": ["Audiobook", "灵异悬疑"],
          "tags": ["人格分裂", "悬疑"],
          "description": "JSON 简介"
        }
        """#
        let jsonMeta = try #require(SpokenWordBookIntroText.sidecarMetadata(Data(json.utf8), fileName: "metadata.json"))
        #expect(jsonMeta.authors == ["艾达·示例"])
        #expect(jsonMeta.narrators == ["纸灯剧场"])
        #expect(jsonMeta.publishedYear == 2022)
        #expect(jsonMeta.intro == "JSON 简介")

        let opf = """
        <package><metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
          <dc:title>24个提姆</dc:title>
          <dc:creator opf:role="aut">艾达·示例</dc:creator>
          <dc:creator opf:role="nrt">纸灯剧场</dc:creator>
          <dc:date>2022-05-01</dc:date>
          <dc:subject>悬疑</dc:subject>
          <dc:description>OPF 简介</dc:description>
        </metadata></package>
        """
        let opfMeta = try #require(SpokenWordBookIntroText.sidecarMetadata(Data(opf.utf8), fileName: "metadata.opf"))
        #expect(opfMeta.authors == ["艾达·示例"])
        #expect(opfMeta.narrators == ["纸灯剧场"])
        #expect(opfMeta.publishedYear == 2022)
        #expect(opfMeta.genres == ["悬疑"])
    }

    @Test("头部展示剥除与署名重复的书名前缀、组合原著与演播者双署名并清洗噪声标签")
    func buildsHeaderPresentationWithDualCreditAndFilteredTags() {
        let meta = SpokenWordBookMetadata(
            title: "【纸灯剧场】24个提姆·提姆战争",
            subtitle: "风靡多年的悬疑经典，一人千面的另类体验",
            authors: ["艾达·示例"],
            narrators: ["纸灯剧场"],
            publishedYear: 2022,
            genres: ["Audiobook", "灵异悬疑"],
            tags: ["人格分裂", "影视原著", "心理", "新品限免", "24个", "悬疑", "谋杀", "犯罪", "有声图书其他", "影视"]
        )
        let header = SpokenWordBookHeaderPresentation.make(
            bookTitle: "【纸灯剧场】24个提姆·提姆战争",
            bookAuthor: "纸灯剧场",
            songArtists: ["纸灯剧场"],
            songYears: [2022],
            songGenres: ["Audiobook"],
            metadata: meta
        )
        #expect(header.displayTitle == "24个提姆·提姆战争")
        #expect(header.subtitle == "风靡多年的悬疑经典，一人千面的另类体验")
        #expect(header.creditLine == "艾达·示例 · 纸灯剧场")
        #expect(header.yearText == "2022")
        #expect(header.genreText == "灵异悬疑")
        #expect(header.factLine(bookSummary: "92 章 · 31:16:07") == "2022 · 灵异悬疑 · 92 章 · 31:16:07")
        #expect(header.cleanTags == ["人格分裂", "影视原著", "心理", "悬疑", "谋杀", "犯罪"])

        // 尚未加载旁路元数据时，仅凭音轨歌手名也能剥除书名里冗余的【纸灯剧场】角标，非重名角标保持不变。
        let shelfOnly = SpokenWordBookHeaderPresentation.make(
            bookTitle: "【纸灯剧场】24个提姆·提姆战争",
            bookAuthor: "纸灯剧场",
            metadata: nil
        )
        #expect(shelfOnly.displayTitle == "24个提姆·提姆战争")
        #expect(shelfOnly.creditLine == "纸灯剧场")

        let nonMatchingBadge = SpokenWordBookHeaderPresentation.make(
            bookTitle: "【精校版】雾港",
            bookAuthor: "刘试欣",
            metadata: nil
        )
        #expect(nonMatchingBadge.displayTitle == "【精校版】雾港")

        // 书架和书页把整本书定好的名字交进来:不再看封面那一章是谁读的。
        let decided = SpokenWordBookHeaderPresentation.make(
            bookTitle: "【纸灯剧场】24个提姆",
            bookAuthor: "刘示文",
            names: SpokenWordNaming.book(title: "【纸灯剧场】24个提姆", author: "刘示文", narrator: "纸灯剧场"),
            songArtists: ["客串演播"],
            metadata: nil
        )
        #expect(decided.displayTitle == "24个提姆" && decided.creditLine == "刘示文 · 纸灯剧场")
    }

    @Test("章节展示剥除重复序号、重复书名和平台拉新广告，提炼连续分卷组头并保留完结篇标注")
    func cleansChapterTitlesAndExtractsVolumeHeaders() {
        var rawTitles = [
            "01-【发刊词】《24个提姆》（悬疑经典新品上线，“订阅”节目领取限免礼包）",
            "02-【彩蛋】一人分饰24重人格（比《纸镜疑案》更真实，预告抢先听）",
            "03-《24个提姆》第一部 第1集 失窃案01（新品上线，邀请好友免费畅听）",
            "04-《24个提姆》第一部 第2集 失窃案02",
        ]
        for ep in 3...41 {
            rawTitles.append(String(format: "%02d-《24个提姆》第一部 第%d集 失窃案%02d", ep + 2, ep, ep))
        }
        rawTitles.append("44-《24个提姆》第二部 第1集 序幕")
        for ep in 2...48 {
            rawTitles.append(String(format: "%02d-《24个提姆》第二部 第%d集 正文%02d", ep + 43, ep, ep))
        }
        rawTitles.append("92-《24个提姆》第二部 第49集 尾声“夜雾散了”（完结篇）")

        let chapters = SpokenWordChapterPresentation.present(
            titles: rawTitles,
            displayBookTitle: "24个提姆·提姆战争",
            rawBookTitle: "【纸灯剧场】24个提姆·提姆战争"
        )
        #expect(chapters.count == 92)
        #expect(chapters[0] == .init(displayTitle: "【发刊词】《24个提姆》", volumeHeader: nil))
        #expect(chapters[1] == .init(displayTitle: "【彩蛋】一人分饰24重人格（比《纸镜疑案》更真实，预告抢先听）", volumeHeader: nil))
        #expect(chapters[2] == .init(displayTitle: "第1集 失窃案01", volumeHeader: "第一部"))
        #expect(chapters[3] == .init(displayTitle: "第2集 失窃案02", volumeHeader: nil))
        #expect(chapters[43] == .init(displayTitle: "第1集 序幕", volumeHeader: "第二部"))
        #expect(chapters[91] == .init(displayTitle: "第49集 尾声“夜雾散了”（完结篇）", volumeHeader: nil))
    }

    @Test("简介拆分为章节小标题、编号人物条目与正文段落，摘要跳过首行标题直取正文")
    func parsesIntroEditorialBlocksAndTeaser() {
        let intro = """
        《24个提姆》是美国作家艾达·示例创作的长篇小说。

        内容简介：

        1983年，北湾市连续失窃案嫌犯提姆·泰斯曼被警方逮捕。

        创作背景：
        本书依据真实事件采写而成。

        人物介绍：

        1 提摩西·亚当·泰斯曼（提姆，Timothy Adam Testman），26 岁

        核心人格，身高 5 英尺，体重 150 磅，灰眼睛，黑色头发。

        24 “抄写员”（The Scribe），26 岁。

        23 个自我轮流登场时留下的笔记，都由他整理成册。
        """
        let blocks = SpokenWordBookIntroText.blocks(from: intro)
        #expect(blocks == [
            .paragraph("《24个提姆》是美国作家艾达·示例创作的长篇小说。"),
            .sectionHeading("内容简介"),
            .paragraph("1983年，北湾市连续失窃案嫌犯提姆·泰斯曼被警方逮捕。"),
            .sectionHeading("创作背景"),
            .paragraph("本书依据真实事件采写而成。"),
            .sectionHeading("人物介绍"),
            .itemHeading("1 提摩西·亚当·泰斯曼（提姆，Timothy Adam Testman），26 岁"),
            .paragraph("核心人格，身高 5 英尺，体重 150 磅，灰眼睛，黑色头发。"),
            .itemHeading("24 “抄写员”（The Scribe），26 岁。"),
            .paragraph("23 个自我轮流登场时留下的笔记，都由他整理成册。"),
        ])
        #expect(SpokenWordBookIntroText.teaser(from: intro)
            == "《24个提姆》是美国作家艾达·示例创作的长篇小说。 1983年，北湾市连续失窃案嫌犯提姆·泰斯曼被警方逮捕。")
        #expect(SpokenWordBookIntroText.teaser(from: "内容简介：\n第一段正文。") == "第一段正文。")
    }
}
