import Foundation
import Testing
@testable import PrimuseKit

@Suite("One patient request for an answer that takes long")
struct SlowAnswerRequestsTests {
    private typealias Requests = SlowAnswerRequests<String, [String]>

    private func requests(on clock: ControlledClock, policy: SlowAnswerPolicy = .similarSongs) -> Requests {
        Requests(policy: policy, now: { clock.now }, sleep: clock.timing.sleep)
    }

    /// Lets finished work reach the board without moving the clock.
    private func settle(_ condition: @Sendable () async -> Bool) async throws {
        for _ in 0..<2_000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw URLError(.timedOut)
    }

    @Test("A cold server that needs 8 or 25 seconds is answered on the first try", arguments: [8.0, 25.0])
    func waitsForAColdServer(delay: TimeInterval) async throws {
        let clock = ControlledClock()
        let server = SlowServer(clock: clock, replies: [.songs(["a", "b"], after: delay)])
        let ticket = requests(on: clock).ask("seed") { try await server.reply() }
        let answer = Task { try await ticket.answer() }
        try await clock.waitForSleep(at: delay)
        clock.advance(to: delay)
        #expect(try await answer.value == ["a", "b"])
        #expect(await server.received == 1)
    }

    @Test("Waiting a few seconds first does not end the request")
    func keepsAskingAfterTheFirstPatienceIsOver() async throws {
        let clock = ControlledClock()
        let server = SlowServer(clock: clock, replies: [.songs(["late"], after: 25)])
        let board = requests(on: clock)
        let ticket = board.ask("seed") { try await server.reply() }
        let early = Task { try await ticket.answer(within: 4) }
        try await clock.waitForSleep(at: 4)
        try await clock.waitForSleep(at: 25)
        clock.advance(to: 4)
        #expect(try await early.value == nil)
        #expect(board.pendingCount == 1)

        let late = Task { try await ticket.answer() }
        clock.advance(to: 25)
        #expect(try await late.value == ["late"])
        #expect(await server.received == 1)
        #expect(await server.cancelled == 0)
    }

    @Test("A first try cut off is asked once more, after the first one has ended")
    func asksOnceMoreAfterATimeout() async throws {
        let clock = ControlledClock()
        let server = SlowServer(clock: clock, replies: [.never, .songs(["cached"], after: 2)])
        let ticket = requests(on: clock).ask("seed") { try await server.reply() }
        let answer = Task { try await ticket.answer() }
        try await settle { await server.received == 1 }
        try await clock.waitForSleep(at: 50)
        clock.advance(to: 50)
        try await clock.waitForSleep(at: 52)
        try await settle { await server.cancelled == 1 }
        clock.advance(to: 52)
        #expect(try await answer.value == ["cached"])
        #expect(await server.received == 2)
    }

    @Test("A dropped connection counts as a cut, and two cuts in a row end the wait")
    func givesUpAfterTheSecondCut() async throws {
        let clock = ControlledClock()
        let server = SlowServer(clock: clock, replies: [.failure(URLError(.networkConnectionLost), after: 1), .never])
        let board = requests(on: clock)
        let ticket = board.ask("seed") { try await server.reply() }
        let answer = Task { try await ticket.answer() }
        try await clock.waitForSleep(at: 1)
        clock.advance(to: 1)
        try await clock.waitForSleep(at: 51)
        try await settle { await server.received == 2 }
        clock.advance(to: 51)
        do {
            _ = try await answer.value
            Issue.record("Expected no answer")
        } catch let error as URLError {
            #expect(error.code == .timedOut)
        }
        #expect(await server.received == 2)
        #expect(board.pendingCount == 0)
    }

    @Test("The caller says which other cuts deserve the second try")
    func callerNamesItsOwnCuts() async throws {
        struct ConnectionClosed: Error {}
        let clock = ControlledClock()
        let cut = SlowServer.Reply.failure(ConnectionClosed(), after: 0)
        let server = SlowServer(clock: clock, replies: [cut, .songs(["second"], after: 0), cut, cut, .songs(["third"], after: 0)])
        let board = Requests(
            policy: .similarSongs, deservesAnotherTry: { $0 is ConnectionClosed },
            now: { clock.now }, sleep: clock.timing.sleep
        )
        let ticket = board.ask("seed") { try await server.reply() }
        #expect(try await ticket.answer() == ["second"])
        #expect(await server.received == 2)

        let again = board.ask("seed") { try await server.reply() }
        await #expect(throws: ConnectionClosed.self) { _ = try await again.answer() }
        #expect(await server.received == 4)

        // Nobody said so: it ends at once.
        let plain = SlowServer(clock: clock, replies: [cut, .songs(["never asked"], after: 0)])
        let other = requests(on: clock).ask("seed") { try await plain.reply() }
        await #expect(throws: ConnectionClosed.self) { _ = try await other.answer() }
        #expect(await plain.received == 1)
    }

    @Test("What the server did answer is not asked again", arguments: [404, 504])
    func doesNotRepeatARealAnswer(status: Int) async throws {
        let clock = ControlledClock()
        let failure = HTTPResponseFailure(statusCode: status)
        let server = SlowServer(clock: clock, replies: [.failure(failure, after: 0), .songs(["never asked"], after: 0)])
        let ticket = requests(on: clock).ask("seed") { try await server.reply() }
        await #expect(throws: HTTPResponseFailure.self) { _ = try await ticket.answer() }
        #expect(await server.received == 1)
    }

    @Test("Silence, an unreachable server, a proxy giving up and a cancelled wait are no answer; a refusal is one")
    func tellsSilenceFromAnAnswer() {
        #expect(SlowAnswerPolicy.gotNoAnswer(URLError(.timedOut)))
        #expect(SlowAnswerPolicy.gotNoAnswer(URLError(.networkConnectionLost)))
        #expect(SlowAnswerPolicy.gotNoAnswer(HTTPResponseFailure(statusCode: 504)))
        #expect(SlowAnswerPolicy.gotNoAnswer(CancellationError()))
        #expect(SlowAnswerPolicy.gotNoAnswer(URLError(.cannotConnectToHost)))
        #expect(!SlowAnswerPolicy.gotNoAnswer(HTTPResponseFailure(statusCode: 404)))
        #expect(!SlowAnswerPolicy.gotNoAnswer(URLError(.cannotParseResponse)))
        // Whatever is not known to be a reply is not one.
        struct SomethingElse: Error {}
        let silent: [any Error] = [
            SomethingElse(), URLError(.secureConnectionFailed), URLError(.notConnectedToInternet),
            NSError(domain: NSPOSIXErrorDomain, code: 54), NSError(domain: "Network.NWError", code: 1)
        ]
        for error in silent { #expect(SlowAnswerPolicy.gotNoAnswer(error), "\(error)") }
        for status in [408, 502, 503, 520, 522, 524] {
            #expect(SlowAnswerPolicy.gotNoAnswer(HTTPResponseFailure(statusCode: status)), "\(status)")
        }
        for status in [400, 401, 403, 500, 501] {
            #expect(!SlowAnswerPolicy.gotNoAnswer(HTTPResponseFailure(statusCode: status)), "\(status)")
        }
        let notJSON = Data("<html>".utf8)
        #expect(throws: (any Error).self) { _ = try JSONDecoder().decode([String].self, from: notJSON) }
        do { _ = try JSONDecoder().decode([String].self, from: notJSON) } catch {
            #expect(!SlowAnswerPolicy.gotNoAnswer(error))
        }
        do { _ = try JSONSerialization.jsonObject(with: notJSON) } catch {
            #expect(!SlowAnswerPolicy.gotNoAnswer(error))
        }
        #expect(SlowAnswerPolicy.deservesAnotherTry(URLError(.timedOut)))
        #expect(!SlowAnswerPolicy.deservesAnotherTry(URLError(.cannotConnectToHost)))
        #expect(!SlowAnswerPolicy.deservesAnotherTry(HTTPResponseFailure(statusCode: 504)))
        #expect(!SlowAnswerPolicy.deservesAnotherTry(CancellationError()))
    }

    @Test("Everyone asking the same thing shares one request")
    func sharesOneRequest() async throws {
        let clock = ControlledClock()
        let server = SlowServer(clock: clock, replies: [.songs(["shared"], after: 25)])
        let board = requests(on: clock)
        let phone = board.ask("seed") { try await server.reply() }
        let car = board.ask("seed") { try await server.reply() }
        try await clock.waitForSleep(at: 25)
        // Leaving twice counts once: the other one still gets the answer.
        phone.cancel()
        phone.cancel()
        #expect(board.pendingCount == 1)
        let answer = Task { try await car.answer() }
        clock.advance(to: 25)
        #expect(try await answer.value == ["shared"])
        #expect(await server.received == 1)
    }

    @Test("The request ends when the last one leaves, or just lets go of the ticket")
    func endsWhenNobodyWaits() async throws {
        let clock = ControlledClock()
        let server = SlowServer(clock: clock, replies: [.never, .never])
        let board = requests(on: clock)
        let ticket = board.ask("seed") { try await server.reply() }
        try await settle { await server.received == 1 }
        ticket.cancel()
        try await settle { await server.cancelled == 1 }
        #expect(board.pendingCount == 0)

        var forgotten: Requests.Ticket? = board.ask("seed") { try await server.reply() }
        try await settle { await server.received == 2 }
        #expect(forgotten != nil)
        forgotten = nil
        try await settle { await server.cancelled == 2 }
        #expect(board.pendingCount == 0)
    }

    @Test("A cancelled listener stops waiting at once")
    func cancelledListenerReturnsAtOnce() async throws {
        let clock = ControlledClock()
        let server = SlowServer(clock: clock, replies: [.never])
        let ticket = requests(on: clock).ask("seed") { try await server.reply() }
        let listener = Task { try await ticket.answer() }
        try await settle { await server.received == 1 }
        listener.cancel()
        await #expect(throws: CancellationError.self) { _ = try await listener.value }
        ticket.cancel()
        try await settle { await server.cancelled == 1 }
    }

    @Test("An answer nobody could wait for is handed to the next one asking, once")
    func keepsAnUnclaimedAnswer() async throws {
        let clock = ControlledClock()
        let server = SlowServer(clock: clock, replies: [.songs(["kept"], after: 25), .songs(["fresh"], after: 1)])
        let board = requests(on: clock)
        let voice = board.ask("seed") { try await server.reply() }
        try await clock.waitForSleep(at: 25)
        voice.leaveRunning()
        #expect(board.pendingCount == 1)
        clock.advance(to: 25)
        try await settle { board.pendingCount == 0 }

        let again = board.ask("seed") { try await server.reply() }
        #expect(try await again.answer() == ["kept"])
        #expect(await server.received == 1)

        let third = board.ask("seed") { try await server.reply() }
        let fresh = Task { try await third.answer() }
        try await clock.waitForSleep(at: 26)
        clock.advance(to: 26)
        #expect(try await fresh.value == ["fresh"])
        #expect(await server.received == 2)
    }

    @Test("An unclaimed answer does not outlive its time")
    func unclaimedAnswersExpire() async throws {
        let clock = ControlledClock()
        let server = SlowServer(clock: clock, replies: [.songs(["old"], after: 1), .songs(["new"], after: 1)])
        let board = requests(on: clock, policy: SlowAnswerPolicy(answerLimit: 50, keepsUnclaimedAnswer: 600))
        let voice = board.ask("seed") { try await server.reply() }
        try await clock.waitForSleep(at: 1)
        voice.leaveRunning()
        clock.advance(to: 1)
        try await settle { board.pendingCount == 0 }

        clock.advance(to: 700)
        let later = board.ask("seed") { try await server.reply() }
        let answer = Task { try await later.answer() }
        try await clock.waitForSleep(at: 701)
        clock.advance(to: 701)
        #expect(try await answer.value == ["new"])
    }
}

/// Answers each request with the next reply on the list, on the test's clock.
private actor SlowServer {
    enum Reply: Sendable {
        case songs([String], after: TimeInterval)
        case failure(any Error, after: TimeInterval)
        case never
    }

    private let clock: ControlledClock
    private var replies: [Reply]
    private(set) var received = 0
    private(set) var cancelled = 0

    init(clock: ControlledClock, replies: [Reply]) {
        self.clock = clock
        self.replies = replies
    }

    func reply() async throws -> [String] {
        received += 1
        let next: Reply = replies.isEmpty ? .never : replies.removeFirst()
        do {
            switch next {
            case .songs(let songs, after: let delay):
                if delay > 0 { try await clock.timing.sleep(delay) }
                return songs
            case .failure(let error, after: let delay):
                if delay > 0 { try await clock.timing.sleep(delay) }
                throw error
            case .never:
                try await Task.sleep(for: .seconds(3_600))
                return []
            }
        } catch {
            if error is CancellationError { cancelled += 1 }
            throw error
        }
    }
}
