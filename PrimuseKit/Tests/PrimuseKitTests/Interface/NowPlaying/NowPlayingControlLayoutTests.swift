import Foundation
import Testing
@testable import PrimuseKit

@Suite struct NowPlayingControlLayoutTests {
    typealias Layout = NowPlayingControlLayout

    @Test func emptyOrGarbageStorageIsDefault() {
        #expect(Layout.decode("") == .default)
        #expect(Layout.decode("not json") == .default)
        #expect(Layout.default.encoded() == "")
        #expect(Layout.default.isDefault)
        #expect(Layout.default.actions == Layout.defaultActions)
        #expect(Layout.default.bar == [.lyrics, .airPlay, .queue])
        for item in NowPlayingStatusItem.allCases {
            #expect(Layout.default.showsStatusItem(item))
        }
    }

    @Test func placingAnUnplacedActionReplacesTheBarButton() {
        let layout = Layout.default.placing(.sleepTimer, at: .bar(0))
        #expect(layout.bar == [.sleepTimer, .airPlay, .queue])
        #expect(!layout.placedActions.contains(.lyrics))
        #expect(!layout.isDefault)
        #expect(Layout.decode(layout.encoded()) == layout)
    }

    @Test func placingAPlacedActionSwapsTheTwoPlaces() {
        let layout = Layout.default.placing(.queue, at: .slot(.header))
        #expect(layout.action(in: .header) == .queue)
        #expect(layout.bar == [.lyrics, .airPlay, .like])
        // 换回去就回到默认,存成空串。
        let back = layout.placing(.like, at: .slot(.header))
        #expect(back.isDefault)
        #expect(back.encoded() == "")
        // 一排里两颗对调。
        let swapped = Layout.default.placing(.queue, at: .bar(0))
        #expect(swapped.bar == [.queue, .airPlay, .lyrics])
    }

    @Test func barGrowsShrinksAndReorders() {
        let grown = Layout.default
            .placing(.sleepTimer, at: .bar(3))
            .placing(.equalizer, at: .bar(4))
        #expect(grown.bar == [.lyrics, .airPlay, .queue, .sleepTimer, .equalizer])
        #expect(Layout.decode(grown.encoded()) == grown)
        // 从单格挪过来:原处空着。
        let moved = grown.placing(.like, at: .bar(5))
        #expect(moved.bar.last == .like)
        #expect(moved.action(in: .header) == nil)
        // 已经在这一排里的添到最后就是挪到最后。
        #expect(grown.placing(.lyrics, at: .bar(5)).bar == [.airPlay, .queue, .sleepTimer, .equalizer, .lyrics])
        // 拿掉一颗,其余往前靠。
        let removed = grown.placing(nil, at: .bar(0))
        #expect(removed.bar == [.airPlay, .queue, .sleepTimer, .equalizer])
        #expect(!removed.canPlace(nil, at: .bar(9)))
        #expect(!removed.canPlace(.share, at: .bar(9)))
        // 挪顺序。
        let reordered = grown.movingBar(fromOffsets: [4], toOffset: 0)
        #expect(reordered.bar == [.equalizer, .lyrics, .airPlay, .queue, .sleepTimer])
        #expect(Layout.decode(reordered.encoded()) == reordered)
        // 挪回默认那一串就存成空串。
        let shrunk = grown.placing(nil, at: .bar(4)).placing(nil, at: .bar(3))
        #expect(shrunk.isDefault)
        #expect(shrunk.encoded() == "")
    }

    @Test func barCanBeEmptiedWhenAirPlayLivesInTheHeader() {
        var layout = Layout.default.placing(.airPlay, at: .slot(.header))
        #expect(layout.bar == [.lyrics, .like, .queue])
        layout = layout.placing(nil, at: .bar(0)).placing(nil, at: .bar(0)).placing(nil, at: .bar(0))
        #expect(layout.bar.isEmpty)
        let decoded = Layout.decode(layout.encoded())
        #expect(decoded == layout)
        #expect(decoded.bar.isEmpty)
        #expect(decoded.action(in: .header) == .airPlay)
    }

    @Test func airPlayCanBeRemovedLikeAnyOtherButton() {
        let base = Layout.default
        // 左滑拿掉:这一排只剩歌词与队列,页面上不再有隔空播放,读回来也不会补回来。
        #expect(base.canPlace(nil, at: .bar(1)))
        let removed = base.placing(nil, at: .bar(1))
        #expect(removed.bar == [.lyrics, .queue])
        #expect(!removed.placedActions.contains(.airPlay))
        #expect(removed.position(of: .airPlay) == nil)
        #expect(!removed.isDefault)
        let decoded = Layout.decode(removed.encoded())
        #expect(decoded == removed)
        #expect(!decoded.placedActions.contains(.airPlay))
        // 没升级的设备读旧版三格:中间空着,它们自己会把隔空播放补回正中。
        #expect(removed.encoded().contains(#""barCenter":"""#))
        // 换上一颗原来不在页面上的按钮,隔空播放就拿掉了。
        #expect(base.placing(.sleepTimer, at: .bar(1)).bar == [.lyrics, .sleepTimer, .queue])
        // 再添回来放在最后。
        #expect(removed.placing(.airPlay, at: .bar(2)).bar == [.lyrics, .queue, .airPlay])
        // 和页面上另一处对调照旧。
        #expect(base.placing(.queue, at: .bar(1)).bar == [.lyrics, .queue, .airPlay])
        let toHeader = base.placing(.like, at: .bar(1))
        #expect(toHeader.action(in: .header) == .airPlay)
        // 换到两端不行:两端在手机横屏会让出来。
        #expect(!base.canPlace(.airPlay, at: .slot(.leadingEdge)))
        #expect(!base.canPlace(.shuffle, at: .bar(1)))
        #expect(base.placing(.shuffle, at: .bar(1)) == base)
        // 歌名旁是隔空播放时也能空出来、换别的。
        let moved = base.placing(.airPlay, at: .slot(.header))
        #expect(moved.bar == [.lyrics, .like, .queue])
        #expect(moved.canPlace(nil, at: .slot(.header)))
        #expect(moved.placing(.share, at: .slot(.header)).position(of: .airPlay) == nil)
        #expect(!moved.canPlace(.repeatMode, at: .slot(.header)))
        // 旧版底栏那三个名字不是位置。
        #expect(!base.canPlace(.share, at: .slot(.barLeading)))
    }

    @Test func removedAirPlayLeavesEverySurface() {
        let layout = Layout.default.placing(nil, at: .bar(1))
        #expect(layout.compactLandscapeChrome().leading == [.queue])
        #expect(layout.wideLandscapeBar() == [.queue])
        #expect(!layout.toolColumnGroups().airPlay)
        #expect(Layout.default.toolColumnGroups().airPlay)
        let column = NowPlayingControlSurface.toolColumn(showsTransportEdges: true, headerOverflows: false)
        #expect(!layout.visibleActions(on: column).contains(.airPlay))
        #expect(Layout.default.visibleActions(on: column).contains(.airPlay))
        // 在歌名旁时竖栏那一列照样有它(放在下面一组的固定位置,不当作歌名旁那一格)。
        let header = Layout.default.placing(.airPlay, at: .slot(.header))
        #expect(header.toolColumnGroups().airPlay)
        #expect(header.toolColumnGroups().header == nil)
        // 隔空播放补不进「更多」:拿掉后菜单不多出东西。
        #expect(layout.menuFallback(on: .portrait) == Layout.default.menuFallback(on: .portrait))
    }

    @Test func slotsCanBeLeftEmpty() {
        let layout = Layout.default.placing(nil, at: .slot(.leadingEdge)).placing(nil, at: .slot(.header))
        #expect(layout.action(in: .leadingEdge) == nil)
        #expect(layout.action(in: .header) == nil)
        let decoded = Layout.decode(layout.encoded())
        #expect(decoded == layout)
        #expect(decoded.action(in: .leadingEdge) == nil)
    }

    @Test func unknownActionsFromOtherVersionsSurviveUnrelatedEdits() {
        let raw = #"{"slots":{"header":"futureThing"}}"#
        let layout = Layout.decode(raw)
        #expect(layout.action(in: .header) == nil)
        let edited = layout.placing(.sleepTimer, at: .slot(.leadingEdge))
        #expect(edited.encoded().contains("futureThing"))
        #expect(edited.action(in: .leadingEdge) == .sleepTimer)
        // 这一排里认不出的名字留在原位,换别的、挪顺序都不抹掉。
        let future = Layout.decode(#"{"bar":["lyrics","futureThing","airPlay","queue"]}"#)
        #expect(future.bar == [.lyrics, .airPlay, .queue])
        #expect(!future.isDefault)
        #expect(future.encoded().contains("futureThing"))
        let replaced = future.placing(.share, at: .bar(2))
        #expect(replaced.bar == [.lyrics, .airPlay, .share])
        #expect(replaced.encoded().contains("futureThing"))
        let reordered = future.movingBar(fromOffsets: [0], toOffset: 3)
        #expect(reordered.bar == [.airPlay, .queue, .lyrics])
        #expect(reordered.encoded().contains("futureThing"))
    }

    @Test func oldVersionConfigsReadIntoTheBarAndOldVersionsSeeTheFirstThree() {
        // 旧版本写的:左边换成定时,中间故意空着(隔空播放挪到了歌名旁)。
        let legacy = Layout.decode(#"{"slots":{"barLeading":"sleepTimer","barCenter":"","header":"airPlay"}}"#)
        #expect(legacy.bar == [.sleepTimer, .queue])
        #expect(legacy.action(in: .header) == .airPlay)
        // 只改单格时旧版三格原样留着。
        let edited = legacy.placing(nil, at: .slot(.leadingEdge))
        #expect(edited.bar == [.sleepTimer, .queue])
        // 存了整串之后,旧版三格照这一串写:旧版本读到的和以前一样分在两头。
        let grown = legacy.placing(.share, at: .bar(2)).placing(.karaoke, at: .bar(3))
        let encoded = grown.encoded()
        #expect(encoded.contains(#""bar":["sleepTimer","queue","share","karaoke"]"#))
        #expect(encoded.contains(#""barLeading":"sleepTimer""#))
        #expect(encoded.contains(#""barCenter":"queue""#))
        #expect(encoded.contains(#""barTrailing":"share""#))
        let two = Layout.default.placing(nil, at: .bar(0)).encoded()
        #expect(two.contains(#""barLeading":"airPlay""#))
        #expect(two.contains(#""barCenter":"""#))
        #expect(two.contains(#""barTrailing":"queue""#))
        // 读回来不看那三格。
        #expect(Layout.decode(encoded) == grown)
    }

    @Test func corruptStorageIsRepaired() {
        // 同一个按钮两处、隔空播放被拿掉又放进了两端。
        let raw = #"{"slots":{"header":"queue","leadingEdge":"airPlay"},"bar":["lyrics","sleepTimer","queue","sleepTimer"]}"#
        let layout = Layout.decode(raw)
        #expect(layout.action(in: .header) == .queue)
        #expect(layout.action(in: .leadingEdge) == nil)
        // 两端放不了隔空播放,这一排里又没有:当作拿掉了,不再补回来。
        #expect(layout.bar == [.lyrics, .sleepTimer])
        #expect(layout.position(of: .airPlay) == nil)
        let values = NowPlayingControlSlot.single.compactMap { layout.action(in: $0) } + layout.bar
        #expect(values.count == Set(values).count)
        // 旧版三格里中间换成了别的:照存的读,不再硬塞隔空播放。
        let legacy = Layout.decode(#"{"slots":{"barCenter":"sleepTimer"}}"#)
        #expect(legacy.bar == [.lyrics, .sleepTimer, .queue])
    }

    @Test func statusItemsToggleAndRoundTrip() {
        let layout = Layout.default.settingStatusItem(.source, visible: false)
        #expect(!layout.showsStatusItem(.source))
        #expect(layout.showsStatusItem(.output))
        #expect(!layout.isDefault)
        #expect(Layout.decode(layout.encoded()) == layout)
        #expect(layout.settingStatusItem(.source, visible: true).isDefault)
        // 恢复按钮不动状态行。
        let reset = layout.placing(.cast, at: .slot(.header)).placing(.share, at: .bar(3)).resettingActions()
        #expect(reset.actions == Layout.defaultActions)
        #expect(reset.bar == Layout.defaultBar)
        #expect(reset.buttonsAreDefault)
        #expect(!reset.showsStatusItem(.source))
    }

    @Test func statusOrderPersistsAcrossVisibilityAndButtonChanges() {
        let moved = Layout.default.movingStatusItems(fromOffsets: [3], toOffset: 0)
        #expect(moved.statusItems == [.activity, .source, .output, .sleepTimer])
        #expect(!moved.isDefault)
        let changed = moved.settingStatusItem(.output, visible: false)
            .placing(.cast, at: .slot(.header))
            .settingMenuItem(.share, visible: false)
        let decoded = Layout.decode(changed.encoded())
        #expect(decoded.statusItems == moved.statusItems)
        #expect(!decoded.showsStatusItem(.output))
        #expect(decoded.resettingActions().statusItems == moved.statusItems)
        #expect(decoded.replacingActions(with: .default).statusItems == moved.statusItems)
        #expect(moved.movingStatusItems(fromOffsets: [0], toOffset: 4).encoded().isEmpty)
    }

    @Test func statusOrderMigratesOlderAndFutureSettings() {
        let old = Layout.decode(#"{"hiddenStatus":["source"]}"#)
        #expect(old.statusItems == [.source, .output, .sleepTimer, .activity])
        #expect(!old.showsStatusItem(.source))
        let future = Layout.decode(#"{"statusOrder":["activity","futureStatus","source","activity"]}"#)
        #expect(future.statusItems == [.activity, .source, .output, .sleepTimer])
        let moved = future.movingStatusItems(fromOffsets: [2, 3], toOffset: 0)
        #expect(moved.statusItems == [.output, .sleepTimer, .activity, .source])
        #expect(moved.encoded().contains("futureStatus"))
        #expect(Layout.decode(moved.encoded()) == moved)
        #expect(moved.movingStatusItems(fromOffsets: [99], toOffset: 0) == moved)
    }

    @Test func encodingIsStable() {
        let layout = Layout.default
            .placing(.equalizer, at: .slot(.header))
            .placing(.karaoke, at: .bar(0))
            .placing(.dislike, at: .bar(3))
            .settingStatusItem(.output, visible: false)
            .settingStatusItem(.source, visible: false)
        let again = Layout.decode(layout.encoded())
        #expect(again.encoded() == layout.encoded())
        #expect(again == layout)
    }

    // MARK: 一排摆几颗

    @Test func capacityFollowsTheScreenWidth() {
        #expect(NowPlayingBarMetrics.capacity(forWidth: 375) == 6)
        #expect(NowPlayingBarMetrics.capacity(forWidth: 393) == 6)
        #expect(NowPlayingBarMetrics.capacity(forWidth: 402) == 7)
        #expect(NowPlayingBarMetrics.capacity(forWidth: 440) == 7)
        #expect(NowPlayingBarMetrics.capacity(forWidth: 320) == 5)
        #expect(NowPlayingBarMetrics.capacity(forWidth: 1024) == NowPlayingBarMetrics.maximumCount)
        #expect(NowPlayingBarMetrics.capacity(forWidth: 0) == 1)
    }

    @Test func centersKeepTheOldThreeAndSpreadTheRest() {
        // 三颗和原来一样:两头收进 46,左中右。
        #expect(NowPlayingBarMetrics.centers(count: 3, width: 393) == [68, 196.5, 325])
        #expect(NowPlayingBarMetrics.centers(count: 1, width: 393) == [196.5])
        #expect(NowPlayingBarMetrics.centers(count: 2, width: 393) == [68, 325])
        #expect(NowPlayingBarMetrics.centers(count: 2, width: 400, pair: .centerAndTrailing) == [200, 332])
        #expect(NowPlayingBarMetrics.centers(count: 0, width: 393).isEmpty)
        // 颗数多了两头收窄,间距不小于 8。
        let six = NowPlayingBarMetrics.centers(count: 6, width: 375)
        #expect(six.count == 6)
        #expect(six[0] - 22 >= NowPlayingBarMetrics.minimumInset)
        #expect(six[0] - 22 < NowPlayingBarMetrics.preferredInset)
        for index in 1..<six.count {
            #expect(six[index] - six[index - 1] >= 52 - 0.0001)
        }
        #expect(abs((375 - six[5]) - six[0]) < 0.0001)
        // 摆不下时不越界,只是挨得更近。
        let crowded = NowPlayingBarMetrics.centers(count: 8, width: 320)
        #expect(crowded.first! >= 22)
        #expect(crowded.last! <= 298)
    }

    // MARK: 各版面

    @Test func defaultLayoutKeepsTheOldMenuOnEverySurface() {
        let layout = Layout.default
        #expect(layout.menuFallback(on: .portrait).isEmpty)
        #expect(layout.menuSuppressed(on: .portrait).isEmpty)
        #expect(layout.menuFallback(on: .wideLandscape).isEmpty)
        #expect(layout.menuFallback(on: .compactLandscape(showsTransportEdges: true)).isEmpty)
        // 横屏右栏窄到摆不下两端时,随机与循环照旧补进「更多」。
        #expect(layout.menuFallback(on: .compactLandscape(showsTransportEdges: false)) == [.shuffle, .shufflePreference, .repeatMode])
        #expect(layout.menuFallback(on: .toolColumn(showsTransportEdges: false, headerOverflows: false)) == [.shuffle, .shufflePreference, .repeatMode])
        #expect(layout.menuFallback(on: .toolColumn(showsTransportEdges: true, headerOverflows: false)).isEmpty)
        // 竖栏放不下时心形收进「更多」(原来由竖栏自己补,现在走同一套兜底)。
        #expect(layout.menuFallback(on: .toolColumn(showsTransportEdges: true, headerOverflows: true)) == [.like])
        #expect(layout.menuFallback(on: .immersiveLyrics).isEmpty)
        #expect(layout.menuSuppressed(on: .immersiveLyrics).isEmpty)
        #expect(layout.menuSuppressed(on: .compactLandscape(showsTransportEdges: true)).isEmpty)
    }

    @Test func defaultLandscapeChromeMatchesTheOldRow() {
        let chrome = Layout.default.compactLandscapeChrome()
        #expect(chrome.leading == [.queue, .airPlay])
        #expect(chrome.trailing == .like)
        #expect(Layout.default.wideLandscapeBar() == [.airPlay, .queue])
    }

    @Test func removedPageOnlyActionsFallBackIntoTheMenu() {
        let layout = Layout.default
            .placing(.sleepTimer, at: .bar(2))
            .placing(.equalizer, at: .slot(.header))
        #expect(layout.menuFallback(on: .portrait) == [.like, .queue])
        #expect(layout.menuSuppressed(on: .portrait) == [.sleepTimer, .equalizer])
        // 横屏歌词在右栏,歌词键拿掉也不用补。
        let noLyrics = Layout.default.placing(.karaoke, at: .bar(0))
        #expect(noLyrics.menuFallback(on: .portrait) == [.lyrics])
        #expect(noLyrics.menuFallback(on: .wideLandscape).isEmpty)
        #expect(noLyrics.menuFallback(on: .compactLandscape(showsTransportEdges: true)).isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func lyricsFallbackRequiresBothPageEntrancesToBeUnavailable(
        hasLyricsButton: Bool,
        lyricsReachableFromArtwork: Bool
    ) {
        let layout = hasLyricsButton ? Layout.default : Layout.default.placing(.fullScreen, at: .bar(0))
        let fallback = layout.menuFallback(
            on: .portrait,
            lyricsReachableFromArtwork: lyricsReachableFromArtwork
        )
        #expect(fallback.contains(.lyrics) == (!hasLyricsButton && !lyricsReachableFromArtwork))
    }

    @Test func artworkLyricsAccessPreservesOtherFallbackActions() {
        let layout = Layout.default
            .placing(.fullScreen, at: .bar(0))
            .placing(.sleepTimer, at: .bar(2))
            .placing(.equalizer, at: .slot(.header))
        let surface = NowPlayingControlSurface.toolColumn(showsTransportEdges: false, headerOverflows: false)
        #expect(layout.menuFallback(on: surface, lyricsReachableFromArtwork: false)
            == [.like, .lyrics, .queue, .shuffle, .shufflePreference, .repeatMode])
        #expect(layout.menuFallback(on: surface, lyricsReachableFromArtwork: true)
            == [.like, .queue, .shuffle, .shufflePreference, .repeatMode])
    }

    @Test func edgeActionsHiddenInNarrowLandscapeStayInTheMenu() {
        let layout = Layout.default.placing(.sleepTimer, at: .slot(.leadingEdge))
        #expect(layout.menuSuppressed(on: .portrait).contains(.sleepTimer))
        let narrow = NowPlayingControlSurface.compactLandscape(showsTransportEdges: false)
        #expect(!layout.menuSuppressed(on: narrow).contains(.sleepTimer))
        #expect(layout.menuFallback(on: narrow) == [.shuffle, .shufflePreference, .repeatMode])
    }

    @Test func landscapeChromeSkipsLyricsAndFullScreenAndKeepsAirPlayLast() {
        let layout = Layout.default
            .placing(.airPlay, at: .bar(0))
            .placing(.sleepTimer, at: .bar(1))
            .placing(.fullScreen, at: .slot(.header))
        #expect(layout.bar == [.airPlay, .sleepTimer, .queue])
        let chrome = layout.compactLandscapeChrome()
        #expect(chrome.leading == [.sleepTimer, .queue, .airPlay])
        #expect(chrome.trailing == nil)
        #expect(layout.menuFallback(on: .compactLandscape(showsTransportEdges: true)) == [.like])
    }

    @Test func toolColumnAndImmersiveFollowTheLayout() {
        #expect(Layout.default.toolColumnGroups().middle == [.lyrics, .queue])
        #expect(Layout.default.toolColumnGroups().header == .like)
        #expect(Layout.default.immersiveLyricsAction() == .like)
        let layout = Layout.default
            .placing(.sleepTimer, at: .slot(.header))
            .placing(.karaoke, at: .bar(2))
        #expect(layout.toolColumnGroups().middle == [.lyrics, .karaoke])
        #expect(layout.immersiveLyricsAction() == .sleepTimer)
        #expect(layout.menuFallback(on: .immersiveLyrics) == [.like])
        #expect(layout.menuSuppressed(on: .immersiveLyrics) == [.sleepTimer])
        let column = NowPlayingControlSurface.toolColumn(showsTransportEdges: true, headerOverflows: false)
        #expect(layout.menuFallback(on: column) == [.like, .queue])
        #expect(layout.menuSuppressed(on: column) == [.sleepTimer, .karaoke])
    }

    @Test func longerBarsShowEverywhereAndTheColumnCanCapIt() {
        let layout = Layout.default
            .placing(.sleepTimer, at: .bar(3))
            .placing(.equalizer, at: .bar(4))
            .placing(.fullScreen, at: .bar(5))
        #expect(layout.menuSuppressed(on: .portrait) == [.sleepTimer, .equalizer, .fullScreen])
        #expect(layout.wideLandscapeBar() == [.airPlay, .queue, .sleepTimer, .equalizer, .fullScreen])
        #expect(layout.compactLandscapeChrome().leading == [.queue, .sleepTimer, .equalizer, .airPlay])
        // 横屏那一排窄时从后往前让,AirPlay 留着;让掉的队列补进「更多」。
        #expect(layout.compactLandscapeChrome(leadingLimit: 2).leading == [.queue, .airPlay])
        #expect(layout.compactLandscapeChrome(leadingLimit: 1).leading == [.airPlay])
        let narrow = NowPlayingControlSurface.compactLandscape(showsTransportEdges: true, leadingLimit: 1)
        #expect(layout.menuFallback(on: narrow) == [.queue])
        #expect(layout.menuSuppressed(on: narrow).isEmpty)
        #expect(layout.toolColumnGroups().middle == [.lyrics, .queue, .sleepTimer, .equalizer, .fullScreen])
        // 竖栏那一列放不下时只摆前几颗,队列这种只能靠页面点到的补进「更多」。
        #expect(layout.toolColumnGroups(middleLimit: 1).middle == [.lyrics])
        let column = NowPlayingControlSurface.toolColumn(showsTransportEdges: true, headerOverflows: false, middleLimit: 1)
        #expect(layout.menuFallback(on: column) == [.queue])
        #expect(!layout.menuSuppressed(on: column).contains(.sleepTimer))
    }

    @Test func hiddenLikeStaysOutOfEveryMenuWithoutRemovingPageButtons() {
        let surfaces: [NowPlayingControlSurface] = [
            .portrait, .wideLandscape, .compactLandscape(showsTransportEdges: false),
            .toolColumn(showsTransportEdges: true, headerOverflows: true), .immersiveLyrics,
        ]
        let removed = Layout.default.placing(.sleepTimer, at: .slot(.header))
        let hidden = Layout.decode(removed.settingMenuItem(.like, visible: false).encoded())
        for surface in surfaces {
            #expect(!hidden.menuFallback(on: surface).contains(.like))
            #expect(hidden.menuFallback(on: surface) == removed.menuFallback(on: surface).filter { $0 != .like })
            #expect(hidden.visibleActions(on: surface) == removed.visibleActions(on: surface))
            #expect(hidden.showingAllMenuItems().menuFallback(on: surface) == removed.menuFallback(on: surface))
        }
        let onPage = Layout.default.settingMenuItem(.like, visible: false)
        #expect(onPage.visibleActions(on: .portrait).contains(.like))
        #expect(removed.menuFallback(on: .portrait).contains(.like))
    }

    @Test func menuSwitchesHideOnlyTheirOwnFallbackRow() {
        let removed = Layout.default
            .placing(nil, at: .slot(.leadingEdge))
            .placing(nil, at: .slot(.trailingEdge))
            .placing(nil, at: .bar(2))
            .placing(nil, at: .bar(0))
        let items: [NowPlayingMenuItem] = [.lyrics, .queue, .shuffle, .shufflePreference, .repeatMode]
        #expect(removed.menuFallback(on: .portrait) == items)
        for item in items {
            let hidden = Layout.decode(removed.settingMenuItem(item, visible: false).encoded())
            #expect(hidden.menuFallback(on: .portrait) == items.filter { $0 != item })
            #expect(hidden.showingAllMenuItems() == removed)
            let narrow = NowPlayingControlSurface.compactLandscape(showsTransportEdges: false)
            #expect(hidden.menuFallback(on: narrow) == removed.menuFallback(on: narrow).filter { $0 != item })
            let modeItems = hidden.menuFallback(forMissing: [.shuffle, .repeatMode])
            #expect(modeItems == [.shuffle, .shufflePreference, .repeatMode].filter { $0 != item })
            #expect(Layout.default.settingMenuItem(item, visible: false).visibleActions(on: .portrait)
                == Layout.default.visibleActions(on: .portrait))
        }
    }

    @Test func legacyHiddenGroupsSurviveUpgradesAndCanBeSplit() {
        let raw = #"{"hiddenMenu":["futureItem","lyricsDisplay","playbackSpeed"]}"#
        let old = Layout.decode(raw)
        #expect(old.hiddenMenuItems == [.lyricsFontSize, .lyricsFont, .lyricsScrollMotion, .translationFontSize,
                                        .lyricsTranslation, .playbackRate, .pitch])
        #expect(old.encoded() == raw)
        let edited = old.settingMenuItem(.pitch, visible: true).settingMenuItem(.lyricsFont, visible: true)
        let reloaded = Layout.decode(edited.encoded())
        #expect(reloaded.hiddenMenuItems == old.hiddenMenuItems.subtracting([.pitch, .lyricsFont]))
        #expect(reloaded.encoded().contains("futureItem"))
    }

    @Test func menuItemsCanBeHiddenAndRoundTrip() {
        #expect(Layout.default.hiddenMenuItems.isEmpty)
        let layout = Layout.default
            .settingMenuItem(.medley, visible: false)
            .settingMenuItem(.karaoke, visible: false)
        #expect(!layout.showsMenuItem(.medley))
        #expect(!layout.showsMenuItem(.karaoke))
        #expect(layout.showsMenuItem(.share))
        #expect(layout.hiddenMenuItems == [.medley, .karaoke])
        #expect(!layout.isDefault)
        let decoded = Layout.decode(layout.encoded())
        #expect(decoded == layout)
        // 换按钮不影响菜单的显隐,全部显示回来就是默认。
        #expect(decoded.placing(.sleepTimer, at: .slot(.header)).hiddenMenuItems == [.medley, .karaoke])
        #expect(layout.showingAllMenuItems().isDefault)
        // 别的版本写进来的菜单项名字原样保留。
        let future = Layout.decode(#"{"hiddenMenu":["futureItem","medley"]}"#)
        #expect(future.hiddenMenuItems == [.medley])
        #expect(future.settingMenuItem(.share, visible: false).encoded().contains("futureItem"))
    }

    @Test func floatingLyricsAndWeightVisibilityAreIndependentOfDisplayAndPlayback() {
        let existing = Layout.default.settingMenuItem(.lyricsFontSize, visible: false)
        let hidden = existing.settingMenuItem(.miniPlayerLyrics, visible: false)
            .settingMenuItem(.lyricsWeight, visible: false)
        let restored = Layout.decode(hidden.encoded())
        #expect(!restored.showsMenuItem(.miniPlayerLyrics))
        #expect(!restored.showsMenuItem(.lyricsWeight))
        #expect(!restored.showsMenuItem(.lyricsFontSize))
        #expect(restored.showsMenuItem(.floatingLyrics))
        #expect(restored.bar == existing.bar)
        let shown = restored.settingMenuItem(.miniPlayerLyrics, visible: true)
        #expect(shown.showsMenuItem(.miniPlayerLyrics))
        #expect(!shown.showsMenuItem(.lyricsWeight))
        #expect(shown.showingAllMenuItems().hiddenMenuItems.isEmpty)
    }

    // MARK: 横竖屏切换

    @Test func orientationRoundTripsInEveryPosition() {
        #expect(NowPlayingControlAction.orientation.rawValue == "orientation")
        #expect(!NowPlayingControlAction.orientation.duplicatesMenuItem)
        #expect(NowPlayingControlAction.orientation.fitsTransportEdge)
        #expect(!Layout.default.placedActions.contains(.orientation))
        let positions: [NowPlayingControlPosition] = [
            .slot(.header), .slot(.leadingEdge), .slot(.trailingEdge), .bar(0), .bar(3),
        ]
        for position in positions {
            let layout = Layout.default.placing(.orientation, at: position)
            #expect(layout.action(at: position) == .orientation)
            #expect(Layout.decode(layout.encoded()) == layout)
        }
    }

    /// 没摆在页面上时只在能手动转的画布(手机)上补进「更多」;摆着、看得见时不补,让掉了再补回来。
    @Test func orientationFallsBackIntoTheMenuOnlyWhereItCanRotate() {
        #expect(Layout.default.menuFallback(on: .portrait, orientationAvailable: true) == [.orientation])
        #expect(Layout.default.menuFallback(on: .portrait).isEmpty)
        let column = NowPlayingControlSurface.toolColumn(showsTransportEdges: true, headerOverflows: false)
        #expect(Layout.default.menuFallback(on: column, orientationAvailable: true) == [.orientation])
        let placed = Layout.default.placing(.orientation, at: .bar(3))
        #expect(placed.menuFallback(on: .portrait, orientationAvailable: true).isEmpty)
        #expect(placed.compactLandscapeChrome().leading == [.queue, .orientation, .airPlay])
        #expect(placed.menuFallback(on: .compactLandscape(showsTransportEdges: true), orientationAvailable: true).isEmpty)
        let narrow = NowPlayingControlSurface.compactLandscape(showsTransportEdges: true, leadingLimit: 2)
        #expect(placed.menuFallback(on: narrow, orientationAvailable: true) == [.orientation])
        let header = Layout.default.placing(.orientation, at: .slot(.header))
        #expect(header.compactLandscapeChrome().trailing == .orientation)
        #expect(header.immersiveLyricsAction() == .orientation)
        #expect(header.menuFallback(on: .portrait, orientationAvailable: true) == [.like])
        let hidden = Layout.default.settingMenuItem(.orientation, visible: false)
        #expect(hidden.menuFallback(on: .portrait, orientationAvailable: true).isEmpty)
    }

    /// 平板这类不能手动转的画布上铺版面前去掉:单格空着,最下面那一排少这一颗。
    @Test func removingOrientationLeavesItsPlaceEmpty() {
        #expect(Layout.default.removing(.orientation) == .default)
        let header = Layout.default.placing(.orientation, at: .slot(.header))
        #expect(header.removing(.orientation).action(in: .header) == nil)
        #expect(header.removing(.orientation).bar == header.bar)
        let appended = Layout.default.placing(.orientation, at: .bar(3))
        #expect(appended.removing(.orientation) == .default)
        // 别的设备写进两处时两处都去掉。
        let twice = Layout.decode(#"{"slots":{"header":"orientation","leadingEdge":"orientation"}}"#)
        #expect(twice.action(in: .header) == .orientation)
        let removed = twice.removing(.orientation)
        #expect(removed.action(in: .header) == nil)
        #expect(removed.action(in: .leadingEdge) == nil)
        #expect(!removed.placedActions.contains(.orientation))
    }

    @Test func songRadioCanBePlacedAndSuppressesDuplicateMenuItem() {
        #expect(NowPlayingControlAction.songRadio.duplicatesMenuItem)
        #expect(NowPlayingEffectPlayerControls.allows(.songRadio))
        let placed = Layout.default.placing(.songRadio, at: .bar(3))
        #expect(placed.bar.last == .songRadio)
        #expect(placed.menuSuppressed(on: .portrait).contains(.songRadio))
        #expect(Layout.decode(placed.encoded()) == placed)

        let hiddenMenu = Layout.default.settingMenuItem(.songRadio, visible: false)
        #expect(!hiddenMenu.showsMenuItem(.songRadio))
        #expect(Layout.decode(hiddenMenu.encoded()) == hiddenMenu)
    }

    @Test func singAlongSwitchDoesNotHideMixerUnlessExplicitlyHidden() {
        #expect(NowPlayingControlAction.singAlong.rawValue == "singAlong")
        #expect(!NowPlayingControlAction.singAlong.duplicatesMenuItem)
        #expect(NowPlayingControlAction.singAlong.fitsTransportEdge)
        #expect(NowPlayingEffectPlayerControls.allows(.singAlong))
        #expect(!Layout.default.placedActions.contains(.singAlong))
        #expect(!Layout.default.menuSuppressed(on: .portrait).contains(.singAlong))

        let positions: [NowPlayingControlPosition] = [.slot(.header), .slot(.trailingEdge), .bar(3)]
        for position in positions {
            let placed = Layout.default.placing(.singAlong, at: position)
            #expect(placed.action(at: position) == .singAlong)
            #expect(!placed.menuSuppressed(on: .portrait).contains(.singAlong))
            #expect(placed.showsMenuItem(.singAlong))
            #expect(Layout.decode(placed.encoded()) == placed)
        }
        // 摆到歌名旁顶掉了心形，心形补进「更多」。
        let header = Layout.default.placing(.singAlong, at: .slot(.header))
        #expect(header.menuFallback(on: .portrait) == [.like])

        let hiddenMenu = Layout.default.settingMenuItem(.singAlong, visible: false)
        #expect(!hiddenMenu.showsMenuItem(.singAlong))
        #expect(Layout.decode(hiddenMenu.encoded()) == hiddenMenu)
    }

    @Test func savedTransitionMenuItemCanBeHiddenAndRoundTrips() {
        #expect(NowPlayingMenuItem.savedTransition.rawValue == "savedTransition")
        #expect(Layout.default.showsMenuItem(.savedTransition))
        let hidden = Layout.default.settingMenuItem(.savedTransition, visible: false)
        #expect(!hidden.showsMenuItem(.savedTransition))
        #expect(hidden.hiddenMenuItems == [.savedTransition])
        let decoded = Layout.decode(hidden.encoded())
        #expect(decoded == hidden)
        #expect(decoded.showingAllMenuItems().showsMenuItem(.savedTransition))
    }

    @Test func miniPlayerArtistInGapsAndCarouselCanBeHiddenIndependently() {
        #expect(NowPlayingMenuItem.miniPlayerArtistInGaps.rawValue == "miniPlayerArtistInGaps")
        #expect(NowPlayingMenuItem.carousel.rawValue == "carousel")
        #expect(Layout.default.showsMenuItem(.miniPlayerArtistInGaps))
        #expect(Layout.default.showsMenuItem(.carousel))

        let hidden = Layout.default
            .settingMenuItem(.miniPlayerArtistInGaps, visible: false)
            .settingMenuItem(.carousel, visible: false)
        #expect(!hidden.showsMenuItem(.miniPlayerArtistInGaps))
        #expect(!hidden.showsMenuItem(.carousel))
        #expect(hidden.showsMenuItem(.miniPlayerLyrics))
        #expect(hidden.hiddenMenuItems == [.miniPlayerArtistInGaps, .carousel])

        let decoded = Layout.decode(hidden.encoded())
        #expect(decoded == hidden)
        #expect(!decoded.showsMenuItem(.miniPlayerArtistInGaps))
        #expect(!decoded.showsMenuItem(.carousel))
        #expect(decoded.showsMenuItem(.miniPlayerLyrics))

        let restoredCarousel = decoded.settingMenuItem(.carousel, visible: true)
        #expect(restoredCarousel.showsMenuItem(.carousel))
        #expect(!restoredCarousel.showsMenuItem(.miniPlayerArtistInGaps))
        #expect(decoded.showingAllMenuItems().isDefault)
    }
}
