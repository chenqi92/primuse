import Foundation
import Testing
@testable import PrimuseKit

@Suite struct NowPlayingMenuOrderTests {
    typealias Layout = NowPlayingControlLayout

    @Test func defaultOrderIsNotStored() {
        let layout = Layout.default
        #expect(layout.menuOrder == .default)
        #expect(layout.menuOrder.groups == NowPlayingMenuGroup.allCases)
        #expect(layout.menuOrder.items(in: .go) == NowPlayingMenuGroup.go.defaultItems)
        #expect(!layout.hasCustomMenuOrder)
        #expect(layout.encoded() == "")
    }

    @Test func movedGroupsSurviveEncodingAndReset() {
        let moved = Layout.default.movingMenuGroups(fromOffsets: [2], toOffset: 0)
        #expect(moved.menuOrder.groups == [.go, .modes, .song, .playback])
        #expect(moved.hasCustomMenuOrder)
        #expect(!moved.isDefault)

        let restored = Layout.decode(moved.encoded())
        #expect(restored == moved)
        #expect(restored.menuOrder.groups == [.go, .modes, .song, .playback])

        let back = moved.movingMenuGroups(fromOffsets: [0], toOffset: 3)
        #expect(back.menuOrder.groups == NowPlayingMenuGroup.allCases)
        #expect(back.encoded() == "")
        #expect(moved.resettingMenuOrder().encoded() == "")
    }

    @Test func movingShownItemsKeepsUnlistedItemsInPlace() {
        // 设置页里这一组只列出了一部分(有的项只在某些设备上出现):没列的那一项留在原来的位置。
        let shown: [NowPlayingMenuItem] = [.showInLibrary, .songInfo, .goToAlbum, .goToArtist]
        let moved = Layout.default.movingMenuItems(in: .go, displayed: shown, fromOffsets: [3], toOffset: 0)
        #expect(moved.menuOrder.items(in: .go) == [.goToArtist, .showInLibrary, .songInfo, .goToAlbum, .openInAppleMusic])
        #expect(moved.menuOrder.items(in: .song) == NowPlayingMenuGroup.song.defaultItems)
        #expect(Layout.decode(moved.encoded()).menuOrder == moved.menuOrder)
    }

    @Test func playbackOrderIncludesShortcutsAndPreservesVisibilityOnReset() throws {
        let layout = Layout.default.settingMenuItem(.equalizer, visible: false)
        let initial = layout.menuOrder
        let items = initial.items(in: .playback)
        let effects = try #require(items.firstIndex(of: .audioEffects))
        #expect(items.prefix(effects).last == .equalizer)
        #expect(initial.keepsPlaybackShortcutsAtTop)
        #expect(!initial.playbackSections.joined().contains(.miniPlayerLyrics))
        #expect(!initial.playbackSections.joined().contains(.miniPlayerArtistInGaps))
        #expect(initial.playbackSections.joined().contains(.audioEffects))
        #expect(initial.playbackSections.last == [.carousel])

        // 不支持音乐触感的设备也能把音效拖到所有歌词选项前面。
        let shown = items.filter { $0 != .musicHaptics && $0 != .orientation }
        let source = try #require(shown.firstIndex(of: .audioEffects))
        let moved = layout.movingMenuItems(in: .playback, displayed: shown, fromOffsets: [source], toOffset: 0)
        let restored = Layout.decode(moved.encoded())
        let order = restored.menuOrder
        let rows = Array(order.playbackSections.joined())
        #expect(!order.keepsPlaybackShortcutsAtTop)
        #expect(rows == order.items(in: .playback))
        #expect(rows.filter(shown.contains) == [.audioEffects] + shown.filter { $0 != .audioEffects })
        #expect(rows.firstIndex(of: .orientation) == items.firstIndex(of: .orientation))
        #expect(rows.firstIndex(of: .musicHaptics) == items.firstIndex(of: .musicHaptics))
        #expect(!restored.showsMenuItem(.equalizer))
        #expect(restored.showsMenuItem(.audioEffects))
        #expect(restored.resettingMenuOrder() == layout)
    }

    @Test func movingPlaybackGroupIncludesAllItsShortcutsOnce() {
        let moved = Layout.default.movingMenuGroups(fromOffsets: [3], toOffset: 0)
        let order = Layout.decode(moved.encoded()).menuOrder
        #expect(order.groups.first == .playback)
        #expect(!order.keepsPlaybackShortcutsAtTop)
        let rows = Array(order.playbackSections.joined())
        #expect(rows == NowPlayingMenuGroup.playback.defaultItems)
        #expect(rows.contains(.floatingLyrics))
        #expect(rows.contains(.lockControls))
        #expect(Set(rows).count == rows.count)
    }

    @Test func addingEffectsToAnOlderOrderKeepsTheOtherItemsInOrder() throws {
        var previous = NowPlayingMenuGroup.playback.defaultItems.filter { $0 != .audioEffects }
        previous.swapAt(0, try #require(previous.firstIndex(of: .equalizer)))
        let data = try JSONEncoder().encode(["menuItemOrder": ["playback": previous.map(\.rawValue)]])
        let order = Layout.decode(String(decoding: data, as: UTF8.self)).menuOrder
        let rows = order.items(in: .playback)
        #expect(Array(rows.prefix(2)) == [.equalizer, .audioEffects])
        #expect(rows.filter { $0 != .audioEffects } == previous)
    }

    @Test func mixWithOthersUpgradesCustomPlaybackOrderAndMovesIndependently() throws {
        let previous = NowPlayingMenuGroup.playback.defaultItems.filter { $0 != .mixWithOthers }
        let custom = [.audioEffects] + previous.filter { $0 != .audioEffects }
        let data = try JSONEncoder().encode(["menuItemOrder": ["playback": custom.map(\.rawValue)]])
        let layout = Layout.decode(String(decoding: data, as: UTF8.self)).settingMenuItem(.audioEffects, visible: false)
        let rows = Array(layout.menuOrder.playbackSections.joined())
        #expect(Array(rows.prefix(2)) == [.audioEffects, .mixWithOthers])
        #expect(rows.filter { $0 != .mixWithOthers } == custom)
        #expect(layout.showsMenuItem(.mixWithOthers))

        let source = try #require(rows.firstIndex(of: .mixWithOthers))
        let moved = layout.movingMenuItems(in: .playback, displayed: rows, fromOffsets: [source], toOffset: 0)
        let restored = Layout.decode(moved.encoded())
        #expect(restored.menuOrder.items(in: .playback) == [.mixWithOthers] + custom)
        #expect(!restored.showsMenuItem(.audioEffects))
        let hidden = restored.settingMenuItem(.mixWithOthers, visible: false).resettingMenuOrder()
        let reset = Layout.decode(hidden.encoded())
        #expect(!reset.showsMenuItem(.mixWithOthers))
        #expect(reset.menuOrder.keepsPlaybackShortcutsAtTop)
        #expect(reset.menuOrder.playbackSections.joined().filter { $0 == .mixWithOthers }.count == 1)
    }

    @Test func otherEditsKeepTheMenuOrder() {
        let ordered = Layout.default
            .movingMenuGroups(fromOffsets: [1], toOffset: 0)
            .movingMenuItems(in: .modes, displayed: NowPlayingMenuGroup.modes.defaultItems, fromOffsets: [4], toOffset: 0)
        let order = ordered.menuOrder
        #expect(order.items(in: .modes).first == .singAlong)

        #expect(ordered.settingMenuItem(.scrape, visible: false).menuOrder == order)
        #expect(ordered.settingStatusItem(.source, visible: false).menuOrder == order)
        #expect(ordered.movingStatusItems(fromOffsets: [0], toOffset: 2).menuOrder == order)
        #expect(ordered.placing(.sleepTimer, at: .bar(0)).menuOrder == order)
        #expect(ordered.resettingActions().menuOrder == order)
        #expect(ordered.showingAllMenuItems().menuOrder == order)
        #expect(Layout.default.replacingActions(with: ordered).menuOrder == .default)
        #expect(ordered.actionsOnly.menuOrder == .default)
    }

    @Test func unknownNamesArePreservedAndNewItemsFallNearTheirDefaultPlace() throws {
        let raw = #"{"menuGroupOrder":["future","go","song"],"menuItemOrder":{"go":["laterItem","goToArtist","showInLibrary"]}}"#
        let layout = Layout.decode(raw)
        #expect(layout.menuOrder.groups == [.modes, .go, .playback, .song])
        // 没存的项插在它默认的前一项后面：打开 Apple Music 默认排在去艺人后面。
        #expect(layout.menuOrder.items(in: .go) == [.goToArtist, .openInAppleMusic, .showInLibrary, .songInfo, .goToAlbum])

        let moved = layout.movingMenuGroups(fromOffsets: [3], toOffset: 0)
        #expect(moved.menuOrder.groups == [.song, .modes, .go, .playback])
        let stored = try #require(moved.encoded().data(using: .utf8))
        let json = try #require(try JSONSerialization.jsonObject(with: stored) as? [String: Any])
        #expect(json["menuGroupOrder"] as? [String] == ["song", "modes", "go", "playback", "future"])
        let items = try #require(json["menuItemOrder"] as? [String: [String]])
        #expect(items["go"] == ["laterItem", "goToArtist", "showInLibrary"])
    }

    @Test func miniPlayerArtistInGapsAndCarouselUpgradeOlderOrderAndMoveIndependently() throws {
        let previous = NowPlayingMenuGroup.playback.defaultItems.filter {
            $0 != .miniPlayerArtistInGaps && $0 != .carousel
        }
        let custom = [.pitch, .miniPlayerLyrics] + previous.filter { $0 != .pitch && $0 != .miniPlayerLyrics }
        let data = try JSONEncoder().encode(["menuItemOrder": ["playback": custom.map(\.rawValue)]])
        let layout = Layout.decode(String(decoding: data, as: UTF8.self))
        let rows = Array(layout.menuOrder.playbackSections.joined())
        #expect(!layout.menuOrder.keepsPlaybackShortcutsAtTop)
        #expect(Array(rows.prefix(4)) == [.pitch, .carousel, .miniPlayerLyrics, .miniPlayerArtistInGaps])
        #expect(rows.filter { $0 != .miniPlayerArtistInGaps && $0 != .carousel } == custom)
        #expect(layout.showsMenuItem(.miniPlayerArtistInGaps))
        #expect(layout.showsMenuItem(.carousel))

        let carouselIndex = try #require(rows.firstIndex(of: .carousel))
        let moved = layout.movingMenuItems(in: .playback, displayed: rows, fromOffsets: [carouselIndex], toOffset: 0)
        let hidden = moved
            .settingMenuItem(.miniPlayerArtistInGaps, visible: false)
            .settingMenuItem(.carousel, visible: false)
        let restored = Layout.decode(hidden.encoded())
        #expect(restored.menuOrder.items(in: .playback).first == .carousel)
        #expect(!restored.showsMenuItem(.miniPlayerArtistInGaps))
        #expect(!restored.showsMenuItem(.carousel))
        #expect(restored.showsMenuItem(.miniPlayerLyrics))

        let reset = restored.resettingMenuOrder()
        #expect(reset.menuOrder.keepsPlaybackShortcutsAtTop)
        #expect(reset.menuOrder.playbackSections.last == [.carousel])
        #expect(!reset.showsMenuItem(.miniPlayerArtistInGaps))
        #expect(!reset.showsMenuItem(.carousel))
    }
}
