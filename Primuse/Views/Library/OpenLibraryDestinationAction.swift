import PrimuseKit
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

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

/// 从别处打开资料库里的某一页。
enum LibraryDeepLink: Equatable, Sendable {
    case root
    case section(LibrarySection)
    case album(Album)
    case artist(Artist)
    case playlist(Playlist)
    case genre(LibraryGenre)
    case song(String)
}

extension LibraryDeepLink {
    /// 打开以后停在资料库的哪一类。总览不属于哪一类。
    var landingSection: LibrarySection? {
        switch self {
        case .root: nil
        case .section(let section): section
        case .album: .albums
        case .artist: .artists
        case .playlist: .playlists
        case .genre: .genres
        case .song: .songs
        }
    }
}

// MARK: - 换页之前退掉盖在上面的页

/// 一条导航栈里推上来的页，按此刻实际在栈里的数。
///
/// 路径只管得住 `NavigationLink(value:)` 推进去的页。`NavigationLink { … }`（目录一层层点进去、收藏的目录和书）、
/// `navigationDestination(item:)` 推上来的不在路径里：换一条路径、把路径清空，它们照样盖在上面。iPad 的侧栏布局更明显：
/// 各页的 NavigationStack 都并进详情栏那一个导航控制器，在侧栏换一项只换掉最底下的根页，系统也只退路径里的页，
/// 点进去的文件夹一直留在最上面，看着像侧栏点了没有反应（#658）。
///
/// 所以换到某一页时再数一遍栈里实际有几页，多出来的从 UIKit 这一侧退掉：和再点一下选中的标签、长按返回键是同一条路，
/// SwiftUI 会跟着销掉自己记的那几页。Mac 换一栏就把整条栈重建，用不着数，改路径当场就改。
@MainActor
final class NavigationStackPages {
    /// 会自己换路径的根页（资料库、设置）是侧栏的哪一项，写 `SidebarItem` 的原始值。
    fileprivate let item: String
    #if os(iOS)
    private weak var probe: UIView?
    /// 自己没有探针、探针还没摆出来时，别处交过来的那一条。
    private weak var knownController: UINavigationController?
    /// 详情栏里摆着的是侧栏的哪一项，和此刻是不是因为上面弹着编辑页才还留着它。见 `itemToShow`。
    private var shownItem: String?
    private(set) var holdsShownItem = false
    /// 详情栏里最近一次自己换路径的那一页：已经换好了，或者正等着盖在上面的页退掉。
    private weak var driver: NavigationStackPages?
    private var work: Task<Void, Never>?
    #endif

    init(item: String = "") {
        self.item = item
    }

    /// 页面自己换路径（深链、设置里的跳转）。路径以外还盖着页就先退掉，退干净了再换；没有就当场换。
    /// 上一页正退着、点进去的页上弹着编辑页时，也等它走完、关掉再换：退到一半推进来的那一页是空白的。
    /// `depth` 交出此刻路径里有几页：文件夹里又点开了专辑时，在路径里的和不在的交错着，退一次要重数一次。
    /// `host` 是这条栈并进去的详情栏（iPad 侧栏布局）。
    func changePath(
        from depth: @escaping @MainActor () -> Int, in host: NavigationStackPages? = nil,
        _ change: @escaping @MainActor () -> Void
    ) {
        #if os(iOS)
        work?.cancel()
        host?.driver = self
        // 刚换进来、还被盖着的根页，自己的探针可能没挂上：问详情栏是哪一条栈。
        if probe.flatMap(Self.stack(around:)) == nil { knownController = host?.navigationController }
        let apply: @MainActor () -> Void = { [weak host] in
            // 从这里往后推进来的都是这一页自己的，详情栏那边不再往回退。
            host?.work?.cancel()
            change()
        }
        guard let navigation = navigationController,
              navigation.viewControllers.count > depth() + 1 || Self.isTurningPages(navigation) || Self.isEditing(above: navigation)
        else { return apply() }
        settle(at: depth, animated: false, then: apply)
        #else
        change()
        #endif
    }

    /// 根页上面此刻盖着页，不管在不在路径里。还没摆出来、不知道是哪一条栈时为 false。
    var coversRoot: Bool {
        #if os(iOS)
        (navigationController?.viewControllers.count ?? 0) > 1
        #else
        false
        #endif
    }
}

#if os(iOS)
extension NavigationStackPages {
    /// 看过几次、看到了什么，下一次隔多久再看。
    private struct Glance {
        var clean = 0
        var pops = 0
        var moving = 0
        var away = 0
        var pause = Duration.milliseconds(16)
    }

    private enum Verdict { case lookAgain, settled, abandoned }

    /// 详情栏最底下的根页换成了侧栏的 `item`：还盖着的都是上一项留下来的，不带动画地退掉，再做 `finish`。
    /// `depth` 是这一项自己本来就开着几页（窄窗口里在搜索结果里点进去的），那几页留着；每看一眼都重算一次。
    /// 没有要退的页时什么都不动。
    func rootDidChange(
        to item: String, keeping depth: @autoclosure @escaping @MainActor () -> Int = 0,
        then finish: (@MainActor () -> Void)? = nil
    ) {
        // 新换进来的这一页已经自己换好了路径，或者正等着换：盖着的由它来退，再推进来的是它自己的。
        guard driver?.item != item else { return }
        driver?.work?.cancel()
        driver = nil
        // SwiftUI 排着队的那一下推入可能晚一拍才来，退干净以后再看一眼。
        settle(at: depth, looks: 2, animated: false, then: finish)
    }

    /// 又选了当前这一项：回到最上面一层，再做 `finish`。
    func returnToRoot(animated: Bool = true, then finish: (@MainActor () -> Void)? = nil) {
        settle(at: { 0 }, animated: animated, then: finish)
    }

    /// 标签栏布局里没有常驻的探针：用到时把选中那个标签的导航栈交过来。侧栏那边摆过哪一项也不再算数。
    func adopt(_ controller: UINavigationController) {
        probe = nil
        knownController = controller
        shownItem = nil
    }

    /// 上面弹着编辑页、确认框。底下的页这时不能换：弹出它的那一页一没，写到一半的内容也跟着没了。
    var isUnderPresentation: Bool {
        navigationController.map(Self.isUnderPresentation) ?? false
    }

    /// 侧栏选中 `item` 以后详情栏这一次摆哪一项，在 body 里问。平时就是它；上面弹着编辑页时还是原来那一项 ——
    /// 根页一换，系统当场就把点进去的页连同弹着的一起拆掉，来不及等 `rootDidChange`。
    func itemToShow(for item: String) -> String {
        holdsShownItem = shownItem != nil && shownItem != item && isUnderPresentation
        if !holdsShownItem { shownItem = item }
        return shownItem ?? item
    }

    fileprivate func attach(_ view: UIView) {
        probe = view
    }

    private var navigationController: UINavigationController? {
        probe.flatMap(Self.stack(around:)) ?? knownController
    }

    /// 探针挂在 `NavigationStack` 外面：并进了详情栏，就是外面那一条；自己一条时在探针所在的那个控制器底下。
    /// 垫在分栏外面的找详情那一栏的，侧栏自己也有一条，不算。
    private static func stack(around probe: UIView) -> UINavigationController? {
        guard probe.superview != nil,
              let page = sequence(first: probe as UIResponder, next: \.next).lazy.compactMap({ $0 as? UIViewController }).first
        else { return nil }
        if let navigation = page.navigationController { return navigation }
        var nearby = page.children
        while !nearby.isEmpty {
            if let split = nearby.lazy.compactMap({ $0 as? UISplitViewController }).first {
                nearby = [split.viewController(for: .secondary)].compactMap(\.self)
            }
            if let navigation = nearby.lazy.compactMap({ $0 as? UINavigationController }).first { return navigation }
            nearby = nearby.flatMap(\.children)
        }
        return nil
    }

    /// 隔一小会儿看一眼，直到第 `depth` 页以上的都退掉。只做最后一次交代的：又换了一项，前一次就不再动。
    private func settle(
        at depth: @escaping @MainActor () -> Int, looks: Int = 1, animated: Bool,
        then finish: (@MainActor () -> Void)? = nil
    ) {
        work?.cancel()
        work = Task { @MainActor [weak self] in
            var glance = Glance()
            while true {
                try? await Task.sleep(for: glance.pause)
                guard !Task.isCancelled, let self else { return }
                switch self.look(at: depth(), looks: looks, animated: animated, glance: &glance) {
                case .lookAgain: continue
                case .abandoned: return
                case .settled:
                    finish?()
                    return
                }
            }
        }
    }

    private func look(at depth: Int, looks: Int, animated: Bool, glance: inout Glance) -> Verdict {
        // 探针拆掉了：这一页自己已经换走，留着的那几页不归它管。
        guard let navigation = navigationController else { return .abandoned }
        // 整屏的编辑页（歌词）把底下的页从窗口里拿走了，所以先问这个，再问在不在窗口里。
        guard !Self.isEditing(above: navigation) else {
            glance.clean = 0
            glance.pause = .milliseconds(100)
            return .lookAgain
        }
        guard navigation.viewIfLoaded?.window != nil else {
            // 那个标签还没换上来就等一下；一直不上来就不等了。
            glance.away += 1
            glance.pause = .milliseconds(50)
            return glance.away > 40 ? .settled : .lookAgain
        }
        guard navigation.transitionCoordinator == nil else {
            // 有一页正在推进来，或者手指正拖着返回：等它走完再退。
            glance.moving += 1
            glance.pause = .milliseconds(16)
            return glance.moving > 600 ? .settled : .lookAgain
        }
        let pages = navigation.viewControllers
        guard pages.count > depth + 1 else {
            glance.clean += 1
            glance.pause = .milliseconds(40)
            return glance.clean >= looks ? .settled : .lookAgain
        }
        glance.clean = 0
        guard glance.pops < 5 else { return .settled }
        glance.pops += 1
        glance.pause = .milliseconds(16)
        if depth == 0 {
            navigation.popToRootViewController(animated: animated)
        } else {
            navigation.popToViewController(pages[depth], animated: animated)
        }
        if !animated { navigation.view.layoutIfNeeded() }
        return .lookAgain
    }

    /// 只问盖在这条栈上面的：栈自己就在弹出页里时，那张弹出页不算；正在用的搜索框也不算。
    /// 已经在收起的不用再等；手指还拖着的可能又放回去，接着等。
    private static func isUnderPresentation(_ navigation: UINavigationController) -> Bool {
        var presented = navigation.topViewController?.presentedViewController ?? navigation.presentedViewController
        while let search = presented as? UISearchController { presented = search.presentedViewController }
        guard let presented else { return false }
        return !presented.isBeingDismissed || presented.transitionCoordinator?.isInteractive == true
    }

    /// 点进去的页上弹着编辑页：退掉、换掉这一页都会把它一起带走。只有第一页时，推进来的盖在上面，碍不着它。
    private static func isEditing(above navigation: UINavigationController) -> Bool {
        navigation.viewControllers.count > 1 && isUnderPresentation(navigation)
    }

    /// 这条栈自己正推入或退回一页。换标签、关掉弹出页的转场也会从上一级问到，那些不碍事。
    private static func isTurningPages(_ navigation: UINavigationController) -> Bool {
        guard let turn = navigation.transitionCoordinator else { return false }
        return [UITransitionContextViewControllerKey.from, .to].contains { turn.viewController(forKey: $0)?.parent === navigation }
    }
}

/// 认出是哪一条导航栈用的空视图：不占地方，不接触摸。
struct NavigationStackPagesProbe: UIViewRepresentable {
    let pages: NavigationStackPages

    func makeUIView(context: Context) -> ProbeView { ProbeView(pages: pages) }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.pages = pages
        pages.attach(view)
    }

    final class ProbeView: UIView {
        fileprivate var pages: NavigationStackPages

        init(pages: NavigationStackPages) {
            self.pages = pages
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { pages.attach(self) }
        }
    }
}
#endif

#if DEBUG
/// 测试用：在某一条栈的第一页上点开一页不在路径里的，和 `NavigationLink { … }` 一样，不用先备好目录索引、搜索结果。
/// 只有测试摆出来的那一份听（它给了 `allowsSidebarLayout`），App 自己的窗口不跟着动。第一页上挂 `navigationStackDebugRoot`。
@MainActor
enum NavigationStackDebugPage {
    struct Request {
        /// 哪一条栈：`NavigationStackPages.item`。
        let item: String
        let title: String
    }

    static let notification = Notification.Name("primuse.debug.navigationStackPage")

    static func open(_ title: String, in item: String) {
        NotificationCenter.default.post(name: notification, object: Request(item: item, title: title))
    }
}

#if os(iOS)
private struct NavigationStackDebugRoot: ViewModifier {
    let item: String
    @State private var page: String?
    @Environment(\.allowsSidebarLayout) private var testLayout

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: NavigationStackDebugPage.notification)) { note in
                guard testLayout != nil, let request = note.object as? NavigationStackDebugPage.Request,
                      request.item == item else { return }
                page = request.title
            }
            .navigationDestination(item: $page) { title in
                Color.clear.navigationTitle(Text(verbatim: title))
            }
    }
}
#endif
#endif

extension EnvironmentValues {
    /// iPad 侧栏布局的详情栏。换进来的页面自己改了路径，要让它知道哪几页是新推进来的。
    @Entry var detailStackPages: NavigationStackPages? = nil
    /// 标签栏布局里搜索那一条栈。点名要去搜索时（见 `ContentView.openSearch`），上次点进去的结果页靠它退掉。
    @Entry var searchStackPages: NavigationStackPages? = nil
}

extension View {
    /// 让 `pages` 认得这条导航栈。挂在 `NavigationStack` 外面：一打开就停在上次那一页时，第一页从没露过面，
    /// 挂在第一页上的探针根本不会摆出来。
    @ViewBuilder
    func navigationStackPages(_ pages: NavigationStackPages) -> some View {
        #if os(iOS)
        background { NavigationStackPagesProbe(pages: pages).frame(width: 0, height: 0) }
        #else
        self
        #endif
    }

    /// 搜索的 `NavigationStack` 挂这个：外面交了 `searchStackPages` 时让它认得这条栈。
    func searchStack() -> some View {
        modifier(SearchStackScope())
    }

    /// 测试从这一条栈的第一页上点开一页，见 `NavigationStackDebugPage`。正式包里什么都不挂。
    @ViewBuilder
    func navigationStackDebugRoot(_ item: String) -> some View {
        #if DEBUG && os(iOS)
        modifier(NavigationStackDebugRoot(item: item))
        #else
        self
        #endif
    }
}

private struct SearchStackScope: ViewModifier {
    @Environment(\.searchStackPages) private var pages

    func body(content: Content) -> some View {
        #if os(iOS)
        content.background {
            if let pages { NavigationStackPagesProbe(pages: pages).frame(width: 0, height: 0) }
        }
        #else
        content
        #endif
    }
}

// MARK: - 页面拿掉以后收尾

extension View {
    /// 这一页从导航栈里拿掉以后做 `action`，不管那一刻它露着，还是被别的页盖着。
    ///
    /// 被下一层盖住时 `onDisappear` 已经来过一次；后来和下一层一起一口气退掉（再点一下选中的标签、长按返回键、
    /// 在侧栏换一项、关掉 Mac 的弹出页），`onDisappear` 不会再来第二次，只在那里收尾就漏了。
    func onPageRemoved(_ action: @escaping @MainActor () -> Void) -> some View {
        background { PageRemovalProbe(action: action).frame(width: 0, height: 0) }
    }
}

/// SwiftUI 把这一页拆掉时会拆到它。拆的那一刻正在更新视图，要做的事放到这次更新之后。
@MainActor
private final class PageRemovalAction {
    private var action: (@MainActor () -> Void)?

    func use(_ action: @escaping @MainActor () -> Void) { self.action = action }

    func run() {
        guard let action else { return }
        self.action = nil
        Task { @MainActor in action() }
    }
}

#if os(iOS)
private struct PageRemovalProbe: UIViewRepresentable {
    let action: @MainActor () -> Void

    func makeCoordinator() -> PageRemovalAction { PageRemovalAction() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { context.coordinator.use(action) }

    static func dismantleUIView(_ view: UIView, coordinator: PageRemovalAction) { coordinator.run() }
}
#elseif os(macOS)
private struct PageRemovalProbe: NSViewRepresentable {
    let action: @MainActor () -> Void

    func makeCoordinator() -> PageRemovalAction { PageRemovalAction() }

    func makeNSView(context: Context) -> NSView { NSView(frame: .zero) }

    func updateNSView(_ view: NSView, context: Context) { context.coordinator.use(action) }

    static func dismantleNSView(_ view: NSView, coordinator: PageRemovalAction) { coordinator.run() }
}
#endif
