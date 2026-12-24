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
        if let anchor, shuffled.indices.contains(anchor), shuffled[anchor] == currentIndex {
            current = anchor
            round = shuffled
            next = nextRound()
            count = round.count + next.count
        } else {
            current = max(0, min(currentIndex, queueCount - 1))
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
        guard canvas.height > canvas.width, canvas.width > 0, sheet.width > 0, sheet.height > 0 else { return nil }
        let bottomGap = max(0, (canvas.width - sheet.width) / 2)
        let height = canvas.height - sheet.height - bottomGap
        guard height > 0 else { return nil }
        let side: CGFloat = min(height * 0.82, canvas.width * 0.60)
        let origin = CGPoint(x: (canvas.width - side) / 2, y: (height - side) / 2)
        return CGRect(origin: origin, size: CGSize(width: side, height: side))
    }

    public let side: Double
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
        let w = max(width, 1), h = max(height, 1)
        compact = h < 330
        side = min(460, w * 0.86, h * (compact ? 0.76 : 0.68))
        centerX = w / 2
        top = min(h * 0.32, max(side * 0.23, h - side * 0.75 - (compact ? 60 : 108)))
        stride = min(108, max(44, h * 0.145))
    }

    /// 顶部是队尾。从唱片箱向自己拉出下一张，往上推则退回上一张。
    public func scrollOffset(index: Int, count: Int) -> Double {
        lead + Double(max(0, count - 1 - index)) * stride
    }

    /// 停在第几张，拨动途中是小数。头尾之外越拉越紧，见 `give`。
    public func location(offset: Double, count: Int) -> Double {
        let last = Double(max(0, count - 1))
        let position = last - (offset - lead) / stride
        let inside = min(last, max(0, position))
        let past = Self.give * (1 - 1 / (1 + abs(position - inside) / Self.give))
        return position < inside ? inside - past : inside + past
    }

    /// 松手后能停的位置。从顶上的队尾数起，第 0 格是最后一张。
    public func rests(count: Int) -> ScrollRestGrid {
        ScrollRestGrid(origin: lead, pitch: stride, count: count)
    }

    public func visible(at position: Double, count: Int) -> Range<Int> {
        guard count > 0, position.isFinite else { return 0..<0 }
        let first = Int(min(Double(count - 1), max(0, position)))
        return max(0, first - 2)..<min(count, first + 13)
    }

    public enum Tap: Equatable, Sendable {
        case play
        case browse(Int)
    }

    public func tap(x: Double, y: Double, focused: Int, count: Int) -> Tap? {
        guard (0..<count).contains(focused), y >= 0 else { return nil }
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
