import Foundation
import Testing
@testable import PrimuseKit

struct LyricPosterGraphemeTests {
    private typealias Layout = LyricPosterLayoutPolicy

    @Test func modifiersAndCombiningMarksDoNotConsumeExtraColumns() {
        let composed = "\u{00e9}"
        let decomposed = "e\u{0301}"
        #expect(Layout.estimatedEmWidth(of: composed) == Layout.estimatedEmWidth(of: decomposed))
        for symbol in ["\u{1F468}\u{200D}\u{1F4BB}", "\u{1F44B}\u{1F3FE}", "\u{1F1E8}\u{1F1E6}", "1\u{FE0F}\u{20E3}"] {
            let em = Layout.estimatedEmWidth(of: symbol)
            #expect(em >= 1 && em <= 1.1)
            #expect(Layout.wrappedRowCount(of: symbol + symbol, fontSize: 20, textWidth: 45) == 1)
        }
        #expect(Layout.estimatedEmWidth(of: "A\u{200B}B") == Layout.estimatedEmWidth(of: "AB"))
    }

    @Test func veryNarrowLayoutsDoNotTrapConvertingRowCounts() {
        #expect(Layout.wrappedRowCount(of: "Fog\nCloud", fontSize: 1, textWidth: .leastNonzeroMagnitude) == .max)
    }

    @Test func hardBreaksReserveSpaceForMainAndCompanionLines() {
        #expect(Layout.wrappedRowCount(of: "雾岸微灯\r\n\n", fontSize: 20, textWidth: 45) == 4)
        func height(_ text: String, _ translation: String) -> Double {
            let line = LyricPosterLine(id: "one", text: text, translation: translation, romanization: nil,
                                       timestamp: 0, isSynchronized: true)
            let content = LyricPosterContent(songTitle: "Cloud Room", artistName: "Silver Bay", lines: [line])
            return Layout.estimatedHeight(of: content, lyricFontSize: 20, textWidth: 400, includesTranslation: true)
        }
        let single = height("雾岸微灯", "Cloud room")
        #expect(height("雾岸\n微灯", "Cloud room") > single)
        #expect(height("雾岸微灯", "Cloud\nroom") > single)
    }
}
