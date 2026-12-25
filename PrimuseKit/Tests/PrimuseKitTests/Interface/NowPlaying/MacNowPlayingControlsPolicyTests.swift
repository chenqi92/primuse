import CoreGraphics
import Testing
@testable import PrimuseKit

@Suite("Mac now-playing controls policy")
struct MacNowPlayingControlsPolicyTests {
    private typealias Policy = MacNowPlayingControlsPolicy

    @Test("Windowed player with bottom bar avoids duplicating bar and titlebar controls")
    func windowedWithBottomBar() {
        let state = Policy.visibility(
            isWindowFullScreen: false,
            isPlaybackBarInWindow: true,
            isLiveRadio: false,
            showsVolumeBarPreference: true,
            isCasting: true
        )
        #expect(!state.showsCoverTransport)
        #expect(!state.showsFloatingSearch)
        #expect(!state.showsFloatingLyricsToggle)
        #expect(state.showsFloatingClose)
        #expect(!state.showsFloatingQueue)
        #expect(!state.showsFloatingCast)
        #expect(!state.showsFloatingFullScreenEntry)
        #expect(!state.showsVolumePill)
        #expect(!state.showsStandaloneAudioOutputButton)
    }

    @Test("Detaching bottom bar to desktop lyrics moves transport under cover and promotes non-duplicate bar actions")
    func windowedWithoutBottomBar() {
        let withVolumeBar = Policy.visibility(
            isWindowFullScreen: false,
            isPlaybackBarInWindow: false,
            isLiveRadio: false,
            showsVolumeBarPreference: true,
            isCasting: false
        )
        #expect(withVolumeBar.showsCoverTransport)
        #expect(!withVolumeBar.showsFloatingSearch)
        #expect(!withVolumeBar.showsFloatingLyricsToggle)
        #expect(withVolumeBar.showsFloatingClose)
        #expect(withVolumeBar.showsFloatingQueue)
        #expect(!withVolumeBar.showsFloatingCast)
        #expect(withVolumeBar.showsFloatingFullScreenEntry)
        #expect(withVolumeBar.showsVolumePill)
        #expect(!withVolumeBar.showsStandaloneAudioOutputButton)

        let withoutVolumeBarAndCasting = Policy.visibility(
            isWindowFullScreen: false,
            isPlaybackBarInWindow: false,
            isLiveRadio: false,
            showsVolumeBarPreference: false,
            isCasting: true
        )
        #expect(withoutVolumeBarAndCasting.showsCoverTransport)
        #expect(withoutVolumeBarAndCasting.showsFloatingCast)
        #expect(!withoutVolumeBarAndCasting.showsVolumePill)
        #expect(withoutVolumeBarAndCasting.showsStandaloneAudioOutputButton)
    }

    @Test("Full-screen player keeps search and queue without windowed close or duplicate full-screen entry")
    func fullScreenVisibility() {
        let state = Policy.visibility(
            isWindowFullScreen: true,
            isPlaybackBarInWindow: true,
            isLiveRadio: false,
            showsVolumeBarPreference: true,
            isCasting: true
        )
        #expect(state.showsCoverTransport)
        #expect(state.showsFloatingSearch)
        #expect(!state.showsFloatingLyricsToggle)
        #expect(!state.showsFloatingClose)
        #expect(state.showsFloatingQueue)
        #expect(state.showsFloatingCast)
        #expect(!state.showsFloatingFullScreenEntry)
        #expect(state.showsVolumePill)
        #expect(!state.showsStandaloneAudioOutputButton)
    }

    @Test("Live radio keeps its dedicated transport while still exposing volume and full-screen entry when bar detaches")
    func liveRadioVisibility() {
        let detached = Policy.visibility(
            isWindowFullScreen: false,
            isPlaybackBarInWindow: false,
            isLiveRadio: true,
            showsVolumeBarPreference: true,
            isCasting: false
        )
        #expect(!detached.showsCoverTransport)
        #expect(!detached.showsFloatingSearch)
        #expect(!detached.showsFloatingQueue)
        #expect(detached.showsFloatingFullScreenEntry)
        #expect(detached.showsVolumePill)
        #expect(detached.showsFloatingClose)
    }

    @Test("Cover side stays 380pt at standard window height and shrinks gracefully in short windows")
    func coverSideAdaptation() {
        // 默认 820pt 窗口扣掉 48pt 标题栏后 surfaceHeight = 772pt
        #expect(Policy.coverSide(surfaceHeight: 772, isWindowFullScreen: false, showsCoverTransport: false) == 380)
        #expect(Policy.coverSide(surfaceHeight: 772, isWindowFullScreen: false, showsCoverTransport: true) == 380)
        // 矮窗口（例如 640pt 可用高）下按内联控制留白收缩但保底 220pt
        #expect(Policy.coverSide(surfaceHeight: 640, isWindowFullScreen: false, showsCoverTransport: true) == 268)
        #expect(Policy.coverSide(surfaceHeight: 500, isWindowFullScreen: false, showsCoverTransport: true) == 220)
        // 13" MacBook Air (~860pt) 与 14" MacBook Pro (~949pt) 全屏双栏按真实左栏开销留白，不裁切封面与主传输键
        #expect(Policy.coverSide(surfaceHeight: 860, isWindowFullScreen: true, showsCoverTransport: true) == 320)
        #expect(Policy.coverSide(surfaceHeight: 949, isWindowFullScreen: true, showsCoverTransport: true) == 409)
        // 极矮全屏保底 240pt；无封面传输条时多留给封面空间
        #expect(Policy.coverSide(surfaceHeight: 700, isWindowFullScreen: true, showsCoverTransport: true) == 240)
        #expect(Policy.coverSide(surfaceHeight: 860, isWindowFullScreen: true, showsCoverTransport: false) == 420)
        // 大屏全屏保持 520pt 上限
        #expect(Policy.coverSide(surfaceHeight: 1080, isWindowFullScreen: true, showsCoverTransport: true) == 520)
        #expect(Policy.coverSide(surfaceHeight: 0, isWindowFullScreen: true, showsCoverTransport: true) == 520)
    }

    @Test("Wide windows keep the standard 380pt cover column and leading inset")
    func columnLayoutWide() {
        let layout = Policy.columnLayout(surfaceWidth: 1100, isWindowFullScreen: false)
        #expect(!layout.isSingleColumn)
        #expect(layout.artworkColumnWidth == 380)
        #expect(layout.leadingPadding(floatingControlsReserve: 284) == 56)
        // 按钮排伸进封面栏时左边留白往回收,最多一半
        #expect(layout.leadingPadding(floatingControlsReserve: 700) == 28)
    }

    @Test("Narrowing gives up leading inset, then cover width, so the side pane keeps 280pt")
    func columnLayoutNarrowing() {
        for width in stride(from: CGFloat(644), through: 1400, by: 4) {
            let layout = Policy.columnLayout(surfaceWidth: width, isWindowFullScreen: false)
            #expect(!layout.isSingleColumn)
            let leading = layout.leadingPadding(floatingControlsReserve: 284)
            let sidePane = width - leading - layout.artworkColumnWidth - layout.columnSpacing - layout.trailingPadding
            #expect(sidePane >= 280, "surface \(width)")
            #expect(layout.artworkColumnWidth >= 240 && layout.artworkColumnWidth <= 380)
        }
        // 1320 宽窗口、220 侧栏、开着待播(720pt):封面栏 316,歌词 280
        let queueOpen = Policy.columnLayout(surfaceWidth: 720, isWindowFullScreen: false)
        #expect(queueOpen.artworkColumnWidth == 316)
        #expect(queueOpen.leadingPadding(floatingControlsReserve: 284) == 28)
    }

    @Test("Below the two-column minimum the player shows one pane at a time")
    func columnLayoutSingle() {
        // 1180 到 960 宽窗口、220 侧栏、开着待播
        for width: CGFloat in [580, 510, 450, 400, 360] {
            let layout = Policy.columnLayout(surfaceWidth: width, isWindowFullScreen: false)
            #expect(layout.isSingleColumn, "surface \(width)")
            #expect(layout.leadingPadding(floatingControlsReserve: 284) == layout.trailingPadding)
            #expect(layout.artworkColumnWidth == min(380, width - 48))
            #expect(layout.showsArtwork(sidePaneSelected: false) && !layout.showsSidePane(sidePaneSelected: false))
            #expect(!layout.showsArtwork(sidePaneSelected: true) && layout.showsSidePane(sidePaneSelected: true))
        }
        #expect(Policy.columnLayout(surfaceWidth: 643, isWindowFullScreen: false).isSingleColumn)
        let twoColumns = Policy.columnLayout(surfaceWidth: 644, isWindowFullScreen: false)
        #expect(twoColumns.showsArtwork(sidePaneSelected: true) && twoColumns.showsSidePane(sidePaneSelected: false))
        // 还没量到宽度时按标准两栏
        #expect(Policy.columnLayout(surfaceWidth: 0, isWindowFullScreen: false).artworkColumnWidth == 380)
    }

    @Test("Full screen keeps 520pt cover until the side pane would drop under 360pt")
    func columnLayoutFullScreen() {
        #expect(Policy.columnLayout(surfaceWidth: 1512, isWindowFullScreen: true).artworkColumnWidth == 520)
        let withQueue = Policy.columnLayout(surfaceWidth: 1060, isWindowFullScreen: true)
        #expect(!withQueue.isSingleColumn)
        #expect(withQueue.artworkColumnWidth == 470)
        #expect(Policy.columnLayout(surfaceWidth: 900, isWindowFullScreen: true).isSingleColumn)
    }
}
