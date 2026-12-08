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

    @Test("各章注释都不一样时取第一章的，空白注释不算")
    func distinctCommentsFallBackToFirstChapter() {
        #expect(SpokenWordBookIntroText.fromChapterComments(["  ", "第一章说明", "第二章说明"]) == "第一章说明")
        #expect(SpokenWordBookIntroText.fromChapterComments([nil, " \n "]) == nil)
        #expect(SpokenWordBookIntroText.fromChapterComments([]) == nil)
    }

    @Test("HTML 洗成分段的纯文字，书名号照原样留着")
    func cleansHTMLKeepingBookTitleBrackets() {
        let html = "<p>第一段 &amp; 介绍<br/>换行</p>\r\n<p>  </p><p>第二段 <b>重点</b> 说的是<三体></p>"
        #expect(SpokenWordBookIntroText.cleaned(html) == "第一段 & 介绍\n换行\n\n第二段 重点 说的是<三体>")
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

    @Test("太长的简介截断并加省略号")
    func truncatesVeryLongIntro() throws {
        let long = String(repeating: "长", count: SpokenWordBookIntroText.maximumCharacters + 10)
        let cleaned = try #require(SpokenWordBookIntroText.cleaned(long))
        #expect(cleaned.count == SpokenWordBookIntroText.maximumCharacters + 1)
        #expect(cleaned.hasSuffix("…"))
    }
}
