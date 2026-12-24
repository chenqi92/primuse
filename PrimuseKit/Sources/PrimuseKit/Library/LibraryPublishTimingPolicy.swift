import Foundation
import os

/// 后台工作把结果交给资料库(补读标签写回、扫描中间提交)的时机。
///
/// 一次交付的代价与整库规模成正比, 与这一批有几首无关: 重发两个上万元素的
/// 可观察数组, 首页、搜索、CarPlay 各按整库重算一遍。4 万首的库上这一下就是
/// 滑动里能感觉到的"顿一下"。这里管两件事:
/// - 用户正在滑动时先攒着, 停下来稍等一会儿再一次交付;
/// - 大曲库上两次补读交付之间拉开间隔, 让交付占的总开销不随曲库变大而变大。
/// 收尾那一批(读完、停止、进后台)不归这里管, 调用方必须立刻交付。
public enum LibraryPublishTimingPolicy {
    /// 某一刻的滑动状态。`lastActivityAt` 是最近一次看到在滑(或刚停下)的时刻。
    public struct ScrollActivity: Sendable, Equatable {
        public var isScrolling: Bool
        public var lastActivityAt: Date?

        public init(isScrolling: Bool, lastActivityAt: Date?) {
            self.isScrolling = isScrolling
            self.lastActivityAt = lastActivityAt
        }

        public static let idle = ScrollActivity(isScrolling: false, lastActivityAt: nil)
    }

    /// 停下后再等多久才算滑完: 惯性滚动刚停、紧接着又一次轻扫, 都算同一段滑动。
    public static let scrollSettleDelay: TimeInterval = 1
    /// 一直在滑时最多压多久。再往后界面上的标签就旧得能看出来了, 宁可顿一下。
    public static let maximumScrollHold: TimeInterval = 15
    /// 一直在滑时最多攒几批。补读快的时候 15 秒能读上千首, 攒太多一次交付本身也更贵。
    public static let maximumScrollHoldBatches = 8

    public static func isSettled(_ activity: ScrollActivity, now: Date) -> Bool {
        guard !activity.isScrolling else { return false }
        guard let last = activity.lastActivityAt else { return true }
        return now.timeIntervalSince(last) >= scrollSettleDelay
    }

    public enum ScrollGate: Sendable, Equatable {
        /// 没在滑, 照常交付。
        case proceed
        /// 在滑(或刚停), 先攒着。
        case hold
        /// 在滑, 但已经压够久或攒够多, 这次照样交付。
        case proceedDespiteScrolling
    }

    /// 已经到点、本该交付的这一次, 要不要因为滑动往后压。
    /// - Parameters:
    ///   - holdingSince: 这一批从什么时候开始因为滑动被压着; 还没压过传 nil。
    ///   - pendingCount: 攒着没交付的条数。
    ///   - batchSize: 平时多少条交付一次, 用来折算攒的上限。
    public static func scrollGate(
        activity: ScrollActivity,
        holdingSince: Date?,
        pendingCount: Int,
        batchSize: Int,
        now: Date
    ) -> ScrollGate {
        guard !isSettled(activity, now: now) else { return .proceed }
        if let holdingSince, now.timeIntervalSince(holdingSince) >= maximumScrollHold {
            return .proceedDespiteScrolling
        }
        if pendingCount >= max(1, batchSize) * maximumScrollHoldBatches {
            return .proceedDespiteScrolling
        }
        return .hold
    }

    /// 小曲库也会触发首页、索引和系统建议更新，快读时仍需合并发布。
    public static let minimumPublishSpacing: TimeInterval = 10
    /// 从这个规模起按曲库大小继续拉开间隔。
    public static let largeLibrarySongCount = 10_000
    /// 每千首歌至少隔一秒交付一次: 一次交付的代价跟着曲库线性涨, 间隔也跟着涨,
    /// 交付占的总开销就不随曲库变大而变大。
    public static let spacingPerThousandSongs: TimeInterval = 1
    /// 间隔上限。再长读好的标签迟迟不出现, 而且被杀进程时要重读的也更多。
    public static let maximumLargeLibrarySpacing: TimeInterval = 60

    /// 两次补读交付之间至少隔多久(收尾那一批除外)。
    public static func minimumBackfillPublishSpacing(librarySongCount: Int) -> TimeInterval {
        guard librarySongCount >= largeLibrarySongCount else { return minimumPublishSpacing }
        let scaled = TimeInterval(librarySongCount) / 1000 * spacingPerThousandSongs
        return min(maximumLargeLibrarySpacing, scaled)
    }

    /// 补读攒下的结果是否到了该交付的时候(不算滑动; 收尾那一批调用方自己放行)。
    /// 攒满一批或到达档位间隔后，还要满足最小间隔，避免快读时反复更新派生内容。
    public static func isBackfillPublishDue(
        pendingCount: Int,
        batchSize: Int,
        flushInterval: TimeInterval,
        sinceLastPublish: TimeInterval,
        librarySongCount: Int
    ) -> Bool {
        guard pendingCount >= max(1, batchSize) || sinceLastPublish >= flushInterval else {
            return false
        }
        return sinceLastPublish >= minimumBackfillPublishSpacing(librarySongCount: librarySongCount)
    }
}

public enum SearchIndexWorkPacing {
    /// 按实际处理时间让出 CPU；仅 yield 或固定几毫秒无法约束慢批次的占用。
    /// 低电量模式至少按发热的第一级让出。
    public static func delay(workSeconds: TimeInterval, thermalLevel: Int, isLowPower: Bool = false) -> TimeInterval {
        guard workSeconds.isFinite, workSeconds > 0 else { return 0 }
        let idleRatio: Double
        switch isLowPower ? max(1, thermalLevel) : thermalLevel {
        case 0: idleRatio = 4
        case 1: idleRatio = 9
        case 2: idleRatio = 39
        default: idleRatio = 99
        }
        return min(30, workSeconds * idleRatio)
    }
}

/// 「把整库走一遍」的后台任务共用的准入。八十万首时这样的一遍要几秒到几十秒的处理器时间:各自触发、各自节流的话,
/// 启动后头几分钟、每次同步歌单之后会几趟叠着跑,机器热了、退到后台也照跑。经过这里的同时至多一趟;没人等着看的那些,
/// 热的时候、在后台时不开新的,低电量模式下错开很久才开。
///
/// 用户正等着的那种(点了电台、Siri)不经这里等,用 `begin()` 记一笔,让别的先别开。
public final class LibraryPassGate: Sendable {
    public struct Conditions: Equatable, Sendable {
        /// 系统说机器热了(`serious` 以上)。
        public var isHot: Bool
        public var isLowPower: Bool
        public var isInBackground: Bool

        public init(isHot: Bool = false, isLowPower: Bool = false, isInBackground: Bool = false) {
            self.isHot = isHot
            self.isLowPower = isLowPower
            self.isInBackground = isInBackground
        }
    }

    public enum Urgency: Equatable, Sendable {
        /// 界面上已经有上一份可看,或者根本不上界面。
        case passive
        /// 界面上还是占位,等着这一趟才有内容。
        case awaited
    }

    /// 机器一直热着时,占位最多替散热等这么久:加载中的样子不能一直不消失。
    public static let awaitedHold: TimeInterval = 60
    /// 低电量模式是用户长开着的设置,不能永远不算,只是错开。
    public static let lowPowerHold: TimeInterval = 600

    /// 轮到了的这一趟,等了 `waited` 秒之后此刻能不能开。
    public static func mayStart(_ urgency: Urgency, waited: TimeInterval, conditions: Conditions) -> Bool {
        switch urgency {
        // 不看在不在后台:手机上的界面退后台时自己取消,车机的界面在那时还等着。
        case .awaited: return !conditions.isHot || waited >= awaitedHold
        case .passive:
            return !conditions.isHot && !conditions.isInBackground && (!conditions.isLowPower || waited >= lowPowerHold)
        }
    }

    /// 一趟的凭证:`finish()` 或释放时让出位置。
    public final class Ticket: Sendable {
        fileprivate let id: UInt64
        private let gate: LibraryPassGate

        fileprivate init(id: UInt64, gate: LibraryPassGate) {
            self.id = id
            self.gate = gate
        }

        /// App 退到后台之后为 false:走着的那一趟在下一个检查点停下。
        public var mayContinue: Bool { !gate.state.withLock { $0.conditions.isInBackground } }

        public func finish() { gate.leave(id) }

        deinit { gate.leave(id) }
    }

    private struct Waiter: Sendable {
        let id: UInt64
        let urgency: Urgency
        let since: TimeInterval
        let continuation: CheckedContinuation<Ticket?, Never>
    }

    private struct State: Sendable {
        var conditions: Conditions
        var nextID: UInt64 = 0
        var running: Set<UInt64> = []
        var waiters: [Waiter] = []
        /// 还没排上就被取消的。
        var cancelled: Set<UInt64> = []

        mutating func makeID() -> UInt64 {
            nextID += 1
            return nextID
        }
    }

    private let state: OSAllocatedUnfairLock<State>
    private let now: @Sendable () -> TimeInterval

    public init(
        conditions: Conditions = Conditions(),
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        state = OSAllocatedUnfairLock(initialState: State(conditions: conditions))
        self.now = now
    }

    /// 正在跑的有几趟、在等的有几趟。
    public struct Load: Equatable, Sendable {
        public let running: Int
        public let waiting: Int
    }

    public var load: Load {
        state.withLock { Load(running: $0.running.count, waiting: $0.waiters.count) }
    }

    public func update(_ change: @Sendable (inout Conditions) -> Void) {
        state.withLock { change(&$0.conditions) }
        admitNext()
    }

    /// 不等:此刻空着、又能开就拿到凭证。
    public func beginIfFree() -> Ticket? {
        let id = state.withLock { state -> UInt64? in
            guard state.running.isEmpty, state.waiters.isEmpty,
                  Self.mayStart(.passive, waited: 0, conditions: state.conditions) else { return nil }
            let id = state.makeID()
            state.running.insert(id)
            return id
        }
        return id.map { Ticket(id: $0, gate: self) }
    }

    /// 用户正等着的那种:不等别人,也不管热不热;它在跑时后台的不开。
    public func begin() -> Ticket {
        let id = state.withLock { state -> UInt64 in
            let id = state.makeID()
            state.running.insert(id)
            return id
        }
        return Ticket(id: id, gate: self)
    }

    /// 排队等到能开;调用方的 Task 被取消时 nil。
    public func admit(_ urgency: Urgency) async -> Ticket? {
        let id = state.withLock { $0.makeID() }
        let since = now()
        let recheck = recheckTask(for: urgency)
        defer { recheck.cancel() }
        let ticket = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Ticket?, Never>) in
                let isCancelled = state.withLock { state -> Bool in
                    guard state.cancelled.remove(id) == nil else { return true }
                    state.waiters.append(Waiter(id: id, urgency: urgency, since: since, continuation: continuation))
                    return false
                }
                if isCancelled { continuation.resume(returning: nil) } else { admitNext() }
            }
        } onCancel: {
            let waiter = state.withLock { state -> Waiter? in
                guard let index = state.waiters.firstIndex(where: { $0.id == id }) else {
                    state.cancelled.insert(id)
                    return nil
                }
                return state.waiters.remove(at: index)
            }
            waiter?.continuation.resume(returning: nil)
        }
        state.withLock { _ = $0.cancelled.remove(id) }
        return ticket
    }

    /// 等满上限的那一刻没有别的动静来叫醒,自己看一次。
    private func recheckTask(for urgency: Urgency) -> Task<Void, Never> {
        let hold = urgency == .awaited ? Self.awaitedHold : Self.lowPowerHold
        return Task { [weak self] in
            do { try await Task.sleep(for: .seconds(hold + 1)) } catch { return }
            self?.admitNext()
        }
    }

    private func leave(_ id: UInt64) {
        let left = state.withLock { $0.running.remove(id) != nil }
        if left { admitNext() }
    }

    private func admitNext() {
        let instant = now()
        let next = state.withLock { state -> Waiter? in
            guard state.running.isEmpty else { return nil }
            let conditions = state.conditions
            for urgency in [Urgency.awaited, .passive] {
                guard let index = state.waiters.firstIndex(where: {
                    $0.urgency == urgency && Self.mayStart(urgency, waited: instant - $0.since, conditions: conditions)
                }) else { continue }
                let waiter = state.waiters.remove(at: index)
                state.running.insert(waiter.id)
                return waiter
            }
            return nil
        }
        if let next { next.continuation.resume(returning: Ticket(id: next.id, gate: self)) }
    }
}
