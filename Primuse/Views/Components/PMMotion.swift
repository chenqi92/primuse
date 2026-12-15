import SwiftUI
import PrimuseKit

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// 全 App 共用的动效词汇。
///
/// 时长与曲线一旦各写各的，同一种交互在不同页面就会快慢不一 —— 同样是「换页」，
/// 这边 0.15 那边 0.3，用起来像两个 app。所以这里按「这次变化在表达什么」分档，
/// 调用处只写档位名，不写秒数。
///
/// 档位取值与 2.0 皮肤动效表里的同名档一致，将来把这些档位接到皮肤表上时，
/// 经典外观的观感不会变。
enum PMMotion: Sendable {
    /// 悬停高亮、选中底色这类微反馈。
    case hover
    /// 按压反馈。
    case press
    /// 图标与加载圈互换、小浮层出入。
    case control
    /// 页面或标签的内容替换。
    case pageSwitch
    /// 加载态换成内容、空态与内容互换。
    case contentAppear
    /// 列表项增删重排、进出编辑与选择态、横幅出入。
    case list
    /// 面板、侧栏、抽屉的出入。
    case panel
    /// 选中指示在同级项之间移动。
    case selection
    /// 换歌时封面与标题的交叉淡入。
    case trackChange
    /// 取色背景、氛围层这类慢速铺垫。
    case ambient
    /// 带一点回弹的小幅回应：松手回弹、点亮红心、空态图标弹出、迷你条接住入队的歌。
    case pop
    /// 底部提示条浮入、下沉，连续触发时原地换内容（PMToast）。
    case toast
    /// 播放页大封面按方向换歌：用户按的下一首 / 上一首（会回弹）。
    case trackSwap
    /// 同上，自然播完换到下一首：同一方向，不回弹、慢一点。
    case trackSwapGentle
    /// 首页区块冷启动时自上而下错峰入场（淡入 + 上浮几个点）。
    case entrance
    /// 红心点亮时向外散开的那圈光点：从心形飞出、减速、淡掉。
    case burst

    var animation: Animation {
        switch self {
        case .hover: return .easeOut(duration: 0.12)
        case .press: return .easeOut(duration: 0.12)
        case .control: return .easeOut(duration: 0.18)
        case .pageSwitch: return .easeOut(duration: 0.18)
        case .contentAppear: return .easeOut(duration: 0.2)
        case .list: return .snappy(duration: 0.22)
        case .panel: return .easeInOut(duration: 0.25)
        case .selection: return .spring(response: 0.3, dampingFraction: 0.86)
        case .trackChange: return .easeInOut(duration: 0.28)
        case .ambient: return .easeInOut(duration: 0.5)
        case .pop: return .spring(response: 0.34, dampingFraction: 0.56)
        case .toast: return .spring(response: 0.42, dampingFraction: 0.8)
        case .trackSwap: return .spring(response: 0.46, dampingFraction: 0.72)
        case .trackSwapGentle: return .spring(response: 0.7, dampingFraction: 0.92)
        case .entrance: return .spring(response: 0.5, dampingFraction: 0.86)
        case .burst: return .easeOut(duration: 0.62)
        }
    }

    /// 这一档跑完大约要多久。错峰入场、提示条退场后清理状态时按它等，不另写秒数。
    var settleDuration: TimeInterval {
        switch self {
        case .hover, .press: return 0.12
        case .control, .pageSwitch: return 0.18
        case .contentAppear: return 0.2
        case .list: return 0.22
        case .panel: return 0.25
        case .selection: return 0.3
        case .trackChange: return 0.28
        case .ambient: return 0.5
        case .pop: return 0.4
        case .toast: return 0.45
        case .trackSwap: return 0.55
        case .trackSwapGentle: return 0.75
        case .entrance: return 0.55
        case .burst: return 0.62
        }
    }

    /// 这一档会不会让界面上的东西挪位置。只改透明度的档位不算。
    var involvesMovement: Bool {
        switch self {
        case .press, .list, .panel, .selection,
             .pop, .toast, .trackSwap, .trackSwapGentle, .entrance, .burst:
            return true
        case .hover, .control, .pageSwitch, .contentAppear, .trackChange, .ambient:
            return false
        }
    }

    /// 开启「减少动态效果」时位移类档位直接不做动画；纯淡入淡出不构成前庭负担，照常返回。
    func resolved(reduceMotion: Bool) -> Animation? {
        if reduceMotion, involvesMovement { return nil }
        return animation
    }
}

/// 附在过渡本身上的曲线。
///
/// `resolved` 把位移档位判成 nil 是为了「不要动」，但过渡这边此时已经退化成纯淡入淡出，
/// 再不附曲线就成了硬切 —— 开了减少动态效果的人反而看到更生硬的画面。所以这种情况下
/// 换成 `control` 的淡入淡出曲线。
private func pmTransitionAnimation(_ motion: PMMotion?, reduceMotion: Bool) -> Animation? {
    guard let motion else { return nil }
    if reduceMotion, motion.involvesMovement { return PMMotion.control.animation }
    return motion.resolved(reduceMotion: reduceMotion)
}

extension View {
    /// 按档位给某个值挂动画，等价于 `.animation(_:value:)`，但会照顾「减少动态效果」。
    ///
    /// 挂在能代表这次变化的最小容器上，`value` 用小的 `Equatable`。
    func pmAnimation<V: Equatable>(_ motion: PMMotion, value: V) -> some View {
        modifier(PMAnimationModifier(motion: motion, value: value))
    }

    /// 出现时淡入。
    ///
    /// 给被 `.id(...)` 整块重建的页面用：重建本身没有新旧两棵子树可以交叉过渡，
    /// 把重建放进动画事务又会让整页布局跟着抖。这里只在新内容出现后淡一下透明度，
    /// 不加位移。
    func pmAppearFade(_ motion: PMMotion = .pageSwitch) -> some View {
        modifier(PMAppearFadeModifier(motion: motion))
    }

    /// 整页入场: 淡入, 同时从下面轻轻升上来 8 点(减少动态效果时只淡入)。
    ///
    /// 入场这一小段里, 页面里面各块自己的 `pmAppearFade` 直接到位, 不再一层套一层地淡 ——
    /// 页面、内容、行三层各淡 0.2 秒, 透明度相乘, 走到一半只剩一成多, 看着就是慢了半拍。
    /// 入场之后才出现的内容(后台排好序的整张表)照常淡入。位移是绘制变换, 不动布局。
    func pmPageEnter() -> some View {
        modifier(PMPageEnterModifier())
    }

    /// 同级的页原地换成另一页（极简导航顶上换分类、左右滑到相邻分类）：新页一出来就是完整的样子。
    ///
    /// 换分类时旧页在同一帧就拿掉了，新页这一层自己不淡、不移；入场这一小段里，页里各块的
    /// `pmAppearFade` 也直接到位（同 `pmPageEnter`），不然它们一起从透明淡进来，前几帧整页是空的。
    /// 之后才到的内容（后台排好的整张表）照常淡入。`isActive` 只在页面建出来时读一次。
    func pmPageSwap(isActive: Bool = true) -> some View {
        modifier(PMPageSwapModifier(isActive: isActive))
    }

    /// 从某一边推入推出的过渡。开启「减少动态效果」时退化成纯淡入淡出。
    ///
    /// 挂在 `if` / `switch` 分支里的那个视图上，不是挂在外面的容器上。
    /// `motion` 留空表示曲线由外部事务给（调用点自己包了 `withAnimation`）；
    /// 传了档位就把曲线附在过渡上，服务层裸赋值触发的切换也能动起来。
    func pmSlideTransition(edge: Edge, motion: PMMotion? = nil) -> some View {
        modifier(PMSlideTransitionModifier(edge: edge, motion: motion))
    }

    /// 纯淡入淡出的过渡。挂法与 `pmSlideTransition` 相同。
    func pmFadeTransition(motion: PMMotion? = nil) -> some View {
        modifier(PMFadeTransitionModifier(motion: motion))
    }

    /// 出现时淡入并从下面升上来 `rise` 点，可以晚 `delay` 秒开始（错峰入场用）。
    ///
    /// `isActive` 只在视图第一次建出来时读：为 false 时一开始就是到位的样子，之后再变也不补播，
    /// 刷新、换筛选重建子树时不会把入场再放一遍。减少动态效果时只淡入不位移；外层整页正在
    /// `pmPageEnter` 入场时直接到位，不再叠一层淡入。
    func pmEntrance(delay: TimeInterval = 0, rise: CGFloat = 8, isActive: Bool = true) -> some View {
        modifier(PMEntranceModifier(delay: delay, rise: rise, isActive: isActive))
    }

    /// 出现时从小一圈弹到原大小（空态图标这类「到了」的那一下）。减少动态效果时只淡入。
    /// 外层整页正在入场时只弹不淡，免得透明度一层套一层。
    func pmPopIn(delay: TimeInterval = 0, from scale: CGFloat = 0.6) -> some View {
        modifier(PMPopInModifier(delay: delay, initialScale: scale))
    }

    /// 随机、循环这类播放方式键换档时图标自己动一下：随机开关变了弹一下（bounce），
    /// 循环方式变了转一下（rotate）。两样同时变（从单曲循环换到随机）时只弹不转。
    /// 只认值的变化，第一次出现不动；减少动态效果时不动。
    func pmPlaybackModeSymbolEffect<Repeat: Equatable>(
        shuffleEnabled: Bool,
        repeatMode: Repeat
    ) -> some View {
        modifier(PMPlaybackModeSymbolEffect(shuffleEnabled: shuffleEnabled, repeatMode: repeatMode))
    }

    /// 指针悬停时轻微抬起。iOS 上原样返回，共用的视图不必为它写 `#if`。
    ///
    /// 悬停状态记在修饰符自己身上：卡片的 body 里可能有整库级的计算，
    /// 把 hover 放进卡片的 `@State` 会让每次划过都重算一遍。
    ///
    /// - Parameter cornerRadius: 给出的话，悬停时在卡片背后垫一块同圆角的浅色底。
    func pmHoverLift(scale: CGFloat = 1.02, cornerRadius: CGFloat? = nil) -> some View {
        modifier(PMHoverLiftModifier(hoverScale: scale, cornerRadius: cornerRadius))
    }
}

/// 跟着页面一起滚动的卡片、行上的按钮。iOS 和 macOS 26 起就是一个普通 `Button`；
/// macOS 15 上换成点按手势，原因见 `ScrollingControlSurfacePolicy`（#380）。
///
/// 点按面保留按钮的辅助功能特征与默认动作、右键菜单和悬停，少的是按下时变暗或缩一下、键盘焦点。
/// 给跟着页面滚动的卡片、行和区块标题上的按钮用；窗口边上固定不动的按钮照旧写 `Button`。
struct PMScrollingButton<Label: View>: View {
    enum Style {
        /// `.buttonStyle(.plain)`
        case plain
        /// `.buttonStyle(.pmPressable)`
        case pressable
    }

    private let style: Style
    private let action: () -> Void
    private let label: Label

    init(style: Style = .plain, action: @escaping () -> Void, @ViewBuilder label: () -> Label) {
        self.style = style
        self.action = action
        self.label = label()
    }

    var body: some View {
        #if os(macOS)
        if PMScrollingControls.usesButtons {
            button
        } else {
            label.pmScrollingTapSurface(dimsWhenDisabled: style == .plain, action: action)
        }
        #else
        button
        #endif
    }

    @ViewBuilder
    private var button: some View {
        switch style {
        case .plain:
            Button(action: action) { label }
                .buttonStyle(.plain)
        case .pressable:
            Button(action: action) { label }
                .buttonStyle(.pmPressable)
        }
    }
}

#if os(macOS)
struct PMScrollingMenuItem {
    let title: String
    var systemSymbolName: String? = nil
    var isChecked: Bool = false
    let action: @MainActor () -> Void
}

/// 老系统滚动内容里代替 SwiftUI `Menu` 的弹出菜单：避免在滚动树内挂载 `NSPopUpButton` 指针区域，点按时直接弹出原生 `NSMenu`。
@MainActor
enum PMScrollingPopupMenu {
    private final class Target: NSObject {
        let action: @MainActor () -> Void
        init(action: @escaping @MainActor () -> Void) { self.action = action }
        @MainActor @objc func invoke() { action() }
    }

    private nonisolated(unsafe) static var retainedTargetsKey: UInt8 = 0

    static func popUp(_ items: [PMScrollingMenuItem]) {
        guard !items.isEmpty else { return }
        let menu = NSMenu()
        var targets: [Target] = []
        for entry in items {
            let target = Target(action: entry.action)
            targets.append(target)
            let item = NSMenuItem(title: entry.title, action: #selector(Target.invoke), keyEquivalent: "")
            item.target = target
            item.state = entry.isChecked ? .on : .off
            if let symbol = entry.systemSymbolName {
                item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            }
            menu.addItem(item)
        }
        objc_setAssociatedObject(menu, &retainedTargetsKey, targets, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
}
#endif

extension View {
    /// 跟着页面一起滚动的内容上的悬停提示。macOS 15 上不登记提示区域，只留给旁白的说明，
    /// 原因见 `ScrollingControlSurfacePolicy`（#380）。
    @ViewBuilder
    func pmScrollingHelp(_ text: Text) -> some View {
        #if os(macOS)
        if PMScrollingControls.registersPointerRegions {
            help(text)
        } else {
            accessibilityHint(text)
        }
        #else
        help(text)
        #endif
    }

    /// 跟着页面一起滚动的内容上的悬停回调。macOS 15 上不登记，原因同 `pmScrollingHelp`。
    @ViewBuilder
    func pmScrollingOnHover(perform action: @escaping (Bool) -> Void) -> some View {
        #if os(macOS)
        if PMScrollingControls.registersPointerRegions {
            onHover(perform: action)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// 跟着页面一起滚动的卡片的悬停抬起。macOS 15 上不登记，原因同 `pmScrollingHelp`。
    @ViewBuilder
    func pmScrollingHoverLift(scale: CGFloat = 1.02, cornerRadius: CGFloat? = nil) -> some View {
        #if os(macOS)
        if PMScrollingControls.registersPointerRegions {
            pmHoverLift(scale: scale, cornerRadius: cornerRadius)
        } else {
            self
        }
        #else
        pmHoverLift(scale: scale, cornerRadius: cornerRadius)
        #endif
    }
}

#if os(macOS)
enum PMScrollingControls {
    /// 滚动内容里的卡片用不用系统按钮。调试时 `PRIMUSE_DEBUG_LEGACY_POINTER_REGIONS=1` 在新系统上也走点按那条路。
    static let usesButtons: Bool = ScrollingControlSurfacePolicy.surface(
        macOSMajorVersion: macOSMajorVersion,
        forcesLegacy: forcesLegacy
    ) == .button

    /// 滚动内容里登记不登记悬停提示、悬停回调这类指针区域。和按钮同一个分界，进程内不变，
    /// 视图结构不会在运行中来回切换。
    static let registersPointerRegions: Bool = usesButtons

    /// 首页纵向大看板是否改用按视口回收离屏区块的列表容器。只在老系统上开，原因见 `ScrollingControlSurfacePolicy`。
    static let recyclesDashboardSections: Bool = ScrollingControlSurfacePolicy.recyclesDashboardSections(
        macOSMajorVersion: macOSMajorVersion,
        forcesLegacy: forcesLegacy
    )

    private static var macOSMajorVersion: Int {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    }

    private static var forcesLegacy: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment[ScrollingControlSurfacePolicy.legacyOverrideEnvironmentKey] == "1"
        #else
        false
        #endif
    }
}

extension View {
    /// macOS 15 上代替按钮的点按面：整块可点，旁白读作按钮，默认动作就是点它。
    /// 禁用时（`.disabled`）点了不响应；`dimsWhenDisabled` 时像 `.plain` 按钮那样整块变淡。
    func pmScrollingTapSurface(dimsWhenDisabled: Bool = true, action: @escaping () -> Void) -> some View {
        modifier(PMScrollingTapSurfaceModifier(dimsWhenDisabled: dimsWhenDisabled, action: action))
    }
}

private struct PMScrollingTapSurfaceModifier: ViewModifier {
    let dimsWhenDisabled: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    /// `.plain` 按钮禁用时整块的不透明度，照 macOS 上系统按钮的样子量的。
    private static let disabledOpacity: Double = 0.55

    func body(content: Content) -> some View {
        content
            .opacity(dimsWhenDisabled && !isEnabled ? Self.disabledOpacity : 1)
            .contentShape(Rectangle())
            .onTapGesture { if isEnabled { action() } }
            // 系统按钮在窗口没被激活时第一下就能点中;点按手势默认只拿来激活窗口,要点第二下。
            .allowsWindowActivationEvents(true)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { if isEnabled { action() } }
    }
}
#endif

// macOS 辅助功能会在后台读取开关、选择器和滑块。渲染时在主线程取值，
// 绑定的读取只访问这次渲染的快照，实际修改仍交给主线程上的服务。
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

extension Binding {
    /// 让这个绑定的写入自带动画事务，等价于 SwiftUI 的 `animation(_:)`，但会照顾「减少动态效果」。
    ///
    /// 给「开关一开就展开几行子项」这类设置项用：`Toggle(isOn: $enabled.pmAnimated())`。
    /// 被它带出来的行自己挂过渡。
    @MainActor
    func pmAnimated(_ motion: PMMotion = .list) -> Binding<Value> {
        animation(motion.resolved(reduceMotion: PMMotionAccessibility.reduceMotion))
    }
}

/// 给读不到环境的调用点用 —— 按钮的 action、服务层回调这些地方没有 `@Environment`。
///
/// 只包住要变的那几个状态；范围一大，无关的视图也会跟着一起动。
@MainActor
func pmWithAnimation<Result>(_ motion: PMMotion, _ body: () throws -> Result) rethrows -> Result {
    try withAnimation(motion.resolved(reduceMotion: PMMotionAccessibility.reduceMotion), body)
}

/// 按下时缩一下、暗一点。调用处写 `.buttonStyle(.pmPressable)`。
struct PMPressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        PMPressableLabel(configuration: configuration)
    }
}

extension ButtonStyle where Self == PMPressableButtonStyle {
    static var pmPressable: PMPressableButtonStyle { PMPressableButtonStyle() }
}

// MARK: - 实现

private struct PMAnimationModifier<V: Equatable>: ViewModifier {
    let motion: PMMotion
    let value: V

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(motion.resolved(reduceMotion: reduceMotion), value: value)
    }
}

private struct PMAppearFadeModifier: ViewModifier {
    let motion: PMMotion

    @Environment(\.pmPageEntering) private var pageEntering
    @State private var appeared = false

    func body(content: Content) -> some View {
        content
            .opacity(appeared ? 1 : 0)
            .onAppear {
                // 外面整页正在入场: 跟着整页一起出现, 不再自己叠一层淡入。
                if pageEntering {
                    appeared = true
                } else {
                    withAnimation(motion.animation) { appeared = true }
                }
            }
    }
}

private struct PMPageEnteringKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// 外层页面正在 `pmPageEnter` 入场。
    var pmPageEntering: Bool {
        get { self[PMPageEnteringKey.self] }
        set { self[PMPageEnteringKey.self] = newValue }
    }
}

private struct PMPageEnterModifier: ViewModifier {
    @Environment(\.pmPageEntering) private var outerPageEntering
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false
    @State private var risen = false
    @State private var entering = true

    func body(content: Content) -> some View {
        content
            .environment(\.pmPageEntering, entering)
            .opacity(visible ? 1 : 0)
            .offset(y: risen ? 0 : 8)
            .onAppear {
                #if os(macOS)
                // 新的一页出来了(也有页内直接打开的详情):打开它的那串连击后面几下不交给它。
                MacMultiClickPageMonitor.shared.pageDidChange()
                #endif
                if outerPageEntering {
                    visible = true
                    risen = true
                    return
                }
                withAnimation(PMMotion.pageSwitch.animation) { visible = true }
                if let rise = PMMotion.list.resolved(reduceMotion: reduceMotion) {
                    withAnimation(rise) { risen = true }
                } else {
                    risen = true
                }
            }
            .task {
                // 入场的时长之后, 再出现的内容各自淡入。
                try? await Task.sleep(for: .milliseconds(260))
                entering = false
            }
    }
}

private struct PMPageSwapModifier: ViewModifier {
    @State private var entering: Bool

    init(isActive: Bool) {
        _entering = State(initialValue: isActive)
    }

    func body(content: Content) -> some View {
        content
            // 只往「正在入场」那边拨：外面整页自己在入场时不去改它。
            .transformEnvironment(\.pmPageEntering) { if entering { $0 = true } }
            .task {
                guard entering else { return }
                // 和 `pmPageEnter` 同一段入场时长，之后再出现的内容各自淡入。
                try? await Task.sleep(for: .milliseconds(260))
                entering = false
            }
    }
}

private struct PMEntranceModifier: ViewModifier {
    let delay: TimeInterval
    let rise: CGFloat

    @Environment(\.pmPageEntering) private var pageEntering
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealed: Bool

    init(delay: TimeInterval, rise: CGFloat, isActive: Bool) {
        self.delay = delay
        self.rise = rise
        _revealed = State(initialValue: !isActive)
    }

    func body(content: Content) -> some View {
        content
            .opacity(revealed ? 1 : 0)
            .offset(y: revealed || reduceMotion ? 0 : rise)
            .onAppear {
                guard !revealed else { return }
                if pageEntering {
                    revealed = true
                    return
                }
                // 位移档在减少动态效果时被判成 nil，这里退回纯淡入，不能退成硬切。
                let animation = PMMotion.entrance.resolved(reduceMotion: reduceMotion)
                    ?? PMMotion.contentAppear.animation
                withAnimation(animation.delay(delay)) { revealed = true }
            }
    }
}

private struct PMPopInModifier: ViewModifier {
    let delay: TimeInterval
    let initialScale: CGFloat

    @Environment(\.pmPageEntering) private var pageEntering
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var popped = false
    @State private var visible = false

    func body(content: Content) -> some View {
        content
            .opacity(visible ? 1 : 0)
            .scaleEffect(popped || reduceMotion ? 1 : initialScale)
            .onAppear {
                guard !popped || !visible else { return }
                if pageEntering {
                    visible = true
                } else {
                    withAnimation(PMMotion.contentAppear.animation.delay(delay)) { visible = true }
                }
                if let pop = PMMotion.pop.resolved(reduceMotion: reduceMotion) {
                    withAnimation(pop.delay(delay)) { popped = true }
                } else {
                    popped = true
                }
            }
    }
}

private struct PMPlaybackModeSymbolEffect<Repeat: Equatable>: ViewModifier {
    let shuffleEnabled: Bool
    let repeatMode: Repeat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bounceToken = 0
    @State private var rotateToken = 0

    private struct Mode: Equatable {
        let shuffleEnabled: Bool
        let repeatMode: Repeat
    }

    func body(content: Content) -> some View {
        content
            .symbolEffect(.bounce, options: .nonRepeating, value: bounceToken)
            .symbolEffect(.rotate, options: .nonRepeating, value: rotateToken)
            .onChange(of: Mode(shuffleEnabled: shuffleEnabled, repeatMode: repeatMode)) { old, new in
                guard !reduceMotion else { return }
                if old.shuffleEnabled != new.shuffleEnabled {
                    bounceToken &+= 1
                } else if old.repeatMode != new.repeatMode {
                    rotateToken &+= 1
                }
            }
    }
}

private struct PMSlideTransitionModifier: ViewModifier {
    let edge: Edge
    let motion: PMMotion?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.transition(transition)
    }

    private var transition: AnyTransition {
        let base = shape
        guard let animation = pmTransitionAnimation(motion, reduceMotion: reduceMotion) else { return base }
        return base.animation(animation)
    }

    private var shape: AnyTransition {
        if reduceMotion { return .opacity }
        return AnyTransition.move(edge: edge).combined(with: .opacity)
    }
}

private struct PMFadeTransitionModifier: ViewModifier {
    let motion: PMMotion?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.transition(transition)
    }

    private var transition: AnyTransition {
        let base = AnyTransition.opacity
        guard let animation = pmTransitionAnimation(motion, reduceMotion: reduceMotion) else { return base }
        return base.animation(animation)
    }
}

private struct PMHoverLiftModifier: ViewModifier {
    let hoverScale: CGFloat
    let cornerRadius: CGFloat?

    #if os(macOS)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(alignment: .center) { plate }
            .scaleEffect(currentScale)
            .brightness(currentBrightness)
            .onHover { hovering = $0 }
            .animation(PMMotion.hover.animation, value: hovering)
    }

    @ViewBuilder
    private var plate: some View {
        if let cornerRadius, hovering {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.primary.opacity(Self.plateOpacity))
        }
    }

    private var currentScale: CGFloat {
        guard hovering, !reduceMotion else { return 1 }
        return hoverScale
    }

    /// 不缩放时总得留点反馈，提亮一档代替。
    private var currentBrightness: Double {
        guard hovering, reduceMotion else { return 0 }
        return Self.reducedBrightness
    }

    private static let plateOpacity: Double = 0.06
    private static let reducedBrightness: Double = 0.06
    #else
    func body(content: Content) -> some View { content }
    #endif
}

/// `ButtonStyle` 不是视图，里面的 `@Environment` 不会被填。要读环境就得进一层真视图。
private struct PMPressableLabel: View {
    let configuration: ButtonStyleConfiguration

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        configuration.label
            .scaleEffect(currentScale)
            .opacity(currentOpacity)
            // 缩放已经按「减少动态效果」去掉了，剩下的透明度变化不是位移，两种设置下都走同一条曲线。
            .animation(PMMotion.press.animation, value: configuration.isPressed)
    }

    private var currentScale: CGFloat {
        guard configuration.isPressed, !reduceMotion else { return 1 }
        return Self.pressedScale
    }

    private var currentOpacity: Double {
        configuration.isPressed ? Self.pressedOpacity : 1
    }

    private static let pressedScale: CGFloat = 0.97
    private static let pressedOpacity: Double = 0.82
}

/// 环境之外读「减少动态效果」。
@MainActor
private enum PMMotionAccessibility {
    static var reduceMotion: Bool {
        #if os(macOS)
        return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #elseif os(iOS)
        return UIAccessibility.isReduceMotionEnabled
        #else
        return false
        #endif
    }
}

// MARK: - 被系统接走的手势

#if os(iOS) || os(macOS)
/// 手势挂在视图上的方式,和 `gesture(_:including:)`、`simultaneousGesture(_:including:)` 一一对应。
enum PMGestureAttachment {
    case exclusive
    case simultaneous
}

/// 这次手势有没有正常结束。不可观察:手势每一帧都写。
@MainActor
private final class PMGestureEndFlag {
    /// 没有手势在进行时也是 true,出现时不会误报一次取消。
    var ended = true
}

/// 手势被系统接走时(从屏幕顶端拉通知中心、控制中心,从底边上滑回主屏,来电横幅,别的手指按下)
/// SwiftUI 不调 `onEnded`:跟手写进状态的位移、高亮、放大就停在半路,要等下一次拖动才复位。
/// 这里在手势状态复位而结束回调没来时调一次 `onCancel`,由调用处复位或照松手收尾。
private struct PMCancellableGestureModifier<G: Gesture>: ViewModifier {
    let gesture: G
    let attachment: PMGestureAttachment
    let mask: GestureMask
    let onCancel: () -> Void

    @GestureState private var isActive = false
    @State private var flag = PMGestureEndFlag()

    func body(content: Content) -> some View {
        let flag = self.flag
        let tracked = gesture
            .updating($isActive) { _, active, _ in
                active = true
                flag.ended = false
            }
            .onEnded { _ in flag.ended = true }
        Group {
            switch attachment {
            case .exclusive:
                content.gesture(tracked, including: mask)
            case .simultaneous:
                content.simultaneousGesture(tracked, including: mask)
            }
        }
        // 手势状态只在开始、结束时各变一次;只有这个修饰符跟着重算,挂它的页面不重建。
        .task(id: isActive) {
            guard !isActive else { return }
            // 正常松手时 onEnded 与状态复位前后脚到;让出一轮,等 onEnded 跑完再看它来没来。
            await Task.yield()
            guard !Task.isCancelled, !isActive, !flag.ended else { return }
            flag.ended = true
            onCancel()
        }
    }
}

extension View {
    /// 挂一个被系统接走时会通知的手势,见 `PMCancellableGestureModifier`。
    func pmGesture<G: Gesture>(
        _ gesture: G,
        attachment: PMGestureAttachment = .exclusive,
        including mask: GestureMask = .all,
        onCancel: @escaping () -> Void
    ) -> some View {
        modifier(PMCancellableGestureModifier(gesture: gesture, attachment: attachment, mask: mask, onCancel: onCancel))
    }
}
#endif
