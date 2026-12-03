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

    @Test("Light and dark specs differ where the background does")
    func appearanceSpecs() {
        let light = ArtworkCardSoftLookSpec.spec(isLight: true)
        let dark = ArtworkCardSoftLookSpec.spec(isLight: false)
        #expect(dark.glowOpacity > light.glowOpacity)
        // 上亮下暗:上沿是白色高光。
        #expect(light.rimTop.white == 1)
        #expect(dark.rimTop.white == 1)
        #expect(light.rimTop.opacity > light.rimBottom.opacity)
        #expect(dark.rimTop.opacity > dark.rimBottom.opacity)
        // 浅色下沿换成淡黑,深色下沿是淡白。
        #expect(light.rimBottom.white == 0)
        #expect(dark.rimBottom.white == 1)
        // 羽化很轻,最外沿也留着一半左右,描边压得住轮廓。
        #expect(light.featherWidthFraction < 0.03)
        #expect(light.featherEdgeAlpha >= 0.4)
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
