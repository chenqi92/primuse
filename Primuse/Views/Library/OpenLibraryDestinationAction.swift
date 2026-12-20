import SwiftUI

/// 「切到资料库、推到某个详情页」这个环境动作:迷你条长按菜单的「前往专辑」「前往艺人」、
/// 「在资料库中显示」、首页与资料库里的分类入口用。宿主用 `.onOpenLibraryDestination { }` 注入。
///
/// 根视图每次求值都会写一份新的处理函数。直接把闭包放进环境的话, SwiftUI 比不出两个闭包是不是
/// 同一件事, 每次都当成变了: 读这个值的首页、资料库整页会跟着根视图重算, 外面那层按值比较的外壳
/// (`HomeTabPage`、`LibraryTabPage`)也拦不住。这里环境里放的是身份不变的动作, 按持有者比较;
/// 每次求值只把最新的处理函数换进持有者, 读者不再失效, 点下去时走的仍是最新那一份 ——
/// 处理函数里读到的尺寸等级、导航状态都是最近一次求值时的, 不会停在第一次注入的那一刻。
struct OpenLibraryDestinationAction: Equatable {
    /// 注入那一层用 `@State` 留住一个。只在主线程上换处理函数、调用。
    @MainActor final class Holder {
        private var handler: @MainActor (LibraryDeepLink) -> Void = { _ in }

        /// 换上这次求值的处理函数, 交出身份不变的动作。在 body 里调用:
        /// 持有者不是可观察对象, 这次赋值不会让任何视图重算。
        func updating(_ handler: @escaping @MainActor (LibraryDeepLink) -> Void) -> OpenLibraryDestinationAction {
            self.handler = handler
            return OpenLibraryDestinationAction(holder: self)
        }

        fileprivate func open(_ link: LibraryDeepLink) {
            handler(link)
        }
    }

    fileprivate let holder: Holder

    @MainActor func callAsFunction(_ link: LibraryDeepLink) {
        holder.open(link)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.holder === rhs.holder
    }
}

extension EnvironmentValues {
    /// 根视图切到资料库、推到这个详情页。迷你条长按菜单的「前往专辑」「前往艺人」用;
    /// 没注入时为 nil,菜单里就不给这两项。
    @Entry var openLibraryDestination: OpenLibraryDestinationAction? = nil
}

extension View {
    /// 给这一层以下注入「切到资料库某处」。处理函数每次求值都可以是新的闭包, 读者不跟着失效。
    func onOpenLibraryDestination(_ handler: @escaping @MainActor (LibraryDeepLink) -> Void) -> some View {
        modifier(OpenLibraryDestinationScope(handler: handler))
    }
}

/// 持有者留在注入这一层自己的 `@State` 里, 不放进宿主: 处理函数抓着宿主视图的一份拷贝,
/// 持有者若存在宿主的 `@State` 里, 宿主拷贝 → 状态存储 → 持有者 → 处理函数 → 宿主拷贝会绕成一圈,
/// 宿主拆掉(iPad 关掉一个窗口)后整份根视图状态也放不掉。
private struct OpenLibraryDestinationScope: ViewModifier {
    let handler: @MainActor (LibraryDeepLink) -> Void
    @State private var holder = OpenLibraryDestinationAction.Holder()

    func body(content: Content) -> some View {
        content.environment(\.openLibraryDestination, holder.updating(handler))
    }
}
