import Foundation

/// 向系统要下一次后台唤醒时,最早排在什么时候。
///
/// 有活儿欠着就排在一分钟之后,这本身没错;错在有的活儿在后台永远做不完:标签读取被用户关掉了、只许用 Wi-Fi 而人一直在外面、
/// 批量刮削的来源全关了、服务器一直拒收上传,或者每次醒来还没做完就被系统结束。这些都一直算「欠着」,于是一台没人碰的手机
/// 每半小时醒一次、一次用掉几十秒处理器时间(12-23)。
///
/// 所以每一样活儿各记一本账:醒过几次、剩下的数有没有动。动过就照旧一分钟后再来;白醒一次就多等一段,越等越久。
/// 用户打开过 App 之后全部从头算。
public struct BackgroundWakePacing: Codable, Equatable, Sendable {
    public enum Work: String, CaseIterable, Sendable {
        case scan, tagReading, scraping, localImport, periodicSync, upload
    }

    /// 此刻欠着的一样活儿。`left` 是能看出有没有进展的一个数(还剩几首、已经读到第几首、到期的时刻),答不出来时为 nil。
    public struct Owed: Equatable, Sendable {
        public let work: Work
        public let left: Int?

        public init(_ work: Work, left: Int? = nil) {
            self.work = work
            self.left = left
        }
    }

    private struct Account: Codable, Equatable {
        /// 上一次有进展之后白醒了几次。
        var idleWakes = 0
        var lastWakeAt: Date?
        /// 从用户上次打开 App 起见过的最小与最大:出了这个范围才算有进展。来回在同样几个数之间变的
        /// (每次醒来先搁下连不上的那些,进程重启后又算回来)不算。
        var lowest: Int?
        var highest: Int?
    }

    private var accounts: [String: Account] = [:]

    public init() {}

    /// 白醒 0、1、2、3 次及以上之后,从上一次醒来算起至少隔多久。
    public static let pauses: [TimeInterval] = [60, 3_600, 3 * 3_600, 12 * 3_600]
    /// 有进展的、新来的活儿也不早于这么久之后。
    public static var shortestPause: TimeInterval { pauses[0] }

    /// 系统为这些活儿把 App 叫醒了。醒来就先记上:做到一半被系统结束的进程没有机会再记。
    public mutating func wakeBegan(at now: Date) {
        for work in accounts.keys {
            accounts[work]?.idleWakes += 1
            accounts[work]?.lastWakeAt = now
        }
    }

    /// 用户在用 App:所有的账从头算。
    public mutating func appWasOpened() { accounts = [:] }

    /// `owed` 里最早能再来一次的时刻;什么都不欠时为 nil。`scope` 里没欠着的就是做完了,销账。
    public mutating func earliestWake(for owed: [Owed], in scope: Set<Work>, now: Date) -> Date? {
        for work in scope where !owed.contains(where: { $0.work == work }) { accounts[work.rawValue] = nil }
        return owed.map { item in
            var account = accounts[item.work.rawValue] ?? Account()
            if let left = item.left {
                if let lowest = account.lowest, let highest = account.highest, left < lowest || left > highest {
                    account.idleWakes = 0
                }
                account.lowest = min(account.lowest ?? left, left)
                account.highest = max(account.highest ?? left, left)
            }
            accounts[item.work.rawValue] = account
            let soonest = now.addingTimeInterval(Self.shortestPause)
            guard account.idleWakes > 0, let lastWakeAt = account.lastWakeAt else { return soonest }
            let pause = Self.pauses[min(account.idleWakes, Self.pauses.count - 1)]
            // 时钟往回拨过时不让「上一次」落在将来。
            return max(soonest, min(lastWakeAt, now).addingTimeInterval(pause))
        }.min()
    }
}
