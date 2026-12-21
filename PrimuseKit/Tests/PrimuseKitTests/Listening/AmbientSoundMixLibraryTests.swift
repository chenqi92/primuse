import Foundation
import Testing
@testable import PrimuseKit

@Suite("Ambient sounds: saved mixes")
struct AmbientSoundMixLibraryTests {
    private static func track(_ songID: String, _ volume: Float) -> AmbientSoundMix.Track {
        AmbientSoundMix.Track(songID: songID, volume: volume)
    }

    @Test("存下、改名、更新、删除都留在 JSON 里,读回来一模一样")
    func editsRoundTripThroughJSON() throws {
        var library = AmbientSoundMixLibrary()
        let night = library.add(named: "  Rainy \n Night ", tracks: [Self.track("rain", 0.3), Self.track("fan", 0.7)], id: "night")
        #expect(night?.name == "Rainy Night")
        #expect(night?.tracks == [Self.track("rain", 0.3), Self.track("fan", 0.7)])
        library.add(named: "Harbor Morning", tracks: [Self.track("waves", 0.5)], id: "harbor")

        let renamed = library.rename(id: "harbor", to: "Quiet Harbor")
        let blankRename = library.rename(id: "harbor", to: "   ")
        let updated = library.update(id: "night", tracks: [Self.track("fan", 0.2), Self.track("birds", 1)])
        #expect(renamed)
        #expect(!blankRename)
        #expect(updated)
        #expect(library.mix(id: "harbor")?.name == "Quiet Harbor")
        #expect(library.mix(id: "night")?.name == "Rainy Night")
        #expect(library.mix(id: "night")?.tracks == [Self.track("fan", 0.2), Self.track("birds", 1)])

        let data = try #require(library.encoded())
        let isObject = try JSONSerialization.jsonObject(with: data) is [String: Any]
        #expect(isObject, "The offline settings backup only takes JSON objects for this key")
        let decoded = AmbientSoundMixLibrary.decode(data)
        #expect(decoded == library)
        #expect(decoded.mixes.map(\.id) == ["night", "harbor"])

        library.remove(id: "night")
        #expect(library.mixes.map(\.id) == ["harbor"])
        #expect(AmbientSoundMixLibrary.decode(library.encoded()) == library)
    }

    @Test("一段都没有、名字是空的、份数到上限时存不下;更新成空的也不行")
    func refusesEmptyOrOverLimitMixes() {
        var library = AmbientSoundMixLibrary()
        #expect(library.add(named: "", tracks: [Self.track("rain", 0.5)]) == nil)
        #expect(library.add(named: "Empty", tracks: []) == nil)
        #expect(library.add(named: "Blank ids", tracks: [Self.track("", 0.5)]) == nil)
        #expect(library.mixes.isEmpty)

        for index in 0..<AmbientSoundMixLibrary.maximumMixes {
            library.add(named: "Mix \(index)", tracks: [Self.track("rain", 0.5)], id: "mix-\(index)")
        }
        #expect(library.mixes.count == AmbientSoundMixLibrary.maximumMixes)
        #expect(!library.canAddMore)
        #expect(library.add(named: "One more", tracks: [Self.track("rain", 0.5)]) == nil)

        let emptied = library.update(id: "mix-0", tracks: [])
        let missing = library.update(id: "nope", tracks: [Self.track("rain", 0.5)])
        #expect(!emptied)
        #expect(!missing)
        #expect(library.mix(id: "mix-0")?.tracks == [Self.track("rain", 0.5)])
    }

    @Test("读进来的段:去掉空 id 和重复的,音量收进 0…1,读不出的按默认音量,最多五段")
    func tracksAreSanitized() {
        let cleaned = AmbientSoundMixLibrary.sanitized([
            Self.track("rain", 1.7),
            Self.track("", 0.4),
            Self.track("fan", -0.2),
            Self.track("rain", 0.1),
            Self.track("waves", .nan),
            Self.track("birds", 0.5),
            Self.track("stream", 0.5),
            Self.track("fire", 0.5),
        ])
        #expect(cleaned.map(\.songID) == ["rain", "fan", "waves", "birds", "stream"])
        #expect(cleaned.map(\.volume) == [1, 0, AmbientSoundMixLibrary.defaultTrackVolume, 0.5, 0.5])
        #expect(cleaned.count == AmbientSoundMixLibrary.maximumTracksPerMix)
    }

    @Test("坏掉的 JSON 读成空的;坏掉的条目去掉,其余照用")
    func brokenStorageIsDropped() throws {
        #expect(AmbientSoundMixLibrary.decode(nil).mixes.isEmpty)
        #expect(AmbientSoundMixLibrary.decode(Data("[1, 2]".utf8)).mixes.isEmpty)
        #expect(AmbientSoundMixLibrary.decode(Data("{\"mixes\": 3}".utf8)).mixes.isEmpty)

        let stored = AmbientSoundMixLibrary(mixes: [
            AmbientSoundMix(id: "ok", name: "  Forest  Walk ", tracks: [Self.track("birds", 0.4)]),
            AmbientSoundMix(id: "ok", name: "Same id", tracks: [Self.track("rain", 0.4)]),
            AmbientSoundMix(id: "", name: "No id", tracks: [Self.track("rain", 0.4)]),
            AmbientSoundMix(id: "nameless", name: " ", tracks: [Self.track("rain", 0.4)]),
            AmbientSoundMix(id: "silent", name: "Nothing", tracks: []),
        ])
        #expect(stored.mixes.map(\.id) == ["ok"])
        #expect(stored.mixes.first?.name == "Forest Walk")
        let raw = try JSONEncoder().encode([
            "mixes": [
                AmbientSoundMix(id: "a", name: "Kept", tracks: [Self.track("rain", 0.5)]),
                AmbientSoundMix(id: "b", name: "", tracks: [Self.track("rain", 0.5)]),
            ],
        ])
        #expect(AmbientSoundMixLibrary.decode(raw).mixes.map(\.id) == ["a"])
    }

    @Test("名字压掉多余空白、截到上限;默认名跳过已经用了的编号")
    func namesAndSuggestions() {
        #expect(AmbientSoundMixLibrary.normalizedName("  Deep \n  Sleep  ") == "Deep Sleep")
        #expect(AmbientSoundMixLibrary.normalizedName(" \n ") == nil)
        let long = String(repeating: "雨", count: 60)
        #expect(AmbientSoundMixLibrary.normalizedName(long)?.count == AmbientSoundMixLibrary.maximumNameLength)

        var library = AmbientSoundMixLibrary()
        #expect(library.suggestedName(format: "Mix %d") == "Mix 1")
        library.add(named: "Mix 2", tracks: [Self.track("rain", 0.5)], id: "a")
        #expect(library.suggestedName(format: "Mix %d") == "Mix 3")
        library.add(named: "mix 3", tracks: [Self.track("rain", 0.5)], id: "b")
        #expect(library.suggestedName(format: "Mix %d") == "Mix 4")
    }

    @Test("「更新」只在段或音量变了时才有东西可存")
    func sameTracksComparison() {
        let mix = AmbientSoundMix(id: "m", name: "Rainy Night", tracks: [Self.track("rain", 0.3), Self.track("fan", 0.7)])
        let unchanged = mix.hasSameTracks(as: [Self.track("rain", 0.3), Self.track("fan", 0.7)])
        let louder = mix.hasSameTracks(as: [Self.track("rain", 0.4), Self.track("fan", 0.7)])
        let reordered = mix.hasSameTracks(as: [Self.track("fan", 0.7), Self.track("rain", 0.3)])
        let fewer = mix.hasSameTracks(as: [Self.track("rain", 0.3)])
        #expect(unchanged)
        #expect(!louder)
        #expect(!reordered)
        #expect(!fewer)
    }
}
