import Foundation
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
import UIKit.UIGestureRecognizerSubclass
#endif

/// 双击、三击是连着的一串点(按下时点数依次是 1、2、3)。这一串的第一下就换了页 —— 点卡片进歌单、专辑、
/// 艺人,点侧栏,点返回 —— 后面几下不再交给新的那一页:页面换得比第二下快,双击打开歌单时第二下正好落在
/// 刚出来的歌曲行(双击是播放)或「播放」键上,歌单还没看到就开播了。
/// 只吞同一串里换页之后的那几下(连同它们的松开、拖动);点数回到 1 的新一下照常。
/// 只在 Mac 上接到鼠标事件(`MacMultiClickPageMonitor`);判断本身不分平台,单元测试在 iPhone 模拟器上跑。
struct MultiClickPageGuard: Equatable, Sendable {
    enum Phase: Sendable {
        case down
        case up
        case dragged
    }

    /// 这一串第一下按下时的页序号和窗口。
    private var sequencePage: Int?
    private var sequenceWindow: Int?
    /// 这一串已经吞掉了一下:之后的松开、拖动和后面几下一起吞,直到新的一串。
    private(set) var isSwallowing = false

    /// 这一下能不能交给窗口。`clickCount` 只看按下;`page` 是现在的页序号,每换一页加一。
    mutating func admits(_ phase: Phase, clickCount: Int, window: Int, page: Int) -> Bool {
        guard phase == .down else { return !isSwallowing }
        if clickCount <= 1 || window != sequenceWindow {
            sequencePage = page
            sequenceWindow = window
            isSwallowing = false
            return true
        }
        if isSwallowing { return false }
        guard let sequencePage, sequencePage != page else { return true }
        isSwallowing = true
        return false
    }
}

#if os(macOS)
/// 把 `MultiClickPageGuard` 接到 App 的鼠标左键事件上。换页的地方(详情栈、侧栏换页、页内打开的详情)
/// 调 `pageDidChange()`;主窗口详情区出现时装上监听。
@MainActor
final class MacMultiClickPageMonitor {
    static let shared = MacMultiClickPageMonitor()

    private var page = 0
    private var state = MultiClickPageGuard()
    private var monitor: Any?

    func pageDidChange() {
        page &+= 1
    }

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged]) { event in
            let phase: MultiClickPageGuard.Phase = switch event.type {
            case .leftMouseDown: .down
            case .leftMouseUp: .up
            default: .dragged
            }
            // 拖动事件不能读 clickCount。
            let clickCount = phase == .dragged ? 0 : event.clickCount
            let window = event.windowNumber
            // 本地事件监听在主线程同步回调, SDK 没标 @MainActor。
            let admitted = MainActor.assumeIsolated {
                MacMultiClickPageMonitor.shared.admits(phase, clickCount: clickCount, window: window)
            }
            return admitted ? event : nil
        }
    }

    private func admits(_ phase: MultiClickPageGuard.Phase, clickCount: Int, window: Int) -> Bool {
        state.admits(phase, clickCount: clickCount, window: window, page: page)
    }
}
#endif

/// 点一下不只会推入新页:搜索词换成结果、队列和目录盖上来,也会把原处换成一列一点就播的行。
/// 新内容一出来就叫 `note()`:紧跟着落在原处的那一下是冲着旧内容去的,不交给它。
/// 只有叫过的地方才拦,别的弹出页、警告、菜单、选择器照常一点就动。没有刚点过,叫了也没有作用。
@MainActor
enum TapTargetReplacement {
    /// `reusesTappedView`:在点按的动作里叫,点的那一行自己要换成别的内容。列表会重用格子,视图可能还是原来那个,
    /// 不能当成「按钮还在原处」放过去。
    static func note(reusesTappedView: Bool = false) {
        #if os(macOS)
        MacMultiClickPageMonitor.shared.pageDidChange()
        #elseif os(iOS)
        FollowUpTapRecognizer.noteReplacement(reusesTappedView: reusesTappedView)
        #endif
    }
}

/// iPhone、iPad 上的同一件事:点一下歌单进了详情,同一个位置紧跟着的第二下落在刚出来的歌曲行上,
/// 歌单还没看到就开播了。系统给触摸数的点数只认很快的连点,没看到反应又补的一下常常更慢,
/// 所以看两下的间隔、位置和中间换没换页。
/// 只管点按:手指一挪、一按住、又落下一根,就当没拦过,滑动、长按、捏合照常。
/// 判断不分平台,也不持有页面;接到触摸上的是 `FollowUpTapRecognizer`。
struct FollowUpTapGuard: Equatable, Sendable {
    /// 两下按下隔多久以内算紧跟着。松手、换页到推入动画走完要 0.6 秒左右,看清新页、挑中一行再按下还要将近半秒:
    /// 一秒以内的第二下是冲着旧页去的(实测隔 0.3–0.8 秒每次都误播)。再长就会拦到一层层往里点文件夹的人。
    static let timeLimit: TimeInterval = 1
    /// 第二下按下时新页还在推入就放宽到这么久:页面开得慢,点的人看到的一直是旧页。有个头,转场迟迟不收尾也不会一直拦。
    static let openingTimeLimit: TimeInterval = 2.5
    /// 原地换上的内容露面以后至少拦这么久。搜索结果可能过一秒多才到,只从上一下算起就漏了;看清以后再点的不会这么快。
    static let replacementTimeLimit: TimeInterval = 0.5
    /// 隔多远以内算同一个位置。44 点是系统建议的最小点按目标,对着同一处补一下偏不出这么多;点相邻的一行、旁边的卡片照常。
    static let radius: CGFloat = 44
    /// 手指挪了这么多就不是点按了,和列表开始滚动的距离一样。
    static let movementTolerance: CGFloat = 10
    /// 按得比这久也不是点按。赶在系统长按(0.5 秒)之前放手,长按菜单、按住拖动照常。
    static let longestTap: TimeInterval = 0.45

    private struct Touch: Equatable {
        let point: CGPoint
        let time: TimeInterval
    }

    /// 上一下交出去的点按落在哪、当时手指底下是哪一页。
    private var previous: Touch?
    private var previousPage: ObjectIdentifier?
    /// 那一下之后,手指底下的内容什么时候原地换掉、被盖住的(`TapTargetReplacement`)。没换过是 nil。
    private(set) var replacedAt: TimeInterval?
    /// 先扣着的这一下,松手时才知道是不是点按。
    private var held: Touch?
    /// 这一下是因为落在了已经从导航栈退场、仍在走收尾动画的旧页面上而扣住的;吞掉后不改 `previous`,紧接着点底下露出的页面照常。
    private(set) var holdsExitingPage = false

    var isHolding: Bool { held != nil }

    /// 手指落在了正在从导航栈退场的旧页残影上:只拦点按,拖拽、滑动照旧放手。
    mutating func holdExitingPageTap(at point: CGPoint, time: TimeInterval) {
        held = Touch(point: point, time: time)
        holdsExitingPage = true
    }

    /// 手指按下。`pages` 是导航栈里从根到手指底下的各页;上一下那一页垫在现在这一页下面,才是点开了更深的一页。
    /// `onSameView`:还是上一下点到的那个视图,它没被换掉(开合队列的按钮留在原处),连点照常。
    /// 返回真:先扣着,不交给新页。
    mutating func touchDown(
        at point: CGPoint, time: TimeInterval, pages: [ObjectIdentifier], isOpening: Bool, onSameView: Bool = false
    ) -> Bool {
        holdsExitingPage = false
        var keepsReplacement = false
        if let previous, hypot(point.x - previous.point.x, point.y - previous.point.y) < Self.radius {
            let elapsed = time - previous.time
            if isMeantForOldContent(
                time: time, elapsed: elapsed, pages: pages, isOpening: isOpening, onSameView: onSameView
            ) {
                held = Touch(point: point, time: time)
                return true
            }
            // 紧跟着又点在原来的视图上:弹出页说过要盖上来,只是还没盖到这里。接着的第三下仍要拦。
            keepsReplacement = onSameView && elapsed < Self.timeLimit
        }
        held = nil
        previous = Touch(point: point, time: time)
        previousPage = pages.last
        if !keepsReplacement { replacedAt = nil }
        return false
    }

    private func isMeantForOldContent(
        time: TimeInterval, elapsed: TimeInterval, pages: [ObjectIdentifier], isOpening: Bool, onSameView: Bool
    ) -> Bool {
        let isSoon = elapsed < (isOpening ? Self.openingTimeLimit : Self.timeLimit)
        if let previousPage, pages.dropLast().contains(previousPage) { return isSoon }
        guard let replacedAt, !onSameView, elapsed < Self.openingTimeLimit else { return false }
        return isSoon || time - replacedAt < Self.replacementTimeLimit
    }

    /// 上一下点按底下的内容换掉了。再点别处就不算数了;一次点按可以换几回,从最后一回算。
    mutating func noteReplacement(at time: TimeInterval) {
        guard previous != nil else { return }
        replacedAt = time
    }

    /// 扣着的这一下还算不算点按。落到已退场旧页上的触摸绝不因横移超过 10pt 或按住超时而放回给旧页按钮。
    func isStillTap(at point: CGPoint, time: TimeInterval) -> Bool {
        guard let held else { return false }
        if holdsExitingPage { return true }
        return time - held.time < Self.longestTap
            && hypot(point.x - held.point.x, point.y - held.point.y) <= Self.movementTolerance
    }

    /// 松手。返回和上一下的间隔:这一下吞掉;不是点按就返回 nil 并放手。
    /// 吞掉之后仍从第一下算起,连点三下都拦得住,过了时限再点就是新的一下。
    mutating func touchUp(at point: CGPoint, time: TimeInterval) -> TimeInterval? {
        guard isStillTap(at: point, time: time), let held else {
            release()
            return nil
        }
        if holdsExitingPage {
            self.held = nil
            self.holdsExitingPage = false
            return 0
        }
        guard let previous else {
            release()
            return nil
        }
        self.held = nil
        return held.time - previous.time
    }

    /// 不扣了。这一下算新页上的操作,之后在同一个位置再点不再拦。
    mutating func release() {
        guard isHolding else { return }
        if holdsExitingPage {
            held = nil
            holdsExitingPage = false
            return
        }
        self = FollowUpTapGuard()
    }
}

#if os(iOS)
/// 把 `FollowUpTapGuard` 接到窗口的触摸上,一个窗口一个。推入的页面都归它管,各页不用另接。
/// 平常的触摸在 `shouldReceive` 就回绝了,不进任何手势的判定;只有可能是补点的那一下才收下。
/// 收下以后点按类的手势等它的结果,滚动、返回这些拖动不等它,拖动一开始它就让开。
/// 弹出页、原地换掉的内容、标签栏和它上面的迷你条不在导航栈里,只在换内容的地方叫过 `TapTargetReplacement` 时才拦;
/// 极简外壳的上下栏挂在各页里面,按那一页算。
final class FollowUpTapRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private(set) var tapGuard = FollowUpTapGuard()
    /// 上一下交出去的点按落在哪个视图上。
    private weak var previousView: UIView?
    private var isTracking = false
    /// 按够了时长再多留这么一小段才放手。主线程卡过一下时,到点的定时器会排在还没送来的松手前面,不留就把补的那一下放过去了。
    private static let lateReleaseAllowance: TimeInterval = 0.05

    init() {
        super.init(target: nil, action: nil)
        delegate = self
        allowedPressTypes = []
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // 扣着一下的时候又落下一根手指:收下来,在 touchesBegan 里放手。
        if isTracking { return true }
        // 旁白、切换控制替人点的位置由系统定,连着两次激活都是有意的。语音控制查不到开没开,但一秒里说不完两句口令。
        guard !UIAccessibility.isVoiceOverRunning, !UIAccessibility.isSwitchControlRunning else {
            Self.isHandlingExitingTouch = false
            Self.lastTouchedStackPageController = nil
            tapGuard = FollowUpTapGuard()
            return false
        }
        Self.lastTouched = self
        let location = Self.navigationPages(under: touch.view)
        Self.lastTouchedStackPageController = location.stackPageController ?? location.exitingController
        if location.isExiting {
            Self.isHandlingExitingTouch = true
            if let exitingController = location.exitingController {
                let nav = (exitingController.parent as? UINavigationController)
                    ?? exitingController.navigationController
                    ?? location.exitingNavigation
                let stillInStack = nav?.viewControllers.contains(where: { $0 === exitingController }) ?? false
                let isInteractive = nav?.transitionCoordinator?.isInteractive ?? false
                if !stillInStack, !isInteractive {
                    exitingController.viewIfLoaded?.isUserInteractionEnabled = false
                }
            }
            tapGuard.holdExitingPageTap(at: touch.location(in: nil), time: touch.timestamp)
            return true
        }
        Self.isHandlingExitingTouch = false
        let holds = tapGuard.touchDown(
            at: touch.location(in: nil), time: touch.timestamp,
            pages: location.pages, isOpening: location.isOpening,
            onSameView: touch.view != nil && touch.view === previousView
        )
        if !holds { previousView = touch.view }
        return holds
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        !(otherGestureRecognizer is UIPanGestureRecognizer)
    }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
        preventingGestureRecognizer is UIPanGestureRecognizer
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        if tapGuard.holdsExitingPage {
            guard !isTracking else { return }
            isTracking = true
            return
        }
        guard !isTracking, tapGuard.isHolding, touches.count == 1, let touch = touches.first,
              (event.allTouches?.count ?? 1) <= 1, !event.buttonMask.contains(.secondary) else {
            letGo()
            return
        }
        isTracking = true
        let elapsed = ProcessInfo.processInfo.systemUptime - touch.timestamp
        let delay = FollowUpTapGuard.longestTap - Self.lateReleaseAllowance - elapsed
        perform(#selector(holdIsEnding), with: nil, afterDelay: max(0, delay), inModes: [.common])
    }

    @objc private func holdIsEnding() {
        perform(#selector(letGo), with: nil, afterDelay: Self.lateReleaseAllowance, inModes: [.common])
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard isTracking, let touch = touches.first else { return }
        if !tapGuard.isStillTap(at: touch.location(in: nil), time: touch.timestamp) { letGo() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        defer { Self.scheduleClearExitingTouchFlag() }
        guard isTracking, state == .possible, let touch = touches.first,
              let gap = tapGuard.touchUp(at: touch.location(in: nil), time: touch.timestamp) else {
            letGo()
            return
        }
        isTracking = false
        state = .recognized
        plog("follow-up tap on a page just opened ignored, gap=\(Int(gap * 1000))ms")
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        Self.scheduleClearExitingTouchFlag()
        letGo()
    }

    /// 被拖动接走时不经过上面几个回调,在这里收尾。
    override func reset() {
        super.reset()
        NSObject.cancelPreviousPerformRequests(withTarget: self)
        Self.scheduleClearExitingTouchFlag()
        guard isTracking else { return }
        isTracking = false
        tapGuard.release()
    }

    @objc private func letGo() {
        isTracking = false
        tapGuard.release()
        Self.scheduleClearExitingTouchFlag()
        if state == .possible { state = .failed }
    }
}

extension FollowUpTapRecognizer {
    private static var windowObserver: (any NSObjectProtocol)?
    /// 最后被点到的那个窗口的:换内容的动作不知道自己在哪个窗口,是这一下点出来的。
    private static weak var lastTouched: FollowUpTapRecognizer?
    /// 当前正在派发的触摸是否落在已退场旧页上（供第二层播放门禁读取）。
    private(set) static var isHandlingExitingTouch = false
    /// 最近一次触摸命中的导航栈页控制器（供第二层播放门禁校验栈顶活性）。
    private(set) static weak var lastTouchedStackPageController: UIViewController?

    private static func scheduleClearExitingTouchFlag() {
        guard isHandlingExitingTouch else { return }
        DispatchQueue.main.async {
            isHandlingExitingTouch = false
        }
    }

    static func resetSharedTouchStateForTesting() {
        isHandlingExitingTouch = false
        lastTouchedStackPageController = nil
    }

    /// 启动时叫一次,早于第一个窗口。窗口要先显示才点得到,显示时挂上就赶得上第一下;iPad 后开的窗口同样。
    static func install() {
        guard windowObserver == nil else { return }
        windowObserver = NotificationCenter.default.addObserver(
            forName: UIWindow.didBecomeVisibleNotification, object: nil, queue: .main
        ) { note in
            let window = note.object as? UIWindow
            MainActor.assumeIsolated { FollowUpTapRecognizer.attach(to: window) }
        }
    }

    /// 只挂 App 自己的窗口:CarPlay、外接屏是别的场景角色,键盘这类系统窗口当不了主窗口。
    static func attach(to window: UIWindow?) {
        guard let window, window.canBecomeKey, window.windowScene?.session.role == .windowApplication,
              recognizer(in: window) == nil else { return }
        window.addGestureRecognizer(FollowUpTapRecognizer())
    }

    static func noteReplacement(reusesTappedView: Bool = false) {
        guard let lastTouched else { return }
        if reusesTappedView { lastTouched.previousView = nil }
        lastTouched.tapGuard.noteReplacement(at: ProcessInfo.processInfo.systemUptime)
    }

    /// 刚点的这颗按钮换的是它旁边的内容,自己还在原处,只是跟着整页重建、视图换了一个(队列的列表和唱片架切换键):
    /// 接着在原处点是连点,不拦。
    static func tappedControlStays() {
        lastTouched?.tapGuard = FollowUpTapGuard()
    }

    /// 这个窗口里正扣着一下:自己看触摸的反馈(歌曲行的按下和轻震)这时不出,免得像是开播了。
    static func isHoldingTap(in window: UIWindow?) -> Bool {
        recognizer(in: window)?.tapGuard.isHolding ?? false
    }

    private static func recognizer(in window: UIWindow?) -> FollowUpTapRecognizer? {
        window?.gestureRecognizers?.first { $0 is FollowUpTapRecognizer } as? FollowUpTapRecognizer
    }

    /// 手指底下的视图在导航栈里的位置:从根到它所在那一页的各页、那个栈(或弹出页)是不是正在打开,
    /// 以及这一页是不是已经从父容器退场却仍在走收尾动画(`isExiting`, 即使手势接管后已无 `transitionCoordinator`)。
    /// 分栏、嵌套的栈从外往里接。只取标识与当前帧的弱引用检查。
    static func navigationPages(
        under view: UIView?
    ) -> (
        pages: [ObjectIdentifier],
        isOpening: Bool,
        isExiting: Bool,
        exitingController: UIViewController?,
        exitingNavigation: UINavigationController?,
        stackPageController: UIViewController?
    ) {
        var pages: [ObjectIdentifier] = []
        var isOpening = false
        var isExiting = false
        var exitingController: UIViewController?
        var exitingNavigation: UINavigationController?
        var stackPageController: UIViewController?
        var chain: [UIViewController] = []
        var responder: UIResponder? = view
        while let current = responder {
            if let controller = current as? UIViewController {
                chain.append(controller)
                // 弹出页的响应链会接回把它弹出来的那一页:到这里为止,弹出页不算更深的一页。
                if controller.parent == nil, controller.presentingViewController != nil {
                    break
                }
            }
            responder = current.next
        }

        for (index, controller) in chain.enumerated() {
            if controller.isMovingFromParent {
                isExiting = true
                exitingController = exitingController ?? controller
            }
            let enclosingNavigation: UINavigationController? = (controller.parent as? UINavigationController)
                ?? controller.navigationController
                ?? chain[(index + 1)...].first(where: { $0 is UINavigationController }) as? UINavigationController
            if let navigation = enclosingNavigation {
                let stack = navigation.viewControllers
                if let depth = stack.firstIndex(where: { $0 === controller }) {
                    if controller.parent === navigation {
                        pages.insert(contentsOf: stack[...depth].map { ObjectIdentifier($0) }, at: 0)
                        isOpening = isOpening || navigation.transitionCoordinator != nil
                        if stackPageController == nil { stackPageController = controller }
                    }
                } else if navigation.transitionCoordinator?.viewController(forKey: .from) === controller {
                    isExiting = true
                    exitingController = exitingController ?? controller
                    exitingNavigation = exitingNavigation ?? navigation
                } else if !stack.isEmpty,
                          controller !== navigation,
                          controller.presentingViewController == nil,
                          !chain.contains(where: { candidate in stack.contains { $0 === candidate } }),
                          let controllerView = controller.viewIfLoaded,
                          controllerView.isDescendant(of: navigation.view),
                          !controllerView.isDescendant(of: navigation.navigationBar),
                          !(navigation.toolbar.map { controllerView.isDescendant(of: $0) } ?? false) {
                    isExiting = true
                    exitingController = exitingController ?? controller
                    exitingNavigation = exitingNavigation ?? navigation
                }
            }
            if controller.parent == nil, controller.presentingViewController != nil {
                isOpening = isOpening || controller.isBeingPresented
                break
            }
        }
        return (pages, isOpening, isExiting, exitingController, exitingNavigation, stackPageController)
    }
}
#endif
