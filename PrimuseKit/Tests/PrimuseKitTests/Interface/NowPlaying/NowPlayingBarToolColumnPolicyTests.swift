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


    // MARK: 那一列排在哪儿

    @Test("外屏竖握:对准摄像头中线,从竖排状态栏下面往下排到底部安全区之上")
    func columnFrameOuterPortrait() {
        let occlusions: [OcclusionAvoidancePolicy.Region] = [
            .init(x: 382, y: 0, width: 84, height: 170),
            .init(x: 399.7, y: 29.3, width: 37, height: 37),
        ]
        let frame = Policy.columnFrame(
            isRight: true, barWidth: 84, width: 466, height: 678,
            occlusions: occlusions, topInset: 0, bottomInset: 20
        )
        #expect(abs(frame.centerX - 418.2) < 0.001)
        #expect(frame.segment.minY == 182)
        #expect(frame.segment.maxY == 646)
        #expect(!frame.segment.alignsToBottom)
    }

    @Test("外屏横握摄像头在右下角的那个方向:贴着遮挡区往上排;没有遮挡区时在竖栏正中")
    func columnFrameBottomOcclusionAndFallback() {
        let bottom = Policy.columnFrame(
            isRight: true, barWidth: 84, width: 678, height: 466,
            occlusions: [.init(x: 594, y: 384, width: 84, height: 82), .init(x: 617.5, y: 405, width: 37, height: 37)],
            topInset: 0, bottomInset: 0
        )
        #expect(bottom.segment.alignsToBottom)
        #expect(bottom.segment.maxY == 372)
        let none = Policy.columnFrame(
            isRight: false, barWidth: 84, width: 678, height: 466, occlusions: [], topInset: 0, bottomInset: 20
        )
        #expect(none.centerX == 42)
        #expect(none.segment.minY == 12)
        // 竖栏比 60 还窄时按 60 算那一条。
        #expect(Policy.columnFrame(isRight: true, barWidth: 0, width: 400, height: 800, occlusions: [],
                                   topInset: 0, bottomInset: 0).centerX == 370)
    }

    @Test("音乐中间那一组最多几颗:整列按 34 排,扣掉上下两组")
    func musicMiddleLimit() {
        // (450 - 24 - 24) / 34 = 11 颗,上面三颗、下面投放 + 更多两颗。
        #expect(Policy.musicMiddleLimit(segmentLength: 450, navigationCount: 3, showsAirPlay: true) == 6)
        #expect(Policy.musicMiddleLimit(segmentLength: 450, navigationCount: 1, showsAirPlay: false) == 9)
        #expect(Policy.musicMiddleLimit(segmentLength: 60, navigationCount: 3, showsAirPlay: true) == 0)
        #expect(Policy.musicMiddleLimit(segmentLength: .infinity, navigationCount: 3, showsAirPlay: true) == 0)
    }
}
