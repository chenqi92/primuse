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

    /// 等满了上限、但一段转场正走到一半时，最多再等这么久。
    public static let transitionGrace: TimeInterval = 1

    /// 等用户停下来的任务是否该继续往下走了。等满 `maximumHold` 就不再等，但不挑转场走到一半的时候：
    /// 播放页正在展开或收起时改全局主题色、发布结果，会在动画中间顿一下，等这一段走完再做。
    public static func shouldStopWaiting(
        _ activity: ScrollActivity, heldFor held: TimeInterval, maximumHold: TimeInterval, now: Date
    ) -> Bool {
        if isSettled(activity, now: now) { return true }
        guard held >= maximumHold else { return false }
        // 转场登记的是它的结束时刻，还没到就是正在走。
        let isMidTransition = activity.lastActivityAt.map { $0.timeIntervalSince(now) > 0 } ?? false
        return !isMidTransition || held >= maximumHold + transitionGrace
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
/// 启动后头几分钟、每次同步歌单之后会几趟叠着跑,机器热了、退到后台也照跑。经过这里的同时至多一趟;不是占位在等的那些,
/// 热的时候、在后台时不开新的;不上界面的在低电量模式下还错开很久才开。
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
        /// 不上界面,没有人在看。
        case passive
        /// 界面上有上一份可看,但已经旧了。
        case refreshing
        /// 界面上还是占位,等着这一趟才有内容。
        case awaited
    }

    /// 机器一直热着时,占位最多替散热等这么久:加载中的样子不能一直不消失。
    public static let awaitedHold: TimeInterval = 60
    /// 机器一直热着(夏天车里开着导航)时,界面上的旧内容最多替散热留这么久。
    public static let refreshingHold: TimeInterval = 1_800
    /// 低电量模式是用户长开着的设置,不能永远不算,只是错开。
    public static let lowPowerHold: TimeInterval = 600

    /// 轮到了的这一趟,等了 `waited` 秒之后此刻能不能开。
    public static func mayStart(_ urgency: Urgency, waited: TimeInterval, conditions: Conditions) -> Bool {
        switch urgency {
        // 不看在不在后台:手机上的界面退后台时自己取消,车机的界面在那时还等着。
        case .awaited: return !conditions.isHot || waited >= awaitedHold
        case .refreshing: return !conditions.isInBackground && (!conditions.isHot || waited >= refreshingHold)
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

        /// 不急(`.passive`)又停得下来的那种走着时隔一会儿问一次:该停下让位了,`pause()` 之后再来排。有更急的在等着开、
        /// 别的也在跑、机器热了、退到了后台都算;有人催过(`expedite`)的不让。
        public var shouldYield: Bool { gate.shouldYield(id) }

        public func finish() { gate.leave(id) }

        /// 停在半路、走到哪儿已经留下(`ResumableLibraryPass`)的让出位置:等过的照旧算数。热的时候等满了才轮到的那一趟,
        /// 切一次页回来不用从头再等一遍 —— 那样走到一半的留不到那么久,又得从第一首走。
        public func pause() { gate.leave(id, resumesLater: true) }

        deinit { gate.leave(id) }
    }

    private struct Waiter: Sendable {
        let id: UInt64
        let pass: String?
        let urgency: Urgency
        var since: TimeInterval
        let continuation: CheckedContinuation<Ticket?, Never>
    }

    /// 正在跑的那一趟轮到时是怎么排上的,`pause()` 照原样还回去。
    private struct Admission: Sendable {
        let pass: String?
        /// 轮到之前等了多久。
        let waited: TimeInterval
        let isExpedited: Bool
    }

    private struct State: Sendable {
        var conditions: Conditions
        var nextID: UInt64 = 0
        var running: [UInt64: Admission] = [:]
        var waiters: [Waiter] = []
        /// 还没排上就被取消的。
        var cancelled: Set<UInt64> = []
        /// 各种任务从什么时候起想算、还没轮到。
        var askedAt: [String: TimeInterval] = [:]
        /// 停在半路的那几种轮到之前等了多久,下次来排时接着算。跑着、停着的时间不算在内:凉的时候没等就开了的,
        /// 停下之后机器热了,回来照样等它凉下来。
        var waitedBefore: [String: TimeInterval] = [:]
        /// 用户点了要的那几种:下一趟不排队。
        var expedited: Set<String> = []

        mutating func makeID() -> UInt64 {
            nextID += 1
            return nextID
        }

        /// 来排队:从什么时候起算它在等。
        mutating func ask(_ pass: String, at now: TimeInterval) -> TimeInterval {
            let before = waitedBefore.removeValue(forKey: pass) ?? 0
            let since = askedAt[pass] ?? (now - before)
            askedAt[pass] = since
            return since
        }

        /// 开了:这种任务下次从头等。`waited`:轮到之前等了多久。
        mutating func start(_ id: UInt64, _ pass: String?, waited: TimeInterval = 0) {
            guard let pass else {
                running[id] = Admission(pass: nil, waited: 0, isExpedited: false)
                return
            }
            askedAt[pass] = nil
            waitedBefore[pass] = nil
            running[id] = Admission(pass: pass, waited: waited, isExpedited: expedited.remove(pass) != nil)
        }

        /// 停在半路的那一趟以后还要接着走:下次来排时接着算它等了多久;已经又来排着的也照算。
        mutating func willResume(_ admission: Admission) {
            guard let pass = admission.pass else { return }
            if admission.isExpedited { expedited.insert(pass) }
            guard admission.waited > 0 else { return }
            guard let asked = askedAt[pass] else {
                waitedBefore[pass] = admission.waited
                return
            }
            askedAt[pass] = asked - admission.waited
            for index in waiters.indices where waiters[index].pass == pass {
                waiters[index].since -= admission.waited
            }
        }

        mutating func admit(at index: Int, now: TimeInterval) -> Waiter {
            let waiter = waiters.remove(at: index)
            start(waiter.id, waiter.pass, waited: max(0, now - waiter.since))
            return waiter
        }
    }

    private let state: OSAllocatedUnfairLock<State>
    private let recheckInterval: TimeInterval
    private let now: @Sendable () -> TimeInterval

    public init(
        conditions: Conditions = Conditions(),
        recheckInterval: TimeInterval = 10,
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        state = OSAllocatedUnfairLock(initialState: State(conditions: conditions))
        self.recheckInterval = recheckInterval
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

    /// 不等:此刻空着、又能开就拿到凭证。`pass` 同 `admit`。
    public func beginIfFree(as pass: String? = nil) -> Ticket? {
        let id = state.withLock { state -> UInt64? in
            guard state.running.isEmpty, state.waiters.isEmpty,
                  Self.mayStart(.passive, waited: 0, conditions: state.conditions) else { return nil }
            let id = state.makeID()
            state.start(id, pass)
            return id
        }
        return id.map { Ticket(id: $0, gate: self) }
    }

    /// 用户正等着的那种:不等别人,也不管热不热;它在跑时后台的不开。`pass` 同 `admit`。
    public func begin(as pass: String? = nil) -> Ticket {
        let id = state.withLock { state -> UInt64 in
            let id = state.makeID()
            state.start(id, pass)
            return id
        }
        return Ticket(id: id, gate: self)
    }

    /// 用户点了要这种任务的结果:排着的那一趟马上开,还没来排的到时不排队。
    public func expedite(_ pass: String) {
        state.withLock { _ = $0.expedited.insert(pass) }
        admitNext()
    }

    /// 排队等到能开;调用方的 Task 被取消时 nil。`pass` 是哪一种任务:取消重来时等了多久接着算 ——
    /// 首页每放完一首歌就重来一次,从头算的话永远等不满。
    public func admit(_ urgency: Urgency, as pass: String? = nil) async -> Ticket? {
        let asked = now()
        let (id, since) = state.withLock { state -> (UInt64, TimeInterval) in
            let id = state.makeID()
            guard let pass else { return (id, asked) }
            return (id, state.ask(pass, at: asked))
        }
        let recheck = recheckTask()
        defer { recheck.cancel() }
        let ticket = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Ticket?, Never>) in
                let isCancelled = state.withLock { state -> Bool in
                    guard state.cancelled.remove(id) == nil else { return true }
                    state.waiters.append(Waiter(id: id, pass: pass, urgency: urgency, since: since, continuation: continuation))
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

    /// 等满上限的那一刻没有别的动静来叫醒,等着的时候隔一会儿自己看一次。只看一次不够:设备睡着时这里的计时照走、
    /// `now` 停着,醒来那一次往往还没等满。
    private func recheckTask() -> Task<Void, Never> {
        Task { [weak self, recheckInterval] in
            while true {
                do { try await Task.sleep(for: .seconds(recheckInterval)) } catch { return }
                guard let self else { return }
                self.admitNext()
            }
        }
    }

    private func shouldYield(_ id: UInt64) -> Bool {
        let instant = now()
        return state.withLock { state in
            guard let admission = state.running[id], !admission.isExpedited,
                  admission.pass.map(state.expedited.contains) != true else { return false }
            let conditions = state.conditions
            if state.running.count > 1 || conditions.isHot || conditions.isInBackground { return true }
            return state.waiters.contains {
                $0.urgency != .passive && Self.mayStart($0.urgency, waited: instant - $0.since, conditions: conditions)
            }
        }
    }

    private func leave(_ id: UInt64, resumesLater: Bool = false) {
        let left = state.withLock { state -> Bool in
            guard let admission = state.running.removeValue(forKey: id) else { return false }
            if resumesLater { state.willResume(admission) }
            return true
        }
        if left { admitNext() }
    }

    private func admitNext() {
        let instant = now()
        let next = state.withLock { state -> Waiter? in
            let (conditions, expedited) = (state.conditions, state.expedited)
            if !expedited.isEmpty, let index = state.waiters.firstIndex(where: { $0.pass.map(expedited.contains) == true }) {
                return state.admit(at: index, now: instant)
            }
            guard state.running.isEmpty else { return nil }
            for urgency in [Urgency.awaited, .refreshing, .passive] {
                guard let index = state.waiters.firstIndex(where: {
                    $0.urgency == urgency && Self.mayStart(urgency, waited: instant - $0.since, conditions: conditions)
                }) else { continue }
                return state.admit(at: index, now: instant)
            }
            return nil
        }
        if let next { next.continuation.resume(returning: Ticket(id: next.id, gate: self)) }
    }
}

/// 把整座曲库走一遍、可以停在半路、以后接着往后走的一件活。停着的时候它只是内存里的半份结果:没有读事务、没有锁、
/// 不占线程。同一时刻只由一处往前走(`ResumableLibraryPass` 把它整个交给走的那一处),所以自己不带锁。
public protocol ResumableLibraryWalk: AnyObject, Sendable {
    associatedtype Output: Sendable

    /// 走完了,结果在手。
    var isFinished: Bool { get }
    /// 已经读过多少行。停着的几趟里要舍一趟时,舍走得最少的。
    var rowsRead: Int { get }

    /// 从上次停下的地方往后走。两批之间 `shouldStop` 为 true 就停下、返回 nil,读过的不会再读;走完返回结果,
    /// 再调直接给同一份。抛错之后不要再接着用。
    func advance(in catalog: LibraryCatalog, shouldStop: () -> Bool) throws -> Output?
}

/// 按库内顺序一批批读取歌曲或所需字段,每首交给 `visit`,全走完由 `finish` 收尾。
/// `visit` 与 `finish` 自己带着累加的状态(放在类里就地改,一批批下来不拷贝)。
public final class LibraryCatalogWalk<Output: Sendable>: ResumableLibraryWalk, @unchecked Sendable {
    /// 一个范围走一遍。
    public struct Leg {
        typealias Read = (LibraryCatalog, Int32, Int) throws -> (count: Int, lastRowid: Int32)
        let read: Read

        init(read: @escaping Read) {
            self.read = read
        }

        public init(_ scope: LibrarySongScope, visit: @escaping (_ rowid: Int32, _ song: Song) -> Void) {
            read = { catalog, after, limit in
                let batch = try catalog.songBatch(scope, after: after, limit: limit)
                for (rowid, song) in batch { visit(rowid, song) }
                return (batch.count, batch.last?.rowid ?? after)
            }
        }
    }

    /// 一批多少首,也就是说停之后最多再走多少首。比 `forEachSong` 的一批小一半:那边一批中间也能停,这里只停在两批之间。
    static var batchSize: Int { 1_024 }

    /// 还没走完的;走完一段去掉一段。
    private var legs: [Leg]
    private var lastRowid: Int32 = 0
    private var finish: ((LibraryCatalog) throws -> Output)?
    private var output: Output?
    public private(set) var rowsRead = 0

    public init(_ legs: [Leg], finish: @escaping (LibraryCatalog) throws -> Output) {
        self.legs = legs
        self.finish = finish
    }

    /// 只走一个范围。
    public convenience init(
        _ scope: LibrarySongScope,
        visit: @escaping (_ rowid: Int32, _ song: Song) -> Void,
        finish: @escaping (LibraryCatalog) throws -> Output
    ) {
        self.init([Leg(scope, visit: visit)], finish: finish)
    }

    public var isFinished: Bool { output != nil }

    public func advance(in catalog: LibraryCatalog, shouldStop: () -> Bool) throws -> Output? {
        if let output { return output }
        while let leg = legs.first {
            if shouldStop() { return nil }
            let (count, next) = try autoreleasepool { try leg.read(catalog, lastRowid, Self.batchSize) }
            lastRowid = next
            rowsRead += count
            if count < Self.batchSize {
                legs.removeFirst()
                lastRowid = 0
            }
        }
        guard !shouldStop(), let finish else { return nil }
        let result = try finish(catalog)
        output = result
        // 收尾带着累加的状态,走完就放。
        self.finish = nil
        return result
    }

    /// 同一趟遍历,收尾之后再过一道 `transform`(只过一次,停在半路时不过)。在开始走之前换上;原来的这一份不要再用。
    public func finishing<Value: Sendable>(
        _ transform: @escaping (Output, LibraryCatalog) throws -> Value
    ) -> LibraryCatalogWalk<Value> {
        let original = self.finish
        let legs = self.legs.map { LibraryCatalogWalk<Value>.Leg(read: $0.read) }
        return LibraryCatalogWalk<Value>(legs) { catalog in
            guard let original else { throw CancellationError() }
            return try transform(try original(catalog), catalog)
        }
    }
}

/// 停在半路的整库遍历留着的内存,在这里一起管:退到后台、内存告警时一次还回去,前台也只留最近的几趟。
public final class ParkedLibraryWalks: Sendable {
    /// 停下之后最多留这么久。播放页一直开着、一直没人回来时,不替一份首页内容一直占着内存。
    public static let holdTime: Duration = .seconds(600)
    /// 同时最多留几趟。准入一次只放一趟,停着的一般也只有一趟;连着切页时才会攒下第二趟。
    static let maximumParked = 2

    protocol Holder: AnyObject, Sendable {
        /// 停着的那一趟读过多少行;没有停着的为 nil。
        var parkedRows: Int? { get }
        func releaseMemory()
    }

    private struct Entry: Sendable {
        weak var holder: (any Holder)?
    }

    private struct State: Sendable {
        var entries: [Entry] = []
        var isClosed = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// 关着的时候(App 在后台)停下来的不留。
    var isClosed: Bool { state.withLock { $0.isClosed } }

    func register(_ holder: any Holder) {
        state.withLock { state in
            state.entries.removeAll { $0.holder == nil }
            state.entries.append(Entry(holder: holder))
        }
    }

    /// 退到后台:停着的全还回去,正在走的停下之后也不再留。
    public func close() {
        state.withLock { $0.isClosed = true }
        releaseAll()
    }

    public func open() {
        state.withLock { $0.isClosed = false }
    }

    /// 内存告警:停着的全还回去,正在走的停下之后也不再留。
    public func releaseAll() {
        for holder in holders { holder.releaseMemory() }
    }

    /// 刚留下一趟:超过名额时舍走得最少的,重来的代价最小。
    func enforceLimit() {
        let parked = holders.compactMap { holder in holder.parkedRows.map { (holder: holder, rows: $0) } }
        guard parked.count > Self.maximumParked else { return }
        for entry in parked.sorted(by: { $0.rows > $1.rows }).dropFirst(Self.maximumParked) {
            entry.holder.releaseMemory()
        }
    }

    private var holders: [any Holder] { state.withLock { state in state.entries.compactMap { $0.holder } } }
}

/// 一种整库遍历停在哪儿了。
///
/// 切标签页、打开播放页时后台的整库遍历要立刻让开,以前是取消、回来从第一首重走:八十多万首的一趟要半分多钟的处理器
/// 时间,刚打开 App 时切几次页就付几次。现在取消照旧(让开得一样快,任务结束、准入让出、不占线程与读连接),
/// 只是走到一半的那一趟留在这里,下一次用同样的输入来算时接着往后走。因为停着的不是一个挂起的任务,它挡不住任何别的任务。
///
/// 接着走的条件:`Key`(哪一天、哪些设置)相同,还是同一份目录,并且停下之后曲库里这些遍历读的东西没有变过。
/// 对不上、留过了 `hold`、App 退到后台、内存告警,都不再留,下一次从头走。走的途中曲库变了照旧走完(一直在扫描时每变一次就重来
/// 的话永远走不完),所以结果是照哪一刻的曲库算的由 `Start` 说:开始走时记下,停几次都跟着这一趟。
public final class ResumableLibraryPass<Key: Equatable & Sendable, Start: Sendable, Walk: ResumableLibraryWalk>: Sendable {
    public struct Finished: Sendable {
        public let start: Start
        public let output: Walk.Output
    }

    private struct Progress: Sendable {
        let key: Key
        let start: Start
        let walk: Walk
    }

    private struct Parked: Sendable {
        let id: UInt64
        let progress: Progress
        weak var catalog: LibraryCatalog?
        /// 停下那一刻的曲库;走完了的为 nil。
        let content: LibraryCatalogDiscoveryKey?
        let expiry: Task<Void, Never>
    }

    private struct State: Sendable {
        var parked: Parked?
        var nextID: UInt64 = 0
        /// 每次还内存加一:在那之前开始走的停下之后不留。
        var releases: UInt64 = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let shelf: ParkedLibraryWalks
    private let hold: Duration

    public init(in shelf: ParkedLibraryWalks, hold: Duration = ParkedLibraryWalks.holdTime) {
        self.shelf = shelf
        self.hold = hold
        shelf.register(self)
    }

    /// 留着一趟停在半路的,或者走完了还没用上的。被打断的任务看它决定让出准入时是 `pause()` 还是 `finish()`。
    public var holdsWalk: Bool { state.withLock { $0.parked != nil } }

    /// 接着上次停下的地方走;没有能接着走的就用 `start` 从头开始。在主线程外同步跑。
    ///
    /// 被 `shouldStop` 叫停时返回 nil,走到哪儿留着。走完的结果也先留着 —— 调用方可能正好在这时被切页打断、没来得及用上 ——
    /// 用上之后调 `finishedWalkWasUsed()`。
    public func run(
        _ key: Key,
        in catalog: LibraryCatalog,
        shouldStop: () -> Bool,
        start: () throws -> (start: Start, walk: Walk)
    ) throws -> Finished? {
        let (parked, releases) = state.withLock { state -> (Parked?, UInt64) in
            defer { state.parked = nil }
            return (state.parked, state.releases)
        }
        let progress: Progress
        if let resumed = try Self.resumable(parked, key: key, in: catalog) {
            progress = resumed
        } else {
            let fresh = try start()
            progress = Progress(key: key, start: fresh.start, walk: fresh.walk)
        }
        let output = try progress.walk.advance(in: catalog, shouldStop: shouldStop)
        park(progress, in: catalog, releases: releases)
        return output.map { Finished(start: progress.start, output: $0) }
    }

    /// 走完的那份结果已经用上了,不用再留。停在半路的不动。
    public func finishedWalkWasUsed() {
        drop { $0.progress.walk.isFinished }
    }

    /// 停着的还回去;此刻正在走的停下之后也不留。
    public func releaseMemory() {
        state.withLock { $0.releases &+= 1 }
        drop { _ in true }
    }

    private static func resumable(_ parked: Parked?, key: Key, in catalog: LibraryCatalog) throws -> Progress? {
        guard let parked else { return nil }
        parked.expiry.cancel()
        guard parked.progress.key == key, parked.catalog === catalog else { return nil }
        if parked.progress.walk.isFinished { return parked.progress }
        guard let content = parked.content,
              try catalog.discoveryTableKey(includingIdentity: false).matches(content) else { return nil }
        return parked.progress
    }

    private func park(_ progress: Progress, in catalog: LibraryCatalog, releases: UInt64) {
        guard !shelf.isClosed else { return }
        let content = progress.walk.isFinished ? nil : try? catalog.discoveryTableKey(includingIdentity: false)
        guard progress.walk.isFinished || content != nil else { return }
        let id = state.withLock { state -> UInt64 in
            state.nextID += 1
            return state.nextID
        }
        let expiry = Task.detached(priority: .utility) { [weak self, hold] in
            do { try await Task.sleep(for: hold) } catch { return }
            self?.drop { $0.id == id }
        }
        let parked = Parked(id: id, progress: progress, catalog: catalog, content: content, expiry: expiry)
        let displaced = state.withLock { state -> Parked? in
            guard state.releases == releases else { return parked }
            defer { state.parked = parked }
            return state.parked
        }
        displaced?.expiry.cancel()
        shelf.enforceLimit()
    }

    /// 放掉停着的那一趟。几万张专辑的字典释放要几十毫秒,交给后台,不在叫它放的那个线程上(多半是主线程)。
    private func drop(if matches: @Sendable (Parked) -> Bool) {
        let dropped = state.withLock { state -> Parked? in
            guard let parked = state.parked, matches(parked) else { return nil }
            state.parked = nil
            return parked
        }
        guard let dropped else { return }
        dropped.expiry.cancel()
        Task.detached(priority: .utility) { withExtendedLifetime(dropped) {} }
    }
}

extension ResumableLibraryPass: ParkedLibraryWalks.Holder {
    var parkedRows: Int? { state.withLock { $0.parked?.progress.walk.rowsRead } }
}
