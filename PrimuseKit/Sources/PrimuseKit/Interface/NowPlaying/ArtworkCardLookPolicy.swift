import Foundation

/// 播放页卡片式封面(非铺满)的样子。柔光:去掉黑色投影,封面垫在用它自己颜色模糊成的光晕上,
/// 边缘一圈上亮下暗的微光、轻轻羽化,播放时极慢地上下浮动;经典:原来的圆角卡片加黑色投影。
public enum NowPlayingArtworkCardLook: String, CaseIterable, Sendable {
    case soft
    case classic

    /// 键名不带点号(见 #344:带点号的 `@AppStorage` 键会引起设置项通知风暴)。
    public static let storageKey = "playerArtworkCardLook"
    public static let defaultValue: NowPlayingArtworkCardLook = .soft
    /// 「封面悬浮」开关,只在柔光样式下起作用。
    public static let floatsStorageKey = "playerArtworkCardFloats"
    public static let floatsByDefault = true
    /// 两个键都随 iCloud、设置备份与扫码直传一起走。
    public static let preferenceKeys = [storageKey, floatsStorageKey]

    /// 没存过或认不出的值按默认的柔光。
    public init(storedValue: String) {
        self = NowPlayingArtworkCardLook(rawValue: storedValue) ?? Self.defaultValue
    }

    /// 设置里这一档的名字(本地化键)。
    public var titleKey: String {
        switch self {
        case .soft: "player_artwork_card_look_soft"
        case .classic: "player_artwork_card_look_classic"
        }
    }
}

/// 柔光卡片的各项取值。长度按卡片边长的比例给(光晕、羽化),或按屏幕上的点给(描边、浮动);
/// 绘制层把比例乘上当时的边长,飞行途中跟着封面一起缩放,不逐帧重做模糊。
public struct ArtworkCardSoftLookSpec: Equatable, Sendable {
    /// 描边一端的颜色:白或黑(`white` 为 1 或 0)乘不透明度。
    public struct RimStop: Equatable, Sendable {
        public var white: Double
        public var opacity: Double

        public init(white: Double, opacity: Double) {
            self.white = white
            self.opacity = opacity
        }
    }

    /// 光晕整层的不透明度(光晕位图本身边缘已经渐隐到透明)。
    public var glowOpacity: Double
    /// 光晕位图画出来的边长是卡片边长的多少倍:位图四周各留了封面边长一半的透明边,
    /// 再整体放大一点,光晕从卡片边缘外面一圈就开始,不全被卡片盖住。
    public var glowExtent: Double
    /// 光晕往下挪卡片边长的多少,像封面离背景有一点高度。
    public var glowOffsetY: Double
    /// 描边宽度,屏幕上的点。
    public var rimWidth: Double
    public var rimTop: RimStop
    public var rimBottom: RimStop
    /// 羽化那一圈的宽度占卡片边长的比例。
    public var featherWidthFraction: Double
    /// 羽化最外沿还留多少不透明度:羽化很轻,和描边一起用时轮廓不会被抹掉。
    public var featherEdgeAlpha: Double
    /// 浮动幅度(往上抬多少点再落回原位)与一个来回的时长。
    public var floatAmplitude: Double
    public var floatPeriod: Double

    public init(
        glowOpacity: Double,
        glowExtent: Double,
        glowOffsetY: Double,
        rimWidth: Double,
        rimTop: RimStop,
        rimBottom: RimStop,
        featherWidthFraction: Double,
        featherEdgeAlpha: Double,
        floatAmplitude: Double,
        floatPeriod: Double
    ) {
        self.glowOpacity = glowOpacity
        self.glowExtent = glowExtent
        self.glowOffsetY = glowOffsetY
        self.rimWidth = rimWidth
        self.rimTop = rimTop
        self.rimBottom = rimBottom
        self.featherWidthFraction = featherWidthFraction
        self.featherEdgeAlpha = featherEdgeAlpha
        self.floatAmplitude = floatAmplitude
        self.floatPeriod = floatPeriod
    }

    /// 深浅外观各一套。深色背景上光晕更亮一些、描边下沿用淡白;浅色背景上光晕淡一点,
    /// 描边上沿是白的高光、下沿换成淡淡的黑,白封面在浅色背景上也有一道下沿。
    public static func spec(isLight: Bool) -> ArtworkCardSoftLookSpec {
        ArtworkCardSoftLookSpec(
            glowOpacity: isLight ? 0.55 : 0.78,
            glowExtent: ArtworkCardGlowRenderer.canvasToCoverRatio * 1.08,
            glowOffsetY: 0.035,
            rimWidth: 1,
            rimTop: isLight ? RimStop(white: 1, opacity: 0.5) : RimStop(white: 1, opacity: 0.32),
            rimBottom: isLight ? RimStop(white: 0, opacity: 0.12) : RimStop(white: 1, opacity: 0.05),
            featherWidthFraction: 0.018,
            featherEdgeAlpha: 0.45,
            floatAmplitude: 2,
            floatPeriod: 6.4
        )
    }
}

/// 卡片封面用哪种样子、此刻该不该浮动。纯判断,三端的绘制层(UIKit 宿主、SwiftUI 飞行修饰、Mac 播放页)共用。
public enum ArtworkCardLookPolicy {
    /// 这个封面位要不要画柔光(1)还是照经典画(0)。只有卡片封面位才画:铺满、歌词小封面、
    /// 全屏歌词与沉浸效果里的封面、MV、有声书的书封都不画。飞向歌词小封面时这个值从 1 插值到 0,
    /// 光晕、描边、羽化跟着一起收掉。
    public static func emphasis(
        look: NowPlayingArtworkCardLook,
        isCardSlot: Bool,
        fillsSlot: Bool,
        isMusicVideo: Bool
    ) -> Double {
        look == .soft && isCardSlot && !fillsSlot && !isMusicVideo ? 1 : 0
    }

    /// 柔光时黑色投影收掉多少:卡片位完全换成光晕,歌词小封面那头照旧是它自己的投影。
    public static func classicShadowOpacity(_ opacity: Double, emphasis: Double) -> Double {
        max(0, opacity) * (1 - clamped(emphasis))
    }

    /// 光晕此刻的不透明度。
    public static func glowOpacity(spec: ArtworkCardSoftLookSpec, emphasis: Double) -> Double {
        spec.glowOpacity * clamped(emphasis)
    }

    /// 浮动只在这些条件同时满足时跑:柔光、开关开着、停在卡片位(不在飞)、正在播放、
    /// 播放页醒着且露在前台(没收起休眠、没被弹出页盖住、App 在前台)、系统没打开减弱动态效果。
    public static func floats(
        look: NowPlayingArtworkCardLook,
        floatsEnabled: Bool,
        emphasis: Double,
        isPlaying: Bool,
        isSurfaceAwake: Bool,
        reduceMotion: Bool
    ) -> Bool {
        look == .soft && floatsEnabled && emphasis >= 1 && isPlaying && isSurfaceAwake && !reduceMotion
    }

    /// 光晕位图按什么记:同一首歌换了封面(刮削、改标签)版本号会变,换成新的一张。
    public static func glowCacheKey(songID: String, coverReference: String?, coverRevision: Int) -> String {
        "cardglow|\(songID)|\(coverReference ?? "")|\(coverRevision)"
    }

    /// 光晕位图最多记多少张。一张 48×48 约 9KB,前后几首歌来回切时都能直接拿到。
    public static let glowCacheCapacity = 16

    private static func clamped(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }
}

/// 按最近使用记的小缓存,超过容量时丢掉最久没用的那一份。线程安全,主线程与后台都能读写。
public final class ArtworkCardRecentCache<Value>: @unchecked Sendable {
    public let capacity: Int
    private let lock = NSLock()
    private var values: [String: Value] = [:]
    /// 最近用过的在后面。
    private var order: [String] = []

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    public func value(forKey key: String) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        guard let value = values[key] else { return nil }
        touch(key)
        return value
    }

    public func insert(_ value: Value, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        values[key] = value
        touch(key)
        while order.count > capacity {
            values[order.removeFirst()] = nil
        }
    }

    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        values.removeAll()
        order.removeAll()
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return values.count
    }

    private func touch(_ key: String) {
        order.removeAll { $0 == key }
        order.append(key)
    }
}
