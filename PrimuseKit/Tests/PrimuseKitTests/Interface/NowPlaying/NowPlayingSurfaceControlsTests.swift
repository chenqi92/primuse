import Foundation
import Testing
@testable import PrimuseKit

@Suite struct NowPlayingLyricsPageControlsTests {
    typealias Controls = NowPlayingLyricsPageControls

    @Test func defaultFollowsCoverAndKeepsKaraokeAndCollapse() {
        #expect(Controls.decode("") == .default)
        #expect(Controls.decode("garbage") == .default)
        #expect(Controls.default.encoded() == "")
        #expect(!Controls.default.usesOwnButtons)
        #expect(Controls.default.headerExtra == .karaoke)
        #expect(Controls.default.collapsesControlsOnScroll)
        let cover = NowPlayingControlLayout.default.placing(.sleepTimer, at: .bar(0))
        #expect(Controls.default.resolvedLayout(cover: cover) == cover)
    }

    @Test func turningOnOwnButtonsStartsFromTheCoverButtons() {
        let cover = NowPlayingControlLayout.default
            .placing(.sleepTimer, at: .bar(0))
            .settingStatusItem(.source, visible: false)
        let controls = Controls.default.settingUsesOwnButtons(true, cover: cover)
        #expect(controls.usesOwnButtons)
        #expect(controls.ownButtons.actions == cover.actions)
        #expect(controls.ownButtons.bar == cover.bar)
        let changed = controls.placingOwnButton(.dislike, at: .slot(.header))
            .placingOwnButton(.share, at: .bar(3))
            .movingOwnBar(fromOffsets: [3], toOffset: 0)
        let resolved = changed.resolvedLayout(cover: cover)
        #expect(resolved.action(in: .header) == .dislike)
        #expect(resolved.bar == [.share, .sleepTimer, .airPlay, .queue])
        // 状态行与「更多」的开关仍跟封面那份。
        #expect(!resolved.showsStatusItem(.source))
        #expect(Controls.decode(changed.encoded()) == changed)
    }

    @Test func turningOwnButtonsOffAndOnAgainKeepsWhatWasArranged() {
        let cover = NowPlayingControlLayout.default
        let arranged = Controls.default
            .settingUsesOwnButtons(true, cover: cover)
            .placingOwnButton(.equalizer, at: .bar(2))
        let off = arranged.settingUsesOwnButtons(false, cover: cover)
        #expect(off.resolvedLayout(cover: cover) == cover)
        let backOn = off.settingUsesOwnButtons(true, cover: cover.placing(.share, at: .bar(0)))
        #expect(backOn.ownButtons.bar == [.lyrics, .airPlay, .equalizer])
    }

    @Test func headerExtraCanBeEmptiedChangedOrRestored() {
        let empty = Controls.default.settingHeaderExtra(nil)
        #expect(empty.headerExtra == nil)
        #expect(!empty.isDefault)
        #expect(Controls.decode(empty.encoded()).headerExtra == nil)
        let like = empty.settingHeaderExtra(.like)
        #expect(like.headerExtra == .like)
        #expect(like.settingHeaderExtra(.karaoke).isDefault)
        #expect(Controls.default.settingHeaderExtra(.airPlay) == .default)
        #expect(Controls.default.settingHeaderExtra(.lyrics) == .default)
    }

    @Test func collapseCanBeTurnedOff() {
        let off = Controls.default.settingCollapsesControlsOnScroll(false)
        #expect(!off.collapsesControlsOnScroll)
        #expect(Controls.decode(off.encoded()) == off)
        #expect(off.settingCollapsesControlsOnScroll(true).encoded() == "")
    }

    @Test func headerExtraTakesTheOrientationButton() {
        #expect(Controls.allowsHeaderExtra(.orientation))
        let controls = Controls.default.settingHeaderExtra(.orientation)
        #expect(controls.headerExtra == .orientation)
        #expect(Controls.decode(controls.encoded()) == controls)
        let layout = NowPlayingControlLayout.default
        #expect(!layout.menuFallback(on: .portraitLyrics(headerExtra: .orientation), orientationAvailable: true)
            .contains(.orientation))
    }

    @Test func autoHideIsOffByDefaultAndRoundTrips() {
        #expect(!Controls.default.autoHidesControls)
        let on = Controls.default.settingAutoHidesControls(true)
        #expect(on.autoHidesControls)
        #expect(!on.isDefault)
        #expect(on.encoded() == #"{"autohide":true}"#)
        #expect(Controls.decode(on.encoded()) == on)
        let off = on.settingAutoHidesControls(false)
        #expect(off.isDefault)
        #expect(off.encoded() == "")
    }

    @Test func autoHideIsIndependentOfCollapseAndKeepsOtherFields() {
        let base = Controls.default
            .settingCollapsesControlsOnScroll(false)
            .settingHeaderExtra(.like)
        let on = base.settingAutoHidesControls(true)
        let decoded = Controls.decode(on.encoded())
        #expect(decoded == on)
        #expect(decoded.autoHidesControls)
        #expect(!decoded.collapsesControlsOnScroll)
        #expect(decoded.headerExtra == .like)
        #expect(decoded.settingAutoHidesControls(false) == base)
    }

    @Test func payloadsSavedBeforeAutoHideReadAsOff() {
        let old = Controls.decode(#"{"collapses":false,"extra":"like","own":true}"#)
        #expect(!old.autoHidesControls)
        #expect(!old.collapsesControlsOnScroll)
        #expect(old.usesOwnButtons)
        #expect(old.headerExtra == .like)
        // 打开自动收起不动原来的几项。
        let reread = Controls.decode(old.settingAutoHidesControls(true).encoded())
        #expect(reread.autoHidesControls)
        #expect(!reread.collapsesControlsOnScroll)
        #expect(reread.usesOwnButtons)
        #expect(reread.headerExtra == .like)
        // 新版本以后再加的字段不妨碍读出这一项。
        #expect(Controls.decode(#"{"autohide":true,"later":1}"#).autoHidesControls)
    }

    @Test func lyricsSurfaceCountsTheHeaderExtraAsOnThePage() {
        let layout = NowPlayingControlLayout.default.placing(nil, at: .slot(.header))
        #expect(layout.menuFallback(on: .portrait).contains(.like))
        #expect(!layout.menuFallback(on: .portraitLyrics(headerExtra: .like)).contains(.like))
        #expect(layout.menuSuppressed(on: .portraitLyrics(headerExtra: .karaoke)).contains(.karaoke))
        #expect(!layout.menuSuppressed(on: .portraitLyrics(headerExtra: nil)).contains(.karaoke))
    }

    @Test func minimalLyricsKeepsExistingLayoutsAndScrollPreferences() {
        let cover = NowPlayingControlLayout.default.placing(.equalizer, at: .bar(0))
        let previous = Controls.decode(#"{"collapses":false,"autohide":true,"extra":"share"}"#)
            .settingUsesOwnButtons(true, cover: cover)
            .placingOwnButton(.dislike, at: .slot(.header))
        #expect(!previous.minimal)
        let saved = Controls.decode(previous.settingMinimal(true).encoded())
        #expect(saved.minimal)
        #expect(saved.settingMinimal(false) == previous)
        #expect(saved.resolvedLayout(cover: cover) == previous.resolvedLayout(cover: cover))
        #expect(Controls.default.settingMinimal(true).settingMinimal(false).encoded().isEmpty)
    }

    @Test func minimalLyricsProvidesTwoWayPagingWithoutEnablingTheCarousel() {
        let controls = Controls.default.settingMinimal(true)
        #expect(Controls.default.pagingConfiguration(carousel: nil) == nil)
        #expect(controls.pagingConfiguration(carousel: nil)?.pages == [.panel(.lyrics), .player])
        #expect(controls.settingMinimal(false).pagingConfiguration(carousel: nil) == nil)
    }

    @Test func minimalLyricsKeepsConfiguredSideAndOtherPagesInOrder() {
        let controls = Controls.default.settingMinimal(true)
        let saved = NowPlayingCarouselConfiguration(leading: [.stage], trailing: [.sound, .lyrics, .explore])
        let visible = controls.pagingConfiguration(carousel: saved)
        #expect(visible?.pages == [.panel(.stage), .player, .panel(.lyrics), .panel(.sound), .panel(.explore)])
        #expect(controls.settingMinimal(false).pagingConfiguration(carousel: saved)?.trailing == [.sound, .lyrics, .explore])
        #expect(controls.pagingConfiguration(carousel: .default)?.leading == [.lyrics, .sound, .explore])
    }

    @Test func minimalLyricsNeverDisplacesAnExistingPanelOnAFullSide() {
        let saved = NowPlayingCarouselConfiguration(leading: [.sound, .stage, .upNext, .explore], trailing: [.comments])
        let visible = Controls.default.settingMinimal(true).pagingConfiguration(carousel: saved)
        #expect(visible?.leading == saved.leading)
        #expect(visible?.trailing == [.lyrics, .comments])
    }

    @Test func minimalLyricsSlotsDefaultToHeaderShareAndSingAlongAndRoundTrip() {
        let controls = Controls.default.settingMinimal(true)
        #expect(controls.minimalSlotsAreDefault)
        #expect(controls.minimalChoice(in: .topPrimary) == .followHeader)
        #expect(controls.minimalChoice(in: .topSecondary) == .action(.share))
        #expect(controls.minimalChoice(in: .bottomPrimary) == .action(.singAlong))
        #expect(controls.minimalChoice(in: .bottomSecondary) == .empty)
        #expect(controls.minimalActions(header: .like) == [
            .topPrimary: .like,
            .topSecondary: .share,
            .bottomPrimary: .singAlong,
        ])
        // 封面歌名旁摆的是歌词键时,精简歌词上第一格空着;隔空播放与全屏效果均可放入精简槽位。
        #expect(controls.minimalActions(header: .lyrics)[.topPrimary] == nil)
        #expect(controls.minimalActions(header: .airPlay)[.topPrimary] == .airPlay)
        #expect(controls.minimalActions(header: .fullScreen)[.topPrimary] == .fullScreen)
    }

    @Test func minimalLyricsSlotsSwapDeduplicateAndResetWithoutTurningMinimalOff() {
        let base = Controls.default.settingMinimal(true)
            .placingMinimal(.action(.queue), in: .bottomSecondary)
        #expect(!base.minimalSlotsAreDefault)
        #expect(base.minimalActions(header: .like)[.bottomSecondary] == .queue)
        #expect(Controls.decode(base.encoded()) == base)

        // 把已经在底部第一格的伴唱选到顶部第二格:两格自动对调(分享挪到底部第一格)。
        let swapped = base.placingMinimal(.action(.singAlong), in: .topSecondary)
        #expect(swapped.minimalChoice(in: .topSecondary) == .action(.singAlong))
        #expect(swapped.minimalChoice(in: .bottomPrimary) == .action(.share))

        // 「跟歌名旁」只能放顶部两格,不能挪到底部;歌词键不放进精简歌词页。
        #expect(!Controls.allowsFollowingHeader(in: .bottomPrimary))
        #expect(!swapped.canPlaceMinimal(.followHeader, in: .bottomSecondary))
        #expect(swapped.placingMinimal(.followHeader, in: .bottomSecondary) == swapped)
        #expect(!swapped.canPlaceMinimal(.action(.lyrics), in: .topPrimary))
        #expect(swapped.placingMinimal(.action(.lyrics), in: .topPrimary) == swapped)

        // 封面歌名旁也改成分享时,同一颗按钮只保留靠前的一格,不重复出现。
        let deduped = Controls.default.settingMinimal(true).minimalActions(header: .share)
        #expect(deduped[.topPrimary] == .share)
        #expect(deduped[.topSecondary] == nil)

        // 恢复默认按钮只还原精简槽位,不把「精简播放控件」开关本身关掉。
        let reset = swapped.resettingMinimalSlots()
        #expect(reset.minimal)
        #expect(reset.minimalSlotsAreDefault)
        #expect(reset == Controls.default.settingMinimal(true))
    }
}

@Suite struct NowPlayingImmersiveLyricsControlsTests {
    typealias Controls = NowPlayingImmersiveLyricsControls

    @Test func defaultTopSlotFollowsTheHeader() {
        #expect(Controls.decode("") == .default)
        #expect(Controls.default.encoded() == "")
        #expect(Controls.default.choice(in: .topPrimary) == .followHeader)
        #expect(Controls.default.choice(in: .topSecondary) == .empty)
        #expect(Controls.default.actions(header: .like) == [.topPrimary: .like])
        // 和原来一样:歌名旁放的是歌词、全屏或隔空播放时,全屏歌词上那一格空着。
        #expect(Controls.default.actions(header: .airPlay).isEmpty)
        #expect(Controls.default.actions(header: .lyrics).isEmpty)
        #expect(Controls.default.actions(header: nil).isEmpty)
    }

    @Test func dockEdgesTakeTogglesAndRoundTrip() {
        let controls = Controls.default
            .placing(.action(.shuffle), in: .dockLeading)
            .placing(.action(.repeatMode), in: .dockTrailing)
        #expect(controls.actions(header: .like) == [
            .topPrimary: .like, .dockLeading: .shuffle, .dockTrailing: .repeatMode,
        ])
        #expect(Controls.decode(controls.encoded()) == controls)
    }

    @Test func placingAPlacedActionSwapsAndFollowingStaysOnTop() {
        let controls = Controls.default.placing(.action(.queue), in: .dockLeading)
        let swapped = controls.placing(.action(.queue), in: .topPrimary)
        #expect(swapped.choice(in: .topPrimary) == .action(.queue))
        // 「跟歌名旁」挪不到底部,那一格空出来。
        #expect(swapped.choice(in: .dockLeading) == .empty)
        #expect(!Controls.default.canPlace(.followHeader, in: .dockTrailing))
        #expect(Controls.default.placing(.followHeader, in: .dockTrailing) == .default)
        #expect(!Controls.default.canPlace(.action(.lyrics), in: .topSecondary))
        #expect(!Controls.default.canPlace(.action(.fullScreen), in: .dockLeading))
    }

    @Test func theSameButtonShowsOnlyOnce() {
        let controls = Controls.default.placing(.action(.like), in: .topSecondary)
        #expect(controls.actions(header: .like) == [.topPrimary: .like])
        #expect(controls.actions(header: .dislike) == [.topPrimary: .dislike, .topSecondary: .like])
    }

    @Test func unknownNamesSurviveEditsElsewhere() {
        let raw = #"{"slots":{"topSecondary":"futureButton"}}"#
        let controls = Controls.decode(raw).placing(.action(.shuffle), in: .dockLeading)
        #expect(controls.encoded().contains("futureButton"))
        #expect(controls.choice(in: .topSecondary) == .empty)
    }

    @Test func configuredSurfaceDrivesTheMenu() {
        let layout = NowPlayingControlLayout.default
        #expect(layout.menuFallback(on: .configuredImmersiveLyrics(visible: [])) == [.like])
        #expect(layout.menuFallback(on: .configuredImmersiveLyrics(visible: [.like])).isEmpty)
        #expect(layout.menuSuppressed(on: .configuredImmersiveLyrics(visible: [.sleepTimer])) == [.sleepTimer])
    }

    @Test func orientationGoesOnEverySlotAndFollowsTheHeader() {
        #expect(Controls.allows(.orientation))
        for slot in Controls.Slot.allCases {
            #expect(Controls.default.canPlace(.action(.orientation), in: slot))
        }
        let controls = Controls.default.placing(.action(.orientation), in: .dockTrailing)
        #expect(controls.actions(header: .like) == [.topPrimary: .like, .dockTrailing: .orientation])
        #expect(Controls.decode(controls.encoded()) == controls)
        #expect(Controls.default.actions(header: .orientation) == [.topPrimary: .orientation])
        let layout = NowPlayingControlLayout.default
        #expect(layout.menuFallback(on: .configuredImmersiveLyrics(visible: [.like]), orientationAvailable: true)
            == [.orientation])
        #expect(layout.menuFallback(on: .configuredImmersiveLyrics(visible: [.like, .orientation]), orientationAvailable: true)
            .isEmpty)
    }
}

@Suite struct NowPlayingEffectPlayerControlsTests {
    typealias Controls = NowPlayingEffectPlayerControls

    @Test func defaultKeepsTheQueueButton() {
        #expect(Controls.decode("") == .default)
        #expect(Controls.default.encoded() == "")
        #expect(Controls.default.actions == [.topTrailing: .queue])
    }

    @Test func pillEdgesAndSwapping() {
        let controls = Controls.default
            .placing(.like, in: .pillLeading)
            .placing(.queue, in: .pillTrailing)
        #expect(controls.action(in: .pillLeading) == .like)
        #expect(controls.action(in: .pillTrailing) == .queue)
        #expect(controls.action(in: .topTrailing) == nil)
        #expect(Controls.decode(controls.encoded()) == controls)
        #expect(controls.placing(.queue, in: .topTrailing).placing(nil, in: .pillLeading).isDefault)
    }

    @Test func pageChangingActionsAreRejected() {
        for action in [NowPlayingControlAction.lyrics, .fullScreen, .cast] {
            #expect(!Controls.allows(action))
            #expect(Controls.default.placing(action, in: .pillLeading) == .default)
            #expect(Controls.default.placing(action, in: .bottomRowLeading) == .default)
        }
    }

    /// 卡拉OK 点了先收起全屏再打开,可以放进全屏效果页。
    @Test func karaokeCanBePlaced() {
        #expect(Controls.allows(.karaoke))
        let controls = Controls.default.placing(.karaoke, in: .pillTrailing)
        #expect(controls.action(in: .pillTrailing) == .karaoke)
        #expect(Controls.decode(controls.encoded()) == controls)
    }

    /// 加这两格之前存下的配置照旧读出来:原来那几格不变,新的两格空着,不出那一排,再编码也不多出键。
    @Test func configurationsSavedBeforeTheBottomRowStillDecode() {
        let raw = #"{"slots":{"pillLeading":"like","pillTrailing":"sleepTimer","topTrailing":""}}"#
        let controls = Controls.decode(raw)
        #expect(controls.actions == [.pillLeading: .like, .pillTrailing: .sleepTimer])
        #expect(controls.action(in: .topTrailing) == nil)
        #expect(controls.action(in: .bottomRowLeading) == nil)
        #expect(controls.action(in: .bottomRowTrailing) == nil)
        #expect(!controls.hasBottomRow)
        #expect(controls.encoded() == raw)

        let defaults = Controls.decode(#"{"slots":{"pillLeading":"share"}}"#)
        #expect(defaults.actions == [.topTrailing: .queue, .pillLeading: .share])
        #expect(!defaults.hasBottomRow)
        #expect(!Controls.default.hasBottomRow)
    }

    @Test func bottomRowSlotsPlaceSwapAndClear() {
        let controls = Controls.default
            .placing(.karaoke, in: .bottomRowLeading)
            .placing(.equalizer, in: .bottomRowTrailing)
        #expect(controls.hasBottomRow)
        #expect(controls.action(in: .bottomRowLeading) == .karaoke)
        #expect(controls.action(in: .bottomRowTrailing) == .equalizer)
        #expect(controls.action(in: .topTrailing) == .queue)
        #expect(Controls.decode(controls.encoded()) == controls)

        // 选已经在别处的按钮,两格对调。
        let swapped = controls.placing(.queue, in: .bottomRowLeading)
        #expect(swapped.action(in: .bottomRowLeading) == .queue)
        #expect(swapped.action(in: .topTrailing) == .karaoke)

        // 两格都清空就没有那一排了,也回到默认。
        let cleared = controls.placing(nil, in: .bottomRowLeading).placing(nil, in: .bottomRowTrailing)
        #expect(!cleared.hasBottomRow)
        #expect(cleared.isDefault)
        #expect(cleared.encoded() == "")
    }

    /// 同一个按钮被写进两格(别的设备同步来的)时只留前面那格:原来的几格排在新的两格前面。
    @Test func duplicatesKeepTheEarlierSlot() {
        let raw = #"{"slots":{"bottomRowLeading":"like","pillLeading":"like"}}"#
        let controls = Controls.decode(raw)
        #expect(controls.action(in: .pillLeading) == .like)
        #expect(controls.action(in: .bottomRowLeading) == nil)
        #expect(!controls.hasBottomRow)
    }

    /// 横竖屏切换转的是这一页本身,可以放;平板这类不能手动转的画布上那一格当作空着。
    @Test func orientationCanBePlacedAndIsRemovedWhereItCannotRotate() {
        #expect(Controls.allows(.orientation))
        let controls = Controls.default.placing(.orientation, in: .bottomRowTrailing)
        #expect(controls.action(in: .bottomRowTrailing) == .orientation)
        #expect(controls.hasBottomRow)
        #expect(Controls.decode(controls.encoded()) == controls)
        let removed = controls.removing(.orientation)
        #expect(removed.action(in: .bottomRowTrailing) == nil)
        #expect(!removed.hasBottomRow)
        #expect(removed.action(in: .topTrailing) == .queue)
        #expect(Controls.default.removing(.orientation) == .default)
        let twice = Controls.decode(#"{"slots":{"pillLeading":"orientation","topTrailing":"orientation"}}"#)
        #expect(twice.removing(.orientation).actions.isEmpty)
    }
}

@Suite struct NowPlayingRadioControlLayoutTests {
    typealias Layout = NowPlayingRadioControlLayout

    @Test func defaultShowsEverythingInTheOriginalOrder() {
        #expect(Layout.decode("") == .default)
        #expect(Layout.default.encoded() == "")
        #expect(Layout.default.visibleItems == [.airPlay, .info, .share, .history, .sleepTimer, .orientation])
        #expect(Layout.default.showsVolumeBar)
    }

    @Test func itemsCanBeHiddenAndMovedIncludingAirPlay() {
        let layout = Layout.default
            .settingItem(.info, shown: false)
            .settingItem(.airPlay, shown: false)
            .movingItems(fromOffsets: IndexSet(integer: 4), toOffset: 0)
        #expect(layout.visibleItems == [.sleepTimer, .share, .history, .orientation])
        #expect(!layout.isShown(.airPlay))
        #expect(Layout.decode(layout.encoded()) == layout)
        #expect(layout.settingItem(.airPlay, shown: true).visibleItems == [.sleepTimer, .airPlay, .share, .history, .orientation])
    }

    @Test func volumeBarAndMissingItems() {
        let layout = Layout.default.settingShowsVolumeBar(false)
        #expect(!Layout.decode(layout.encoded()).showsVolumeBar)
        let partial = Layout.decode(#"{"order":["history","airPlay","nope"]}"#)
        #expect(partial.order == [.history, .sleepTimer, .voiceBoost, .orientation, .airPlay, .info, .share])
    }

    /// 横竖屏切换默认摆在这一排末尾(电台页没有「更多」可补);关掉记在 hidden 里,
    /// 加这一项之前存下的配置读出来它也摆着。
    @Test func orientationIsShownByDefault() {
        #expect(Layout.default.order.last == .orientation)
        #expect(Layout.default.isShown(.orientation))
        let off = Layout.default.settingItem(.orientation, shown: false)
        #expect(off.visibleItems == [.airPlay, .info, .share, .history, .sleepTimer])
        #expect(!off.isDefault)
        #expect(off.encoded() == #"{"hidden":["orientation"]}"#)
        #expect(Layout.decode(off.encoded()) == off)
        #expect(off.settingItem(.orientation, shown: true).encoded() == "")
        let old = Layout.decode(#"{"hidden":["info"]}"#)
        #expect(old.isShown(.orientation))
        #expect(old.visibleItems == [.airPlay, .share, .history, .sleepTimer, .orientation])
        #expect(old.encoded() == #"{"hidden":["info"]}"#)
    }

    @Test func voiceBoostIsHiddenByDefaultAndOptInPersistsInShown() throws {
        #expect(Layout.defaultHidden == [.voiceBoost])
        #expect(!Layout.default.isShown(.voiceBoost))
        #expect(!Layout.decode(#"{"hidden":["info"]}"#).isShown(.voiceBoost))

        let enabled = Layout.default.settingItem(.voiceBoost, shown: true)
        #expect(enabled.isShown(.voiceBoost))
        #expect(enabled.visibleItems == [.airPlay, .info, .share, .history, .sleepTimer, .voiceBoost, .orientation])
        #expect(enabled.encoded() == #"{"shown":["voiceBoost"]}"#)
        #expect(Layout.decode(enabled.encoded()) == enabled)
        #expect(enabled.settingItem(.voiceBoost, shown: false).encoded() == "")

        let suite = "NowPlayingRadioControlLayoutTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(!Layout.isVoiceBoostControlShown(in: defaults))
        defaults.set(enabled.encoded(), forKey: Layout.storageKey)
        #expect(Layout.isVoiceBoostControlShown(in: defaults))
    }
}
