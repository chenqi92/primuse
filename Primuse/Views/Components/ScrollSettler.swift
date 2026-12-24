import PrimuseKit
import SwiftUI

/// 松手停到整格，以及程序把某一格摆到位。代替系统的滚动吸附：`scrollTargetBehavior` 在 iOS 27 里会闪退
/// （PM-HXZE1E，见 `ScrollRestGrid`），全 App 不再使用，`scripts/check-crash-patterns.py` 会拦下新加的。
///
/// 由滚动区所在的视图用 `@State` 拿着，配合 `settlesOnSlots`。怎么算、什么时候补一次都在 `ScrollSettlement` 里，
/// 这里只管把系统报的滚动状态交过去、照它说的滚。
///
/// 停在哪只由这里说了算，滚动区不要再绑 `scrollPosition(id:)`：第一次排版或者正在滑的时候改它绑的值，
/// 系统会丢掉后一次，还会自己往回写。居中停的几排要用 `HStack`，惰性容器跳到中间时位置是估的，会认错格子。
@MainActor
final class ScrollSettler {
    enum Change: Equatable {
        /// 正在滚。`byHand` 为 false：是程序要求的（换歌、点选、转屏后重新对齐），不是手指划的。
        case moving(byHand: Bool)
        /// 手指划着、或者松手后还在滑：离得最近的换成了第几格。
        case passing(Int)
        /// 滚过以后真正停稳，带着停在第几格；说不出时为 nil。
        case settled(Int?, byHand: Bool)
    }

    typealias Move = ScrollRestGrid.Move

    private let keepsAligned: Bool
    private var settlement: ScrollSettlement
    /// 两个回调连着视图的 `@State`，只在还要再看一次时留着，看完就放手，否则视图拆不掉。
    private var apply: ((Move) -> Void)?
    private var report: ((Change) -> Void)?
    private var recheck: Task<Void, Never>?
    /// 这一次滚动是程序要求的，停稳就清掉；手指一拖就不算。
    private var isRequested = false
    private var isDragging = false
    /// 已经报过开始滚，还没报停稳。滚动区刚出现时系统也会报一次「停了」，那次不算。
    private var isMoving = false
    private var passed: Int?
    /// 从出现到现在还没滚过，也没人要求过位置。
    private var isUnscrolled = true
    /// 一个系统版本只有一种，认出来以后整个 App 共用。
    private static var mirroredStart: ScrollRestGrid.MirroredStart?
    #if os(iOS)
    private let trace: ForegroundReturnRecorder.Scroller
    #endif

    /// `keepsAligned`：转屏、换了内容以后自己重新停到整格。会自己重新定位的滚动区不用开。
    init(_ kind: ForegroundReturnTrace.Scroller, keepsAligned: Bool = false) {
        self.keepsAligned = keepsAligned
        settlement = ScrollSettlement(keepsAligned: keepsAligned)
        #if os(iOS)
        trace = ForegroundReturnRecorder.Scroller(kind)
        #endif
    }

    /// 把第几格摆到停的位置。还没排好版时先记着，排好了再补，看到真的到了才算完。
    func place(_ slot: Int, on grid: ScrollRestGrid, animation: Animation? = nil, apply: @escaping (Move) -> Void) {
        self.apply = apply
        isRequested = !isDragging
        isUnscrolled = false
        let move = settlement.place(slot, on: grid, glides: animation != nil)
        run(move, animation: settlement.isResting(on: slot) ? nil : animation)
        lookAgain()
    }

    /// 换了一个滚动区（转屏换了横竖两种排法）：前一个留下的状态不算数。
    func restart() {
        recheck?.cancel()
        recheck = nil
        isRequested = false
        isDragging = false
        isMoving = false
        passed = nil
        isUnscrolled = true
        settlement = ScrollSettlement(keepsAligned: keepsAligned)
    }

    /// 某一格摆到正中时，贴边停在第几格。
    func slot(centering slot: Int) -> Int {
        settlement.slot(centering: slot)
    }

    fileprivate func adopt(
        _ grid: ScrollRestGrid, momentum: ScrollRestGrid.Momentum?,
        apply: @escaping (Move) -> Void, report: @escaping (Change) -> Void
    ) {
        settlement.adopt(grid, momentum: momentum)
        self.apply = apply
        self.report = report
    }

    fileprivate func laidOut(_ measure: ScrollMeasure, isMirrored: Bool) {
        let isAtRest = recheck == nil
        let step = settlement.laidOut(self.reading(measure, isMirrored: isMirrored))
        if isAtRest, case .move = step { isRequested = true }
        reportPassing()
        perform(step)
    }

    private func reading(_ measure: ScrollMeasure, isMirrored: Bool) -> ScrollSettlement.Reading {
        if isMirrored, isUnscrolled, Self.mirroredStart == nil, measure.container > 0 {
            Self.mirroredStart = .init(unscrolled: measure.raw, leading: measure.leading, trailing: measure.trailing)
        }
        let offset = ScrollRestGrid.position(
            raw: measure.raw, leading: measure.leading, trailing: measure.trailing,
            mirrored: isMirrored ? Self.mirroredStart ?? .trailing : nil
        )
        return .init(
            offset: offset, limit: measure.content - measure.container,
            container: measure.container, margins: measure.leading + measure.trailing
        )
    }

    private func reportPassing() {
        guard isMoving, !isRequested, let slot = settlement.nearestSlot, slot != passed else { return }
        passed = slot
        report?(.passing(slot))
    }

    /// `velocity` 是系统报的，手指在屏幕上的方向；从右往左排版时反过来才是往后。
    fileprivate func changed(to phase: ScrollPhase, velocity: Double, measure: ScrollMeasure, isMirrored: Bool) {
        let next: ScrollSettlement.Phase = switch phase {
        case .idle: .idle
        case .tracking: .touching
        case .interacting: .dragging
        case .decelerating: .coasting
        case .animating: .animating
        }
        isDragging = phase == .interacting
        if isDragging { isRequested = false }
        let reading = self.reading(measure, isMirrored: isMirrored)
        if phase != .idle, phase != .tracking {
            isMoving = true
            isUnscrolled = false
            report?(.moving(byHand: !isRequested))
        }
        let along = ScrollRestGrid.pointsPerSecond(isMirrored ? -velocity : velocity)
        let step = settlement.changed(to: next, velocity: along, reading: reading)
        reportPassing()
        perform(step)
    }

    private func perform(_ step: ScrollSettlement.Step) {
        switch step {
        case .none:
            break
        case .wait:
            lookAgain()
        case .move(let move):
            let animation = move.spring.map {
                Animation.interpolatingSpring(
                    mass: 1, stiffness: $0.stiffness, damping: $0.damping, initialVelocity: $0.initialVelocity
                )
            }
            run(move, animation: animation)
            lookAgain()
        case .settled(let slot):
            recheck?.cancel()
            recheck = nil
            let byHand = !isRequested
            isRequested = false
            passed = nil
            guard isMoving else { break }
            isMoving = false
            report?(.settled(slot, byHand: byHand))
        }
        if recheck == nil {
            apply = nil
            report = nil
        }
    }

    private func run(_ move: Move, animation: Animation?) {
        #if os(iOS)
        trace.requested()
        #endif
        if let animation {
            withAnimation(animation) { apply?(move) }
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { apply?(move) }
        }
    }

    private func lookAgain() {
        recheck?.cancel()
        let pause = settlement.pause
        recheck = Task { [weak self] in
            try? await Task.sleep(for: pause)
            guard !Task.isCancelled, let self else { return }
            recheck = nil
            perform(settlement.look())
        }
    }
}

extension UnitPoint {
    /// 横滑一排开头的那条边，给 `scrollTo` 用。27 以前的 `.leading` 一直是左边，从右往左排版时要反过来。
    static func leadingEdge(_ direction: LayoutDirection) -> UnitPoint {
        if #available(iOS 27, macOS 27, *) { return .leading }
        return direction == .rightToLeft ? .trailing : .leading
    }
}

extension ScrollViewProxy {
    /// 把第几张摆到正中。
    @MainActor
    func center<ID: Hashable>(_ slot: Int, of ids: [ID]) {
        if ids.indices.contains(slot) { scrollTo(ids[slot], anchor: .center) }
    }
}

extension View {
    /// 松手后停到整格，代替 `scrollTargetBehavior`。`cards` 为 true 时照横滑卡片的手感（轻轻一划换一张，
    /// 窄屏一次最多一屏），否则顺着惯性停到最近的一格。
    func settlesOnSlots(
        _ settler: ScrollSettler, _ grid: ScrollRestGrid, axis: Axis = .horizontal, cards: Bool = true,
        apply: @escaping (ScrollSettler.Move) -> Void,
        report: @escaping (ScrollSettler.Change) -> Void = { _ in }
    ) -> some View {
        modifier(ScrollSettling(settler: settler, grid: grid, axis: axis, cards: cards, apply: apply, report: report))
    }

    /// 首页横滑的一排卡片：每张一样宽，松手后停在某一张的前沿。`ids` 是各张的身份（几行一列时取每列第一张）。
    func settlesOnCards<ID: Hashable>(
        _ ids: [ID], spacing: Double, moving: @escaping (Bool) -> Void = { _ in }
    ) -> some View {
        modifier(ShelfCardSettling(ids: ids, spacing: spacing, moving: moving))
    }

    /// 一排定宽的卡片，居中的那张就是选中的：滑到哪张选哪张，别处换了选中的就滑过去，前面多了几张也跟着它走。
    /// `width` 是这一排量到的宽度：量到以后才摆第一次，变了就再摆一次。
    func selectsCentered<ID: Hashable>(
        _ selection: Binding<ID>, of ids: [ID], pitch: Double, width: CGFloat, kind: ForegroundReturnTrace.Scroller
    ) -> some View {
        modifier(CenteredSelection(
            selection: selection, ids: ids, grid: ScrollRestGrid(pitch: pitch, count: ids.count),
            width: width, kind: kind
        ))
    }
}

private struct ScrollSettling: ViewModifier {
    let settler: ScrollSettler
    let grid: ScrollRestGrid
    let axis: Axis
    let cards: Bool
    let apply: (ScrollSettler.Move) -> Void
    let report: (ScrollSettler.Change) -> Void

    @Environment(\.layoutDirection) private var direction
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.verticalSizeClass) private var heightClass

    /// Mac 上滚停了才对齐，不接惯性。
    private var momentum: ScrollRestGrid.Momentum? {
        #if os(macOS)
        return nil
        #else
        guard cards else { return .inertia }
        return .cards(limited: (axis == .horizontal ? widthClass : heightClass) == .compact)
        #endif
    }

    func body(content: Content) -> some View {
        let axis = axis
        let isMirrored = axis == .horizontal && direction == .rightToLeft
        let momentum = momentum
        return content
            .onScrollGeometryChange(for: ScrollMeasure.self) { geometry in
                ScrollMeasure(geometry, axis: axis)
            } action: { _, measure in
                settler.adopt(grid, momentum: momentum, apply: apply, report: report)
                settler.laidOut(measure, isMirrored: isMirrored)
            }
            .onScrollPhaseChange { _, phase, context in
                settler.adopt(grid, momentum: momentum, apply: apply, report: report)
                let velocity = context.velocity.map { axis == .vertical ? $0.dy : $0.dx } ?? 0
                settler.changed(
                    to: phase, velocity: Double(velocity),
                    measure: ScrollMeasure(context.geometry, axis: axis), isMirrored: isMirrored
                )
            }
    }
}

/// 系统给的滚动几何里用得到的几个数，只取滚动的那个方向。
private struct ScrollMeasure: Equatable {
    let raw: Double
    let leading: Double
    let trailing: Double
    let content: Double
    /// 已经扣掉前后留白，内容长度减去它就是最远能滚到哪。
    let container: Double

    init(_ geometry: ScrollGeometry, axis: Axis) {
        let insets = geometry.contentInsets
        if axis == .vertical {
            raw = Double(geometry.contentOffset.y)
            (leading, trailing) = (Double(insets.top), Double(insets.bottom))
            (content, container) = (Double(geometry.contentSize.height), Double(geometry.containerSize.height))
        } else {
            raw = Double(geometry.contentOffset.x)
            (leading, trailing) = (Double(insets.leading), Double(insets.trailing))
            (content, container) = (Double(geometry.contentSize.width), Double(geometry.containerSize.width))
        }
    }
}

private struct ShelfCardSettling<ID: Hashable>: ViewModifier {
    let ids: [ID]
    let spacing: Double
    let moving: (Bool) -> Void
    @State private var settler = ScrollSettler(.homeShelf, keepsAligned: true)
    @Environment(\.layoutDirection) private var direction

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content.settlesOnSlots(settler, ScrollRestGrid(spacing: spacing, count: ids.count)) { move in
                guard ids.indices.contains(move.slot) else { return }
                proxy.scrollTo(ids[move.slot], anchor: .leadingEdge(direction))
            } report: { change in
                switch change {
                case .moving: moving(true)
                case .passing: break
                case .settled: moving(false)
                }
            }
        }
    }
}

private struct CenteredSelection<ID: Hashable>: ViewModifier {
    @Binding var selection: ID
    let ids: [ID]
    let grid: ScrollRestGrid
    let width: CGFloat

    @Environment(\.layoutDirection) private var direction
    @State private var settler: ScrollSettler
    /// 停在中间、或者正滑向中间的那张。
    @State private var centered: ID?

    init(selection: Binding<ID>, ids: [ID], grid: ScrollRestGrid, width: CGFloat, kind: ForegroundReturnTrace.Scroller) {
        _selection = selection
        self.ids = ids
        self.grid = grid
        self.width = width
        _settler = State(initialValue: ScrollSettler(kind, keepsAligned: true))
    }

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content
                .settlesOnSlots(settler, grid) { move in
                    proxy.center(move.slot, of: ids)
                } report: { change in
                    switch change {
                    case .passing(let slot), .settled(let slot?, byHand: true):
                        guard ids.indices.contains(slot) else { return }
                        centered = ids[slot]
                        if selection != ids[slot] { selection = ids[slot] }
                    case .moving, .settled:
                        break
                    }
                }
                .onChange(of: selection) { _, new in
                    if centered != new { show(new, proxy, animation: .snappy(duration: 0.3)) }
                }
                .onChange(of: ids) { old, new in
                    // 从右往左排版时，后面多了几张，停着的位置也会整段挪开。
                    guard direction == .rightToLeft || old.firstIndex(of: selection) != new.firstIndex(of: selection) else { return }
                    show(selection, proxy)
                }
                // iOS 18 变宽变窄时报的留白是改之前的，光靠量到的位置看不出挪开了。
                .task(id: width) {
                    guard width > 0 else { return }
                    await Task.yield()
                    show(selection, proxy)
                }
        }
    }

    private func show(_ id: ID, _ proxy: ScrollViewProxy, animation: Animation? = nil) {
        guard let slot = ids.firstIndex(of: id) else { return }
        centered = id
        settler.place(slot, on: grid, animation: animation) { proxy.center($0.slot, of: ids) }
    }
}
