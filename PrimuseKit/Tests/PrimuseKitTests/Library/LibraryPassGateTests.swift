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
