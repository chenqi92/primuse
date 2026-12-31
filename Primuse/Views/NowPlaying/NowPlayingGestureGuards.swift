import PrimuseKit
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// 收起手势与翻页、切歌同时收到拖动。只在起手时读一次页面状态；封面横滑途中即使折返带出纵向位移也不下拉。
@MainActor
final class NowPlayingMinimizeDragActivity {
    typealias Policy = NowPlayingDismissGesturePolicy
    var startLocation: CGPoint?
    var axis: Policy.Axis?
    #if os(iOS)
    /// 嵌在播放页里的唱片架(`NowPlayingRecordRackRegion`):在那儿往下拉是翻到下一首,不带着整页收起。
    let recordRacks = NSHashTable<UIView>.weakObjects()
    #endif
    private(set) var maximumStartY = Policy.topStartMaximumY
    private var leadingDistance = 0.0
    private var startsOnRecordRack = false
    private var ignoresDrag = false

    func update(
        start: CGPoint, translation: CGSize, width: CGFloat, height: CGFloat, isRTL: Bool,
        isAwayFromPlayer: @autoclosure () -> Bool, showsLyrics: @autoclosure () -> Bool
    ) -> Policy.Axis? {
        if startLocation != start {
            startLocation = start
            axis = nil
            let onPanel = isAwayFromPlayer()
            maximumStartY = onPanel || showsLyrics() ? Policy.topStartMaximumY : max(Policy.topStartMaximumY, height * 0.62)
            // 在转轮侧页从边缘横滑要回到播放器。
            leadingDistance = onPanel ? .infinity : Policy.distanceFromLeadingEdge(
                startX: start.x, containerWidth: width, layoutIsRightToLeft: isRTL
            )
            startsOnRecordRack = isOnRecordRack(start)
            ignoresDrag = TurntableTonearmDragClaim.shared.claimsGlobalStart(start)
        }
        if ignoresDrag || axis != nil { return axis }
        if leadingDistance > Policy.leadingEdgeMaximumX,
           NowPlayingCarouselPolicy.recognizedAxis(translationX: translation.width, translationY: translation.height) == .horizontal {
            ignoresDrag = true
            return nil
        }
        axis = Policy.recognizedAxis(
            startY: start.y, startDistanceFromLeadingEdge: leadingDistance,
            translationTowardCenter: Policy.translationTowardCenter(translationX: translation.width, layoutIsRightToLeft: isRTL),
            translationY: translation.height, verticalStartMaximumY: maximumStartY,
            startsOnRecordRack: startsOnRecordRack
        )
        return axis
    }

    /// 起手时才量。整页展开、拉下来又弹回都是直接挪图层,SwiftUI 报过的屏幕位置可能停在半路上。
    private func isOnRecordRack(_ point: CGPoint) -> Bool {
        #if os(iOS)
        recordRacks.allObjects.contains { $0.window != nil && $0.convert($0.bounds, to: nil).contains(point) }
        #else
        false
        #endif
    }
}

extension NowPlayingMinimizeDragActivity: Equatable {
    nonisolated static func == (lhs: NowPlayingMinimizeDragActivity, rhs: NowPlayingMinimizeDragActivity) -> Bool {
        lhs === rhs
    }
}

#if os(iOS)
/// 垫在唱片架底下的空视图,只用来让收起手势认出唱片架占着哪块地方。
struct NowPlayingRecordRackRegion: UIViewRepresentable {
    let minimizeDrag: NowPlayingMinimizeDragActivity

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        minimizeDrag.recordRacks.add(view)
    }
}
#endif

/// 控件跟着整页移动，松手仍可能落在原按钮里。拖动先取消子控件的点击，
/// 外层的 simultaneousGesture 继续收起页面；不延迟下一次独立点按。
/// 播放页里能点的一块（按钮行、歌名、评分、有声书的书名与章节那一行）都套它：上下滑着收起页面、
/// 或者只是滑一下时，起手落在按钮上也不会按下去。
struct NowPlayingControlDragCancellation: ViewModifier {
    static let minimumDistance: CGFloat = 12

    func body(content: Content) -> some View {
        content.highPriorityGesture(
            DragGesture(minimumDistance: Self.minimumDistance, coordinateSpace: .global)
        )
    }
}

/// 播放页的左边沿（侧滑收起从这里起手）。进度条拿它认出「从左边往右一划、手指擦过进度条」的那一下，
/// 不拖进度（`NowPlayingInteractionPolicy.startsAtLeadingEdge`）。只有能侧滑收起的播放页给这个值。
struct NowPlayingEdgeSwipeZone: Equatable {
    /// 整个播放页的宽度，和侧滑收起手势用的是同一个（`.global` 坐标）。
    var containerWidth: CGFloat
    var isRightToLeft: Bool
    /// 收起手势本身。唱片架在它那里登记(`recordRacks`)。
    let minimizeDrag: NowPlayingMinimizeDragActivity

    func contains(globalX x: CGFloat) -> Bool {
        NowPlayingInteractionPolicy.startsAtLeadingEdge(
            startX: Double(x), containerWidth: Double(containerWidth), layoutIsRightToLeft: isRightToLeft
        )
    }
}

extension EnvironmentValues {
    @Entry var nowPlayingEdgeSwipeZone: NowPlayingEdgeSwipeZone? = nil
}

extension ProgressScrubSession {
    /// 进度条起手。按在播放头上就从播放头按位移推，不跳到手指底下，左边沿那一条里也照样能拖
    /// (歌刚开始时播放头就在那里)；别处起手照旧落到手指那里，从左边沿起手的一划整下不拖进度。
    static func starting(
        interactionID: String?, edgeSwipeZone: NowPlayingEdgeSwipeZone?, startGlobalX: CGFloat,
        trackFrame: CGRect, value: TimeInterval, duration: TimeInterval, isRightToLeft: Bool = false
    ) -> ProgressScrubSession {
        let touchX = NowPlayingInteractionPolicy.localTrackPosition(
            globalX: Double(startGlobalX),
            trackMinX: Double(trackFrame.minX),
            trackMaxX: Double(trackFrame.maxX),
            isRightToLeft: isRightToLeft
        )
        let onPlayhead = NowPlayingInteractionPolicy.startsOnPlayhead(
            touchX: touchX, trackWidth: Double(trackFrame.width),
            value: value, duration: duration
        )
        return ProgressScrubSession(
            interactionID: interactionID,
            startsAtLeadingEdge: edgeSwipeZone?.contains(globalX: startGlobalX) == true,
            playheadAnchor: onPlayhead ? value : nil,
            seeksOnClick: seeksOnClick
        )
    }

    private static var seeksOnClick: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }
}

extension FocusInteractions {
    /// 进度条怎么拿键盘焦点。Mac 上只有开了「键盘导航」才拿:用鼠标点一下就拿焦点的话,
    /// 进度条外面会一直围着一圈粗蓝框。
    static var progressTrack: FocusInteractions {
        #if os(macOS)
        .activate
        #else
        .automatic
        #endif
    }
}

#if os(iOS)
// MARK: - 唱片架

/// 播放队列的唱片架翻到哪儿了。逐帧变的只有 `position`，只有摆封套的那几层读它；歌名、按钮、封套里的内容读后面几个，
/// 翻过一张、停稳了才变，翻动途中不跟着重算。
@MainActor
@Observable
final class QueueRackMotion {
    /// 停在第几张，翻动途中是小数，拉过头尾时略微超出（`QueueRecordRackLayout.give`）。
    private(set) var position: Double
    /// 面前的那一张。
    private(set) var focused: Int
    /// 正从第几张往下一张翻：露出哪些封套由它定。
    private(set) var front: Int
    /// 要看清的那一张：松手、点后排时马上就是要停的那一张，翻到面前时图已经清楚了；手指还按着时慢下来才换，快速拨过去的不算。
    private(set) var sharp: Int
    /// 上一次停稳的那一张。
    private(set) var rested: Int
    private(set) var isTurning = false
    @ObservationIgnored fileprivate weak var scroller: QueueRackScroller?

    init(at index: Int) {
        position = Double(index)
        focused = index
        front = index
        sharp = index
        rested = index
    }
}

extension QueueRackMotion {
    /// 松手以后要停的那一张。没在滑时就是面前这一张。
    var destination: Int { scroller?.destination ?? focused }

    /// 这一张用不用清楚的大图：要看清的和刚才停着的，连同各自前后一张。刚才停着的那几张停稳了才换回去，不在翻着时变糊。
    func isSharp(_ index: Int) -> Bool { abs(index - sharp) <= 1 || abs(index - rested) <= 1 }

    /// 从按钮上起手拨过架子以后，按钮跟着的那一下松手不算点：弹出页里的按钮，系统不一定会在拖动时取消它。
    var swallowsTap: Bool { scroller?.isFinishingButtonDrag ?? false }

    /// 把第几张摆到面前。手指正按着架子时不抢，停在哪听手指的。
    func show(_ index: Int, on turn: QueueRackTurn, animated: Bool) {
        let rest = turn.rest(at: index)
        if let scroller { scroller.show(rest, on: turn, animated: animated) } else { settle(at: rest.index) }
    }

    /// 返回面前换没换成另一张。
    fileprivate func move(to position: Double, count: Int) -> Bool {
        let last = max(0, count - 1)
        let front = max(0, min(last, Int(position.rounded(.down)))), focused = max(0, min(last, Int(position.rounded())))
        if self.position != position { self.position = position }
        if self.front != front { self.front = front }
        if !isTurning { isTurning = true }
        guard self.focused != focused else { return false }
        self.focused = focused
        return true
    }

    fileprivate func sharpen(_ index: Int) {
        if sharp != index { sharp = index }
    }

    fileprivate func settle(at index: Int) {
        if position != Double(index) { position = Double(index) }
        if front != index { front = index }
        if focused != index { focused = index }
        sharpen(index)
        if rested != index { rested = index }
        if isTurning { isTurning = false }
    }
}

/// 铺在唱片架最底下的系统滚动视图：只收手势、报位置，自己什么也不画。跟手、触控板、键盘、在弹出页里不和拉高收起打架，
/// 都是它本来就有的。它不管的几样在 `QueueRackScroller`。
struct QueueRackScrollSurface: UIViewRepresentable {
    let motion: QueueRackMotion
    let turn: QueueRackTurn
    /// 在转轮里横着划是翻页，架子不接。
    let yieldsToPaging: Bool
    /// 点在哪，这一层多大。
    let onTap: (CGPoint, CGSize) -> Void

    func makeCoordinator() -> QueueRackScroller { QueueRackScroller(motion: motion) }

    func makeUIView(context: Context) -> QueueRackScrollView { context.coordinator.view }

    func updateUIView(_ view: QueueRackScrollView, context: Context) {
        context.coordinator.update(
            turn, isEnabled: context.environment.isScrollEnabled, yieldsToPaging: yieldsToPaging, onTap: onTap
        )
    }

    static func dismantleUIView(_ view: QueueRackScrollView, coordinator: QueueRackScroller) {
        coordinator.stop()
    }
}

/// 架子上的按钮（播放、定位、下一首）盖在滚动视图上面，手指落在它们身上时滚动视图收不到，原先从那里一拨，动的是整张弹出页。
/// 套上它以后上下拖过十点就是拨唱片，没拖照常是点。横着划不接，留给翻页。
///
/// 挂在一组按钮外面，不挂在单个按钮上：翻回正在播放的那张时定位键会消失，手上这一拨不能跟着断。
struct QueueRackButtonDrag: UIGestureRecognizerRepresentable {
    let motion: QueueRackMotion
    /// 只有一张时没有可翻的，上下拖留给弹出页。
    let isEnabled: Bool

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        recognizer.maximumNumberOfTouches = 1
        recognizer.cancelsTouchesInView = true
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.delegate = context.coordinator
        recognizer.isEnabled = isEnabled
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        recognizer.isEnabled = isEnabled
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        // 按窗口坐标量：弹出页、转轮自己挪开时也对得上手指。
        let point = recognizer.location(in: nil)
        switch recognizer.state {
        case .began:
            motion.scroller?.handleBegan(recognizer, at: point, travel: recognizer.translation(in: nil))
            context.coordinator.moved(to: point)
        case .changed:
            motion.scroller?.handleMoved(to: point)
            context.coordinator.moved(to: point)
        case .ended:
            let finger = Double(recognizer.velocity(in: nil).y)
            motion.scroller?.handleEnded(speed: QueueRackTurn.speed(ofFinger: finger, restedFor: context.coordinator.rested))
        case .cancelled, .failed:
            motion.scroller?.handleEnded(speed: 0)
        default:
            break
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private weak var touch: UITouch?
        private var last: (point: CGPoint, time: TimeInterval)?

        /// 手指停了多久。两头都用触摸自己的时刻，主线程卡一下也不会把一甩看成停住。
        var rested: TimeInterval {
            guard let touch, let last else { return 0 }
            return touch.timestamp - last.time
        }

        func moved(to point: CGPoint) {
            guard let touch, last?.point != point else { return }
            last = (point, touch.timestamp)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            self.touch = touch
            last = nil
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let travel = pan.translation(in: nil)
            return abs(travel.y) > abs(travel.x)
        }

        /// 弹出页拉高、收起的那个拖动手势等这边先认：认成拨唱片，弹出页就不动。架子自己的滚动不等，一根手指搭在按钮上时，
        /// 另一根照样拨得动。
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            otherGestureRecognizer is UIPanGestureRecognizer && !(otherGestureRecognizer.view is QueueRackScrollView)
        }
    }
}

/// 滚动起步以前，手指的头十点系统不报；这里照实转给 `QueueRackScroller`。
final class QueueRackScrollView: UIScrollView {
    fileprivate weak var scroller: QueueRackScroller?
    private weak var finger: UITouch?

    override func layoutSubviews() {
        super.layoutSubviews()
        scroller?.viewDidLayout()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        guard finger == nil, let touch = touches.first else { return }
        finger = touch
        scroller?.touchDown(at: touch.location(in: nil))
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        guard let finger, touches.contains(finger) else { return }
        scroller?.touchMoved(to: finger.location(in: nil))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        lift(touches, handedOver: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        lift(touches, handedOver: true)
    }

    private func lift(_ touches: Set<UITouch>, handedOver: Bool) {
        guard let finger, touches.contains(finger) else { return }
        self.finger = nil
        scroller?.touchUp(handedOver: handedOver)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer, scroller?.leavesDragToPaging == true { return false }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

/// 滚动视图和架子之间：起步以前的那十点先跟上，松手以后接着手指的速度滑到某一张上，还在翻时落下的手指只是按住。
/// 都怎么算在 `QueueRackTurn`、`QueueRackGrip`、`QueueRackGlide`。
@MainActor
final class QueueRackScroller: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    let view = QueueRackScrollView()
    private let motion: QueueRackMotion
    private let tap = UITapGestureRecognizer()
    private var turn: QueueRackTurn?
    private var yieldsToPaging = false
    private var onTap: (CGPoint, CGSize) -> Void = { _, _ in }

    private var grip = QueueRackGrip()
    private var isPressed = false
    /// 手指按在哪（窗口坐标）。起步以后触摸归滚动视图了，靠它把系统没补的那一截补上。
    private var press: CGPoint?
    private var handedOverAt: TimeInterval = 0
    private var catchesUp = false
    /// 这一次拨动从哪里开始。
    private var origin = 0.0
    /// 正从按钮上拨着架子的手势（`QueueRackButtonDrag`），和它最近一次动的时刻。
    private weak var handle: UIGestureRecognizer?
    private var handledAt: Date?

    /// 松手那一刻定下的去处和速度，滚动视图一放手就滑过去。
    private var landing: (rest: QueueRackTurn.Rest, velocity: Double)?
    /// 正滑着的那一段，由自己的显示链接逐帧推。系统的减速越到最后越慢，改了终点以后怎么走也没有写明；自己推的接着手指的速度走，
    /// 停在哪、多久停住在哪台机器上都一样，手指一落下当场就停。
    private var run: QueueRackGlide?
    private var runBegan: TimeInterval?
    private var link: CADisplayLink?
    /// 这一段是点后排、定位要求的。被按停了又没拖就放开时，还去那一张，记在 `pending`。
    private var isRequested = false
    private var pending: Int?
    /// 这一段只是把停在两张之间的摆正，这时又滚起来（鼠标滚轮）就让开。
    private var isAligning = false
    /// 惯性会冲过头尾时由系统减速、回弹，这是它报的终点。
    private var goal: Double?
    /// 看上去停了、其实还差一点点的架子，按上去滚动视图只当是按停，认不出点按：记下来，没挪就放开时补上。
    private var quietTouch: (point: CGPoint, time: TimeInterval)?
    private var isAnswering = false
    private var placedSize = CGSize.zero
    private var isPlacing = false
    private var check: Task<Void, Never>?
    private var glance: Task<Void, Never>?
    private let trace = ForegroundReturnRecorder.Scroller(.queueRack)
    #if DEBUG
    private var probe: QueueRackProbe?
    #endif

    init(motion: QueueRackMotion) {
        self.motion = motion
        super.init()
        motion.scroller = self
        view.scroller = self
        view.delegate = self
        view.backgroundColor = .clear
        view.showsVerticalScrollIndicator = false
        view.contentInsetAdjustmentBehavior = .never
        // 手指一落下就知道，从头几点起就跟着走。
        view.delaysContentTouches = false
        // 架子的顶上是队尾：点状态栏不把人送到最后一首。
        view.scrollsToTop = false
        // 读屏认的是 SwiftUI 那边的一个控件（`queue.rack`）。
        view.accessibilityElementsHidden = true
        tap.addTarget(self, action: #selector(tapped))
        tap.delegate = self
        view.addGestureRecognizer(tap)
    }

    private var offset: Double { Double(view.contentOffset.y) }

    /// 架子画在哪。自己推着滑时以画着的为准。
    private var drawn: Double {
        if run != nil, let turn { return turn.offset(of: motion.position) }
        return grip.drawn(at: offset)
    }

    private var isHeld: Bool { isPressed || view.isTracking || view.isDragging || isHandled }

    // MARK: 摆放

    func update(
        _ turn: QueueRackTurn, isEnabled: Bool, yieldsToPaging: Bool, onTap: @escaping (CGPoint, CGSize) -> Void
    ) {
        self.onTap = onTap
        self.yieldsToPaging = yieldsToPaging
        // 只有一张时关掉滚动，上下拖由弹出页、播放页接去收起。翻页途中也关着，停在半路的随后摆正。
        let turns = isEnabled && turn.canTurn
        if view.isScrollEnabled != turns {
            view.isScrollEnabled = turns
            lookAgain()
        }
        guard self.turn != turn else { return }
        self.turn = turn
        place()
    }

    func viewDidLayout() {
        if view.bounds.size != placedSize { place() }
    }

    /// 架子换了大小、多了少了几首：滚动视图照着重新摆，画着的还是原来那一张。手指正按着也不松开，正滑着的接着滑。
    private func place() {
        guard let turn, view.bounds.height > 0 else { return }
        placedSize = view.bounds.size
        isPlacing = true
        view.contentSize = CGSize(width: placedSize.width, height: placedSize.height + CGFloat(turn.limit))
        isPlacing = false
        let drawn = turn.offset(of: motion.position)
        if isHeld {
            // 手指从现在的地方重新算起，见 `touchMoved`。
            press = nil
            catchesUp = false
            origin = drawn
            grip.rebase(to: drawn, at: offset)
        } else if run != nil {
            put(at: drawn)
        } else {
            hold(at: drawn)
            if motion.isTurning { lookAgain() }
        }
    }

    /// 滚动视图照着画着的摆。它会把位置凑到整像素上，差的那一点点由 `grip` 记着。
    private func put(at drawn: Double) {
        isPlacing = true
        view.setContentOffset(CGPoint(x: 0, y: drawn), animated: false)
        isPlacing = false
        grip.rebase(to: drawn, at: offset)
    }

    /// 停到 `drawn`：正滑着的、系统正减速的都停下。
    private func hold(at drawn: Double) {
        check?.cancel()
        endRun()
        goal = nil
        grip = QueueRackGrip()
        trace.requested()
        put(at: drawn)
    }

    fileprivate var destination: Int? {
        if let run { return run.index }
        guard let turn, let goal else { return nil }
        return turn.rest(near: goal).index
    }

    fileprivate func show(_ rest: QueueRackTurn.Rest, on turn: QueueRackTurn, animated: Bool) {
        guard isAnswering || !isHeld else { return }
        pending = nil
        // 还没排好版，或者新的首数还没交到这里：先记下是第几张，`place` 照它摆。
        guard self.turn == turn, placedSize.height > 0 else {
            endRun()
            return motion.settle(at: rest.index)
        }
        if animated, view.window != nil { glide(to: rest, velocity: nil) } else { align(to: rest) }
    }

    private func align(to rest: QueueRackTurn.Rest) {
        hold(at: rest.offset)
        pending = nil
        motion.settle(at: rest.index)
        #if DEBUG
        probe?.finish(at: rest.index)
        probe = nil
        #endif
    }

    /// 没有手指按着、也没有在滑时：已经在某一张上就算停稳，停在两张之间就滑到该停的那一张。
    private func comeToRest() {
        guard let turn, run == nil else { return }
        handle = nil
        if let pending {
            self.pending = nil
            return glide(to: turn.rest(at: pending), velocity: nil)
        }
        let drawn = drawn
        let rest = turn.rest(near: goal ?? drawn)
        guard abs(rest.offset - drawn) > 1 else { return align(to: rest) }
        glide(to: rest, velocity: 0)
        isAligning = true
    }

    /// 按了一下没拖、键盘翻页、翻页打断：都没有「滚完了」的回报，等手指松开、滑完了看一眼。
    private func lookAgain() {
        check?.cancel()
        check = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(90))
                guard !Task.isCancelled, let self else { return }
                if self.isHeld { continue }
                if !self.view.isDecelerating { self.comeToRest() }
                return
            }
        }
    }

    func stop() {
        check?.cancel()
        glance?.cancel()
        endRun()
        onTap = { _, _ in }
        #if DEBUG
        probe?.finish(at: motion.focused)
        probe = nil
        #endif
    }

    private func report() {
        guard let turn else { return }
        let crossed = motion.move(to: turn.location(offset: drawn), count: turn.count)
        guard isHeld, !isAnswering else { return }
        // 和全屏「封面流」一样，手指拨过一张有轻轻的一下。
        if crossed { PMHaptics.albumFlowDetent() }
        if glance == nil { watchPace() }
    }

    /// 手指还按着时隔一会儿看一眼：停住了、或者慢慢在拨，面前那张就换成清楚的大图。
    private func watchPace() {
        glance = Task { [weak self] in
            var seen = self?.motion.position ?? 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(QueueRackTurn.glance))
                guard !Task.isCancelled, let self else { return }
                guard self.isHeld else {
                    self.glance = nil
                    return
                }
                let position = self.motion.position
                if QueueRackTurn.isReadable(moved: position - seen) { self.motion.sharpen(self.motion.focused) }
                seen = position
            }
        }
    }

    // MARK: 滑过去

    /// 滑到某一张。`velocity` 是松手时每秒滚多少点，接着它走；nil 是点后排、定位，很远的先跳到跟前。
    private func glide(to rest: QueueRackTurn.Rest, velocity: Double?) {
        guard let turn else { return }
        let drawn = drawn
        let start = velocity == nil ? turn.glideStart(from: drawn, to: rest) ?? drawn : drawn
        hold(at: start)
        if start != drawn { report() }
        let run = turn.glide(from: start, to: rest, velocity: velocity)
        guard !run.isSettled(at: 0) else { return align(to: rest) }
        motion.sharpen(rest.index)
        self.run = run
        isRequested = velocity == nil
        // 这一段不在滚动视图的减速里，要自己说一声还在动，后台交付先等着。
        UserScrollActivityMonitor.shared.recordInteraction(lasting: run.duration)
        startLink()
    }

    private func startLink() {
        guard link == nil else { return }
        let link = CADisplayLink(target: QueueRackLinkTarget(self), selector: #selector(QueueRackLinkTarget.tick(_:)))
        // 没有谁要高刷时 iPhone 的屏幕按 60Hz 走，架子会比系统的滚动明显不顺。
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func endRun() {
        run = nil
        runBegan = nil
        isRequested = false
        isAligning = false
        link?.invalidate()
        link = nil
    }

    fileprivate func advance(_ link: CADisplayLink) {
        guard let turn, let run else {
            // 从按钮上拨着时也开着，只让屏幕按高刷走；手势没了就停。
            if !isHandled { endRun() }
            return
        }
        // 第一帧从上一次上屏的时刻起算。
        let began = runBegan ?? link.timestamp
        runBegan = began
        let elapsed = link.targetTimestamp - began
        guard !run.isSettled(at: elapsed) else { return align(to: turn.rest(at: run.index)) }
        let position = run.position(at: elapsed)
        put(at: turn.offset(of: position))
        _ = motion.move(to: position, count: turn.count)
        #if DEBUG
        probe?.glided(remaining: Double(run.index) - position)
        #endif
    }

    // MARK: 手指

    func touchDown(at point: CGPoint) {
        isPressed = true
        handle = nil
        grab(at: point)
    }

    /// 按住架子：正滑着的停在手底下，从画着的地方接着走。系统正减速的由它自己停。
    private func grab(at point: CGPoint) {
        check?.cancel()
        landing = nil
        let drawn = drawn
        if let run {
            if isRequested { pending = run.index }
            hold(at: drawn)
        }
        goal = nil
        press = point
        grip.press(at: offset)
        origin = drawn
        // 按停以后一动不动也要看得清。
        if motion.isTurning, glance == nil { watchPace() }
    }

    func touchMoved(to point: CGPoint) {
        guard let turn, view.isScrollEnabled, !view.isDragging else { return }
        guard let press else {
            // 刚换过大小。
            self.press = point
            return
        }
        let travel = Double(point.y - press.y), sideways = Double(point.x - press.x)
        if grip.pull(travel, sideways: sideways, at: offset, within: 0...turn.limit) { report() }
    }

    /// `handedOver`：触摸被手势接走了，多半是滚动起步，按下的地方还要用一次。
    func touchUp(handedOver: Bool) {
        isPressed = false
        handedOverAt = CACurrentMediaTime()
        if !handedOver { press = nil }
        lookAgain()
    }

    /// 起步的方向以横着为主，和转轮用同一条规则：翻页时架子不动，拨架子时页不动。
    fileprivate var leavesDragToPaging: Bool {
        guard yieldsToPaging else { return false }
        let pan = view.panGestureRecognizer
        var travel = pan.translation(in: nil)
        // 另一只手的拇指也搭在架子上时，手势报的是几根手指的正中，和按下的地方对不上。
        if pan.numberOfTouches == 1, let press = freshPress {
            let now = pan.location(in: nil)
            travel = CGPoint(x: now.x - press.x, y: now.y - press.y)
        }
        return abs(travel.x) > abs(travel.y) * NowPlayingCarouselPolicy.horizontalDominance
    }

    /// 这一次触摸按下的地方。触摸刚交给滚动视图时还算数，再早的是上一次留下的。
    private var freshPress: CGPoint? {
        isPressed || CACurrentMediaTime() - handedOverAt < 0.1 ? press : nil
    }

    /// 还在翻时落下的那一下只是按住它，不算点中。
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        quietTouch = nil
        guard let turn, let heading = run.map({ turn.rest(at: $0.index).offset }) ?? goal else { return true }
        // 万一系统只停下、没有别的回报，也有人把它摆正。
        lookAgain()
        guard !turn.isTurning(at: drawn, toward: heading) else { return false }
        if view.isDecelerating { quietTouch = (inView(touch.location(in: view)), touch.timestamp) }
        return true
    }

    @objc private func tapped() {
        quietTouch = nil
        answerTap(at: inView(tap.location(in: view)))
    }

    private func inView(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - view.bounds.minX, y: point.y - view.bounds.minY)
    }

    private func answerTap(at point: CGPoint) {
        // 点后排的一张当场就要滑过去，这时手指可能还算没抬起来。
        isAnswering = true
        onTap(point, view.bounds.size)
        isAnswering = false
    }

    // MARK: 从按钮上起手

    /// 手势还在拖着。按钮半路跟着页面没了（翻页、开合），收不到松手，也看得出来。
    private var isHandled: Bool {
        guard let handle, handle.view != nil else { return false }
        return handle.state == .began || handle.state == .changed
    }

    fileprivate var isFinishingButtonDrag: Bool {
        // 松手那一下按钮和拖动谁先收到不一定：手势还没复位都算正在拖。
        let isDragging = handle.map { $0.view != nil && $0.state != .possible } ?? false
        return NowPlayingCarouselTapPolicy.swallowsTap(isDragging: isDragging, lastDragActivity: handledAt, now: Date())
    }

    /// 滚动视图收不到这一拨，整段由这里带着架子走。`travel` 是认成拖动以前手指已经挪了多少。
    func handleBegan(_ gesture: UIGestureRecognizer, at point: CGPoint, travel: CGPoint) {
        handledAt = Date()
        // 另一根手指正按着架子时听那一根的。
        guard let turn, turn.canTurn, view.isScrollEnabled, !isPressed, !view.isTracking, !view.isDragging else { return }
        // 手指不在滚动视图上，它正回弹的话自己不会停。
        if view.isDecelerating { hold(at: drawn) }
        grab(at: CGPoint(x: point.x - travel.x, y: point.y - travel.y))
        pending = nil
        handle = gesture
        lookAgain()
        startLink()
        #if DEBUG
        beginProbe()
        #endif
        handleMoved(to: point)
    }

    func handleMoved(to point: CGPoint) {
        guard handle != nil, view.isScrollEnabled else { return }
        UserScrollActivityMonitor.shared.recordInteraction()
        guard let press else {
            // 刚换过大小。
            self.press = point
            return
        }
        if grip.pullFromButton(Double(point.y - press.y), at: offset) { report() }
    }

    /// `speed` 是松手时架子每秒滚多少点，见 `QueueRackTurn.speed`。
    func handleEnded(speed: Double) {
        handledAt = Date()
        guard handle != nil, let turn else { return }
        handle = nil
        press = nil
        #if DEBUG
        probe?.release()
        #endif
        glide(to: turn.stop(from: drawn, velocity: speed, start: origin), velocity: speed)
    }

    // MARK: 滚动

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        check?.cancel()
        let drawn = drawn
        if run != nil {
            // 触控板接过来的：没有先落下手指，这时才停。
            endRun()
            grip.rebase(to: drawn, at: offset)
        }
        handle = nil
        landing = nil
        goal = nil
        pending = nil
        press = freshPress
        if press == nil {
            // 触控板，或者直接按住了正滑着的架子：从画着的地方接着走。
            grip.press(at: offset)
            origin = drawn
        }
        catchesUp = press != nil
        #if DEBUG
        beginProbe()
        #endif
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // 尺寸正在变时系统自己会先挪一下，排好版再照原来那一张摆。
        guard !isPlacing, scrollView.bounds.size == placedSize else { return }
        if run != nil {
            // 松手以后画着的只听自己推的，系统收尾时再挪也不跟。
            guard isAligning, !scrollView.isDecelerating else { return }
            endRun()
        }
        if catchesUp { catchUp() }
        report()
        if goal == nil, !isHeld, !scrollView.isDecelerating { lookAgain() }
    }

    /// 滚动起步的第一下：系统没补的那一截补齐，之后手指按着哪儿就是哪儿。
    private func catchUp() {
        catchesUp = false
        guard let turn, let press, view.panGestureRecognizer.numberOfTouches == 1 else { return }
        let travel = Double(view.panGestureRecognizer.location(in: nil).y - press.y)
        _ = grip.pull(travel, at: offset, within: 0...turn.limit)
    }

    func scrollViewWillEndDragging(
        _ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        press = nil
        catchesUp = false
        guard let turn else { return }
        // 系统报的是每毫秒多少点。
        let speed = ScrollRestGrid.pointsPerSecond(Double(velocity.y))
        if let rest = turn.landing(from: drawn, velocity: speed, start: origin) {
            // 滚动视图就停在这里，剩下的在 `scrollViewDidEndDragging` 里接着滑。
            targetContentOffset.pointee = scrollView.contentOffset
            landing = (rest, speed)
        } else {
            let target = Double(targetContentOffset.pointee.y)
            grip.release(at: offset, toward: target)
            goal = target
            motion.sharpen(turn.rest(near: target).index)
        }
        #if DEBUG
        probe?.release()
        #endif
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        press = nil
        catchesUp = false
        let moved = scrollView.panGestureRecognizer.translation(in: nil)
        if let quietTouch, CACurrentMediaTime() - quietTouch.time < 0.35, hypot(moved.x, moved.y) < 10 {
            self.quietTouch = nil
            Task { self.answerTap(at: quietTouch.point) }
        }
        if let landing {
            self.landing = nil
            glide(to: landing.rest, velocity: landing.velocity)
        } else if !decelerate {
            comeToRest()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        if !isPlacing, !isHeld { comeToRest() }
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        if !isPlacing, !isHeld { comeToRest() }
    }

    #if DEBUG
    private func beginProbe() {
        if probe == nil, FrameHitchMonitor.shared.isRunning { probe = QueueRackProbe(at: motion.position) }
    }
    #endif
}

/// CADisplayLink 强引用 target；经这层弱引用转发，架子没了链接自己停。
@MainActor
private final class QueueRackLinkTarget: NSObject {
    private weak var scroller: QueueRackScroller?

    init(_ scroller: QueueRackScroller) {
        self.scroller = scroller
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let scroller else { return link.invalidate() }
        scroller.advance(link)
    }
}

#if DEBUG
/// 诊断模式下每拨一次记一行：从第几张停到第几张、松手以后多久看着停住（差不到二十分之一张）、多久完全停稳、最长一帧、
/// 主线程一共用了多少、途中新建了几张封套和黑胶。
@MainActor
struct QueueRackProbe {
    /// 新建过的封套和黑胶。翻动时轮着用，这个数不该涨。
    static var mounts = 0
    private let frames = DebugFrameGapProbe()
    private let start: Double
    private let mounted: Int
    private var released: TimeInterval?
    private var still: TimeInterval?

    init(at position: Double) {
        start = position
        mounted = Self.mounts
        frames.start()
    }

    mutating func release() {
        released = CACurrentMediaTime()
        still = nil
    }

    mutating func glided(remaining records: Double) {
        if still == nil, abs(records) <= 0.05 { still = CACurrentMediaTime() }
    }

    func finish(at index: Int) {
        let now = CACurrentMediaTime()
        let result = frames.finishDetailed()
        let released = released ?? now
        plog(String(
            format: "queue rack turned %.2f to %d, still %.0fms and at rest %.0fms after release, worst frame %dms, over budget %dms, main thread %.1fms, mounts %d",
            start, index, ((still ?? now) - released) * 1_000, (now - released) * 1_000,
            result.worst, result.over, result.mainCPU, Self.mounts - mounted
        ))
    }
}
#endif
#endif
