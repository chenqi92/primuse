import Foundation
import PrimuseKit

/// 后台处理任务的下一次请求排在什么时候,全 App 只问这一处:规则在 `BackgroundWakePacing`,这里记着盘、答「剩多少」。
///
/// 每次被系统叫醒先记一笔(`wakeBegan`):做到一半被系统结束的那次没有机会再记,而最该往后推的正是它。
@MainActor
final class BackgroundWakeLedger {
    /// 每样活儿剩多少,看得出有没有进展就行;答不出来为 nil。
    typealias Remaining = @MainActor (BackgroundWakePacing.Work) -> Int?

    static let shared = BackgroundWakeLedger(remaining: { work in
        switch work {
        case .tagReading:
            let left = AppServices.shared.metadataBackfill.remainingCount
            return left > 0 ? left : nil
        case .scraping:
            return AppServices.shared.scraperService.scrapeCheckpoint?.nextSongIndex
        case .scan, .localImport, .periodicSync, .upload:
            return nil
        }
    })

    private static let key = "primuse.backgroundWakes.v1"

    private let defaults: UserDefaults
    private let background: AppBackgroundState
    private let remaining: Remaining
    private(set) var pacing: BackgroundWakePacing

    init(
        defaults: UserDefaults = .standard, background: AppBackgroundState = AppBackgroundFlag.flag,
        remaining: @escaping Remaining = { _ in nil }
    ) {
        self.defaults = defaults
        self.background = background
        self.remaining = remaining
        pacing = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(BackgroundWakePacing.self, from: $0) } ?? .init()
    }

    /// 系统为后台处理任务把 App 叫醒了。
    func wakeBegan(now: Date = Date()) {
        change { $0.wakeBegan(at: now) }
    }

    /// 续扫、读标签、刮削、本机导入与定时刷新合用的那一次唤醒。`dates`:定时刷新与失败后续扫的时刻,到了的算欠着,没到的原样排。
    /// 什么都不欠、也没有以后的时刻时为 nil。
    func earliestResume(
        scannedRows: Int?, tagReading: Bool, scraping: Bool, localImport: Bool, dates: [Date], now: Date = Date()
    ) -> Date? {
        var owed: [BackgroundWakePacing.Owed] = []
        if let scannedRows { owed.append(.init(.scan, left: scannedRows)) }
        if tagReading { owed.append(.init(.tagReading, left: remaining(.tagReading))) }
        if scraping { owed.append(.init(.scraping, left: remaining(.scraping))) }
        if localImport { owed.append(.init(.localImport)) }
        let moment = now.timeIntervalSinceReferenceDate
        let later = dates.filter { $0.timeIntervalSinceReferenceDate > moment }
        if let overdue = dates.map(\.timeIntervalSinceReferenceDate).filter({ $0 <= moment }).min() {
            // 刷新成功之后到期的时刻会往后走;一直停在原处就是每次都没做成。
            owed.append(.init(.periodicSync, left: Int(overdue)))
        }
        let next = earliestWake(for: owed, in: Set(BackgroundWakePacing.Work.allCases).subtracting([.upload]), now: now)
        let soonest = now.addingTimeInterval(BackgroundWakePacing.shortestPause)
        return (later.map { max($0, soonest) } + [next].compactMap { $0 }).min()
    }

    /// 只为自动整库上传排的那一次。
    func earliestUpload(isOwed: Bool, now: Date = Date()) -> Date? {
        earliestWake(for: isOwed ? [.init(.upload)] : [], in: [.upload], now: now)
    }

    private func earliestWake(for owed: [BackgroundWakePacing.Owed], in scope: Set<BackgroundWakePacing.Work>, now: Date) -> Date? {
        var next: Date?
        change {
            // 在前台排的:有人在用 App,白醒过几次不再算数。
            if !background.isSet { $0.appWasOpened() }
            next = $0.earliestWake(for: owed, in: scope, now: now)
        }
        return next
    }

    /// 变了才写。
    private func change(_ body: (inout BackgroundWakePacing) -> Void) {
        let before = pacing
        body(&pacing)
        guard pacing != before, let data = try? JSONEncoder().encode(pacing) else { return }
        defaults.set(data, forKey: Self.key)
    }
}

extension ScanService {
    /// 续扫到第几首了:下一次醒来还是同一个数,就是这一次没有进展。
    var resumableScannedRows: Int {
        scanStates.values.reduce(0) { total, state in
            guard state.isScanning || state.canResume else { return total }
            return total + state.scannedCount + (state.pagedComparisonCount ?? 0)
        }
    }
}
