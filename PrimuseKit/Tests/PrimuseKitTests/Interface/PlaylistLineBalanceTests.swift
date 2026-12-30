import Testing
@testable import PrimuseKit

struct PlaylistLineBalanceTests {
    private let box = PlaylistNameFit.Box(width: 240, height: 1_200, maximumLines: 3, maximumFontSize: 240, minimumFontSize: 1)

    @Test func equalWidthsKeepTheLongerLineFirstAndDiscardOnlyBreakSpaces() {
        let segments = "ABCDEFG".map { PlaylistNameFit.Segment(text: String($0), trailingSpace: " ",
                                                               width: 1, trailingSpaceWidth: 0.25) }
        let fit = PlaylistNameFit.fitting(segments, in: box)
        #expect(fit.lines == ["A B C", "D E", "F G"])
        #expect(abs(fit.fontSize - 240 / 3.5) < 0.0001)
    }

    @Test func manyNarrowSegmentsStayBalancedAndInOrder() {
        let pieces = (0..<600).map { PlaylistNameFit.Segment(text: String($0 % 10), width: 0.05) }
        let fit = PlaylistNameFit.fitting(pieces, in: box)
        #expect(fit.lines.map(\.count) == [200, 200, 200])
        #expect(fit.lines.joined() == pieces.map(\.text).joined())
        #expect(abs(fit.fontSize - 24) < 0.0001)
    }
}
