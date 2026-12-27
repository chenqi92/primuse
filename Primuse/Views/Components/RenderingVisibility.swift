import SwiftUI
#if os(macOS)
import AppKit
#endif

extension EnvironmentValues {
    /// 画面只关心能否播放动效，离开前台后不必再为 inactive → background 排版一次。
    var isRenderingSceneActive: Bool { scenePhase == .active }

    /// 歌词与行预览在前台及多任务切换器、控制中心、解锁/切回过渡（`.inactive`）期间保持实时滚动与逐字扫光，
    /// 仅在真正退入 `.background` 后停掉帧率级渲染时钟。
    var isLyricsSceneForeground: Bool { scenePhase != .background }
}

/// 惰性列表的边缘行可能在一次布局里移出又移回（Duo 分栏转场、机身开合、回到前台重新排版）。
/// 当场清空封面会重启加载任务、再次触发布局，来回收不住就是主线程死循环。等本轮布局结束，只释放仍在屏幕外的行。
/// 只在 `onScreenPresence` 的 `left` 里用，理由见那里。
@MainActor
class ReleaseAfterLayout {
    private var releaseScheduled = false
    private var pendingRelease: (@MainActor () -> Void)?

    #if DEBUG
    /// 测试用:一共真的释放过几次。
    static var releasesForTesting = 0
    #endif

    func cancelRelease() {
        pendingRelease = nil
    }

    func releaseAfterLayout(_ release: @escaping @MainActor () -> Void) {
        pendingRelease = release
        guard !releaseScheduled else { return }
        releaseScheduled = true
        DispatchQueue.main.async { [self] in
            releaseScheduled = false
            let action = pendingRelease
            pendingRelease = nil
            #if DEBUG
            if action != nil { Self.releasesForTesting += 1 }
            #endif
            action?()
        }
    }
}

#if os(iOS) || os(macOS)
extension CachedArtworkView {
    /// 惰性容器会保留旧行的闭包。把位图放在引用类型里，行离屏时能真正释放它。
    @MainActor
    final class DecodedArtworkState: ReleaseAfterLayout {
        var image: PlatformImage?
        var cachedIdentity: String?
    }
}
#endif

/// 仅动态封面、艺人授权或需要回前台重试的封面订阅场景变化。
struct ArtworkSceneObserver: ViewModifier {
    @Environment(\.isRenderingSceneActive) private var active
    let onActivity: (Bool) -> Void
    let onReactivate: () -> Void

    func body(content: Content) -> some View {
        content.onChange(of: active, initial: true) { previous, current in
            onActivity(current)
            if current && !previous { onReactivate() }
        }
    }
}

/// 「出现 / 离开屏幕」的回调挂在一层身份固定的外壳上。
///
/// 内容里有会换的分支（有图 / 没图、挂不挂任务）时，直接挂在内容上的 `onAppear`、`onDisappear` 每换一次分支就各来一次，
/// 页面藏在别的标签后面也来。回调再去改让内容换分支的状态，就成了停不下来的来回：离开 → 清图 → 换分支 → 又「出现」→
/// 读图 → 换分支……退到后台放着歌时占满处理器，48 秒后被系统结束（PM-DJWBYT）。
private struct ScreenPresence: ViewModifier {
    let appeared: () -> Void
    let left: () -> Void

    func body(content: Content) -> some View {
        ZStack { content }
            .onAppear(perform: appeared)
            .onDisappear(perform: left)
    }
}

extension View {
    /// 内容自己会随回调改的状态换分支时，用它代替 `onAppear` / `onDisappear`。
    func onScreenPresence(appeared: @escaping () -> Void, left: @escaping () -> Void) -> some View {
        modifier(ScreenPresence(appeared: appeared, left: left))
    }

    /// Scene activity alone does not describe visibility of secondary Mac windows.
    func onRenderingVisibilityChange(_ action: @escaping (Bool) -> Void) -> some View {
        modifier(RenderingVisibilityModifier(action: action))
    }
}

/// 一块画面此刻该不该播动效:页面在屏幕上,而且场景在前台。
/// 切到别的标签后页面还挂着,回到前台时它也会收到场景变化,不能只凭场景在前台就当成看得见。
struct RenderingVisibility: Equatable {
    private(set) var isOnScreen = false
    private(set) var isSceneActive = false

    var isVisible: Bool { isOnScreen && isSceneActive }

    mutating func appear(sceneActive: Bool) {
        isOnScreen = true
        isSceneActive = sceneActive
    }

    mutating func disappear() { isOnScreen = false }

    mutating func sceneChanged(active: Bool) { isSceneActive = active }
}

private struct RenderingVisibilityModifier: ViewModifier {
    let action: (Bool) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var visibility = RenderingVisibility()

    func body(content: Content) -> some View {
        #if os(macOS)
        content.background(MacRenderingVisibilityObserver(action: action))
        #else
        content
            .onAppear { report { $0.appear(sceneActive: scenePhase == .active) } }
            .onChange(of: scenePhase) { _, phase in report { $0.sceneChanged(active: phase == .active) } }
            .onDisappear { report { $0.disappear() } }
        #endif
    }

    #if !os(macOS)
    private func report(_ change: (inout RenderingVisibility) -> Void) {
        var next = visibility
        change(&next)
        visibility = next
        action(next.isVisible)
    }
    #endif
}

#if os(macOS)
private struct MacRenderingVisibilityObserver: NSViewRepresentable {
    let action: (Bool) -> Void

    func makeNSView(context: Context) -> VisibilityView {
        VisibilityView(action: action)
    }

    func updateNSView(_ nsView: VisibilityView, context: Context) {
        nsView.action = action
        nsView.scheduleUpdate()
    }

    final class VisibilityView: NSView {
        var action: (Bool) -> Void
        private var lastValue: Bool?
        private var updatePending = false

        init(action: @escaping (Bool) -> Void) {
            self.action = action
            super.init(frame: .zero)
            for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification,
                         NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                         NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged(_:)), name: name, object: nil)
            }
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(visibilityChanged(_:)),
                name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
            )
        }

        required init?(coder: NSCoder) { return nil }

        deinit {
            NotificationCenter.default.removeObserver(self)
            NSWorkspace.shared.notificationCenter.removeObserver(self)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleUpdate()
        }

        override func viewDidHide() { super.viewDidHide(); scheduleUpdate() }
        override func viewDidUnhide() { super.viewDidUnhide(); scheduleUpdate() }

        @objc private func visibilityChanged(_ notification: Notification) {
            if let changedWindow = notification.object as? NSWindow, changedWindow !== window { return }
            scheduleUpdate()
        }

        func scheduleUpdate() {
            guard !updatePending else { return }
            updatePending = true
            // AppKit can attach the observer while SwiftUI is laying out its body.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                updatePending = false
                let visible = window.map {
                    !NSApp.isHidden && $0.isVisible && $0.isOnActiveSpace && !$0.isMiniaturized
                        && $0.occlusionState.contains(.visible) && !isHiddenOrHasHiddenAncestor
                } ?? false
                guard lastValue != visible else { return }
                lastValue = visible
                action(visible)
            }
        }
    }
}
#endif

/// One cell of a `ForEach` that a lazy stack lays out, written as
/// `ForEach(items) { @Sendable item in LazyItemCell { … } }`.
///
/// While the main thread is busy, SwiftUI draws animation frames on its async
/// renderer thread (`com.apple.SwiftUI.AsyncRenderer`). When such a frame lays
/// out a grid nested in a `LazyVStack`, the stack calls the `ForEach` content
/// closure right there to build the cells that came into view. A closure
/// written in a view inherits main-actor isolation, and Swift 6 opens it with a
/// runtime isolation check, so that call traps (`_dispatch_assert_queue_fail`;
/// recommendations page in 1.11.3 (102), release-date page in 98).
///
/// With a nonisolated `ForEach` closure that only stores the builder, nothing
/// of ours runs on that thread: the cell is built when SwiftUI evaluates this
/// view's body, which it always does on the main thread.
struct LazyItemCell<Content: View>: View {
    private let make: @MainActor () -> Content

    nonisolated init(@ViewBuilder _ make: @escaping @MainActor () -> Content) {
        self.make = make
    }

    var body: some View { make() }
}

/// The `LazyItemCell` form for a container that is generic over its row view:
/// `lazyCells(items) { index, item in … }`.
///
/// A `@Sendable` closure written there would capture the row's metatype, which
/// Swift 6 rejects. This function is nonisolated, so the `ForEach` closure is
/// too, and it only stores the builder.
nonisolated func lazyCells<Item: Identifiable & Sendable, Cell: View>(
    _ items: [Item],
    @ViewBuilder cell: @escaping @MainActor (Int, Item) -> Cell
) -> some View {
    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
        LazyElementCell(index: index, item: item, make: cell)
    }
}

private struct LazyElementCell<Item: Sendable, Content: View>: View {
    private let index: Int
    private let item: Item
    private let make: @MainActor (Int, Item) -> Content

    nonisolated init(index: Int, item: Item, make: @escaping @MainActor (Int, Item) -> Content) {
        self.index = index
        self.item = item
        self.make = make
    }

    var body: some View { make(index, item) }
}

/// 系统菜单（`Menu`、`.contextMenu`）里自己读状态的内容，隔着这一层画。
///
/// 菜单开着时，里面只要有一项重新求值，整份菜单就重建一遍：往下滑到一半弹回顶部，展开的子菜单也收起来（REQ-451）。
/// 而这些内容读的东西动得远比要显示的勤：后台每写回一首别的歌，曲库的修订号就加一；键名带点号的 `@AppStorage`
/// 听的是整份偏好设置，放着歌单时每 15 秒记一次位置，它就跟着重算一次。
///
/// 外面照常读状态，算成 `shown`（此刻要显示的全部）交进来。值没变就一直用同一份内容，里面不重新求值。
/// 不靠 `.equatable()`：它的 `==` 要等 SwiftUI 在后台备好这种视图的布局信息才用得上，设备忙、低电量时几秒都备不好，
/// 这期间带闭包的视图一律算变了。这里自己比，往下只递一个引用。
///
/// 值没变时留着的是先前那份 `content`。里面的按钮要用歌、专辑这类会被换掉的资料时，点下去那一刻再取，不从外面带一份进来；
/// 非带不可的（歌曲行手上那一行）也放进 `shown`，它换了，按钮才跟着换。按钮动的是哪一首，id 也要在 `shown` 里：
/// 两首歌别的都一样时，少了它，换了歌的那一行还留着上一首的按钮。
struct StableMenuContent<Shown: Equatable, Content: View>: View {
    private let shown: Shown
    private let content: (Shown) -> Content
    @State private var keeper = StableMenuContentKeeper<Shown, Content>()
    #if DEBUG
    @Environment(\.stableMenuContentProbe) private var probe
    #endif

    init(_ shown: Shown, @ViewBuilder content: @escaping (Shown) -> Content) {
        self.shown = shown
        self.content = content
    }

    var body: some View {
        StableMenuContentBody(source: keeper.source(showing: shown, content: content) { noteNewSource() })
    }

    private func noteNewSource() {
        #if DEBUG
        probe?.sourcesMade.append(String(reflecting: Shown.self))
        #endif
    }
}

/// 值没变就交出同一份来源。不是可观察对象，在 body 里换下一份不会让任何视图重算。
@MainActor
final class StableMenuContentKeeper<Shown: Equatable, Content: View> {
    private var current: StableMenuContentSource<Shown, Content>?

    func source(
        showing shown: Shown, content: @escaping (Shown) -> Content, onMake: () -> Void = {}
    ) -> StableMenuContentSource<Shown, Content> {
        if let current, current.shown == shown { return current }
        let next = StableMenuContentSource(shown: shown, content: content)
        current = next
        onMake()
        return next
    }
}

#if DEBUG
/// 测试用：挂在指定视图下的菜单内容每换一份，记一笔它 `Shown` 的类型；没套这一层的行一笔也没有。
/// 同一进程里宿主 App 自己的页面也可能开着菜单，它们拿不到这一份，不会混进来。
@MainActor final class StableMenuContentProbe {
    var sourcesMade: [String] = []
}

extension EnvironmentValues {
    @Entry var stableMenuContentProbe: StableMenuContentProbe? = nil
}
#endif

@MainActor
final class StableMenuContentSource<Shown: Equatable, Content: View> {
    let shown: Shown
    let content: (Shown) -> Content

    init(shown: Shown, content: @escaping (Shown) -> Content) {
        self.shown = shown
        self.content = content
    }
}

/// 只放一个引用，逐字节比较也认得出没变。加字段前先想清楚这一点。
private struct StableMenuContentBody<Shown: Equatable, Content: View>: View {
    let source: StableMenuContentSource<Shown, Content>

    var body: some View {
        source.content(source.shown)
    }
}

// macOS 辅助功能会在后台读取开关、选择器和滑块。渲染时在主线程取值，
// 绑定的读取只访问这次渲染的快照，实际修改仍交给主线程上的服务。写在视图里的 `Binding(get:)`
// 总是继承主线程隔离（标上 `@Sendable` 也一样），所以要从这里建。
extension Binding where Value: Sendable {
    nonisolated init(snapshot value: Value, set: @escaping @MainActor @Sendable (Value) -> Void) {
        self.init(get: { value }, set: { newValue in
            if Thread.isMainThread {
                MainActor.assumeIsolated { set(newValue) }
            } else {
                Task { @MainActor in set(newValue) }
            }
        })
    }
}

private struct TracksArtworkScrollVisibilityKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// 封面是否按视口滚动可见性(`onScrollVisibilityChange`)在滚出屏幕时释放静态位图、滚回时重挂淡入过渡。
    /// 万级曲库网格保持开启以控内存;卡片总数固定的首页看板设为 `false`,省去几十张卡逐帧做多层滚动坐标换算与状态写回。
    var tracksArtworkScrollVisibility: Bool {
        get { self[TracksArtworkScrollVisibilityKey.self] }
        set { self[TracksArtworkScrollVisibilityKey.self] = newValue }
    }
}
