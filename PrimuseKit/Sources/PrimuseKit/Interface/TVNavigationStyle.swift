import Foundation

/// Apple TV 的一级导航用哪一套。
///
/// 存盘按 rawValue,case 名发布后不能改。只存在这台电视上(不经 iCloud 同步):
/// 侧栏要 tvOS 26,同一个账号下的几台电视系统不一定一样新。
public enum TVNavigationStyle: String, CaseIterable, Sendable {
    /// 自绘顶栏:App 图标、文字页签,右上角迷你播放器和设置。tvOS 17 起都能用。
    case classic
    /// 系统侧栏(`TabView` 的 `.sidebarAdaptable`):进内容时收成左上角一枚标签,
    /// 按返回展开。tvOS 26 起才有:更早的系统上侧栏进了内容就展不开。
    case sidebar

    /// 用户的选择。没选过时不写(见 `TVNavigationStylePolicy.decide`)。
    public static let storageKey = "primuse.tv.navigationStyle.v1"
    /// 升级上来的用户回答过「要不要换成新版菜单」没有(选了哪一种、按返回略过都算回答过)。
    public static let promptedKey = "primuse.tv.navigationStylePrompted.v1"

    /// 读存盘的值。认不出的值、系统不支持侧栏时一律按经典。
    public static func resolved(_ rawValue: String?, supportsSidebar: Bool) -> TVNavigationStyle {
        guard supportsSidebar, let rawValue, let style = TVNavigationStyle(rawValue: rawValue) else {
            return .classic
        }
        return style
    }
}

/// 启动时决定用哪一套导航、要不要问升级用户换新版菜单。
///
/// - 系统不够新:只有经典顶栏,不问,也不存(以后系统升上来再按升级用户问一次)。
/// - 新装(这台电视上以前没跑过 Primuse):直接用侧栏,记成已经问过。
/// - 升级上来、还没选过:先保持经典顶栏,问一次。
/// - 选过:照选的来;还没回答过、又停在经典上时继续问(上次弹出来之前就退出了)。
public enum TVNavigationStylePolicy {
    public struct Decision: Equatable, Sendable {
        /// 这一次用哪一套。
        public let style: TVNavigationStyle
        /// 要写进 `TVNavigationStyle.storageKey` 的值;nil 表示不写。
        public let storesStyle: TVNavigationStyle?
        /// 要把 `TVNavigationStyle.promptedKey` 记成 true(新装的不用问)。
        public let marksPrompted: Bool
        /// 要弹「换成新版菜单?」。
        public let shouldPrompt: Bool

        public init(style: TVNavigationStyle, storesStyle: TVNavigationStyle?, marksPrompted: Bool, shouldPrompt: Bool) {
            self.style = style
            self.storesStyle = storesStyle
            self.marksPrompted = marksPrompted
            self.shouldPrompt = shouldPrompt
        }
    }

    /// - Parameters:
    ///   - storedRawValue: `TVNavigationStyle.storageKey` 里存的值,没存过是 nil。
    ///   - hasBeenPrompted: `TVNavigationStyle.promptedKey`。
    ///   - supportsSidebar: 系统是不是 tvOS 26 或更新。
    ///   - isExistingUser: 这台电视上以前跑过 Primuse(这次启动、我们的代码动之前,App 的偏好里就有东西)。
    public static func decide(
        storedRawValue: String?,
        hasBeenPrompted: Bool,
        supportsSidebar: Bool,
        isExistingUser: Bool
    ) -> Decision {
        guard supportsSidebar else {
            return Decision(style: .classic, storesStyle: nil, marksPrompted: false, shouldPrompt: false)
        }
        if let storedRawValue, let stored = TVNavigationStyle(rawValue: storedRawValue) {
            let prompts = !hasBeenPrompted && stored == .classic
            return Decision(style: stored, storesStyle: nil, marksPrompted: false, shouldPrompt: prompts)
        }
        if isExistingUser {
            return Decision(style: .classic, storesStyle: .classic, marksPrompted: false, shouldPrompt: !hasBeenPrompted)
        }
        return Decision(style: .sidebar, storesStyle: .sidebar, marksPrompted: true, shouldPrompt: false)
    }
}
