import Foundation
import Testing
@testable import PrimuseKit

@Suite("Playlist names on record sleeves and discs")
struct PlaylistNameFitTests {
    /// 和电视上封套一样大的一块地方。
    private let sleeve = PlaylistNameFit.Box(width: 180, height: 160, maximumLines: 3, maximumFontSize: 46, minimumFontSize: 22)

    /// 假想的一种字：汉字一个字宽，别的六成宽，空格三成宽。
    private func width(_ text: String) -> Double {
        var total = 0.0
        for scalar in text.unicodeScalars {
            if scalar == " " { total += 0.3 } else { total += scalar.value >= 0x2E80 ? 1 : 0.6 }
        }
        return total
    }

    private func fit(_ name: String, in box: PlaylistNameFit.Box? = nil) -> PlaylistNameFit {
        let box = box ?? sleeve
        let segments = PlaylistNameFit.segments(of: name, widest: box.width / box.minimumFontSize, measure: width)
        return PlaylistNameFit.fitting(segments, in: box)
    }

    /// 一段一个字。
    private func characters(_ text: String) -> [PlaylistNameFit.Segment] {
        text.map { PlaylistNameFit.Segment(text: String($0), width: width(String($0))) }
    }

    @Test("Short names stay on one line at the largest size")
    func shortNames() {
        for name in ["齐秦", "我喜欢", "Jazz"] {
            #expect(fit(name) == PlaylistNameFit(lines: [name], fontSize: 46), "\(name)")
        }
        // 四个字差一点点放不下最大的字：缩一点仍排一行，不拆成两行。
        #expect(fit("萍水相逢") == PlaylistNameFit(lines: ["萍水相逢"], fontSize: 45))
    }

    @Test("Longer Chinese names break into even lines, the longer one first")
    func evenLines() {
        #expect(PlaylistNameFit.fitting(characters("一二三四五"), in: sleeve).lines == ["一二三", "四五"])
        #expect(PlaylistNameFit.fitting(characters("一二三四五六七八"), in: sleeve).lines == ["一二三四", "五六七八"])
        let ten = PlaylistNameFit.fitting(characters("一二三四五六七八九十"), in: sleeve)
        #expect(ten.lines == ["一二三四", "五六七", "八九十"])
        for count in 1...22 {
            let name = String("甲乙丙丁戊己庚辛壬癸子丑寅卯辰巳午未申酉戌亥".prefix(count))
            let lines = PlaylistNameFit.fitting(characters(name), in: sleeve).lines
            #expect(lines.joined() == name)
            #expect(count == 1 || (lines.last?.count ?? 0) > 1, "\(count): a single character is left over")
        }
    }

    @Test("Chinese words are not cut in half")
    func chineseWords() {
        let lines = fit("深夜电台节目").lines
        #expect(lines.joined() == "深夜电台节目")
        #expect(lines.count == 2)
        #expect(!lines.contains { $0.hasSuffix("电") || $0.hasSuffix("节") }, "\(lines)")
    }

    @Test("Words in Latin script are never split while they fit on a line of their own")
    func latinWords() {
        #expect(fit("Late Night Drive").lines == ["Late", "Night", "Drive"])
        #expect(fit("Road Trip").lines == ["Road", "Trip"])
        for name in ["Late Night Drive", "Songs from the Big Chair", "Sunday Morning Coffee & Vinyl", "2024 年度精选", "Ab 4 Sternen"] {
            let result = fit(name)
            #expect(result.lines.joined(separator: " ") == name, "\(name) → \(result.lines)")
            #expect(result.lines.allSatisfy { width($0) * result.fontSize <= sleeve.width + 0.01 }, "\(name)")
        }
    }

    @Test("Punctuation does not start a line")
    func punctuation() {
        let lines = fit("周末早餐，慢慢来").lines
        #expect(lines.joined() == "周末早餐，慢慢来")
        #expect(!lines.contains { $0.hasPrefix("，") }, "\(lines)")
    }

    @Test("The text never grows out of its place, however long the name is")
    func longNames() {
        let names = [
            String(repeating: "很长的歌单名字", count: 12),
            String(repeating: "A very long playlist name ", count: 12),
            "Donaudampfschifffahrtsgesellschaftskapitänslieblingslieder",
            "👨‍👩‍👧‍👦👨‍👩‍👧‍👦👨‍👩‍👧‍👦 全家一起听的歌，路上慢慢放",
        ]
        let disc = PlaylistNameFit.Box(width: 180, height: 61, maximumLines: 2, maximumFontSize: 45, minimumFontSize: 20)
        for name in names {
            for box in [sleeve, disc] {
                let result = fit(name, in: box)
                #expect(result.fontSize >= box.minimumFontSize)
                #expect(result.lines.count <= box.maximumLines)
                #expect(Double(result.lines.count) * result.fontSize * PlaylistNameFit.lineHeight <= box.height + 0.01, "\(name)")
                // 只有最后一行可以放不下，由界面截断。
                #expect(result.lines.dropLast().allSatisfy { width($0) * result.fontSize <= box.width + 0.01 }, "\(name)")
            }
        }
    }

    @Test("A blank name leaves the sleeve empty; line breaks in a name become spaces")
    func unusualNames() {
        #expect(fit("").lines.isEmpty)
        #expect(fit(" \n ").lines.isEmpty)
        #expect(fit("Road\nTrip").lines == ["Road", "Trip"])
        #expect(fit("  齐秦  ").lines == ["齐秦"])
    }
}
