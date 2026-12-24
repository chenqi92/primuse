import Foundation
import Testing
@testable import PrimuseKit

@Suite("Apple TV playlist cards: style and colours")
struct TVPlaylistCardStyleTests {
    @Test("A fresh install shows record sleeves")
    func defaultsToSleeves() {
        #expect(TVPlaylistCardStyle.default == .sleeve)
        #expect(TVPlaylistCardStyle.resolved("") == .sleeve)
    }

    @Test("Stored choices survive a round trip; unknown values fall back to the default")
    func resolvesStoredValues() {
        for style in TVPlaylistCardStyle.allCases {
            #expect(TVPlaylistCardStyle.resolved(style.rawValue) == style)
        }
        // 存下来的值是给以后的版本读的：改了名字，用户选过的样式就丢了。
        #expect(TVPlaylistCardStyle.allCases.map(\.rawValue) == ["sleeve", "disc", "mosaic"])
        #expect(TVPlaylistCardStyle.resolved("cassette") == .sleeve)
        #expect(TVPlaylistCardStyle.storageKey == "tvPlaylistCardStyle")
    }

    @Test("A playlist keeps its colour across launches, updates and devices")
    func toneIsStableForAnID() {
        // 按 FNV-1a 另外算好的，不能改成调用被测的代码。
        let expected: [String: UInt32] = [
            "3F2504E0-4F89-41D3-9A0C-0305E82C3301": 0xE3DCCE,
            "playlist-1": 0xE2D0CD,
            "playlist-2": 0xD7D8D5,
            "server:quiet-harbour:42": 0xE2D0CD,
            "通勤路上": 0xCDD5C8,
            "": 0xE8D8C5,
        ]
        for (id, paper) in expected {
            #expect(TVPlaylistCardTone.tone(forPlaylistID: id).paper == paper, "\(id)")
        }
    }

    @Test("Every tone gets used, and none of them much more than the others")
    func tonesAreSpreadEvenly() {
        var counts: [TVPlaylistCardTone: Int] = [:]
        for index in 0..<2_000 {
            counts[TVPlaylistCardTone.tone(forPlaylistID: "playlist-\(index)"), default: 0] += 1
        }
        #expect(counts.count == TVPlaylistCardTone.palette.count)
        #expect((counts.values.min() ?? 0) > 150)
        #expect((counts.values.max() ?? 0) < 250)
    }

    @Test("Tones are light, slightly grey, and easy to read dark text on")
    func tonesSuitDarkText() {
        let fixed = [TVPlaylistCardTone.liked, .disliked] + [5, 4, 3].map(TVPlaylistCardTone.stars)
        let all = TVPlaylistCardTone.palette + fixed
        #expect(Set(all).count == all.count, "Liked, disliked and the star lists have colours of their own")
        #expect(TVPlaylistCardTone.stars(0) == TVPlaylistCardTone.stars(3))
        let ink = luminance(TVPlaylistCardTone.ink)
        for tone in all {
            let paper = luminance(tone.paper)
            #expect((paper + 0.05) / (ink + 0.05) > 7, "\(String(tone.paper, radix: 16))")
            #expect(paper < 0.75, "\(String(tone.paper, radix: 16)) would glare on the black page")
            #expect(luminance(tone.label) < paper, "The record's label is the darker relative of the sleeve")
        }
        for tone in TVPlaylistCardTone.palette {
            #expect(saturation(tone.paper) < 0.2, "\(String(tone.paper, radix: 16))")
        }
    }

    @Test("Section titles on the Apple TV playlist page have four characters in Chinese")
    func kitSectionTitlesInChinese() throws {
        let expected = [
            "zh-Hans": ["ext.tv.playlists.collection": "个性私藏", "ext.tv.playlists.rated": "星级精选"],
            "zh-Hant": ["ext.tv.playlists.collection": "個性私藏", "ext.tv.playlists.rated": "星級精選"],
        ]
        for (language, titles) in expected {
            let path = try #require(Bundle.primuseKit.path(forResource: language, ofType: "lproj"))
            let bundle = try #require(Bundle(path: path))
            for (key, title) in titles {
                #expect(bundle.localizedString(forKey: key, value: nil, table: nil) == title, "\(language) \(key)")
            }
        }
    }

    private func components(_ rgb: UInt32) -> [Double] {
        [16, 8, 0].map { Double((rgb >> UInt32($0)) & 0xFF) / 255 }
    }

    private func luminance(_ rgb: UInt32) -> Double {
        let linear = components(rgb).map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    }

    private func saturation(_ rgb: UInt32) -> Double {
        let values = components(rgb)
        let brightest = values.max() ?? 0
        return brightest > 0 ? (brightest - (values.min() ?? 0)) / brightest : 0
    }
}
