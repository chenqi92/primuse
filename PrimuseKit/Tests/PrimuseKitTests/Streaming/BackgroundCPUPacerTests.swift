import Foundation
import Testing
@testable import PrimuseKit

@Suite("后台长活歇够处理器")
struct BackgroundCPUPacerTests {
    /// 一直占满一个核心的整理：每页做完歇一会儿，任意一分钟都离系统的 48 秒上限远远的。
    @Test("连续占满处理器的活在任意一分钟里都低于系统的后台上限")
    func keepsAnyMinuteBelowTheBackgroundLimit() {
        var uptime: TimeInterval = 1_000
        var cpu: TimeInterval = 20
        var pacer = BackgroundCPUPacer(uptime: uptime, cpu: cpu)
        var work: [(start: TimeInterval, end: TimeInterval)] = []
        for page in 0..<200 {
            let seconds = page.isMultiple(of: 7) ? 4.0 : 0.8
            work.append((uptime, uptime + seconds))
            uptime += seconds
            cpu += seconds
            uptime += pacer.restNeeded(uptime: uptime, cpu: cpu)
            pacer.restart(uptime: uptime, cpu: cpu)
        }
        for minute in stride(from: 1_000, to: uptime - 60, by: 5) {
            var used: TimeInterval = 0
            for page in work {
                let start = max(page.start, minute)
                let end = min(page.end, minute + 60)
                used += max(0, end - start)
            }
            #expect(used < 35)
        }
    }

    @Test("歇多久按用掉的处理器时间算，等盘等网的时间已经算歇过")
    func restsOnlyForWhatWasUsed() {
        let pacer = BackgroundCPUPacer(share: 0.5, uptime: 100, cpu: 10)
        #expect(abs(pacer.restNeeded(uptime: 102, cpu: 12) - 2) < 0.000_1)
        #expect(abs(pacer.restNeeded(uptime: 103, cpu: 12) - 1) < 0.000_1)
        #expect(pacer.restNeeded(uptime: 104, cpu: 12) == 0)
        #expect(pacer.restNeeded(uptime: 110, cpu: 10.5) == 0)
        // 同一段时间里别的线程也在用：合在一起算。
        #expect(abs(pacer.restNeeded(uptime: 101, cpu: 12) - 3) < 0.000_1)
    }

    @Test("重新开始之后，之前用掉的不再算")
    func restartForgetsWhatCameBefore() {
        var pacer = BackgroundCPUPacer(share: 0.5, uptime: 100, cpu: 10)
        pacer.restart(uptime: 130, cpu: 40)
        #expect(pacer.restNeeded(uptime: 131, cpu: 40.2) == 0)
        #expect(pacer.age(uptime: 135) == 5)
        #expect(BackgroundCPUPacer(share: 5, uptime: 0, cpu: 0).share == 1)
        #expect(BackgroundCPUPacer.processCPUSeconds() > 0)
    }
}
