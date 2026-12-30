import Foundation

/// 一排等距的格子（卡片、唱片、图标）松手以后停在哪一格、怎么滑过去。
///
/// 系统的滚动吸附（`scrollTargetBehavior`）遇上程序定位、转屏或回到前台时的重新排版，会在 iOS 27 里闪退（PM-HXZE1E），
/// 栈上没有 App 的代码。所以 App 不用它：停在哪由这里算，再用一次普通的程序滚动过去。停的位置和惯性照系统原来的算法。
/// 位置都从第一格停稳时算起，往后为正；从右往左排版时也一样。
public struct ScrollRestGrid: Equatable, Sendable {
    /// 第一格停稳时的滚动距离。
    public let origin: Double
    /// 相邻两格的距离。0 表示还不知道，见 `fitted`。
    public let pitch: Double
    public let count: Int
    private let spacing: Double?

    private init(origin: Double, pitch: Double, count: Int, spacing: Double?) {
        self.origin = origin
        self.pitch = pitch
        self.count = max(0, count)
        self.spacing = spacing
    }

    public init(origin: Double = 0, pitch: Double, count: Int) {
        self.init(origin: origin, pitch: pitch, count: count, spacing: nil)
    }

    /// 每格一样长、只知道间距时用。间距可以是负的（互相压住的封面）。
    public init(spacing: Double, count: Int) {
        self.init(origin: 0, pitch: 0, count: count, spacing: spacing)
    }

    /// 只知道间距时，从内容总长反推格距。
    public func fitted(contentLength: Double) -> Self {
        guard let spacing, spacing.isFinite, count > 0, contentLength.isFinite, contentLength > 0 else { return self }
        let measured = (contentLength + spacing) / Double(count)
        guard measured.isFinite, measured > 0 else { return self }
        return Self(origin: 0, pitch: measured, count: count, spacing: spacing)
    }

    public struct Rest: Equatable, Sendable {
        public let slot: Int
        public let offset: Double
    }

    /// 按排版给的格距，最后一格也放得下；从内容反推的，末尾几格本来就滚不到贴边。
    var fitsEverySlot: Bool { spacing == nil }

    private var last: Int { max(0, count - 1) }

    public func offset(of slot: Int) -> Double {
        guard origin.isFinite else { return 0 }
        guard pitch.isFinite, pitch > 0 else { return origin }
        let value = origin + Double(min(last, max(0, slot))) * pitch
        return value.isFinite ? value : .greatestFiniteMagnitude
    }

    /// 离 `offset` 最近的一格。滚到头也算停稳，`limit` 是最远能滚到哪。
    public func rest(near offset: Double, limit: Double) -> Rest? {
        guard count > 0, origin.isFinite, pitch.isFinite, pitch > 0,
              limit.isFinite, limit >= 0, !offset.isNaN else { return nil }
        let atEnd = offset >= limit - 0.5
        let steps = atEnd ? ((limit - 0.5 - origin) / pitch).rounded(.up) : ((offset - origin) / pitch).rounded()
        let slot = min(last, max(0, steps).finiteInt(or: last))
        return Rest(slot: slot, offset: atEnd ? limit : min(limit, self.offset(of: slot)))
    }

    /// 把某一格摆到正中时，贴边停在哪一格。
    public func slot(centering slot: Int, container: Double, limit: Double) -> Int? {
        let length = spacing.map { pitch - $0 } ?? pitch
        return rest(near: offset(of: slot) - (container - length) / 2, limit: limit)?.slot
    }

    /// 从右往左排版时，系统给的横向滚动距离从哪里算起，两种差一整段前后留白。
    public enum MirroredStart: Sendable {
        /// 第一格停稳时给的是末尾那段留白的长度（iOS 27）。
        case trailing
        /// 和从左往右排版时一样，给的是开头那段留白的负值。
        case leading

        /// 还没滚过的滚动区一定停在第一格，拿它认。没有留白时两种一样，给 nil。
        public init?(unscrolled raw: Double, leading: Double, trailing: Double) {
            guard leading + trailing > 2 else { return nil }
            if abs(raw - trailing) <= 1 {
                self = .trailing
            } else if abs(raw + leading) <= 1 {
                self = .leading
            } else {
                return nil
            }
        }
    }

    /// 系统给的横向滚动距离换成这里的位置。`mirrored` 只在从右往左排版时给。
    public static func position(raw: Double, leading: Double, trailing: Double, mirrored: MirroredStart? = nil) -> Double {
        mirrored == .trailing ? raw - trailing : raw + leading
    }

    /// 惰性容器里没画过的格子按估的长度排，量到的滚动距离和格数对不上：以停稳时量到的为准，只用格距往两边数。
    func measured(from offset: Double, at slot: Int) -> Self {
        Self(origin: offset - Double(slot) * pitch, pitch: pitch, count: count, spacing: spacing)
    }
}

extension ScrollRestGrid {
    /// 松手后顺着惯性走多远。
    public enum Momentum: Equatable, Sendable {
        /// 滑到哪算哪，停在离那里最近的一格。
        case inertia
        /// 横滑卡片：轻轻一划至少换一张。`limited` 时一次最多划过一屏（系统在窄的那个方向上就是这样）。
        case cards(limited: Bool)
    }

    public struct Move: Equatable, Sendable {
        public let slot: Int
        public let offset: Double
        /// nil 时直接放过去，不加动画。
        public let spring: Spring?

        public init(slot: Int, offset: Double, spring: Spring? = nil) {
            self.slot = slot
            self.offset = offset
            self.spring = spring
        }
    }

    /// 接着手指的速度滑到停的位置，不冲过头、不回弹。
    public struct Spring: Equatable, Sendable {
        /// 每秒收敛多少。
        public let rate: Double
        /// SwiftUI 的口径：速度除以还要走的距离。
        public let initialVelocity: Double
        public var stiffness: Double { rate * rate }
        public var damping: Double { 2 * rate }

        public init(distance: Double, velocity: Double = 0, pitch: Double) {
            let span = abs(distance)
            guard span >= 0.5, velocity.isFinite else {
                rate = 16
                initialVelocity = 0
                return
            }
            let pull = velocity / distance
            rate = min(60, max(4.5, 2 * pull, min(16, 8 * max(0, pitch) / span)))
            initialVelocity = min(rate, max(-2 * rate, pull))
        }
    }

    /// 系统滚动视图每 1 点/秒的速度能滑出多远：普通减速，和一次一屏时用的快速减速。
    static let coast = 0.499
    static let shortCoast = 0.099

    /// 松手那一刻决定滑到哪一格。`start` 是这次拖动从哪里开始。
    /// 已经拉过头，或者惯性本来就会冲到头时给 nil，由系统照常减速、回弹。
    public func landing(
        from offset: Double, velocity: Double, start: Double,
        limit: Double, container: Double, momentum: Momentum
    ) -> Move? {
        guard velocity.isFinite, offset.isFinite, start.isFinite, container.isFinite,
              offset >= -1, offset <= limit + 1 else { return nil }
        var target = offset + velocity * Self.coast
        if momentum == .cards(limited: true) {
            target = min(start + container, max(start - container, offset + velocity * Self.shortCoast))
        }
        guard var rest = self.rest(near: target, limit: limit) else { return nil }
        if momentum != .inertia, abs(velocity) > 20, (offset - start) * velocity > 0,
           rest.slot == self.rest(near: start, limit: limit)?.slot {
            let next = rest.slot + (velocity > 0 ? 1 : -1)
            if (0..<count).contains(next) { rest = Rest(slot: next, offset: min(limit, self.offset(of: next))) }
        }
        let coasted = offset + velocity * Self.coast
        if (rest.offset <= 0 && coasted < 0) || (rest.offset >= limit && coasted > limit) { return nil }
        return Move(
            slot: rest.slot, offset: rest.offset,
            spring: Spring(distance: rest.offset - offset, velocity: velocity, pitch: pitch)
        )
    }

    /// 系统报的是每毫秒多少点。万一哪个版本改成每秒，数值会大得多，照原样用。
    public static func pointsPerSecond(_ reported: Double) -> Double {
        guard reported.isFinite else { return 0 }
        let velocity = abs(reported) > 20 ? reported : reported * 1_000
        return min(12_000, max(-12_000, velocity))
    }
}

/// 一处滚动区从手指松开、程序定位到真正停稳的过程。
///
/// 程序要求的位置会一直记着：内容还没排好、尺寸正在变的时候发出的请求系统可能丢掉，
/// 等量到的尺寸放得下了再补一次，看到真的到了才算完。手指一拖就作废；补几次不成就停手，不会来回滚。
public struct ScrollSettlement: Sendable {
    public enum Phase: Sendable {
        case touching, dragging, coasting, animating, idle

        var isFinger: Bool { self == .touching || self == .dragging }
    }

    public struct Reading: Equatable, Sendable {
        public let offset: Double
        /// 最远能滚到哪。
        public let limit: Double
        /// 扣掉前后留白，一屏有多长。
        public let container: Double
        /// 前后留白一共多长。居中停的一排只变宽、卡片不变时，只有它会变。
        public let margins: Double

        public init(offset: Double, limit: Double, container: Double, margins: Double = 0) {
            self.offset = offset
            self.limit = max(0, limit)
            self.container = container
            self.margins = margins
        }

        var isLaidOut: Bool { container > 0 && limit.isFinite && offset.isFinite }

        func hasSameLayout(as other: Reading) -> Bool {
            abs(limit - other.limit) <= 0.5 && hasSameSize(as: other)
        }

        func hasSameSize(as other: Reading) -> Bool {
            abs(container - other.container) <= 0.5 && abs(margins - other.margins) <= 0.5
        }
    }

    public enum Step: Equatable, Sendable {
        case none
        /// 过 `pause` 再看一次（`look`）。
        case wait
        /// 滚过去，然后同样过一会儿再看。
        case move(ScrollRestGrid.Move)
        /// 停稳了。说不出停在哪一格时为 nil。
        case settled(Int?)
    }

    private struct Target {
        var slot: Int
        /// 程序要求的位置；另一种是手指松开后自己定的。
        var isRequest: Bool
        var glides: Bool
        var moved = false
        var waited = false
        var tries = 0
        var holds = 0
    }

    /// 停下后位置和目标差这么多以内算到了。
    static let tolerance = 1.0
    static let maximumTries = 3
    static let maximumHolds = 5
    static let maximumStillLooks = 3

    private var template = ScrollRestGrid(pitch: 0, count: 0)
    /// nil：不接手指的惯性，等系统滚停了再对齐（Mac 上惯性还会接着推，接过来两边会打架）。
    private var momentum: ScrollRestGrid.Momentum?
    /// 尺寸变了以后自己重新对齐。自己会重新定位的滚动区不用开。
    private let keepsAligned: Bool
    private var phase = Phase.idle
    private var reading: Reading?
    private var start = 0.0
    private var target: Target?
    /// 上次停稳在哪一格，当时的格距和位置（没真的到那一格时为 nil），是不是滚到了头。
    private var resting: (slot: Int, pitch: Double, reading: Reading?, atEnd: Bool)?
    private var waitedForWheel = false
    /// 连着几次看都在滑、位置却没变。
    private var stillLooks = 0
    private var lookedOffset: Double?

    public init(keepsAligned: Bool = false) {
        self.keepsAligned = keepsAligned
    }

    /// 隔多久再看：先等一拍，看不到动静就越等越久。
    public var pause: Duration {
        let holds = target?.holds ?? 0
        return .milliseconds(holds > 2 ? 600 : holds > 1 ? 250 : 120)
    }

    private var grid: ScrollRestGrid {
        guard let reading else { return template }
        let grid = template.fitted(contentLength: reading.limit + reading.container)
        guard !grid.fitsEverySlot, let resting, !resting.atEnd, let rested = resting.reading,
              abs(rested.container - reading.container) <= 0.5 else { return grid }
        return grid.measured(from: rested.offset, at: resting.slot)
    }

    /// 此刻离哪一格最近。
    public var nearestSlot: Int? {
        reading.flatMap { $0.isLaidOut ? grid.rest(near: $0.offset, limit: $0.limit)?.slot : nil }
    }

    /// 已经停在这一格上：再要求滑过去就是一段没有距离的动画，系统只报开始、不报结束。
    public func isResting(on slot: Int) -> Bool {
        guard phase == .idle, let reading, reading.isLaidOut else { return false }
        return abs(min(reading.limit, grid.offset(of: slot)) - reading.offset) <= Self.tolerance
    }

    public mutating func adopt(_ grid: ScrollRestGrid, momentum: ScrollRestGrid.Momentum?) {
        template = grid
        self.momentum = momentum
    }

    /// 程序把某一格摆到停的位置。返回要立刻执行的那一次；还没排好或没滚成的，由 `look` 接着补。
    public mutating func place(_ slot: Int, on grid: ScrollRestGrid, glides: Bool) -> ScrollRestGrid.Move {
        template = grid
        let move = ScrollRestGrid.Move(slot: slot, offset: self.grid.offset(of: slot))
        // 手指正按着：照做一次，之后听手指的。
        target = phase.isFinger ? nil : Target(slot: slot, isRequest: true, glides: glides)
        if phase.isFinger { start = move.offset }
        stillLooks = 0
        return move
    }

    /// `slot` 摆到正中时贴边停在哪一格；还没量到尺寸时就是它自己。
    public func slot(centering slot: Int) -> Int {
        guard let reading, reading.isLaidOut else { return slot }
        return grid.slot(centering: slot, container: reading.container, limit: reading.limit) ?? slot
    }

    public mutating func changed(to phase: Phase, velocity: Double = 0, reading: Reading) -> Step {
        let old = self.phase
        self.phase = phase
        self.reading = reading
        stillLooks = 0
        if phase != .idle { waitedForWheel = false }
        switch phase {
        case .touching, .dragging:
            if !old.isFinger { start = reading.offset }
            // 只是按住不算翻页，程序要求的位置还算数。
            if phase == .dragging || target?.isRequest == false { target = nil }
            return .none
        case .coasting:
            return steer(velocity)
        case .animating:
            target?.moved = true
            return .none
        case .idle:
            if old.isFinger, case .move(let move) = steer(velocity) { return .move(move) }
            return check()
        }
    }

    /// 滚动位置或内容尺寸变了。只有尺寸变了才可能要补一次。
    public mutating func laidOut(_ reading: Reading) -> Step {
        let old = self.reading
        self.reading = reading
        guard phase == .idle, reading.isLaidOut, old.map({ !reading.hasSameLayout(as: $0) }) ?? true else { return .none }
        if let target {
            // 一次转屏会分几步报，中间某一步碰巧对上不算到，静下来再看。
            return fits(target, in: reading) && abs(gap(to: target, in: reading)) <= Self.tolerance ? .wait : check()
        }
        guard keepsAligned, let resting, let nearest = grid.rest(near: reading.offset, limit: reading.limit) else { return .none }
        // 转屏、开合换了格距，停着的还是原来那一格；原来就滚到了头的，还停在头上。
        let isRegridded = abs(resting.pitch - grid.pitch) > 0.5
        let isResized = isRegridded || old.map { !$0.hasSameSize(as: reading) } ?? false
        let staysAtEnd = reading.offset >= reading.limit - Self.tolerance && (resting.atEnd || !isResized)
        let slot = if staysAtEnd {
            grid.count - 1
        } else if isResized || !grid.fitsEverySlot {
            // 格子变少了，原来那一格可能已经没有。
            min(resting.slot, grid.count - 1)
        } else {
            nearest.slot
        }
        let offset = min(reading.limit, grid.offset(of: slot))
        let isThere = staysAtEnd || abs(offset - reading.offset) <= Self.tolerance
        if isThere, grid.fitsEverySlot, !isResized {
            // 前面多了或少了几格，停着的这一格序号也变了，下次转屏要认新的。
            rest(at: slot)
            return .none
        }
        target = Target(slot: slot, isRequest: false, glides: false)
        // 换了尺寸以后系统接着排还会自己挪一段，不再报尺寸变了：现在对得上，也过一会儿再看一次。
        return isThere ? .wait : .move(.init(slot: slot, offset: offset))
    }

    private mutating func steer(_ velocity: Double) -> Step {
        guard target == nil, let momentum, let reading, reading.isLaidOut,
              let landing = grid.landing(
                  from: reading.offset, velocity: velocity, start: start,
                  limit: reading.limit, container: reading.container, momentum: momentum
              ),
              phase != .idle || abs(landing.offset - reading.offset) > Self.tolerance else { return .none }
        target = Target(slot: landing.slot, isRequest: false, glides: true)
        return .move(landing)
    }

    /// 隔 `pause` 看一次。程序要求的位置还没到时，动画途中也接着看：系统偶尔不报动画结束，
    /// 连着几次都没动就当已经停了，不然之后转屏、换内容都不会再对齐。
    public mutating func look() -> Step {
        guard phase == .animating, target != nil, let reading else { return check() }
        stillLooks = lookedOffset == reading.offset ? stillLooks + 1 : 0
        lookedOffset = reading.offset
        guard stillLooks >= Self.maximumStillLooks else { return .wait }
        stillLooks = 0
        phase = .idle
        return check()
    }

    /// 停下来以后看到没到；没到就补，或者停到最近的一格。
    public mutating func check() -> Step {
        guard phase == .idle else { return .none }
        guard var goal = target else { return align() }
        guard let reading, reading.isLaidOut, fits(goal, in: reading) else {
            // 内容还放不下这个位置：先记着，尺寸一变就会再来（`laidOut`）。
            goal.holds += 1
            target = goal
            return goal.holds > Self.maximumHolds ? .settled(nil) : .wait
        }
        let gap = gap(to: goal, in: reading)
        if abs(gap) <= Self.tolerance { return finish(goal.slot) }
        // 松手到动画起步之间会有一瞬间报「停了」，动画也可能还没轮到。
        if goal.glides, !goal.moved, !goal.waited {
            goal.waited = true
            target = goal
            return .wait
        }
        guard goal.tries < Self.maximumTries else { return finish(goal.slot) }
        let glides = goal.glides && !goal.moved && goal.tries == 0
        goal.tries += 1
        goal.glides = glides
        goal.moved = false
        goal.waited = false
        target = goal
        return .move(.init(
            slot: goal.slot,
            // 和上一次一模一样的位置会被当成没变，差一点点才会真的再滚一次。
            offset: reading.offset + gap - 0.01 * Double(goal.tries),
            spring: glides ? .init(distance: gap, pitch: grid.pitch) : nil
        ))
    }

    /// 内容放不放得下要求的位置。
    private func fits(_ goal: Target, in reading: Reading) -> Bool {
        !goal.isRequest || !grid.fitsEverySlot || grid.offset(of: goal.slot) <= reading.limit + max(Self.tolerance, grid.pitch / 2)
    }

    private func gap(to goal: Target, in reading: Reading) -> Double {
        min(reading.limit, grid.offset(of: goal.slot)) - reading.offset
    }

    /// 没有目标却停在两格之间：点状态栏、读屏翻页、Mac 上滚完，或者动画被手指按停。
    private mutating func align() -> Step {
        guard let reading, reading.isLaidOut,
              let rest = grid.rest(near: reading.offset, limit: reading.limit) else { return .settled(nil) }
        let distance = rest.offset - reading.offset
        if abs(distance) <= Self.tolerance { return finish(rest.slot) }
        // 滚轮一格一格地来，两下之间也会报「停了」。
        if momentum == nil, !waitedForWheel {
            waitedForWheel = true
            return .wait
        }
        let glides = abs(distance) <= grid.pitch
        target = Target(slot: rest.slot, isRequest: false, glides: glides)
        return .move(.init(
            slot: rest.slot, offset: rest.offset,
            spring: glides ? .init(distance: distance, pitch: grid.pitch) : nil
        ))
    }

    private mutating func finish(_ slot: Int) -> Step {
        target = nil
        waitedForWheel = false
        rest(at: slot)
        return .settled(slot)
    }

    private mutating func rest(at slot: Int) {
        let atEnd = reading.map { $0.offset >= $0.limit - Self.tolerance } ?? false
        // 滚到头时一屏露着好几格，记贴边的那一格。
        let slot = atEnd ? nearestSlot ?? slot : slot
        // 补了几次也没滚过去的，位置和格子对不上，不能拿来当起点。
        let isThere = reading.map { abs(grid.offset(of: slot) - $0.offset) <= grid.pitch / 2 } ?? false
        resting = (slot, grid.pitch, isThere ? reading : nil, atEnd)
    }
}
