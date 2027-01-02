import Foundation
import Testing
@testable import PrimuseKit

@MainActor
@Suite("Background time while waiting to resume after an interruption")
struct PlaybackResumeBackgroundHoldTests {
    @MainActor
    private final class System {
        var begun = 0
        var ended: [Int] = []
        var expire: (@MainActor () -> Void)?
        var grants = true
        var isWaiting = true

        func makeHold(limit: Duration = .seconds(30)) -> PlaybackResumeBackgroundHold<Int> {
            PlaybackResumeBackgroundHold(limit: limit, interval: .milliseconds(5)) { expired in
                guard self.grants else { return nil }
                self.begun += 1
                self.expire = expired
                return self.begun
            } end: { self.ended.append($0) }
        }

        func settle(_ hold: PlaybackResumeBackgroundHold<Int>) async {
            for _ in 0..<400 where hold.isHolding { try? await Task.sleep(for: .milliseconds(5)) }
        }
    }

    @Test func holdsUntilPlaybackNoLongerWaits() async {
        let system = System()
        let hold = system.makeHold()
        hold.hold { system.isWaiting }
        #expect(hold.isHolding)
        try? await Task.sleep(for: .milliseconds(40))
        #expect(hold.isHolding, "the call has not ended yet")
        #expect(system.ended.isEmpty)
        system.isWaiting = false
        await system.settle(hold)
        #expect(system.ended == [1])
    }

    /// 通话结束、蓝牙切换各自都会来要一次，只占一段，也只还一次。
    @Test func overlappingRequestsShareOneHold() async {
        let system = System()
        let hold = system.makeHold()
        hold.hold { system.isWaiting }
        hold.hold { system.isWaiting }
        #expect(system.begun == 1)
        system.isWaiting = false
        await system.settle(hold)
        #expect(system.ended == [1])
        system.isWaiting = true
        hold.hold { system.isWaiting }
        #expect(system.begun == 2, "the next call gets its own time")
        hold.release()
        #expect(system.ended == [1, 2])
    }

    @Test func givesTheTimeBackAtTheLimitAndWhenTheSystemAsks() async {
        let system = System()
        let short = system.makeHold(limit: .milliseconds(20))
        short.hold { true }
        await system.settle(short)
        #expect(system.ended == [1])

        let expiring = system.makeHold()
        expiring.hold { true }
        system.expire?()
        #expect(!expiring.isHolding)
        expiring.release()
        #expect(system.ended == [1, 2], "returned exactly once")
    }

    /// 后台时间已经用完：系统先通知到期、后给凭据，凭据也要还回去。
    @Test func expiryBeforeTheGrantStillReturnsIt() {
        var ended: [Int] = []
        let hold = PlaybackResumeBackgroundHold<Int>(limit: .seconds(30), interval: .milliseconds(5)) { expired in
            expired()
            return 7
        } end: { ended.append($0) }
        hold.hold { true }
        #expect(!hold.isHolding)
        #expect(ended == [7])
    }

    @Test func nothingIsTakenWhenThereIsNothingToWaitForOrTheSystemRefuses() {
        let system = System()
        let hold = system.makeHold()
        hold.hold { false }
        #expect(system.begun == 0)
        system.grants = false
        hold.hold { true }
        #expect(!hold.isHolding)
        hold.release()
        #expect(system.ended.isEmpty)
    }
}
