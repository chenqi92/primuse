import Foundation
import os
import Testing
@testable import PrimuseKit

/// 整库走一遍的后台任务共用的准入:同时至多一趟,没人等着看的热的时候与在后台时不开新的,占位不会一直等下去,取消了的不占位置。
@Suite("Library pass gate")
struct LibraryPassGateTests {
    private final class Clock: Sendable {
        private let seconds = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
        var now: TimeInterval { seconds.withLock { $0 } }
        func advance(_ by: TimeInterval) { seconds.withLock { $0 += by } }
    }

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }

    @Test func whatHoldsAPassBack() {
        typealias Gate = LibraryPassGate
        let calm = Gate.Conditions()
        let hot = Gate.Conditions(isHot: true)
        let lowPower = Gate.Conditions(isLowPower: true)
        let background = Gate.Conditions(isInBackground: true)
        #expect(Gate.mayStart(.passive, waited: 0, conditions: calm))
        #expect(Gate.mayStart(.awaited, waited: 0, conditions: calm))
        #expect(!Gate.mayStart(.passive, waited: 86_400, conditions: hot), "nobody is waiting for it: it waits until the device cools")
        #expect(!Gate.mayStart(.awaited, waited: 1, conditions: hot))
        #expect(Gate.mayStart(.awaited, waited: Gate.awaitedHold, conditions: hot), "a placeholder does not stay forever")
        #expect(!Gate.mayStart(.passive, waited: 1, conditions: lowPower))
        #expect(Gate.mayStart(.passive, waited: Gate.lowPowerHold, conditions: lowPower), "low power mode may be on all day")
        #expect(Gate.mayStart(.awaited, waited: 0, conditions: lowPower))
        #expect(Gate.mayStart(.awaited, waited: 0, conditions: background), "the car screen still waits while the phone is locked")
        #expect(!Gate.mayStart(.passive, waited: 86_400, conditions: background))
        // 界面上有上一份、但旧了:热的时候让一让,不会一直旧下去;低电量模式开着也照常更新。
        #expect(Gate.mayStart(.refreshing, waited: 0, conditions: calm))
        #expect(Gate.mayStart(.refreshing, waited: 0, conditions: lowPower))
        #expect(!Gate.mayStart(.refreshing, waited: Gate.awaitedHold, conditions: hot))
        #expect(Gate.mayStart(.refreshing, waited: Gate.refreshingHold, conditions: hot))
        #expect(!Gate.mayStart(.refreshing, waited: 86_400, conditions: background))
    }

    @Test func onePassAtATimeAndPlaceholdersGoFirst() async throws {
        let gate = LibraryPassGate()
        let first = try #require(gate.beginIfFree())
        #expect(gate.beginIfFree() == nil)
        let order = OSAllocatedUnfairLock<[String]>(initialState: [])
        let running = OSAllocatedUnfairLock(initialState: 0)
        func pass(_ name: String, _ urgency: LibraryPassGate.Urgency) -> Task<Void, Never> {
            Task {
                guard let ticket = await gate.admit(urgency) else { return }
                let together = running.withLock { count -> Int in
                    count += 1
                    return count
                }
                #expect(together == 1)
                order.withLock { $0.append(name) }
                try? await Task.sleep(for: .milliseconds(5))
                running.withLock { $0 -= 1 }
                ticket.finish()
            }
        }
        var passes = [pass("quiet", .passive)]
        try await until { gate.load.waiting == 1 }
        passes.append(pass("shown", .awaited))
        try await until { gate.load.waiting == 2 }
        #expect(gate.beginIfFree() == nil)
        first.finish()
        for pass in passes { await pass.value }
        #expect(order.withLock { $0 } == ["shown", "quiet"])
        #expect(gate.load == .init(running: 0, waiting: 0))
    }

    @Test func heatHoldsPassesUntilTheDeviceCools() async throws {
        let clock = Clock()
        let gate = LibraryPassGate(conditions: .init(isHot: true), now: { clock.now })
        #expect(gate.beginIfFree() == nil)
        let quiet = Task { await gate.admit(.passive) }
        try await until { gate.load.waiting == 1 }
        clock.advance(LibraryPassGate.awaitedHold * 5)
        gate.update { $0.isInBackground = false }
        #expect(gate.load == .init(running: 0, waiting: 1))
        gate.update { $0.isHot = false }
        let ticket = try #require(await quiet.value)
        #expect(ticket.mayContinue)
        gate.update { $0.isInBackground = true }
        #expect(!ticket.mayContinue, "a pass already walking stops at its next checkpoint")
        ticket.finish()
        #expect(gate.beginIfFree() == nil)
        gate.update { $0.isInBackground = false }
        #expect(gate.beginIfFree() != nil)
    }

    @Test func aPlaceholderIsServedAfterItsHold() async throws {
        let clock = Clock()
        let gate = LibraryPassGate(conditions: .init(isHot: true), now: { clock.now })
        let quiet = Task { await gate.admit(.passive) }
        let shown = Task { await gate.admit(.awaited) }
        try await until { gate.load.waiting == 2 }
        clock.advance(LibraryPassGate.awaitedHold)
        gate.update { _ in }
        let ticket = try #require(await shown.value)
        #expect(gate.load == .init(running: 1, waiting: 1), "the one nobody waits for stays")
        ticket.finish()
        #expect(gate.load == .init(running: 0, waiting: 1))
        quiet.cancel()
        #expect(await quiet.value == nil)
    }

    /// 设备睡着时计时器照走、算等了多久的钟停着:第一次醒来看的时候往往还没等满,之后没有别的动静也要接着看。
    @Test func theHoldIsLookedAtAgainUntilItIsOver() async throws {
        let clock = Clock()
        let gate = LibraryPassGate(conditions: .init(isHot: true), recheckInterval: 0.02, now: { clock.now })
        let shown = Task { await gate.admit(.awaited) }
        try await until { gate.load.waiting == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(gate.load == .init(running: 0, waiting: 1))
        clock.advance(LibraryPassGate.awaitedHold)
        try await until { gate.load.running == 1 }
        shown.cancel()
        await shown.value?.finish()
        #expect(gate.load == .init(running: 0, waiting: 0))
    }

    /// 首页每放完一首歌、每切一次页就取消重来:等了多久接着上一次的算,不然热着的机器上永远轮不到;轮到过之后从头算。
    @Test func startingOverKeepsTheTimeAlreadyWaited() async throws {
        let clock = Clock()
        let gate = LibraryPassGate(conditions: .init(isHot: true), now: { clock.now })
        for _ in 0..<4 {
            let restarted = Task { await gate.admit(.refreshing, as: "harbor") }
            try await until { gate.load.waiting == 1 }
            clock.advance(LibraryPassGate.refreshingHold / 4)
            restarted.cancel()
            #expect(await restarted.value == nil)
        }
        let other = Task { await gate.admit(.refreshing, as: "meadow") }
        try await until { gate.load.waiting == 1 }
        let shown = Task { await gate.admit(.refreshing, as: "harbor") }
        try await until { gate.load.running == 1 }
        #expect(gate.load.waiting == 1, "another kind waits its own time")
        shown.cancel()
        await shown.value?.finish()
        let again = Task { await gate.admit(.refreshing, as: "harbor") }
        try await until { gate.load.waiting == 2 }
        gate.update { _ in }
        #expect(gate.load == .init(running: 0, waiting: 2))
        // 不排队就开了的那种也算轮到过。
        clock.advance(LibraryPassGate.refreshingHold / 2)
        gate.begin(as: "harbor").finish()
        again.cancel()
        #expect(await again.value == nil)
        clock.advance(LibraryPassGate.refreshingHold / 4)
        let afresh = Task { await gate.admit(.refreshing, as: "harbor") }
        try await until { gate.load.waiting == 2 }
        clock.advance(LibraryPassGate.refreshingHold / 4)
        gate.update { _ in }
        #expect(gate.load == .init(running: 1, waiting: 1), "only the one that kept waiting")
        await other.value?.finish()
        #expect(gate.load == .init(running: 0, waiting: 1))
        afresh.cancel()
        #expect(await afresh.value == nil)
    }

    /// 切一次页让出位置、留着走到哪儿的那一趟:等过的照旧算数,回来不用从头再等;别的照样轮得到。走完了的从头算。
    @Test func aPausedPassKeepsTheTimeItWaited() async throws {
        let clock = Clock()
        let gate = LibraryPassGate(conditions: .init(isHot: true), now: { clock.now })
        let first = Task { await gate.admit(.refreshing, as: "harbor") }
        try await until { gate.load.waiting == 1 }
        clock.advance(LibraryPassGate.refreshingHold)
        gate.update { _ in }
        let walking = try #require(await first.value)
        walking.pause()
        #expect(gate.load == .init(running: 0, waiting: 0))
        walking.finish()

        let user = gate.begin(as: "search")
        #expect(gate.load.running == 1, "what the user asked for does not wait for a paused pass")
        user.finish()
        let other = Task { await gate.admit(.refreshing, as: "meadow") }
        try await until { gate.load.waiting == 1 }

        let resumed = try #require(await gate.admit(.refreshing, as: "harbor"))
        #expect(gate.load == .init(running: 1, waiting: 1))
        resumed.finish()
        let afresh = Task { await gate.admit(.refreshing, as: "harbor") }
        try await until { gate.load.waiting == 2 }
        gate.update { _ in }
        #expect(gate.load == .init(running: 0, waiting: 2), "a finished one waits its own time")
        for waiting in [other, afresh] {
            waiting.cancel()
            #expect(await waiting.value == nil)
        }
    }

    /// 已经又来排着的时候上一次才让出(停下要等手上那一批读完):等过的、用户点了要的,也算给排着的这一次。
    @Test(arguments: [false, true])
    func aPassPausedAfterItAskedAgainStillCounts(isExpedited: Bool) async throws {
        let clock = Clock()
        let gate = LibraryPassGate(conditions: .init(isHot: true), now: { clock.now })
        let first = Task { await gate.admit(.refreshing, as: "harbor") }
        try await until { gate.load.waiting == 1 }
        if isExpedited {
            gate.expedite("harbor")
        } else {
            clock.advance(LibraryPassGate.refreshingHold)
            gate.update { _ in }
        }
        let walking = try #require(await first.value)
        let again = Task { await gate.admit(.refreshing, as: "harbor") }
        try await until { gate.load == .init(running: 1, waiting: 1) }
        walking.pause()
        try await until { gate.load == .init(running: 1, waiting: 0) }
        await again.value?.finish()
        #expect(gate.load == .init(running: 0, waiting: 0))
    }

    /// 只有真的排着队的时间算等:凉的时候没等就开了的,走了一阵、停了一阵之后机器热了,回来照样从头等它凉下来。
    @Test func timeSpentWalkingOrStoppedIsNotWaiting() async throws {
        let clock = Clock()
        let gate = LibraryPassGate(now: { clock.now })
        let walking = try #require(await gate.admit(.refreshing, as: "harbor"))
        clock.advance(LibraryPassGate.refreshingHold)
        walking.pause()
        clock.advance(LibraryPassGate.refreshingHold)
        gate.update { $0.isHot = true }
        let resumed = Task { await gate.admit(.refreshing, as: "harbor") }
        try await until { gate.load.waiting == 1 }
        gate.update { _ in }
        #expect(gate.load == .init(running: 0, waiting: 1), "a stopped pass does not start on a hot device at once")
        clock.advance(LibraryPassGate.refreshingHold)
        gate.update { _ in }
        await resumed.value?.finish()
        #expect(gate.load == .init(running: 0, waiting: 0))
    }

    /// 用户点了「重新整理」:排着的那一趟马上开,点在排队之前的也一样;只管这一趟。
    @Test func whatTheUserAskedForDoesNotQueue() async throws {
        let gate = LibraryPassGate(conditions: .init(isHot: true))
        let running = gate.begin()
        for clickedFirst in [false, true] {
            if clickedFirst { gate.expedite("harbor") }
            let asked = Task { await gate.admit(.refreshing, as: "harbor") }
            if !clickedFirst {
                try await until { gate.load.waiting == 1 }
                gate.expedite("harbor")
            }
            try await until { gate.load == .init(running: 2, waiting: 0) }
            asked.cancel()
            await asked.value?.finish()
        }
        let later = Task { await gate.admit(.refreshing, as: "harbor") }
        try await until { gate.load.waiting == 1 }
        running.finish()
        #expect(gate.load == .init(running: 0, waiting: 1))
        later.cancel()
        #expect(await later.value == nil)
    }

    /// 不急又停得下来的那一趟走着时问该不该让位:更急的在等、别的也在跑、热了、退到后台都让;有人催过的不让。
    @Test func aPassNobodyWaitsForStepsAside() async throws {
        let gate = LibraryPassGate()
        let walking = try #require(await gate.admit(.passive, as: "filter"))
        #expect(!walking.shouldYield)
        let quiet = Task { await gate.admit(.passive, as: "meadow") }
        try await until { gate.load.waiting == 1 }
        #expect(!walking.shouldYield, "another one nobody waits for takes its turn afterwards")
        let shown = Task { await gate.admit(.awaited, as: "harbor") }
        try await until { gate.load.waiting == 2 }
        #expect(walking.shouldYield)
        walking.pause()
        let first = try #require(await shown.value)
        #expect(gate.load == .init(running: 1, waiting: 1))
        first.finish()
        await quiet.value?.finish()

        let resumed = try #require(await gate.admit(.passive, as: "filter"))
        #expect(!resumed.shouldYield)
        let user = gate.begin(as: "search")
        #expect(resumed.shouldYield)
        user.finish()
        #expect(!resumed.shouldYield)
        gate.update { $0.isHot = true }
        #expect(resumed.shouldYield)
        gate.expedite("filter")
        #expect(!resumed.shouldYield, "somebody is waiting for it now")
        resumed.finish()
        #expect(!resumed.shouldYield)
        #expect(gate.load == .init(running: 0, waiting: 0))
    }

    @Test func cancelledAndDroppedTicketsFreeTheGate() async throws {
        let gate = LibraryPassGate()
        var held: LibraryPassGate.Ticket? = gate.begin()
        let waiting = Task { await gate.admit(.passive) }
        try await until { gate.load.waiting == 1 }
        waiting.cancel()
        #expect(await waiting.value == nil)
        #expect(gate.load == .init(running: 1, waiting: 0))
        let late = Task { () -> LibraryPassGate.Ticket? in
            withUnsafeCurrentTask { $0?.cancel() }
            return await gate.admit(.awaited)
        }
        #expect(await late.value == nil)
        #expect(held != nil)
        held = nil
        #expect(gate.load == .init(running: 0, waiting: 0), "a dropped ticket counts as finished")
        // 用户等着的不排队,它在跑时后台的不开。
        let user = gate.begin()
        #expect(gate.beginIfFree() == nil)
        user.finish()
        #expect(gate.beginIfFree() != nil)
    }
}
