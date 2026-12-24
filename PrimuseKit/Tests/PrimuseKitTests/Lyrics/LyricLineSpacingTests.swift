import Testing
@testable import PrimuseKit

@Suite("Lyric line spacing")
struct LyricLineSpacingTests {
    /// 各端标准档的距离:手机、Mac 窗口、Mac 全屏、电视。
    private let standards: [Double] = [12, 14, 18, 30]

    @Test("Standard is the default and leaves every platform's distance as it was")
    func standardChangesNothing() {
        #expect(LyricLineSpacing.defaultValue == .standard)
        for standard in standards + [13.5] {
            #expect(LyricLineSpacing.standard.distance(standard: standard) == standard)
        }
    }

    /// 一句里歌词和译文隔 4 点;正在唱的那一行放大一成,两行歌词加两行译文大约多占 6 点。剩下的还要明显比 4 点宽一些才分得清句子。
    @Test("On the Mac a compact page still keeps sentences apart")
    func macCompact() {
        #expect(LyricLineSpacing.compact.macDistance(isFullScreen: false) == 10)
        #expect(LyricLineSpacing.compact.macDistance(isFullScreen: true) == 12)
        #expect(LyricLineSpacing.standard.macDistance(isFullScreen: false) == 14)
        #expect(LyricLineSpacing.standard.macDistance(isFullScreen: true) == 18)
        #expect(LyricLineSpacing.relaxed.macDistance(isFullScreen: false) > 14)
    }

    @Test("Compact is tighter and relaxed is wider than the standard distance")
    func order() {
        for standard in standards {
            let compact = LyricLineSpacing.compact.distance(standard: standard)
            let relaxed = LyricLineSpacing.relaxed.distance(standard: standard)
            #expect(compact >= 4)
            #expect(compact <= standard * 0.5)
            #expect(relaxed >= standard * 2)
            #expect(relaxed <= standard * 2.5)
        }
    }

    @Test("Stored values survive, unknown ones fall back to standard")
    func storedValues() {
        #expect(LyricLineSpacing.allCases.map(\.rawValue) == ["compact", "standard", "relaxed"])
        for spacing in LyricLineSpacing.allCases {
            #expect(LyricLineSpacing.resolved(rawValue: spacing.rawValue) == spacing)
        }
        for stored in [nil, "", "cinema"] as [String?] {
            #expect(LyricLineSpacing.resolved(rawValue: stored) == .standard)
        }
    }
}
