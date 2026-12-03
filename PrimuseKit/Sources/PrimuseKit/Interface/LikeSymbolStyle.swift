import Foundation
import Observation

/// 「喜欢」画成什么:心形(默认,和原来一样)或五角星。只换图标,喜欢本身(「我喜欢」、喜欢的专辑与艺人、
/// 收藏区、播客单集的喜欢)不变。各处画喜欢状态的地方都从这里取图标名,不再各写各的 "heart"。
///
/// 评分(`library_review_*`)也画五角星:那是一排五颗、黄色,和单独一颗、按喜欢的颜色画的「喜欢」不会混。
public enum LikeSymbolStyle: String, CaseIterable, Sendable {
    case heart
    case star

    /// 键名不带点号(见 #344:带点号的 `@AppStorage` 键会引起设置项通知风暴)。
    public static let storageKey = "likeSymbolStyle"
    public static let defaultValue: LikeSymbolStyle = .heart
    /// 随 iCloud、设置备份与扫码直传一起走。
    public static let preferenceKeys = [storageKey]

    /// 没存过或认不出的值按默认的心形。
    public init(storedValue: String?) {
        self = storedValue.flatMap(Self.init(rawValue:)) ?? Self.defaultValue
    }

    /// 设置里这一档的名字(本地化键)。
    public var titleKey: String {
        switch self {
        case .heart: "like_symbol_style_heart"
        case .star: "like_symbol_style_star"
        }
    }

    private var base: String {
        switch self {
        case .heart: "heart"
        case .star: "star"
        }
    }

    /// 喜欢了:实心。
    public var filled: String { base + ".fill" }
    /// 还没喜欢,或者「喜欢」这个动作本身:空心。
    public var outline: String { base }
    /// 「取消喜欢」「取消收藏」这个动作。
    public var slash: String { base + ".slash" }
    /// 「不喜欢」那一档(播放页「喜欢 / 不喜欢」合成的那一颗):同一种图形,带斜线的实心。
    public var slashFilled: String { base + ".slash.fill" }
    /// 「喜欢的专辑」那种方框里的。
    public var square: String { base + ".square" }
    /// 「喜欢的艺人」那种圆圈里的。
    public var circle: String { base + ".circle" }

    /// 喜欢状态的图标:喜欢了实心,没喜欢空心。
    public func symbol(isLiked: Bool) -> String {
        isLiked ? filled : outline
    }

    /// 菜单里切换喜欢的那一项:已经喜欢时是「取消」(带斜线),还没喜欢时是空心。
    public func toggleSymbol(isLiked: Bool) -> String {
        isLiked ? slash : outline
    }

    /// 此刻选的样式。主线程上读 `LikeSymbolPreference.shared`:视图在 `body` 里读了它,改样式时跟着重画,
    /// 也不用每个视图各挂一个 `@AppStorage`。别的线程(车机列表、后台拼的清单)直接读设置。
    public static var current: LikeSymbolStyle {
        if Thread.isMainThread {
            return MainActor.assumeIsolated { LikeSymbolPreference.shared.style }
        }
        return LikeSymbolStyle(storedValue: UserDefaults.standard.string(forKey: storageKey))
    }
}

/// 「喜欢」图标样式的现值。设置页、iCloud、设置备份、扫码直传都只写 `UserDefaults`,这里盯着那一个键跟上。
@MainActor @Observable
public final class LikeSymbolPreference {
    public private(set) var style: LikeSymbolStyle
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var observer: LikeSymbolDefaultsObserver?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.style = LikeSymbolStyle(storedValue: defaults.string(forKey: LikeSymbolStyle.storageKey))
        observer = LikeSymbolDefaultsObserver(defaults: defaults) { [weak self] in
            guard let self else { return }
            // 键值观察在写的那个线程上回调:主线程上当场跟上,别的线程转到主线程。
            if Thread.isMainThread {
                MainActor.assumeIsolated { self.reload() }
            } else {
                Task { @MainActor in self.reload() }
            }
        }
    }
}

extension LikeSymbolPreference {
    public static let shared = LikeSymbolPreference()

    /// 按设置里存的值更新;没变时不写,免得读它的视图白白重画。
    public func reload() {
        let stored = LikeSymbolStyle(storedValue: defaults.string(forKey: LikeSymbolStyle.storageKey))
        if stored != style { style = stored }
    }
}

#if canImport(ObjectiveC)
/// 只盯 `LikeSymbolStyle.storageKey` 这一个键(键名不带点号,键值观察才收得到)。
private final class LikeSymbolDefaultsObserver: NSObject, @unchecked Sendable {
    private let defaults: UserDefaults
    private let onChange: @Sendable () -> Void

    init(defaults: UserDefaults, onChange: @escaping @Sendable () -> Void) {
        self.defaults = defaults
        self.onChange = onChange
        super.init()
        defaults.addObserver(self, forKeyPath: LikeSymbolStyle.storageKey, options: [], context: nil)
    }

    deinit {
        defaults.removeObserver(self, forKeyPath: LikeSymbolStyle.storageKey)
    }

    override func observeValue(
        forKeyPath keyPath: String?,
        of object: Any?,
        change: [NSKeyValueChangeKey: Any]?,
        context: UnsafeMutableRawPointer?
    ) {
        onChange()
    }
}
#else
/// 没有键值观察的平台上只在启动时读一次。
private final class LikeSymbolDefaultsObserver: @unchecked Sendable {
    init(defaults: UserDefaults, onChange: @escaping @Sendable () -> Void) {}
}
#endif
