import Foundation

/// 整页加载的小猴跟着图标走：用户在图标选择里选了「萌宠」图标才出现，换回其他任何图标就回到系统的转圈。
/// 冷启动的声波开场不看图标，只由「萌宠动画」开关管，见 `MascotLaunchSequence.plan`。
public enum MascotIconPolicy {
    /// 萌宠备用图标的名字：iOS 的 alternate icon 名，也是 Mac 上存的图标 id。
    public static let iconName = "AppIconMascot"

    /// - Parameter selectedIconName: iOS 传 `UIApplication.alternateIconName`（主图标为 nil），
    ///   Mac 传 App 自己存的图标 id（默认图标为空串）。
    public static func isMascotIcon(_ selectedIconName: String?) -> Bool {
        selectedIconName == iconName
    }
}

/// 「萌宠动画」开关：冷启动的声波开场和整页加载的小猴都由它一起管。
///
/// 默认打开，不论选的哪个图标都可以开关。开场对所有图标都生效；加载的小猴还要选了萌宠图标才出现。
/// 关掉后启动直接进主界面，加载回到系统的转圈。
/// 系统开了「减弱动态效果」时开场只显示静态标志，加载只留静止的小猴做轻微的透明度呼吸（见 `MascotMotionMode`）。
public enum MascotMotionPreferences {
    /// 键名不带点号：带点号的键收不到 UserDefaults 的变更通知，别处改了 `@AppStorage` 跟不上。
    public static let storageKey = "mascotAnimationsEnabled"
    public static let enabledByDefault = true

    /// 没存过就是默认值（打开）。
    public static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: storageKey) as? Bool ?? enabledByDefault
    }

    public static func setEnabled(_ isEnabled: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(isEnabled, forKey: storageKey)
    }
}

/// 整页加载的小猴此刻该是什么样子。实际生效 = 选了萌宠图标 且 开关打开 且 没开「减弱动态效果」。
/// 冷启动开场不走这里（不看图标），见 `MascotLaunchSequence.plan`。
public enum MascotMotionMode: Equatable, Sendable {
    /// 没选萌宠图标，或者用户关了开关：加载用系统样式。
    case off
    /// 系统开了「减弱动态效果」：加载只显示静止的形象。
    case still
    /// 完整动画。
    case animated

    public static func resolve(isMascotIconSelected: Bool, isEnabled: Bool, reduceMotion: Bool) -> MascotMotionMode {
        guard isMascotIconSelected, isEnabled else { return .off }
        return reduceMotion ? .still : .animated
    }
}

/// 整页加载的小猴先等一会儿再露面：很快就加载完的页面不让它一闪而过。
public struct MascotLoadingReveal: Equatable, Sendable {
    /// 新换上小猴的加载位置一律等 0.3 秒。
    public static let standard = MascotLoadingReveal(delay: 0.3)

    /// 原来已经有延迟的位置（资料库首次装载的骨架等 180 毫秒）沿用原来的时长。
    public let delay: TimeInterval

    public init(delay: TimeInterval) {
        self.delay = max(0, delay)
    }

    /// 加载开始 `elapsed` 秒之后该不该露面。
    public func isVisible(after elapsed: TimeInterval) -> Bool {
        elapsed >= delay
    }

    /// 还要再等多久。
    public func remainingDelay(after elapsed: TimeInterval) -> TimeInterval {
        max(0, delay - max(0, elapsed))
    }
}
