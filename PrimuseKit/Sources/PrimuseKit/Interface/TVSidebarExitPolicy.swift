import Foundation

/// Apple TV 系统侧栏下防止误退出 App 的状态机(纯逻辑,窗口级的识别器和焦点监视在 App 里)。
///
/// 正常的两步是「内容里按返回 → 展开侧栏 → 再按返回退出 App」。但冷启动时焦点可能一开始就落在侧栏里,
/// 在内容最左边再往左按也会把焦点带进侧栏;这两种情况下按返回应该收起侧栏、回到内容,而不是直接退出。
/// 移植自 Viozi(真机上用着),逻辑不变。
public struct TVSidebarExitPolicy: Sendable, Equatable {
    public enum EntrySource: Sendable, Equatable {
        case none
        /// 冷启动以来还没进过内容,焦点一开始就在侧栏里。
        case launch
        /// 在内容里往左移进了侧栏(没按返回键)。
        case leftNavigation
        /// 按返回键展开的侧栏。
        case menuCommand
    }

    /// 按下返回键到焦点跳进侧栏之间最长隔多久,还算是这一下返回键把它带进去的。
    public static let menuCorrelationWindow: TimeInterval = 0.75

    public private(set) var isSidebarFocused = false
    public private(set) var hasVisitedContent = false
    public private(set) var entrySource: EntrySource = .none
    private var lastMenuPressAt: TimeInterval?

    public init() {}

    /// 返回键按下了。焦点已经在侧栏里时不记(那一下是要退出)。
    public mutating func noteMenuPressed(at now: TimeInterval) {
        if !isSidebarFocused {
            lastMenuPressAt = now
        }
    }

    public mutating func focusChanged(inSidebar: Bool, at now: TimeInterval) {
        if !inSidebar {
            isSidebarFocused = false
            hasVisitedContent = true
            entrySource = .none
            return
        }
        guard !isSidebarFocused else { return }
        isSidebarFocused = true
        if let menuTime = lastMenuPressAt, now >= menuTime, now - menuTime <= Self.menuCorrelationWindow {
            entrySource = .menuCommand
        } else if !hasVisitedContent {
            entrySource = .launch
        } else {
            entrySource = .leftNavigation
        }
        lastMenuPressAt = nil
    }

    /// 焦点在侧栏里按返回时,该不该拦下来收起侧栏(而不是交给系统退出 App)。
    public var shouldInterceptExitInSidebar: Bool {
        isSidebarFocused && (entrySource == .leftNavigation || entrySource == .launch)
    }

    /// 拦过一次就算用掉:内容接不住焦点时,下一次返回键照常退出,不会把人困在侧栏里。
    public mutating func consumeInterceptedExit() {
        entrySource = .menuCommand
    }
}
