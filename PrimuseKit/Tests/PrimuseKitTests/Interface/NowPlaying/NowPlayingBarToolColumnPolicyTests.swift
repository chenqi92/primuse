import Testing
@testable import PrimuseKit

@Suite("竖栏按钮列")
struct NowPlayingBarToolColumnPolicyTests {
    private typealias Policy = NowPlayingBarToolColumnPolicy

    @Test("没有系统竖栏时不排那一列,也不让位;开关怎么拨都一样")
    func noVerticalBar() {
        for enabled in [true, false] {
            #expect(Policy.placement(in: .init(verticalBar: nil), isEnabled: enabled) == .unplaced)
            #expect(Policy.placement(in: .init(verticalBar: nil, usesLandscapeSkeleton: true), isEnabled: enabled) == .unplaced)
            #expect(Policy.placement(in: .init(verticalBar: nil, arrangement: .split), isEnabled: enabled) == .unplaced)
        }
    }

    @Test("外屏竖握:开着时那一列排在竖栏那侧;关掉时不排,播放器照旧让开那一侧")
    func outerPortrait() {
        let context = Policy.Context(verticalBar: .trailing)
        let on = Policy.placement(in: context, isEnabled: true)
        #expect(on == .init(column: .trailing, keepsClearOf: .trailing))
        #expect(on.offersToggle)
        let off = Policy.placement(in: context, isEnabled: false)
        #expect(off == .init(column: nil, keepsClearOf: .trailing))
        // 关掉以后「更多」里照样有这个开关,能再打开。
        #expect(off.offersToggle)
    }

    @Test("外屏横握与内屏收起右栏走横屏骨架,竖栏在哪侧就排在哪侧")
    func landscapeSkeleton() {
        let context = Policy.Context(
            verticalBar: .leading,
            usesLandscapeSkeleton: true,
            landscapeMode: .standardLyrics,
            layoutMode: .compactLandscape
        )
        #expect(Policy.placement(in: context, isEnabled: true) == .init(column: .leading, keepsClearOf: .leading))
        #expect(Policy.placement(in: context, isEnabled: false) == .init(column: nil, keepsClearOf: .leading))
    }

    @Test("内屏摊平分栏排那一列,桌面半折不排、也不给开关")
    func innerArrangements() {
        #expect(Policy.placement(in: .init(verticalBar: .trailing, arrangement: .split), isEnabled: true).column == .trailing)
        #expect(Policy.placement(in: .init(verticalBar: .trailing, arrangement: .split), isEnabled: false)
            == .init(column: nil, keepsClearOf: .trailing))
        let tabletop = Policy.placement(in: .init(verticalBar: .trailing, arrangement: .tabletop), isEnabled: true)
        #expect(tabletop == .unplaced)
        #expect(!tabletop.offersToggle)
    }

    @Test("电台、全屏效果、全屏歌词各有自己的控件,不排那一列,也不给开关")
    func ownControls() {
        let cases: [Policy.Context] = [
            .init(verticalBar: .trailing, isLiveRadio: true),
            .init(verticalBar: .trailing, isFullscreenPlayerPresented: true),
            .init(verticalBar: .trailing, showsImmersiveLyrics: true),
            .init(verticalBar: .leading, showsImmersiveLyrics: true, usesLandscapeSkeleton: true, layoutMode: .compactLandscape),
            .init(verticalBar: .trailing, isLiveRadio: true, arrangement: .split),
        ]
        for context in cases {
            #expect(Policy.placement(in: context, isEnabled: true) == .unplaced)
            #expect(!Policy.placement(in: context, isEnabled: false).offersToggle)
        }
    }

    @Test("MV:横屏放着画面时整屏是视频不排;画面还没放出来时照竖版排")
    func musicVideo() {
        let playing = Policy.Context(verticalBar: .leading, landscapeMode: .musicVideo, layoutMode: .compactLandscape, showsMusicVideoPicture: true)
        #expect(Policy.placement(in: playing, isEnabled: true) == .unplaced)
        let preparing = Policy.Context(verticalBar: .leading, landscapeMode: .musicVideo, layoutMode: .compactLandscape)
        #expect(Policy.placement(in: preparing, isEnabled: true).column == .leading)
        #expect(Policy.placement(in: preparing, isEnabled: false) == .init(column: nil, keepsClearOf: .leading))
    }

    @Test("骨架之外的横屏歌词、宽横屏不排")
    func otherLandscapes() {
        #expect(Policy.placement(in: .init(verticalBar: .trailing, landscapeMode: .standardLyrics, layoutMode: .wideLandscape), isEnabled: true) == .unplaced)
        #expect(Policy.placement(in: .init(verticalBar: .trailing, landscapeMode: .immersiveLyrics, layoutMode: .compactLandscape), isEnabled: true) == .unplaced)
        #expect(Policy.placement(in: .init(verticalBar: .trailing, layoutMode: .wideLandscape), isEnabled: true) == .unplaced)
    }

    @Test("开关默认打开,键名不带点号,随同步走")
    func preference() {
        #expect(Policy.enabledByDefault)
        #expect(Policy.preferenceKeys == [Policy.storageKey])
        #expect(!Policy.storageKey.contains("."))
    }
}
