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
        // 全屏保持 520pt 上限
        #expect(Policy.coverSide(surfaceHeight: 960, isWindowFullScreen: true, showsCoverTransport: true) == 520)
    }
}
