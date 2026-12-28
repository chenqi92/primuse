import Foundation
import Testing
@testable import PrimuseKit

@Suite("External HTTP requests")
struct RequestExecutorTests {
    @Test("Unsent writes wait through a short cooldown without consuming an attempt", arguments: [200, 500])
    func admitsUnsentWriteAfterShortCooldown(status: Int) async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(policy: .init(maximumAttempts: 1), timing: clock.timing)
        _ = try? await executor.execute { reply(429, headers: ["Retry-After": "2"]) }
        let write = Task {
            try await executor.execute {
                clock.recordStart()
                return reply(status)
            }
        }
        defer { write.cancel() }
        try await clock.waitForSleep(at: 2)
        #expect(clock.starts.isEmpty)
        clock.advance(to: 2)
        do {
            let result = try await write.value
            #expect(status == 200)
            #expect(result.response.statusCode == 200)
        } catch let failure as HTTPResponseFailure {
            #expect(status == 500)
            #expect(failure.statusCode == 500)
        }
        #expect(clock.starts == [2])
    }

    @Test("Queued unsent requests respect cooldown learned from the active request")
    func queuedRequestWaitsForNewCooldown() async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(policy: .init(maximumConcurrentRequests: 1), timing: clock.timing)
        let gate = HeldResponse()
        let first = Task { try await executor.execute { try await gate.read() } }
        defer { first.cancel() }
        try await gate.waitUntilStarted()
        let second = Task { try await executor.execute { clock.recordStart(); return reply(200) } }
        defer { second.cancel() }
        try await clock.waitForSleep(at: 30, count: 2)
        await gate.finish(reply(429, headers: ["Retry-After": "2"]))
        _ = await first.result
        try await clock.waitForSleep(at: 2)
        clock.advance(to: 2)
        _ = try await second.value
        #expect(clock.starts == [2])
    }

    @Test("Cancellation during short cooldown never reaches transport")
    func cancelsShortCooldownAdmission() async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(timing: clock.timing)
        _ = try? await executor.execute { reply(429, headers: ["Retry-After": "2"]) }
        let request = Task { try await executor.execute { clock.recordStart(); return reply(200) } }
        try await clock.waitForSleep(at: 2)
        request.cancel()
        do { _ = try await request.value; Issue.record("Expected cancellation") }
        catch { #expect(error is CancellationError) }
        #expect(clock.starts.isEmpty)
        clock.advance(to: 2)
        _ = try await executor.execute { reply(200) }
    }

    @Test("A cooldown that exceeds the caller's deadline returns without sending")
    func shortCooldownRespectsDeadline() async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(timing: clock.timing)
        _ = try? await executor.execute { reply(429, headers: ["Retry-After": "2"]) }
        do {
            _ = try await executor.execute(timeout: 1) { clock.recordStart(); return reply(200) }
            Issue.record("Expected cooldown beyond the available deadline")
        } catch let failure as HTTPResponseFailure { #expect(failure.retryAfter == 2) }
        #expect(clock.starts.isEmpty)
    }

    @Test("Raw Retry-After fields share complete HTTP response parsing")
    func parsesRawRetryAfterFields() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(HTTPResponseFailure.retryDelay(from: " 172800 ", now: now) == 172800)
        #expect(HTTPResponseFailure.retryDelay(from: "Sun, 17 Jan 2027 08:00:00 GMT", now: now) == 172800)
        #expect(HTTPResponseFailure.retryDelay(from: "Thu, 14 Jan 2027 08:00:00 GMT", now: now) == 0)
        for header in [nil, "", "-1", "1.5", "NaN", "infinity", "invalid"] as [String?] {
            #expect(HTTPResponseFailure.retryDelay(from: header, now: now) == nil)
        }
    }

    @Test("Data and streamed results retain caller pacing through authentication recovery")
    func mixedTransportsRetainPacingDuringRecovery() async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(timing: clock.timing)
        _ = try await executor.execute(minimumInterval: 2) { clock.recordStart(); return reply(200) }
        let server = RecoveringServer(statuses: [401, 200])
        let request = Task {
            try await executor.execute(minimumInterval: 3, recover: { error in
                guard error is TokenRejected else { return false }
                await server.refresh()
                return true
            }, operation: {
                clock.recordStart()
                _ = try await server.send()
                return URL(fileURLWithPath: "/fixture/complete.flac")
            })
        }
        defer { request.cancel() }
        try await clock.waitForSleep(at: 2)
        clock.advance(to: 2)
        try await clock.waitForSleep(at: 5)
        clock.advance(to: 5)
        #expect(try await request.value.lastPathComponent == "complete.flac")
        #expect(clock.starts == [0, 2, 5])
        #expect(await server.refreshes == 1)
        #expect(await executor.isCoolingDown == false)
    }

    @Test("A transport that throws an HTTP failure shares its full cooldown")
    func sharesThrownHTTPFailure() async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(timing: clock.timing)
        do {
            _ = try await executor.execute(replay: .idempotent) {
                throw HTTPResponseFailure(statusCode: 429, retryAfter: 3600)
            }
            Issue.record("Expected the transport's HTTP failure")
        } catch let failure as HTTPResponseFailure {
            #expect(failure.retryAfter == 3600)
        }
        clock.advance(to: 60)
        do {
            _ = try await executor.execute {
                Issue.record("Another request escaped the shared cooldown")
                return reply(200)
            }
            Issue.record("Expected remaining cooldown")
        } catch let failure as HTTPResponseFailure {
            #expect(failure.statusCode == 429)
            #expect(failure.retryAfter == 3540)
        }
    }

    @Test("Authentication recovery consumes the existing HTTP attempt budget")
    func recoverySharesAttemptBudget() async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(policy: .init(rateLimitStatusCodes: [429]), timing: clock.timing, jitter: { _ in 0 })
        let server = RecoveringServer(statuses: [500, 401, 500, 200])
        let task = Task {
            try await executor.execute(replay: .idempotent, recover: { error in
                guard error is TokenRejected else { return false }
                await server.refresh()
                return true
            }, operation: { try await server.send() })
        }
        defer { task.cancel() }
        try await clock.waitForSleep(at: 0.5)
        clock.advance(to: 0.5)
        do { _ = try await task.value; Issue.record("Recovery reset the attempt budget") }
        catch let failure as HTTPResponseFailure { #expect(failure.statusCode == 500) }
        #expect(await server.requests == 3)
        #expect(await server.refreshes == 1)
    }

    @Test("An authentication recovery does not authorize replaying an uncertain write")
    func recoveryDoesNotReplayWrite() async throws {
        let server = RecoveringServer(statuses: [401, 500, 200])
        do {
            _ = try await RequestExecutor().execute(recover: { error in
                guard error is TokenRejected else { return false }
                await server.refresh()
                return true
            }, operation: { try await server.send() })
            Issue.record("An uncertain write was replayed")
        } catch let failure as HTTPResponseFailure { #expect(failure.statusCode == 500) }
        #expect(await server.requests == 2)
    }

    @Test("The total deadline includes token recovery")
    func deadlineIncludesRecovery() async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(policy: .init(timeout: 5), timing: clock.timing)
        let task = Task {
            try await executor.execute(recover: { _ in
                try await clock.timing.sleep(100)
                return true
            }, operation: { () async throws -> URL in throw TokenRejected() })
        }
        defer { task.cancel() }
        try await clock.waitForSleep(at: 100)
        try await clock.waitForSleep(at: 5)
        clock.advance(to: 5)
        do { _ = try await task.value; Issue.record("Recovery escaped the deadline") }
        catch let error as URLError { #expect(error.code == .timedOut) }
    }

    @Test("Business rate limits keep their real status and body across callers", arguments: [200, 403])
    func preservesBusinessCooldown(status: Int) async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(timing: clock.timing)
        let body = Data("provider quota rejection".utf8)
        for _ in 0..<2 {
            do {
                _ = try await executor.execute(operation: { () async throws -> URL in
                    clock.recordStart()
                    throw HTTPResponseFailure(statusCode: status, body: body, retryAfter: 3600, isRateLimited: true)
                })
                Issue.record("Expected quota rejection")
            } catch let failure as HTTPResponseFailure {
                #expect(failure.statusCode == status)
                #expect(failure.body == body)
                #expect(failure.retryAfter == 3600)
                #expect(failure.isRateLimited)
            }
        }
        #expect(clock.starts.count == 1)
    }

    @Test("An overloaded service bounds pending work")
    func boundsPendingRequests() async throws {
        // A controlled clock keeps the held request inside its deadline however
        // slowly a loaded test host schedules the second caller.
        let executor = RequestExecutor(policy: .init(
            maximumConcurrentRequests: 1, maximumPendingRequests: 0
        ), timing: ControlledClock().timing)
        let gate = HeldResponse()
        let first = Task { try await executor.execute { try await gate.read() } }
        defer { first.cancel() }
        try await gate.waitUntilStarted()
        do {
            _ = try await executor.execute { reply(200) }
            Issue.record("Expected admission to reject an overloaded service")
        } catch RequestExecutor.AdmissionError.queueFull {
            // Rejected before entering the transport.
        } catch { Issue.record("Expected queueFull, got \(error)") }
    }

    @Test("Cancellation removes a waiting caller without consuming a later slot")
    func cancelsQueuedRequest() async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(policy: .init(maximumConcurrentRequests: 1), timing: clock.timing)
        let gate = HeldResponse()
        let first = Task { try await executor.execute { try await gate.read() } }
        defer { first.cancel() }
        try await gate.waitUntilStarted()
        let second = Task {
            try await executor.execute { Issue.record("Cancelled work reached transport"); return reply(200) }
        }
        try await clock.waitForSleep(at: 30, count: 2)
        second.cancel()
        do { _ = try await second.value; Issue.record("Expected cancellation") }
        catch { #expect(error is CancellationError) }
        await gate.finish(reply(200))
        _ = try await first.value
        _ = try await executor.execute { reply(200) }
    }

    @Test("Late success and shorter server limits cannot clear a longer cooldown")
    func retainsLongestCooldown() async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(timing: clock.timing)
        let gates = [HeldResponse(), HeldResponse(), HeldResponse()]
        let tasks = gates.map { gate in Task { try await executor.execute { try await gate.read() } } }
        defer { for task in tasks { task.cancel() } }
        for gate in gates { try await gate.waitUntilStarted() }
        await gates[0].finish(reply(429, headers: ["Retry-After": "3600"]))
        _ = await tasks[0].result
        clock.advance(to: 1)
        await gates[1].finish(reply(503, headers: ["Retry-After": "2"]))
        _ = await tasks[1].result
        await gates[2].finish(reply(200))
        _ = try await tasks[2].value
        do {
            _ = try await executor.execute { Issue.record("Cooldown was cleared"); return reply(200) }
            Issue.record("Expected shared cooldown")
        } catch let failure as HTTPResponseFailure { #expect(failure.retryAfter == 3599) }
        #expect(await executor.isCoolingDown)
        clock.advance(to: 301)
        #expect(await executor.isCoolingDown)
        clock.advance(to: 3600)
        #expect(await executor.isCoolingDown == false)
        _ = try await executor.execute { reply(200) }
    }

    @Test("Changing a caller's configured interval preserves the reserved quota slot")
    func updatesPacingWithoutResettingReservations() async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(timing: clock.timing)
        _ = try await executor.execute(minimumInterval: 1) { clock.recordStart(); return reply(200) }
        let second = Task {
            try await executor.execute(minimumInterval: 2) { clock.recordStart(); return reply(200) }
        }
        defer { second.cancel() }
        try await clock.waitForSleep(at: 1)
        clock.advance(to: 1)
        _ = try await second.value
        let third = Task {
            try await executor.execute(minimumInterval: 0) { clock.recordStart(); return reply(200) }
        }
        defer { third.cancel() }
        try await clock.waitForSleep(at: 3)
        clock.advance(to: 3)
        _ = try await third.value
        #expect(clock.starts == [0, 1, 3])
    }

    @Test("Writes default to a single attempt after an uncertain outcome")
    func neverReplaysByDefault() async throws {
        let server = FailingServer()
        do {
            _ = try await RequestExecutor().execute { await server.reply() }
            Issue.record("Expected the HTTP failure")
        } catch let failure as HTTPResponseFailure { #expect(failure.statusCode == 500) }
        #expect(await server.requests == 1)
    }

    @Test("Permanent HTTP and cancellation errors are not retried", arguments: [401, 403, 404])
    func permanentFailures(status: Int) async throws {
        let clock = ControlledClock()
        do {
            _ = try await RequestExecutor(timing: clock.timing).execute(replay: .idempotent) {
                clock.recordStart(); return reply(status)
            }
            Issue.record("Expected permanent HTTP error")
        } catch let failure as HTTPResponseFailure { #expect(failure.statusCode == status) }
        #expect(clock.starts.count == 1)
    }

    @Test("Transport cancellation and uncertain writes are never replayed", arguments: [URLError.Code.cancelled, .networkConnectionLost])
    func transportFailure(code: URLError.Code) async throws {
        let clock = ControlledClock()
        do {
            _ = try await RequestExecutor(timing: clock.timing).execute {
                clock.recordStart(); throw URLError(code)
            }
            Issue.record("Expected transport failure")
        } catch let error as URLError { #expect(error.code == code) }
        #expect(clock.starts.count == 1)
    }

    @Test("The deadline includes waiting for a rate slot")
    func deadlineIncludesRateWait() async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(policy: .init(minimumInterval: 1, timeout: 0.5), timing: clock.timing)
        _ = try await executor.execute { reply(200) }
        let waiting = Task {
            try await executor.execute { Issue.record("Rate wait escaped the deadline"); return reply(200) }
        }
        defer { waiting.cancel() }
        try await clock.waitForSleep(at: 1)
        try await clock.waitForSleep(at: 0.5)
        clock.advance(to: 0.5)
        do {
            _ = try await waiting.value
            Issue.record("Expected admission timeout")
        } catch let error as URLError { #expect(error.code == .timedOut) }
    }

    @Test("Malformed Retry-After does not become a duration", arguments: ["", "-1", "1.5", "NaN", "tomorrow"])
    func malformedRetryAfter(value: String) {
        let response = reply(429, headers: ["Retry-After": value]).1 as! HTTPURLResponse
        #expect(HTTPResponseFailure.retryDelay(from: response) == nil)
    }

    @Test("The total deadline cancels an in-flight transport")
    func cancelsAtDeadline() async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(policy: .init(timeout: 5), timing: clock.timing)
        let server = CancellationServer()
        let request = Task { try await executor.execute { try await server.reply() } }
        defer { request.cancel() }
        try await server.waitUntilStarted()
        try await clock.waitForSleep(at: 5)
        clock.advance(to: 5)
        do {
            _ = try await request.value
            Issue.record("Expected the request deadline")
        } catch let error as URLError {
            #expect(error.code == .timedOut)
        }
        #expect(await server.cancelled)
    }

    @Test("An answer that keeps arriving past the usual limit is received")
    func longAnswersAreReceived() async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(policy: .init(timeout: 3_600), timing: clock.timing)
        let gate = HeldResponse()
        let listing = Task {
            try await executor.execute(replay: .idempotent, timeout: 300, replayWindow: 60, operation: {
                clock.recordStart()
                return try await gate.read()
            })
        }
        defer { listing.cancel() }
        try await gate.waitUntilStarted()
        try await clock.waitForSleep(at: 300)
        clock.advance(to: 240)
        await gate.finish(reply(200))
        _ = try await listing.value
        #expect(clock.starts == [0])
    }

    @Test("A long answer that breaks off is only asked for again while the replay window is open", arguments: [59.0, 240.0])
    func longAnswersAreNotStartedOver(brokenAt: TimeInterval) async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(policy: .init(timeout: 3_600), timing: clock.timing, jitter: { _ in 0 })
        let listing = Task {
            try await executor.execute(replay: .idempotent, timeout: 300, replayWindow: 60, operation: {
                clock.recordStart()
                if clock.starts.count == 1 {
                    clock.advance(to: brokenAt)
                    throw URLError(.networkConnectionLost)
                }
                return reply(200)
            })
        }
        defer { listing.cancel() }
        if brokenAt < 60 {
            try await clock.waitForSleep(at: brokenAt + 0.5)
            clock.advance(to: brokenAt + 0.5)
            _ = try await listing.value
            #expect(clock.starts == [0, brokenAt + 0.5])
        } else {
            await #expect(throws: URLError.self) { _ = try await listing.value }
            #expect(clock.starts == [0], "minutes of waiting are not spent all over again")
        }
    }

    @Test("A service-specific quota status starts a shared cooldown")
    func sharesConfiguredQuotaStatus() async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(
            policy: .init(rateLimitStatusCodes: [403, 429, 503]), timing: clock.timing
        )
        let server = FailingServer(status: 403)
        for expectedDelay in [nil, 30] as [TimeInterval?] {
            do {
                _ = try await executor.execute(replay: .idempotent) { await server.reply() }
                Issue.record("Expected the quota failure")
            } catch let failure as HTTPResponseFailure {
                #expect(failure.statusCode == 403)
                #expect(failure.retryAfter == expectedDelay)
            }
        }
        #expect(await server.requests == 1)
        clock.advance(to: 30)
        _ = try? await executor.execute { await server.reply() }
        #expect(await server.requests == 2)
    }

    @Test("Safe reads have a finite attempt budget")
    func boundsRetries() async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(timing: clock.timing, jitter: { _ in 0 })
        let server = FailingServer()
        let task = Task {
            do {
                _ = try await executor.execute(replay: .idempotent) { await server.reply() }
                Issue.record("Expected the final HTTP failure")
            } catch let failure as HTTPResponseFailure {
                #expect(failure.statusCode == 500)
            }
        }
        defer { task.cancel() }
        try await clock.waitForSleep(at: 0.5)
        clock.advance(to: 0.5)
        try await clock.waitForSleep(at: 1.5)
        clock.advance(to: 1.5)
        try await task.value
        #expect(await server.requests == 3)
    }

    @Test("All callers share the in-flight request limit")
    func boundsConcurrency() async throws {
        let executor = RequestExecutor(policy: .init(maximumConcurrentRequests: 2))
        let server = ConcurrentServer()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask { _ = try await executor.execute { try await server.reply() } }
            }
            try await group.waitForAll()
        }
        #expect(await server.peak == 2)
        #expect(await server.completed == 20)
    }

    @Test("Request starts obey the service interval")
    func spacesRequests() async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(policy: .init(minimumInterval: 3), timing: clock.timing)
        let task = Task {
            for _ in 0..<3 {
                _ = try await executor.execute { clock.recordStart(); return reply(200) }
            }
        }
        defer { task.cancel() }
        try await clock.waitForSleep(at: 3)
        clock.advance(to: 3)
        try await clock.waitForSleep(at: 6)
        clock.advance(to: 6)
        try await task.value
        #expect(clock.starts == [0, 3, 6])
    }

    @Test("Another caller cannot send during an existing server cooldown", arguments: [429, 503, 500, 403])
    func sharesCooldownAcrossCallers(status: Int) async throws {
        let executor = RequestExecutor()
        let server = RateLimitedServer(status: status)
        for _ in 0..<2 {
            do {
                _ = try await executor.execute { await server.reply() }
                Issue.record("The service is still rate limited")
            } catch let failure as HTTPResponseFailure {
                #expect(failure.statusCode == status)
                #expect(try #require(failure.retryAfter) > 3590)
            }
        }
        #expect(await server.requests == 1)
    }

    @Test("HTTP-date cooldowns use the supplied receipt time", arguments: [
        "Sun, 06 Nov 1994 08:51:37 GMT",
        "Sunday, 06-Nov-94 08:51:37 GMT",
        "Sun Nov  6 08:51:37 1994"
    ])
    func preservesHTTPDate(header: String) throws {
        let now = try #require(ISO8601DateFormatter().date(from: "1994-11-06T08:49:37Z"))
        let response = try #require(HTTPURLResponse(
            url: URL(string: "https://fixture.invalid/read")!, statusCode: 503,
            httpVersion: nil, headerFields: ["Retry-After": header]
        ))
        #expect(HTTPResponseFailure.retryDelay(from: response, now: now) == 120)
    }

    @Test("A server's hour-long cooldown is not shortened")
    func preservesLongRetryAfter() async throws {
        let executor = RequestExecutor()
        let response = HTTPURLResponse(
            url: URL(string: "https://fixture.invalid/read")!, statusCode: 429,
            httpVersion: nil, headerFields: ["Retry-After": "3600"]
        )!
        do {
            _ = try await executor.execute(replay: .idempotent) { (Data(), response) }
            Issue.record("Expected the server's rate limit")
        } catch let failure as HTTPResponseFailure {
            #expect(failure.statusCode == 429)
            #expect(failure.retryAfter == 3600)
        }
    }

    @Test("Priority lanes admit high before normal before background and stay FIFO within each tier")
    func priorityLaneAdmissionOrder() async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(policy: .init(maximumConcurrentRequests: 1), timing: clock.timing)
        let blocker = HeldResponse()
        let order = LockedOrder()

        let active = Task { try await executor.execute(priority: .normal) { try await blocker.read() } }
        defer { active.cancel() }
        try await blocker.waitUntilStarted()

        let bg1 = Task {
            try await executor.execute(priority: .background) { order.append("bg-1"); return reply(200) }
        }
        try await clock.waitForSleep(at: 30, count: 2)
        let bg2 = Task {
            try await executor.execute(priority: .background) { order.append("bg-2"); return reply(200) }
        }
        try await clock.waitForSleep(at: 30, count: 3)
        let normal1 = Task {
            try await executor.execute(priority: .normal) { order.append("normal-1"); return reply(200) }
        }
        try await clock.waitForSleep(at: 30, count: 4)
        let high1 = Task {
            try await executor.execute(priority: .high) { order.append("high-1"); return reply(200) }
        }
        try await clock.waitForSleep(at: 30, count: 5)
        let normal2 = Task {
            try await executor.execute(priority: .normal) { order.append("normal-2"); return reply(200) }
        }
        try await clock.waitForSleep(at: 30, count: 6)
        let high2 = Task {
            try await executor.execute(priority: .high) { order.append("high-2"); return reply(200) }
        }
        try await clock.waitForSleep(at: 30, count: 7)

        await blocker.finish(reply(200))
        _ = try await active.value
        _ = try await high1.value
        _ = try await high2.value
        _ = try await normal1.value
        _ = try await normal2.value
        _ = try await bg1.value
        _ = try await bg2.value

        #expect(order.values == ["high-1", "high-2", "normal-1", "normal-2", "bg-1", "bg-2"])
    }

    @Test("Priority maps to bounded URLSessionTask priority tiers")
    func urlSessionTaskPriorityMapping() {
        #expect(RequestExecutor.Priority.high > .normal)
        #expect(RequestExecutor.Priority.normal > .background)
        #expect(abs(RequestExecutor.Priority.high.urlSessionTaskPriority - 0.9) < 0.001)
        #expect(abs(RequestExecutor.Priority.normal.urlSessionTaskPriority - URLSessionTask.defaultPriority) < 0.001)
        #expect(abs(RequestExecutor.Priority.background.urlSessionTaskPriority - 0.2) < 0.001)
    }

    @Test("Per-call maximumAttempts and transport retry override bound idempotent retries")
    func perCallRetryOverrides() async throws {
        let clock = ControlledClock()
        let executor = RequestExecutor(
            policy: .init(maximumAttempts: 5, maximumRetryWait: 8, rateLimitStatusCodes: [429]),
            timing: clock.timing,
            jitter: { _ in 0 }
        )
        let httpAttempts = LockedOrder()
        let httpTask = Task {
            try await executor.execute(
                replay: .idempotent,
                maximumAttempts: 2,
                retriesTransportFailures: false,
                operation: { () async throws -> Int in
                    httpAttempts.append("attempt")
                    throw HTTPResponseFailure(statusCode: 503)
                }
            )
        }
        defer { httpTask.cancel() }
        try await clock.waitForSleep(at: 0.5)
        clock.advance(to: 0.5)
        do {
            _ = try await httpTask.value
            Issue.record("Expected 503 after 2 attempts")
        } catch let failure as HTTPResponseFailure {
            #expect(failure.statusCode == 503)
        }
        #expect(httpAttempts.values.count == 2)

        let transportAttempts = LockedOrder()
        do {
            _ = try await executor.execute(
                replay: .idempotent,
                maximumAttempts: 3,
                retriesTransportFailures: false,
                operation: { () async throws -> Int in
                    transportAttempts.append("attempt")
                    throw URLError(.networkConnectionLost)
                }
            )
            Issue.record("Expected transport failure without executor replay")
        } catch let error as URLError {
            #expect(error.code == .networkConnectionLost)
        }
        #expect(transportAttempts.values.count == 1)
    }
}

private final class LockedOrder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ value: String) { lock.withLock { items.append(value) } }
    var values: [String] { lock.withLock { items } }
}

private actor RateLimitedServer {
    let status: Int
    init(status: Int) { self.status = status }
    var requests = 0

    func reply() -> (Data, URLResponse) {
        requests += 1
        return (Data(), HTTPURLResponse(
            url: URL(string: "https://fixture.invalid/read")!, statusCode: status,
            httpVersion: nil, headerFields: ["Retry-After": "3600"]
        )!)
    }
}

private func reply(_ status: Int, headers: [String: String] = [:]) -> (Data, URLResponse) {
    (Data(), HTTPURLResponse(url: URL(string: "https://fixture.invalid/read")!,
                            statusCode: status, httpVersion: nil, headerFields: headers)!)
}

/// Only the test advances time; rate waits, retry waits and deadline timers
/// observe the same monotonic clock without racing automatic time advances.
final class ControlledClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant: TimeInterval = 0
    private var recorded: [TimeInterval] = []
    private var sleepers: [UUID: (TimeInterval, CheckedContinuation<Void, Error>)] = [:]
    var now: TimeInterval { lock.withLock { instant } }
    var starts: [TimeInterval] { lock.withLock { recorded } }
    func recordStart() { lock.withLock { recorded.append(instant) } }
    func advance(to value: TimeInterval) {
        let ready = lock.withLock {
            instant = value
            let ready = sleepers.filter { $0.value.0 <= value }
            for id in ready.keys { sleepers.removeValue(forKey: id) }
            return Array(ready.values)
        }
        for (_, continuation) in ready { continuation.resume() }
    }
    private func sleep(_ interval: TimeInterval) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else { sleepers[id] = (instant + interval, continuation) }
                }
            }
        } onCancel: {
            self.lock.withLock { self.sleepers.removeValue(forKey: id) }?.1.resume(throwing: CancellationError())
        }
    }
    func waitForSleep(at deadline: TimeInterval, count: Int = 1) async throws {
        for _ in 0..<2000 {
            if lock.withLock({ sleepers.values.filter { abs($0.0 - deadline) < 0.00001 }.count >= count }) { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw URLError(.timedOut)
    }
    var timing: RequestExecutor.Timing {
        .init(now: { self.now }, sleep: { try await self.sleep($0) })
    }
}

private actor ConcurrentServer {
    var active = 0
    var peak = 0
    var completed = 0
    func reply() async throws -> (Data, URLResponse) {
        active += 1
        peak = max(peak, active)
        defer { active -= 1 }
        try await Task.sleep(for: .milliseconds(10))
        completed += 1
        return (Data(), HTTPURLResponse(url: URL(string: "https://fixture.invalid/read")!,
                                       statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

private actor FailingServer {
    let status: Int
    init(status: Int = 500) { self.status = status }
    var requests = 0
    func reply() -> (Data, URLResponse) {
        requests += 1
        return (Data(), HTTPURLResponse(url: URL(string: "https://fixture.invalid/read")!,
                                       statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

private actor CancellationServer {
    var cancelled = false
    private var started = false
    func reply() async throws -> (Data, URLResponse) {
        started = true
        do { try await Task.sleep(for: .seconds(60)) }
        catch { cancelled = true; throw error }
        return (Data(), HTTPURLResponse(url: URL(string: "https://fixture.invalid/read")!,
                                       statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    func waitUntilStarted() async throws {
        for _ in 0..<2000 {
            if started { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw URLError(.timedOut)
    }
}

actor HeldResponse {
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    private var started = false
    func read() async throws -> (Data, URLResponse) {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                started = true
            }
        } onCancel: { Task { await self.cancel() } }
    }
    func waitUntilStarted() async throws {
        for _ in 0..<2000 {
            if started { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw URLError(.timedOut)
    }
    func finish(_ response: (Data, URLResponse)) {
        continuation?.resume(returning: response)
        continuation = nil
    }
    private func cancel() {
        continuation?.resume(throwing: CancellationError())
        continuation = nil
    }
}

private struct TokenRejected: Error {}
private actor RecoveringServer {
    let statuses: [Int]
    var requests = 0
    var refreshes = 0
    init(statuses: [Int]) { self.statuses = statuses }
    func refresh() { refreshes += 1 }
    func send() throws -> URL {
        let status = statuses[min(requests, statuses.count - 1)]
        requests += 1
        if status == 401 { throw TokenRejected() }
        if status != 200 { throw HTTPResponseFailure(statusCode: status) }
        return URL(fileURLWithPath: "/fixture/download")
    }
}
