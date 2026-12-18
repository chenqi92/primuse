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

        let playback = Layout.default.movingMenuItems(
            in: .playback, displayed: NowPlayingMenuGroup.playback.defaultItems, fromOffsets: [0], toOffset: 3
        )
        #expect(playback == .default, "The playback group keeps its fixed order")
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
}
