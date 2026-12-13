import Foundation
import Testing
@testable import PrimuseKit

@Suite struct NowPlayingToolColumnTitleControlsTests {
    typealias Controls = NowPlayingToolColumnTitleControls
    typealias Layout = NowPlayingControlLayout

    @Test func bothSlotsStartEmptySoTheColumnLooksTheSame() {
        #expect(Controls.decode("") == .default)
        #expect(Controls.decode("not json") == .default)
        #expect(Controls.default.isDefault)
        #expect(Controls.default.encoded() == "")
        for slot in NowPlayingToolColumnTitleSlot.allCases {
            #expect(Controls.default.choice(in: slot) == .empty)
        }
        #expect(Controls.default.actions(in: .default).isEmpty)
        // 没设置时竖栏那一列和原来一模一样。
        let groups = Layout.default.toolColumnGroups(excluding: [])
        #expect(groups.middle == [.lyrics, .queue])
        #expect(groups.header == .like)
        #expect(groups.airPlay)
    }

    @Test func pickedButtonsShowInOrderAndSurviveARoundTrip() {
        let controls = Controls.default
            .placing(.action(.like), in: .primary)
            .placing(.action(.comments), in: .secondary)
        #expect(controls.orderedActions(in: .default) == [.like, .comments])
        #expect(!controls.isDefault)
        #expect(Controls.decode(controls.encoded()) == controls)
        #expect(controls.encoded() == Controls.decode(controls.encoded()).encoded())
    }

    @Test func followingTheHeaderTakesTheCoverHeaderButButNotAirPlayOrFullScreen() {
        let controls = Controls.default.placing(.followHeader, in: .primary)
        #expect(controls.choice(in: .primary) == .followHeader)
        #expect(controls.actions(in: .default) == [.primary: .like])
        let karaoke = Layout.default.placing(.karaoke, at: .slot(.header))
        #expect(controls.actions(in: karaoke) == [.primary: .karaoke])
        for kept in [NowPlayingControlAction.airPlay, .fullScreen] {
            let layout = Layout.default.placing(kept, at: .slot(.header))
            #expect(controls.actions(in: layout).isEmpty)
        }
        #expect(Controls.decode(controls.encoded()).choice(in: .primary) == .followHeader)
    }

    @Test func aButtonShowsOnceAndSkipsTheTransportEdges() {
        let doubled = Controls.default
            .placing(.followHeader, in: .primary)
            .placing(.action(.like), in: .secondary)
        #expect(doubled.orderedActions(in: .default) == [.like])
        // 随机已经在播放键左边。
        let edge = Controls.default.placing(.action(.shuffle), in: .primary)
        #expect(edge.actions(in: .default).isEmpty)
        let moved = Layout.default.placing(.sleepTimer, at: .slot(.leadingEdge))
        #expect(edge.actions(in: moved) == [.primary: .shuffle])
    }

    @Test func pickingTheOtherSlotsButtonSwapsAndEmptyClears() {
        let controls = Controls.default
            .placing(.action(.like), in: .primary)
            .placing(.action(.comments), in: .secondary)
        let swapped = controls.placing(.action(.comments), in: .primary)
        #expect(swapped.choice(in: .primary) == .action(.comments))
        #expect(swapped.choice(in: .secondary) == .action(.like))
        let followed = controls.placing(.followHeader, in: .secondary)
            .placing(.followHeader, in: .primary)
        #expect(followed.choice(in: .primary) == .followHeader)
        #expect(followed.choice(in: .secondary) == .action(.like))
        let cleared = controls.placing(.empty, in: .primary).placing(.empty, in: .secondary)
        #expect(cleared == .default)
        #expect(cleared.encoded() == "")
    }

    @Test func airPlayAndFullScreenStayInTheColumn() {
        for kept in [NowPlayingControlAction.airPlay, .fullScreen] {
            #expect(!Controls.allows(kept))
            #expect(!Controls.default.canPlace(.action(kept), in: .primary))
            #expect(Controls.default.placing(.action(kept), in: .primary) == .default)
        }
        #expect(Controls.default.canPlace(.followHeader, in: .secondary))
        #expect(Controls.default.canPlace(.empty, in: .secondary))
    }

    @Test func namesFromNewerVersionsStayEmptyButAreKept() {
        let stored = #"{"slots":{"primary":"someFutureButton","secondary":"like"}}"#
        let controls = Controls.decode(stored)
        #expect(controls.choice(in: .primary) == .empty)
        #expect(controls.orderedActions(in: .default) == [.like])
        let edited = controls.placing(.action(.comments), in: .secondary)
        #expect(edited.encoded().contains("someFutureButton"))
        #expect(edited.orderedActions(in: .default) == [.comments])
    }

    @Test func titleButtonsLeaveTheColumnAndTheMenu() {
        let layout = Layout.default
            .placing(.dislike, at: .bar(3))
            .placing(.comments, at: .bar(4))
        let title: Set<NowPlayingControlAction> = [.like, .comments]
        let groups = layout.toolColumnGroups(excluding: title)
        #expect(groups.middle == [.lyrics, .queue, .dislike])
        #expect(groups.header == nil)
        #expect(groups.airPlay)
        // 留在歌名旁的不再占中间那一组的名额。
        #expect(layout.toolColumnGroups(middleLimit: 2, excluding: title).middle == [.lyrics, .queue])
        let column = NowPlayingControlSurface.toolColumn(
            showsTransportEdges: true, headerOverflows: true, titleActions: title
        )
        #expect(layout.visibleActions(on: column).isSuperset(of: title))
        // 竖栏放不下时心形原来会收进「更多」;它留在歌名旁就不再补进去,评论也不在菜单里重复。
        #expect(!layout.menuFallback(on: column).contains(.like))
        #expect(layout.menuSuppressed(on: column).contains(.comments))
        let plain = NowPlayingControlSurface.toolColumn(showsTransportEdges: true, headerOverflows: true)
        #expect(layout.menuFallback(on: plain).contains(.like))
    }
}
