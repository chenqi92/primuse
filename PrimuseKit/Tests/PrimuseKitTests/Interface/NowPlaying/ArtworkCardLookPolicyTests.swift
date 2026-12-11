import Testing
@testable import PrimuseKit

@Suite("Artwork card look policy")
struct ArtworkCardLookPolicyTests {
    @Test("Soft is the default and unknown stored values fall back to it")
    func defaultLook() {
        #expect(NowPlayingArtworkCardLook.defaultValue == .soft)
        #expect(NowPlayingArtworkCardLook(storedValue: "") == .soft)
        #expect(NowPlayingArtworkCardLook(storedValue: "neon") == .soft)
        #expect(NowPlayingArtworkCardLook(storedValue: "classic") == .classic)
        #expect(NowPlayingArtworkCardLook(storedValue: "soft") == .soft)
        #expect(NowPlayingArtworkCardLook.floatsByDefault)
    }

    @Test("Preference keys carry no dots and both are synced")
    func preferenceKeys() {
        let keys = NowPlayingArtworkCardLook.preferenceKeys
        #expect(keys == [NowPlayingArtworkCardLook.storageKey, NowPlayingArtworkCardLook.floatsStorageKey])
        let dotted = keys.filter { $0.contains(".") }
        #expect(dotted.isEmpty)
    }

    @Test("Only soft card slots get the soft treatment")
    func emphasisFollowsStyleAndSlot() {
        #expect(ArtworkCardLookPolicy.emphasis(look: .soft, isCardSlot: true, fillsSlot: false, isMusicVideo: false) == 1)
        // 经典:一律不画。
        #expect(ArtworkCardLookPolicy.emphasis(look: .classic, isCardSlot: true, fillsSlot: false, isMusicVideo: false) == 0)
        // 铺满、歌词小封面、MV:不画。
        #expect(ArtworkCardLookPolicy.emphasis(look: .soft, isCardSlot: true, fillsSlot: true, isMusicVideo: false) == 0)
        #expect(ArtworkCardLookPolicy.emphasis(look: .soft, isCardSlot: false, fillsSlot: false, isMusicVideo: false) == 0)
        #expect(ArtworkCardLookPolicy.emphasis(look: .soft, isCardSlot: true, fillsSlot: false, isMusicVideo: true) == 0)
    }

    @Test("Glow replaces the black shadow on the card and hands it back on the way to the lyrics thumbnail")
    func shadowAndGlowCrossOver() {
        let spec = ArtworkCardSoftLookSpec.spec(isLight: false)
        #expect(ArtworkCardLookPolicy.classicShadowOpacity(0.3, emphasis: 1) == 0)
        #expect(ArtworkCardLookPolicy.classicShadowOpacity(0.3, emphasis: 0) == 0.3)
        #expect(abs(ArtworkCardLookPolicy.classicShadowOpacity(0.3, emphasis: 0.5) - 0.15) < 0.0001)
        #expect(ArtworkCardLookPolicy.glowOpacity(spec: spec, emphasis: 1) == spec.glowOpacity)
        #expect(ArtworkCardLookPolicy.glowOpacity(spec: spec, emphasis: 0) == 0)
        // 插值越界、算出 NaN 时都收在 0…1 里。
        #expect(ArtworkCardLookPolicy.glowOpacity(spec: spec, emphasis: 1.4) == spec.glowOpacity)
        #expect(ArtworkCardLookPolicy.glowOpacity(spec: spec, emphasis: .nan) == 0)
    }

    @Test("Floating runs only while playing on an awake, settled soft card")
    func floatingConditions() {
        func floats(
            look: NowPlayingArtworkCardLook = .soft,
            enabled: Bool = true,
            emphasis: Double = 1,
            playing: Bool = true,
            awake: Bool = true,
            reduceMotion: Bool = false
        ) -> Bool {
            ArtworkCardLookPolicy.floats(
                look: look,
                floatsEnabled: enabled,
                emphasis: emphasis,
                isPlaying: playing,
                isSurfaceAwake: awake,
                reduceMotion: reduceMotion
            )
        }
        #expect(floats())
        #expect(!floats(look: .classic))
        #expect(!floats(enabled: false))
        // 飞向歌词小封面途中、停在铺满或小封面位:不浮动。
        #expect(!floats(emphasis: 0.5))
        #expect(!floats(emphasis: 0))
        // 暂停时停住。
        #expect(!floats(playing: false))
        // 播放页收起休眠、被弹出页盖住、退到后台。
        #expect(!floats(awake: false))
        // 系统打开减弱动态效果。
        #expect(!floats(reduceMotion: true))
    }

    @Test("The edge sheen runs only while playing on an awake, settled soft card, whatever the float switch says")
    func sheenConditions() {
        func sweeps(
            look: NowPlayingArtworkCardLook = .soft,
            emphasis: Double = 1,
            playing: Bool = true,
            awake: Bool = true,
            reduceMotion: Bool = false
        ) -> Bool {
            ArtworkCardLookPolicy.sweeps(
                look: look, emphasis: emphasis, isPlaying: playing, isSurfaceAwake: awake, reduceMotion: reduceMotion
            )
        }
        #expect(sweeps())
        #expect(!sweeps(look: .classic))
        #expect(!sweeps(emphasis: 0.5))
        #expect(!sweeps(emphasis: 0))
        #expect(!sweeps(playing: false))
        #expect(!sweeps(awake: false))
        #expect(!sweeps(reduceMotion: true))

        // 关掉「封面悬浮」只停浮动,流光照旧。
        let noFloat = ArtworkCardLookPolicy.motion(
            look: .soft, floatsEnabled: false, isPlaying: true, isSurfaceAwake: true, reduceMotion: false
        )
        #expect(noFloat == ArtworkCardMotion(floats: false, sweeps: true))
        #expect(ArtworkCardLookPolicy.motion(
            look: .soft, floatsEnabled: true, isPlaying: true, isSurfaceAwake: true, reduceMotion: false
        ) == ArtworkCardMotion(floats: true, sweeps: true))
        for (playing, awake, reduceMotion) in [(false, true, false), (true, false, false), (true, true, true)] {
            #expect(ArtworkCardLookPolicy.motion(
                look: .soft, floatsEnabled: true, isPlaying: playing, isSurfaceAwake: awake, reduceMotion: reduceMotion
            ) == .still)
        }
        #expect(ArtworkCardLookPolicy.motion(
            look: .classic, floatsEnabled: true, isPlaying: true, isSurfaceAwake: true, reduceMotion: false
        ) == .still)
    }

    @Test("Light and dark specs differ where the background does")
    func appearanceSpecs() {
        let light = ArtworkCardSoftLookSpec.spec(isLight: true)
        let dark = ArtworkCardSoftLookSpec.spec(isLight: false)
        #expect(dark.glowOpacity > light.glowOpacity)
        // 静止时没有亮边:深色两端全透明;浅色只有一道淡淡的暗下沿,上沿透明。
        #expect(dark.rimTop.opacity == 0)
        #expect(dark.rimBottom.opacity == 0)
        #expect(light.rimTop.opacity == 0)
        #expect(light.rimBottom.white == 0)
        #expect(light.rimBottom.opacity > 0 && light.rimBottom.opacity <= 0.12)
        // 流光:浅色背景上亮一点,但都不是实线那么亮。
        #expect(light.sheen.peakOpacity > dark.sheen.peakOpacity)
        #expect(light.sheen.peakOpacity <= 0.75)
        #expect(dark.rimWidth == light.rimWidth)
        #expect(light.rimWidth >= 1 && light.rimWidth <= 2)
        // 光晕比卡片大,四周都露得出来。
        #expect(light.glowExtent > ArtworkCardGlowRenderer.canvasToCoverRatio)
        // 浮动一两点、很慢。
        #expect(light.floatAmplitude >= 1 && light.floatAmplitude <= 2)
        #expect(light.floatPeriod >= 5)
        #expect(light.floatAmplitude == dark.floatAmplitude)
    }

    @Test("Glow cache keys follow the cover revision")
    func glowCacheKey() {
        let first = ArtworkCardLookPolicy.glowCacheKey(songID: "s1", coverReference: "cover.jpg", coverRevision: 0)
        let revised = ArtworkCardLookPolicy.glowCacheKey(songID: "s1", coverReference: "cover.jpg", coverRevision: 1)
        let otherCover = ArtworkCardLookPolicy.glowCacheKey(songID: "s1", coverReference: "front.png", coverRevision: 0)
        #expect(first != revised)
        #expect(first != otherCover)
        #expect(first == ArtworkCardLookPolicy.glowCacheKey(songID: "s1", coverReference: "cover.jpg", coverRevision: 0))
    }

    @Test("The recent cache drops the least recently used entry past its capacity")
    func recentCacheCapacity() {
        let cache = ArtworkCardRecentCache<Int>(capacity: 3)
        cache.insert(1, forKey: "a")
        cache.insert(2, forKey: "b")
        cache.insert(3, forKey: "c")
        // 读一次 a,它变成最近用过的。
        #expect(cache.value(forKey: "a") == 1)
        cache.insert(4, forKey: "d")
        #expect(cache.count == 3)
        #expect(cache.value(forKey: "b") == nil)
        #expect(cache.value(forKey: "a") == 1)
        #expect(cache.value(forKey: "c") == 3)
        #expect(cache.value(forKey: "d") == 4)
        // 同一个键再写一次不占两格。
        cache.insert(5, forKey: "d")
        #expect(cache.count == 3)
        #expect(cache.value(forKey: "d") == 5)
        cache.removeAll()
        #expect(cache.count == 0)
    }

    @Test("The shipped glow cache stays small")
    func shippedCapacity() {
        let cache = ArtworkCardRecentCache<Int>(capacity: ArtworkCardLookPolicy.glowCacheCapacity)
        for index in 0..<100 { cache.insert(index, forKey: "song\(index)") }
        #expect(cache.count == ArtworkCardLookPolicy.glowCacheCapacity)
        #expect(cache.value(forKey: "song0") == nil)
        #expect(cache.value(forKey: "song99") == 99)
        #expect(ArtworkCardRecentCache<Int>(capacity: 0).capacity == 1)
    }
}
