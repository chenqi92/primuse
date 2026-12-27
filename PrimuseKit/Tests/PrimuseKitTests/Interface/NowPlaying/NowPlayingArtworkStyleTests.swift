import Testing
@testable import PrimuseKit

@Suite("Now playing artwork style")
struct NowPlayingArtworkStyleTests {
    /// 老版本里的枚举只有这两档,读值的写法是 `NowPlayingArtworkStyle(rawValue:) ?? .card`。
    private enum LegacyStyle: String {
        case card
        case fullBleed
    }

    @Test("Stored values written by older versions keep their meaning")
    func olderValuesDecodeUnchanged() {
        #expect(NowPlayingArtworkStyle.card.rawValue == "card")
        #expect(NowPlayingArtworkStyle.fullBleed.rawValue == "fullBleed")
        #expect(NowPlayingArtworkStyle(storedValue: "card") == .card)
        #expect(NowPlayingArtworkStyle(storedValue: "turntable") == .turntable)
        #expect(NowPlayingArtworkStyle(storedValue: "fullBleed") == .fullBleed)
        #expect(NowPlayingArtworkStyle(storedValue: "fullScreen") == .fullScreen)
    }

    @Test("Missing or unknown values fall back to the card, like before")
    func unknownValuesFallBackToCard() {
        for stored in ["", "FullScreen", "full_screen", "immersive", "1"] {
            #expect(NowPlayingArtworkStyle(storedValue: stored) == .card)
        }
    }

    @Test("An older version reading the new value falls back to the card instead of failing")
    func olderVersionsReadTheNewValueAsCard() {
        let synced = NowPlayingArtworkStyle.fullScreen.rawValue
        #expect(LegacyStyle(rawValue: synced) == nil)
        #expect((LegacyStyle(rawValue: synced) ?? .card) == .card)
        // 老版本写出的两档,新版本照样认得。
        for legacy in [LegacyStyle.card, .fullBleed] {
            #expect(NowPlayingArtworkStyle(rawValue: legacy.rawValue) != nil)
        }
    }

    @Test("Turntable and full screen are offered for music only; podcast and radio fall back by bleed behavior")
    func musicOnlyStylesFallBackCleanly() {
        #expect(NowPlayingArtworkStyle.offered(on: .music) == [.card, .turntable, .fullBleed, .fullScreen])
        #expect(NowPlayingArtworkStyle.offered(on: .podcast) == [.card, .fullBleed])
        #expect(NowPlayingArtworkStyle.offered(on: .radio) == [.card, .fullBleed])
        #expect(NowPlayingArtworkStyle(storedValue: "turntable", on: .music) == .turntable)
        #expect(NowPlayingArtworkStyle(storedValue: "turntable", on: .podcast) == .card)
        #expect(NowPlayingArtworkStyle(storedValue: "turntable", on: .radio) == .card)
        #expect(NowPlayingArtworkStyle(storedValue: "fullScreen", on: .music) == .fullScreen)
        #expect(NowPlayingArtworkStyle(storedValue: "fullScreen", on: .podcast) == .fullBleed)
        #expect(NowPlayingArtworkStyle(storedValue: "fullScreen", on: .radio) == .fullBleed)
        #expect(NowPlayingArtworkStyle(storedValue: "card", on: .radio) == .card)
        #expect(NowPlayingArtworkStyle(storedValue: "bogus", on: .podcast) == .card)
    }

    @Test("Card and turntable stay inset while edge to edge and full screen bleed; every style has a unique title")
    func bleedingAndTitles() {
        #expect(!NowPlayingArtworkStyle.card.bleeds)
        #expect(!NowPlayingArtworkStyle.turntable.bleeds)
        #expect(NowPlayingArtworkStyle.fullBleed.bleeds)
        #expect(NowPlayingArtworkStyle.fullScreen.bleeds)
        #expect(Set(NowPlayingArtworkStyle.allCases.map(\.titleKey)).count == NowPlayingArtworkStyle.allCases.count)
        #expect(NowPlayingArtworkStyle.turntable.titleKey == "player_artwork_style_turntable")
        #expect(NowPlayingArtworkStyle.fullScreen.titleKey == "player_artwork_style_full_screen")
    }

    @Test("Full screen fills the screen only for music on an iPhone in the standard portrait column")
    func fullScreenScope() {
        typealias Policy = NowPlayingFullScreenArtworkPolicy
        let phonePortrait = Policy.Context(isPhone: true, isPortrait: true, isStandardColumn: true, isMusic: true)
        #expect(Policy.fillsScreen(style: .fullScreen, context: phonePortrait))
        #expect(!Policy.fillsScreen(style: .fullBleed, context: phonePortrait))
        #expect(!Policy.fillsScreen(style: .card, context: phonePortrait))
        #expect(!Policy.fillsScreen(style: .turntable, context: phonePortrait))
        var context = phonePortrait
        context.isPhone = false
        #expect(!Policy.fillsScreen(style: .fullScreen, context: context))
        context = phonePortrait
        context.isPortrait = false
        #expect(!Policy.fillsScreen(style: .fullScreen, context: context))
        context = phonePortrait
        context.isStandardColumn = false
        #expect(!Policy.fillsScreen(style: .fullScreen, context: context))
        context = phonePortrait
        context.isMusic = false
        #expect(!Policy.fillsScreen(style: .fullScreen, context: context))
    }
}
