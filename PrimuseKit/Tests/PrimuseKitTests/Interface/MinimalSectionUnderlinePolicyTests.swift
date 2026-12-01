import Testing
@testable import PrimuseKit

@Suite("Minimal section underline policy")
struct MinimalSectionUnderlinePolicyTests {
    @Test("按标签几何计算下划线中心与宽度，兼容短标签与长标签")
    func computesItemSpan() {
        // 二字中文约 34pt 宽时保持 20pt 主题色短线。
        let twoChar = MinimalSectionUnderlinePolicy.span(itemMinX: 20, itemWidth: 34)
        #expect(twoChar == .init(centerX: 37, width: 20))

        // 四字中文或英文长词按内容宽度随标签伸展。
        let fourChar = MinimalSectionUnderlinePolicy.span(itemMinX: 76, itemWidth: 68)
        #expect(fourChar == .init(centerX: 110, width: 54))

        // 极窄标签不超过自身宽度。
        let narrow = MinimalSectionUnderlinePolicy.span(itemMinX: 10, itemWidth: 14)
        #expect(narrow == .init(centerX: 17, width: 14))

        #expect(MinimalSectionUnderlinePolicy.span(itemMinX: .nan, itemWidth: 34) == nil)
        #expect(MinimalSectionUnderlinePolicy.span(itemMinX: 0, itemWidth: 0) == nil)
    }

    @Test("横滑位移归一化到 0...1 并对下划线中心与宽度同步线性插值")
    func interpolatesPositionAndWidthAcrossSwipeProgress() {
        #expect(MinimalSectionUnderlinePolicy.normalizedProgress(offset: -97.5, width: 390) == 0.25)
        #expect(MinimalSectionUnderlinePolicy.normalizedProgress(offset: 500, width: 390) == 1)
        #expect(MinimalSectionUnderlinePolicy.normalizedProgress(offset: 40, width: 0) == 0)
        #expect(MinimalSectionUnderlinePolicy.normalizedProgress(offset: .infinity, width: 390) == 0)

        let from = MinimalSectionUnderlinePolicy.Span(centerX: 37, width: 20)
        let to = MinimalSectionUnderlinePolicy.Span(centerX: 117, width: 52)

        #expect(MinimalSectionUnderlinePolicy.interpolated(from: from, to: nil, progress: 0.5) == from)
        #expect(MinimalSectionUnderlinePolicy.interpolated(from: from, to: to, progress: 0) == from)
        #expect(MinimalSectionUnderlinePolicy.interpolated(from: from, to: to, progress: 0.25)
            == .init(centerX: 57, width: 28))
        #expect(MinimalSectionUnderlinePolicy.interpolated(from: from, to: to, progress: 0.5)
            == .init(centerX: 77, width: 36))
        #expect(MinimalSectionUnderlinePolicy.interpolated(from: from, to: to, progress: 1) == to)
        #expect(MinimalSectionUnderlinePolicy.interpolated(from: from, to: to, progress: 1.4) == to)
    }
}
