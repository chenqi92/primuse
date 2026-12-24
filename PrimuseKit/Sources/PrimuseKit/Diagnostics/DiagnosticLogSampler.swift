import Foundation

/// 整库读取会把同一行诊断刷成几百遍, 而用户能导出的日志只有 10 MB。
///
/// 每一类故障在一个时间窗口内留前若干条完整记录, 之后只按间隔记一行计数;
/// 窗口过去额度重新发放 —— 用户过一会儿再试一次时, 日志里仍然有完整现场,
/// 而不是只剩一串"已省略"。
public struct DiagnosticLogSampler: Sendable {
    public struct Decision: Sendable, Equatable {
        /// 这一条写完整细节。
        public let detailed: Bool
        /// 当前窗口内的第几次。
        public let count: Int
        /// 细节已经省略, 但这一条要写一行计数摘要。
        public let summarize: Bool
    }

    private struct Window {
        var count: Int
        var startedAt: Date
    }

    private var windows: [String: Window] = [:]
    private let detailLimit: Int
    private let summaryInterval: Int
    private let windowDuration: TimeInterval

    public init(
        detailLimit: Int = 20,
        summaryInterval: Int = 50,
        windowDuration: TimeInterval = 300
    ) {
        self.detailLimit = max(0, detailLimit)
        self.summaryInterval = max(1, summaryInterval)
        self.windowDuration = max(0, windowDuration)
    }

    public mutating func record(key: String, now: Date = Date()) -> Decision {
        var window = windows[key] ?? Window(count: 0, startedAt: now)
        // 窗口按"第一条"起算而不是滚动重置: 持续失败时额度不会被无限续上。
        if now.timeIntervalSince(window.startedAt) > windowDuration {
            window = Window(count: 0, startedAt: now)
        }
        window.count += 1
        windows[key] = window

        if window.count <= detailLimit {
            return Decision(detailed: true, count: window.count, summarize: false)
        }
        return Decision(
            detailed: false,
            count: window.count,
            summarize: window.count % summaryInterval == 0
        )
    }

    public func count(forKey key: String) -> Int {
        windows[key]?.count ?? 0
    }

    public mutating func reset() {
        windows.removeAll()
    }
}

/// App 回到前台时写进日志的那一行：当时开着哪些页面、窗口多大、哪处滚动区刚被要求过定位。
///
/// 回到前台后的第一次排版里崩溃或卡死时，报告里往往只有系统自己的调用栈，看不出是哪一页。
/// 只记页面和版式，不记歌名、路径这类内容。
public struct ForegroundReturnTrace: Equatable, Sendable {
    /// 松手后停到整格、程序也会自己定位的滚动区。滚到哪由系统在下一次排版时执行，出错时栈上没有 App 的代码。
    public enum Scroller: String, Sendable {
        case queueRack, sectionRail, tabletopStrip, effectDrawer, scrapeReview, homeShelf
    }

    public enum Player: String, Sendable {
        case closed, standby, open
    }

    /// 某一处滚动区最近一次被要求定位。
    public struct ScrollRequest: Equatable, Sendable {
        public let scroller: Scroller
        /// `Date.timeIntervalSinceReferenceDate`。
        public let time: TimeInterval
        public let inBackground: Bool

        public init(scroller: Scroller, time: TimeInterval, inBackground: Bool) {
            self.scroller = scroller
            self.time = time
            self.inBackground = inBackground
        }
    }

    public struct Lyrics: Equatable, Sendable {
        public let isVisible: Bool
        public let lineCount: Int
        public let isLazy: Bool

        public init(isVisible: Bool, lineCount: Int, isLazy: Bool) {
            self.isVisible = isVisible
            self.lineCount = lineCount
            self.isLazy = isLazy
        }
    }

    /// 播放页底下是哪一页：第几个标签、导航栈里有几页、上面有没有弹出页。
    public struct Page: Equatable, Sendable {
        public let tab: Int?
        public let depth: Int
        public let hasSheet: Bool

        public init(tab: Int?, depth: Int, hasSheet: Bool) {
            self.tab = tab
            self.depth = depth
            self.hasSheet = hasSheet
        }
    }

    public struct Window: Equatable, Sendable {
        public let width: Double
        public let height: Double
        /// 上、左、下、右。iPhone Duo 的竖栏算在左右里。
        public let insets: [Double]

        public init(width: Double, height: Double, insets: [Double]) {
            self.width = width
            self.height = height
            self.insets = insets
        }
    }

    public var player: Player
    public var isPlaying: Bool
    public var lyrics: Lyrics?
    public var page: Page?
    public var window: Window?
    public var hinge: ScreenChangeTransitionPolicy.HingeSequencer.HingeStatus?
    /// 还在界面上的那几处。
    public var scrolls: [ScrollRequest]

    public init(
        player: Player, isPlaying: Bool, lyrics: Lyrics? = nil, page: Page? = nil, window: Window? = nil,
        hinge: ScreenChangeTransitionPolicy.HingeSequencer.HingeStatus? = nil, scrolls: [ScrollRequest] = []
    ) {
        self.player = player
        self.isPlaying = isPlaying
        self.lyrics = lyrics
        self.page = page
        self.window = window
        self.hinge = hinge
        self.scrolls = scrolls
    }

    public func line(at now: TimeInterval) -> String {
        var parts = ["foreground return", "player=\(player.rawValue)", "playing=\(isPlaying ? "yes" : "no")"]
        if let lyrics {
            parts.append("lyrics=\(lyrics.isVisible ? "shown" : "hidden")/\(lyrics.lineCount)\(lyrics.isLazy ? "/lazy" : "")")
        }
        if let page {
            let tab = page.tab.map { "\($0)" } ?? "?"
            parts.append("page=tab\(tab)/depth\(page.depth)\(page.hasSheet ? "/sheet" : "")")
        }
        if let window {
            parts.append("window=\(Self.points(window.width))x\(Self.points(window.height))")
            parts.append("insets=" + window.insets.map { Self.points($0) }.joined(separator: "/"))
        }
        if let hinge { parts.append("hinge=\(hinge.rawValue)") }
        let requests = scrolls.map { request -> String in
            let age = "\(Self.points(max(0, now - request.time)))s ago"
            return "\(request.scroller.rawValue)(\(age)\(request.inBackground ? " background" : ""))"
        }
        parts.append("scrollers=" + (requests.isEmpty ? "none" : requests.joined(separator: ",")))
        return parts.joined(separator: " ")
    }

    /// 取整；量不出来的写成问号，不让日志这一行自己出错。
    private static func points(_ value: Double) -> String {
        guard value.isFinite, abs(value) < 1_000_000_000 else { return "?" }
        return String(Int(value.rounded()))
    }
}

/// 回到前台后的头几秒，滚动区每被要求定位一次就补一行日志。
///
/// `ForegroundReturnTrace` 那一行写在界面亮出来之前，看不到之后才发出的定位；出错又可能紧跟在某一次定位后面。
/// 行数封顶：窗口尺寸连着变时同一处会连续要求定位。
public struct ForegroundScrollLogWindow: Equatable, Sendable {
    public static let duration: TimeInterval = 3
    public static let limit = 12

    private var openedAt: TimeInterval?
    private var remaining = 0

    public init() {}

    public mutating func open(at time: TimeInterval) {
        openedAt = time
        remaining = Self.limit
    }

    /// 要记的话给出离回到前台多少毫秒；过了头几秒、记满了或时间往回调过都不记。
    public mutating func elapsedMilliseconds(at time: TimeInterval) -> Int? {
        guard let openedAt, remaining > 0 else { return nil }
        let elapsed = time - openedAt
        guard elapsed >= 0, elapsed <= Self.duration else { return nil }
        remaining -= 1
        return Int((elapsed * 1_000).rounded())
    }
}
