import Foundation
import Testing
@testable import PrimuseKit

/// 后台处理任务的下一次唤醒:有进展的照旧一分钟后再来,白醒的越隔越久。
struct BackgroundWakePacingTests {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000_000)
    private let everything = Set(BackgroundWakePacing.Work.allCases)

    private func seconds(_ date: Date?, since now: Date) -> TimeInterval? { date.map { $0.timeIntervalSince(now) } }

    /// 每次都在系统允许的最早时刻被叫醒,`left` 给出那时还剩多少,返回相邻两次相隔多久。
    private func gaps(wakes: Int, work: BackgroundWakePacing.Work = .tagReading, left: (Int) -> Int?) -> [TimeInterval] {
        var pacing = BackgroundWakePacing()
        var now = start
        var gaps: [TimeInterval] = []
        for wake in 0...wakes {
            guard let next = pacing.earliestWake(for: [.init(work, left: left(wake))], in: everything, now: now) else { break }
            gaps.append(next.timeIntervalSince(now))
            now = next
            pacing.wakeBegan(at: now)
        }
        return gaps
    }

    @Test func workThatNeverMovesIsAskedForLessAndLessOften() {
        #expect(gaps(wakes: 6) { _ in 512 } == [60, 3_600, 10_800, 43_200, 43_200, 43_200, 43_200])
    }

    @Test func workWithNoNumberToShowIsTreatedAsNotMoving() {
        #expect(gaps(wakes: 3, work: .localImport) { _ in nil } == [60, 3_600, 10_800, 43_200])
    }

    @Test func workThatMovesOnComesBackAfterAMinute() {
        #expect(gaps(wakes: 4) { 5_000 - $0 * 40 } == [60, 60, 60, 60, 60])
        #expect(gaps(wakes: 4, work: .scan) { $0 * 300 } == [60, 60, 60, 60, 60])
    }

    /// 进程每次重启把搁下的歌又算回来:剩下的数在两个值之间来回,不是进展。
    @Test func aCountThatGoesBackAndForthIsNotProgress() {
        #expect(gaps(wakes: 6) { $0.isMultiple(of: 2) ? 500 : 300 } == [60, 60, 3_600, 10_800, 43_200, 43_200, 43_200])
    }

    @Test func finishedWorkStartsOverWhenItIsOwedAgain() {
        var pacing = BackgroundWakePacing()
        _ = pacing.earliestWake(for: [.init(.scraping, left: 9)], in: everything, now: start)
        pacing.wakeBegan(at: start)
        #expect(pacing.earliestWake(for: [], in: everything, now: start) == nil)
        let next = pacing.earliestWake(for: [.init(.scraping, left: 9)], in: everything, now: start)
        #expect(seconds(next, since: start) == 60)
    }

    /// 上传自己排自己的,续扫那一边没提到它不等于它做完了。
    @Test func workOutsideTheAskedScopeKeepsItsAccount() {
        var pacing = BackgroundWakePacing()
        _ = pacing.earliestWake(for: [.init(.upload)], in: [.upload], now: start)
        pacing.wakeBegan(at: start)
        _ = pacing.earliestWake(for: [], in: everything.subtracting([.upload]), now: start)
        let next = pacing.earliestWake(for: [.init(.upload)], in: [.upload], now: start)
        #expect(seconds(next, since: start) == 3_600)
    }

    @Test func aHealthyJobIsNotHeldBackByAStuckOne() {
        var pacing = BackgroundWakePacing()
        var now = start
        for wake in 0..<4 {
            _ = pacing.earliestWake(for: [.init(.scraping, left: 7), .init(.scan, left: wake)], in: everything, now: now)
            now.addTimeInterval(3_600)
            pacing.wakeBegan(at: now)
        }
        let both = pacing.earliestWake(for: [.init(.scraping, left: 7), .init(.scan, left: 40)], in: everything, now: now)
        #expect(seconds(both, since: now) == 60)
        let stuck = pacing.earliestWake(for: [.init(.scraping, left: 7)], in: everything, now: now)
        #expect(seconds(stuck, since: now) == 43_200)
    }

    /// 收推送的那几次启动也会重排请求:从上一次醒来算,不会每次都往后推。
    @Test func askingAgainDoesNotPushTheWakeFurtherOut() {
        var pacing = BackgroundWakePacing()
        _ = pacing.earliestWake(for: [.init(.tagReading, left: 5)], in: everything, now: start)
        pacing.wakeBegan(at: start)
        let later = start.addingTimeInterval(3_000)
        let next = pacing.earliestWake(for: [.init(.tagReading, left: 5)], in: everything, now: later)
        #expect(seconds(next, since: later) == 600)
        let overdue = start.addingTimeInterval(9_000)
        #expect(seconds(pacing.earliestWake(for: [.init(.tagReading, left: 5)], in: everything, now: overdue), since: overdue) == 60)
    }

    @Test func openingTheAppStartsEverythingOver() {
        var pacing = BackgroundWakePacing()
        for _ in 0..<5 {
            _ = pacing.earliestWake(for: [.init(.tagReading, left: 5)], in: everything, now: start)
            pacing.wakeBegan(at: start)
        }
        pacing.appWasOpened()
        #expect(pacing == BackgroundWakePacing())
        #expect(seconds(pacing.earliestWake(for: [.init(.tagReading, left: 5)], in: everything, now: start), since: start) == 60)
    }

    @Test func aClockSetBackDoesNotStretchThePause() {
        var pacing = BackgroundWakePacing()
        _ = pacing.earliestWake(for: [.init(.upload)], in: everything, now: start)
        pacing.wakeBegan(at: start.addingTimeInterval(400_000))
        #expect(seconds(pacing.earliestWake(for: [.init(.upload)], in: everything, now: start), since: start) == 3_600)
    }

    @Test func theAccountsSurviveARestart() throws {
        var pacing = BackgroundWakePacing()
        _ = pacing.earliestWake(for: [.init(.scan, left: 10), .init(.upload)], in: everything, now: start)
        pacing.wakeBegan(at: start)
        let restored = try JSONDecoder().decode(BackgroundWakePacing.self, from: JSONEncoder().encode(pacing))
        #expect(restored == pacing)
    }
}
