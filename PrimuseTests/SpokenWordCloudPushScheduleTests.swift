import XCTest
@testable import Primuse

/// 听书进度、书签合成的那份文档什么时候推给 iCloud(`SpokenWordCloudPushSchedule`)。推一次要写好几个设置键,藏着的界面
/// 跟着重画(MSG-207):在后台只在该推的时候推,攒着的一样也不丢。
@MainActor
final class SpokenWordCloudPushScheduleTests: XCTestCase {
    /// 记下推了几次。`isHeld` 时推到一半停在那里。
    @MainActor
    private final class Cloud {
        private(set) var started = 0
        private(set) var finished = 0
        private(set) var interrupted = 0
        var isHeld = false

        func push() async {
            started += 1
            while isHeld, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            if Task.isCancelled { interrupted += 1 } else { finished += 1 }
        }
    }

    private func makeSchedule(
        _ cloud: Cloud, _ background: AppBackgroundState, relaxed: Duration = .milliseconds(20), backgroundLimit: Duration = .seconds(60)
    ) -> SpokenWordCloudPushSchedule {
        SpokenWordCloudPushSchedule(
            delays: .init(prompt: .milliseconds(20), relaxed: relaxed, background: backgroundLimit), background: background
        ) { await cloud.push() }
    }

    private func eventually(_ message: String, line: UInt = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(message, line: line)
    }

    /// 锁着屏听书,进度每隔十几秒记一次:攒着,回到前台推一次。
    func testProgressMadeBehindALockedScreenGoesOutOnceOnTheReturn() async throws {
        let cloud = Cloud(), background = AppBackgroundState(isSet: true)
        let schedule = makeSchedule(cloud, background)
        for _ in 0..<10 {
            schedule.schedule(.relaxed)
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(cloud.started, 0)
        XCTAssertEqual(schedule.pending, .relaxed)

        background.set(false)
        try await eventually("sent on the return") { cloud.finished == 1 }
        XCTAssertNil(schedule.pending)
        schedule.schedule(.relaxed)
        try await eventually("in front it keeps its usual pace") { cloud.finished == 2 }
    }

    /// 一直听着不停、也不打开 App 的,隔一段时间也推一次。
    func testProgressIsNotHeldForever() async throws {
        let cloud = Cloud(), background = AppBackgroundState(isSet: true)
        let schedule = makeSchedule(cloud, background, backgroundLimit: .milliseconds(100))
        schedule.schedule(.relaxed)
        try await eventually("sent at the limit") { cloud.finished == 1 }
        XCTAssertTrue(background.isSet)
    }

    /// 在锁屏、车机上手动做的(标记听完、加书签)不攒。
    func testWhatTheListenerDidOnPurposeIsNotHeld() async throws {
        let cloud = Cloud()
        let schedule = makeSchedule(cloud, AppBackgroundState(isSet: true))
        schedule.schedule(.relaxed)
        schedule.schedule(.prompt)
        schedule.schedule(.relaxed)
        XCTAssertEqual(schedule.pending, .prompt)
        try await eventually("sent") { cloud.finished == 1 }
        XCTAssertNil(schedule.pending, "the progress went with it")
    }

    func testStoppingSendsWhatIsWaitingOnlyInTheBackground() async throws {
        let cloud = Cloud(), background = AppBackgroundState()
        let schedule = makeSchedule(cloud, background, relaxed: .seconds(60))
        schedule.schedule(.relaxed)
        schedule.playbackStopped()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(cloud.started, 0, "in front there is time")

        background.set(true)
        schedule.playbackStopped()
        try await eventually("sent") { cloud.finished == 1 }
        schedule.playbackStopped()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(cloud.started, 1, "nothing is waiting any more")
    }

    /// 暂停时先说停了、再记下最后的位置、再要求马上推:还没开始推之前记下的一起走,只推一次。
    func testAPauseSendsItsLastPositionInOnePush() async throws {
        let cloud = Cloud()
        let schedule = makeSchedule(cloud, AppBackgroundState(isSet: true), relaxed: .seconds(60))
        schedule.schedule(.relaxed)
        schedule.playbackStopped()
        schedule.schedule(.relaxed)
        schedule.pushNow()
        await schedule.finish()
        XCTAssertEqual(cloud.finished, 1)
        XCTAssertNil(schedule.pending)
    }

    /// 正在推的那一次不被打断;途中又记下的,推完再推一次。
    func testProgressMadeDuringAPushFollowsItWithoutInterruptingIt() async throws {
        let cloud = Cloud()
        cloud.isHeld = true
        let schedule = makeSchedule(cloud, AppBackgroundState(isSet: true), relaxed: .seconds(60))
        schedule.schedule(.prompt)
        try await eventually("started") { cloud.started == 1 }
        schedule.schedule(.prompt)
        schedule.playbackStopped()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(cloud.started, 1)
        XCTAssertEqual(schedule.pending, .prompt)

        cloud.isHeld = false
        await schedule.finish()
        XCTAssertEqual(cloud.finished, 2)
        XCTAssertEqual(cloud.interrupted, 0)
        XCTAssertNil(schedule.pending)
    }

    /// 离开 App 时等它推完才算收好尾;没有攒着的马上返回。
    func testLeavingTheAppSendsWhatIsWaiting() async {
        let cloud = Cloud()
        let schedule = makeSchedule(cloud, AppBackgroundState(), relaxed: .seconds(60))
        await schedule.finish()
        XCTAssertEqual(cloud.started, 0)
        schedule.schedule(.relaxed)
        await schedule.finish()
        XCTAssertEqual(cloud.finished, 1)
        XCTAssertNil(schedule.pending)
    }
}
