import Foundation

/// 按播放顺序取架子上的某一格。沿用播放器的随机轮次，不展开队列或复制歌曲。
public struct QueueRackOrder: Sendable {
    public let current: Int
    public let count: Int
    private let queueCount: Int
    private let round: [Int]
    private let next: [Int]

    public init(queueCount: Int, currentIndex: Int, shuffled: [Int], anchor: Int?, nextRound: () -> [Int]) {
        self.queueCount = max(0, queueCount)
        if let anchor, (0..<self.queueCount).contains(currentIndex),
           shuffled.indices.contains(anchor), shuffled[anchor] == currentIndex {
            current = anchor
            round = shuffled
            next = nextRound()
            count = round.count + next.count
        } else {
            current = max(0, min(currentIndex, self.queueCount - 1))
            round = []
            next = []
            count = self.queueCount
        }
    }

    public func occurrence(at position: Int) -> QueuePresentationOccurrence? {
        guard (0..<count).contains(position) else { return nil }
        let inNext = !round.isEmpty && position >= round.count
        let index = round.isEmpty ? position : inNext ? next[position - round.count] : round[position]
        guard (0..<queueCount).contains(index) else { return nil }
        return .init(queueIndex: index, roundOffset: inNext ? 1 : 0)
    }
}

/// 后排唱片逐层远离，翻过的两张向前压低。滚动距离与透视深度分离，翻一张的手势距离保持不变。
public struct QueueRecordRackLayout: Equatable, Sendable {
    /// Duo 外屏的浮动面板底边和两侧等距，封面只占面板上方的空间。
    public static func artworkAboveSheet(in canvas: CGSize, sheet: CGSize) -> CGRect? {
        guard canvas.width.isFinite, canvas.height.isFinite, sheet.width.isFinite, sheet.height.isFinite,
              canvas.height > canvas.width, canvas.width > 0, sheet.width > 0, sheet.height > 0 else { return nil }
        let bottomGap = max(0, (canvas.width - sheet.width) / 2)
        let height = canvas.height - sheet.height - bottomGap
        guard height > 0 else { return nil }
        let side: CGFloat = min(height * 0.82, canvas.width * 0.60)
        let origin = CGPoint(x: (canvas.width - side) / 2, y: (height - side) / 2)
        return CGRect(origin: origin, size: CGSize(width: side, height: side))
    }

    public let side: Double
    /// 封套的圆角。
    public var corner: Double { max(2, side * 0.016) }
    public let stride: Double
    public let centerX: Double
    public let top: Double
    public let reducedMotion: Bool
    public let compact: Bool
    /// 队尾上方垫着的一段。弹出页看到滚动区停在最顶上，就把往下拉当成收起、往上推当成拉高；
    /// 这里的顶上是队尾，往下拉是「下一首」。垫上以后滚动区停不到最顶上，这两下都只翻唱片，拉高、收起用标题栏和把手。
    /// 只有一张时没有可翻的，不垫。
    public let lead: Double
    /// 比一次从头拖到尾的距离长，最大的 iPad 上也拉不穿。
    public static let sheetLead = 2_000.0
    /// 翻过头时最多再倾这么多格，松手弹回。不到半格，选中的还是头尾那一张。
    public static let give = 0.25

    public init(width: Double, height: Double, reducedMotion: Bool = false, inSheet: Bool = false) {
        self.reducedMotion = reducedMotion
        lead = inSheet ? Self.sheetLead : 0
        let w = width.isFinite ? max(width, 1) : 1
        let h = height.isFinite ? max(height, 1) : 1
        compact = h < 330
        side = min(460, w * 0.86, h * (compact ? 0.76 : 0.68))
        centerX = w / 2
        top = min(h * 0.32, max(side * 0.23, h - side * 0.75 - (compact ? 60 : 108)))
        stride = min(108, max(44, h * 0.145))
    }

    /// 顶部是队尾。从唱片箱向自己拉出下一张，往上推则退回上一张。
    public func scrollOffset(index: Int, count: Int) -> Double {
        guard count > 0 else { return lead }
        let last = count - 1
        return lead + Double(last - min(last, max(0, index))) * stride
    }

    /// 停在第几张，拨动途中是小数。头尾之外越拉越紧，见 `give`。
    public func location(offset: Double, count: Int) -> Double {
        guard count > 0, offset.isFinite else { return 0 }
        let last = Double(count - 1)
        let position = last - (offset - lead) / stride
        let inside = min(last, max(0, position))
        let past = Self.give * (1 - 1 / (1 + abs(position - inside) / Self.give))
        return position < inside ? inside - past : inside + past
    }

    /// 松手后能停的位置。从顶上的队尾数起，第 0 格是最后一张。
    public func rests(count: Int) -> ScrollRestGrid {
        ScrollRestGrid(origin: lead, pitch: stride, count: max(0, count))
    }

    /// 同时露出来的最多这么多张。封套按这么多个格子轮着用，翻过一张只换一格里的内容。
    public static let visibleLimit = 15

    public func visible(at position: Double, count: Int) -> Range<Int> {
        guard count > 0, position.isFinite else { return 0..<0 }
        let first = min(count - 1, max(0, position).finiteInt(or: count - 1))
        let end = first + min(count - first, Self.visibleLimit - 2)
        return max(0, first - 2)..<end
    }

    /// 备着黑胶的几张：探出来的只有面前那一张，前后各先备好一张，翻过去时不用现做。
    public static let discLimit = 3

    public static func discs(around focused: Int, count: Int) -> Range<Int> {
        guard count > 0 else { return 0..<0 }
        let focused = max(0, min(count - 1, focused))
        return max(0, focused - 1)..<(focused + min(2, count - focused))
    }

    public enum Tap: Equatable, Sendable {
        case play
        case browse(Int)
    }

    public func tap(x: Double, y: Double, focused: Int, count: Int) -> Tap? {
        guard count > 0, (0..<count).contains(focused), x.isFinite, y.isFinite, y >= 0 else { return nil }
        // 与实际绘制的前后关系一致。黑胶探出封套的部分也能点播。
        for index in visible(at: Double(focused), count: count) {
            let pose = sleeve(distance: Double(index - focused))
            if index == focused, hypot(x - centerX, y - top - side * 0.15) <= side * 0.35 { return .play }
            guard abs(x - centerX) <= pose.width / 2, y >= pose.top, y <= pose.top + pose.width else { continue }
            return index == focused ? .play : .browse(index)
        }
        return nil
    }

    public struct Sleeve: Sendable {
        public let top: Double
        public let width: Double
        public let angle: Double
        public let focus: Double
        public let opacity: Double
    }

    public func sleeve(distance: Double) -> Sleeve {
        let t = max(0, 1 - abs(distance))
        let focus = t * t * (3 - 2 * t)
        if distance >= 0 {
            let scale = 1 / (1 + 0.125 * distance)
            let depth = pow(scale, 1.85)
            return Sleeve(top: top * depth, width: side * scale, angle: 0, focus: focus,
                          opacity: min(1, max(0, (12 - distance) / 3)))
        }
        let fold = min(1, -distance)
        let extra = max(0, -distance - 1)
        let y = top + side * (fold * 0.74 + extra * 0.15)
        return Sleeve(top: y, width: side * (1 + 0.07 * fold + 0.10 * extra),
                      angle: reducedMotion ? 0 : 57 * (1 - focus), focus: focus,
                      opacity: min(1, max(0, 3 + distance)))
    }
}

/// 唱片架的手感：手指挪多少架子就翻多少，松手停在哪一张，落在正翻着的架子上的那一下算什么。
///
/// 跟手、触控板、键盘，还有弹出页里不和拉高收起打架，都交给系统的滚动视图；这里只管它不管的几样。松手以后滑过去的那一段在
/// `QueueRackGlide`。位置用滚动视图的距离（点），和第几张之间的换算在 `QueueRecordRackLayout`。
public struct QueueRackTurn: Equatable, Sendable {
    public let layout: QueueRecordRackLayout
    public let count: Int

    public init(layout: QueueRecordRackLayout, count: Int) {
        self.layout = layout
        self.count = max(0, count)
    }

    /// 停稳的一张和它的滚动距离。
    public struct Rest: Equatable, Sendable {
        public let index: Int
        public let offset: Double
    }

    /// 只有一张时没有可翻的：上下拖交还给弹出页、播放页去收起。
    public var canTurn: Bool { count > 1 }

    /// 第一张停稳时的滚动距离，也是最远能滚到哪。
    public var limit: Double { layout.scrollOffset(index: 0, count: count) }

    /// 停在第几张，拨动途中是小数，见 `QueueRecordRackLayout.location`。
    public func location(offset: Double) -> Double {
        layout.location(offset: offset, count: count)
    }

    /// 摆到第几张（可以带小数）要滚多远，和 `location` 正好反过来：头尾之外画着的那一点点倾斜，对应手指多拉的一大截。
    /// 架子换了大小、多了少了几首时，照它重新摆，停着的还是原来那一张。
    public func offset(of position: Double) -> Double {
        let last = Double(max(0, count - 1))
        let inside = min(last, max(0, position))
        let tilt = abs(position - inside), give = QueueRecordRackLayout.give
        // 倾到头的是首数刚变少、还没重新定位，按头尾那一张摆。
        let past = tilt < give ? tilt * give / (give - tilt) : 0
        return layout.lead + (last - inside + (position < 0 ? past : -past)) * layout.stride
    }

    public func rest(at index: Int) -> Rest {
        let index = max(0, min(count - 1, index))
        return Rest(index: index, offset: offset(of: Double(index)))
    }

    /// 离这个位置最近的一张。
    public func rest(near offset: Double) -> Rest {
        let slot = layout.rests(count: count).rest(near: offset, limit: limit)?.slot ?? 0
        return rest(at: count - 1 - slot)
    }

    // MARK: 松手

    /// 松手时还有这么快就算拨了一下，再轻也翻一张，不弹回原处。
    static let flickSpeed = 80.0
    /// 画着的比滚动视图多走了起步前的那十点：刚过头尾这么一点，松手往回甩照样停到整张上。
    static let edgeSlack = 12.0

    /// 顺着惯性滑到哪，停在离那里最近的一张。甩多远和系统的列表一样。
    private func coasted(from offset: Double, velocity: Double) -> Double {
        velocity.isFinite ? offset + velocity * ScrollRestGrid.coast : offset
    }

    /// 松手后停在哪一张。`velocity` 是每秒滚多少点，`start` 是这一次拨动从哪里开始。
    ///
    /// 已经拉过头，或者惯性本来就会冲过头尾时给 nil，由系统照常减速、回弹。弹出页的队尾例外：上方垫着一大段空的，
    /// 系统会当成还有得滚，一直滑到最顶上，那时弹出页又把往下拉当成收起。所以甩得再猛也直接停在最后一张。
    public func landing(from offset: Double, velocity: Double, start: Double) -> Rest? {
        guard canTurn, velocity.isFinite, offset >= -Self.edgeSlack, offset <= limit + Self.edgeSlack else { return nil }
        let coasted = self.coasted(from: offset, velocity: velocity)
        guard coasted <= limit, coasted >= 0 || layout.lead > 0 else { return nil }
        let rest = self.rest(near: coasted)
        guard abs(velocity) >= Self.flickSpeed, (offset - start) * velocity > 0 else { return rest }
        // 滚动距离变大是往前面的歌翻。起手时架子可能正停在两张之间，已经越过起手的地方就算翻过了。
        let advance = (rest.offset - start) * (velocity > 0 ? 1 : -1)
        return advance > Self.restingSlack * layout.stride ? rest : self.rest(at: rest.index + (velocity > 0 ? -1 : 1))
    }

    /// 手指停住这么久再抬起来，是停在了那里，不是甩。
    static let stillness = 0.1

    /// 从按钮上起手的一拨，松手时架子接着滑多快（每秒滚多少点）。`finger` 是手势报的手指速度，往下为正。
    /// 滚动视图自己会把停住再抬起来的算成没有惯性；手势不会，停住以后还一直报着停下以前的速度，照它走就多翻一张。
    public static func speed(ofFinger finger: Double, restedFor rest: Double) -> Double {
        guard finger.isFinite, rest < stillness else { return 0 }
        return min(12_000, max(-12_000, -finger))
    }

    /// 从架子上的按钮起手的一拨，滚动视图没有跟着动，头尾也不会替它回弹：一律自己停住。
    public func stop(from offset: Double, velocity: Double, start: Double) -> Rest {
        landing(from: offset, velocity: velocity, start: start) ?? rest(near: coasted(from: offset, velocity: velocity))
    }

    // MARK: 滑过去

    /// 从 `offset` 滑到 `rest` 的那一段。`velocity` 是松手时每秒滚多少点，接着它走；nil 是点后排、定位，自己起步。
    public func glide(from offset: Double, to rest: Rest, velocity: Double?) -> QueueRackGlide {
        let position = location(offset: offset)
        guard let velocity else { return QueueRackGlide(from: position, to: rest.index) }
        let pace = velocity.isFinite ? -velocity / layout.stride : 0
        // 已经拉过头的直接弹回来，不再往外冲。
        let isLeaving = (position > Double(count - 1) && pace > 0) || (position < 0 && pace < 0)
        return QueueRackGlide(from: position, to: rest.index, pace: isLeaving ? 0 : pace, stride: layout.stride)
    }

    /// 定位、点后排时最多真的翻过这么多张。
    static let longestGlide = 6.0

    /// 更远的先跳到跟前再翻这几张：几百张在三分之一秒里闪过去什么也看不清，还要把每一张都装一遍。不用跳时给 nil。
    public func glideStart(from offset: Double, to rest: Rest) -> Double? {
        let distance = rest.offset - offset
        let longest = Self.longestGlide * layout.stride
        guard abs(distance) > longest + 1 else { return nil }
        return rest.offset - (distance > 0 ? longest : -longest)
    }

    // MARK: 点按与看清

    /// 离要停的那张只差这么多格时，看上去已经停了。
    static let restingSlack = 0.12

    /// 手指落下的这一刻架子算不算还在翻。还在翻时那一下只是把它按住，不算点中了哪一张；看上去停了就照常算点按。
    public func isTurning(at offset: Double, toward goal: Double) -> Bool {
        abs(goal - offset) > Self.restingSlack * layout.stride
    }

    /// 手指还按着时，每隔这么多秒看一眼翻得快不快。
    public static let glance = 0.1

    /// 这一眼的工夫只翻过三分之一张以内，就是停下来或者慢慢在看：面前那张值得换成清楚的大图。快速拨过去的不为它解码。
    public static func isReadable(moved records: Double) -> Bool { abs(records) <= 1.0 / 3 }
}

/// 松手、点后排、定位以后滑到某一张的那一段：一条不冲过头的弹簧。
///
/// 按第几张算，不按滚动距离。滑到一半开合、拉高弹出页，照样滑到那一张；拉过头尾才松手时，从画着的那一点点倾斜弹回来，
/// 不把手指多拉的上百点再走一遍，马上往回推也接得住。
public struct QueueRackGlide: Equatable, Sendable {
    public let from: Double
    public let index: Int
    /// 每秒收敛多少。
    private let rate: Double
    /// 起步的速度除以要走的张数，朝着要停的那张去为正。
    private let push: Double

    /// 接着手指走：App 里别处松手停到整格也是这一条弹簧。`pace` 是每秒翻几张，往后面的歌为正。
    init(from position: Double, to index: Int, pace: Double, stride: Double) {
        let spring = ScrollRestGrid.Spring(
            distance: (Double(index) - position) * stride, velocity: pace * stride, pitch: stride
        )
        from = position
        self.index = index
        rate = spring.rate
        push = spring.initialVelocity
    }

    /// 从停着起步，三分之一秒左右到。
    init(from position: Double, to index: Int) {
        from = position
        self.index = index
        rate = 2 * Double.pi / 0.3
        push = 0
    }

    /// 还差几张没走，带方向。
    private func remaining(at elapsed: Double) -> Double {
        let elapsed = max(0, elapsed)
        return (Double(index) - from) * (1 + (rate - push) * elapsed) * exp(-rate * elapsed)
    }

    /// 起步以后过了 `elapsed` 秒停在第几张，途中是小数。
    public func position(at elapsed: Double) -> Double {
        Double(index) - remaining(at: elapsed)
    }

    /// 剩下的不到半点，再走也看不出来。
    public func isSettled(at elapsed: Double) -> Bool {
        abs(remaining(at: elapsed)) < 0.002
    }

    /// 一共滑多久，秒。
    public var duration: Double {
        var elapsed = 0.0
        while elapsed < 4, !isSettled(at: elapsed) { elapsed += 0.05 }
        return elapsed
    }
}

/// 架子画在哪，和滚动视图报的位置差多少。
///
/// 系统的滚动要等手指挪过十点左右才起步，这十点也不补：架子先不动，起步以后一直落后手指一截。Duo 外屏弹出的队列里
/// 翻一张只要拖四十几点，慢慢拉过半张，松手又弹回来。这里从头几点就跟上手指；滚动起步时把差的补齐，之后手指按着哪儿就是哪儿；
/// 松手以后滚动视图照着画着的摆，由系统回弹的那几下在路上把差的抹平。
public struct QueueRackGrip: Equatable, Sendable {
    private struct Glide: Equatable, Sendable {
        let from: Double
        let goal: Double
    }

    private var gap = 0.0
    /// 手指按下时架子画在哪。
    private var pressed: Double?
    private var glide: Glide?

    public init() {}

    /// 滚动视图在 `offset` 时，架子画在哪。
    public func drawn(at offset: Double) -> Double {
        guard let glide else { return offset + gap }
        let left = (glide.goal - offset) / (glide.goal - glide.from)
        return offset + gap * min(1, max(0, left))
    }

    /// 手指按下：正滑着也从画着的地方接住，不往前后跳。
    public mutating func press(at offset: Double) {
        let drawn = self.drawn(at: offset)
        gap = drawn - offset
        glide = nil
        pressed = drawn
    }

    /// 手指往下挪了 `travel`、往旁边挪了 `sideways`。横着走、拉过头尾时不跟，返回 false。
    public mutating func pull(
        _ travel: Double, sideways: Double = 0, at offset: Double, within range: ClosedRange<Double>
    ) -> Bool {
        guard abs(travel) >= abs(sideways) else { return false }
        return follow(Self.eased(travel), at: offset, within: range)
    }

    /// 从架子上的按钮起手、往下挪了 `travel`。挪过十点才认得出不是在点按钮，那十点在接下来的路上慢慢补齐，不一下子跳过去；
    /// 滚动视图没有跟着动，拉过头尾也照样倾一点。
    public mutating func pullFromButton(_ travel: Double, at offset: Double) -> Bool {
        follow(Self.eased(travel, over: Self.buttonSoftness), at: offset, within: -Double.infinity...Double.infinity)
    }

    private mutating func follow(_ travel: Double, at offset: Double, within range: ClosedRange<Double>) -> Bool {
        guard let pressed else { return false }
        // 往下拉是下一首，滚动距离变小。
        let drawn = pressed - travel
        guard range.contains(drawn) else { return false }
        gap = drawn - offset
        return true
    }

    /// 松手，由系统从 `offset` 减速、回弹到 `goal`。两处本来就挨着时没有路可走，差的那点还留着，由调用的人再摆一次。
    public mutating func release(at offset: Double, toward goal: Double) {
        gap = drawn(at: offset) - offset
        pressed = nil
        glide = abs(goal - offset) > 0.5 ? Glide(from: offset, goal: goal) : nil
    }

    /// 手指还按着时架子换了大小或张数：画着的还是那一张，手指从现在的地方重新算起。
    public mutating func rebase(to drawn: Double, at offset: Double) {
        gap = drawn - offset
        glide = nil
        if pressed != nil { pressed = drawn }
    }

    /// 头几点慢慢带上去：按着不动时手指自己也会晃一两点，架子不跟着抖。挪过这么多以后一点不差。
    static let softness = 4.0
    /// 从按钮上起手的，挪过这么多以后一点不差。
    static let buttonSoftness = 30.0

    static func eased(_ travel: Double, over softness: Double = QueueRackGrip.softness) -> Double {
        let share = min(1, abs(travel) / softness)
        return travel * share * share * (3 - 2 * share)
    }
}
