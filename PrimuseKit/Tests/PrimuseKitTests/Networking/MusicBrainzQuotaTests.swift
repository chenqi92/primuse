import Foundation
import Testing
@testable import PrimuseKit

@Suite("Unified MusicBrainz quota")
struct MusicBrainzQuotaTests {
    private static func response(url: URL, status: Int, headers: [String: String] = [:]) -> (Data, URLResponse) {
        (Data("{}".utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }

    @Test func musicBrainzQuotaMatchesOnlyHTTPSMusicBrainzEndpoints() {
        #expect(RequestQuota.musicBrainz(for: URL(string: "https://musicbrainz.org/ws/2/artist/")!) != nil)
        #expect(RequestQuota.musicBrainz(for: URL(string: "https://MUSICBRAINZ.ORG:443/ws/2/recording/")!) != nil)
        for rejected in [
            "http://musicbrainz.org/ws/2/artist/",
            "https://musicbrainz.org:8443/ws/2/artist/",
            "https://coverartarchive.org/release/123/front-250",
            "https://musicbrainz.org.evil.invalid/ws/2/artist/",
        ] {
            #expect(RequestQuota.musicBrainz(for: URL(string: rejected)!) == nil)
        }
    }

    @Test func concurrentCallersSerializeNonReentrantlyAtAtMostOneRequestPerSecond() async throws {
        let clock = ControlledClock()
        let registry = RequestQuotaRegistry(timing: clock.timing)
        let artistURL = URL(string: "https://musicbrainz.org/ws/2/artist/?query=test&fmt=json")!
        let recordingURL = URL(string: "https://musicbrainz.org/ws/2/recording/?query=test&fmt=json")!
        let artistQuota = try #require(RequestQuota.musicBrainz(for: artistURL))
        let recordingQuota = try #require(RequestQuota.musicBrainz(for: recordingURL))

        let gate = HeldResponse()
        let first = Task {
            try await registry.execute(for: artistQuota, replay: .idempotent) {
                clock.recordStart()
                return try await gate.read()
            }
        }
        defer { first.cancel() }
        try await gate.waitUntilStarted()

        let second = Task {
            try await registry.execute(for: recordingQuota, replay: .idempotent) {
                clock.recordStart()
                return Self.response(url: recordingURL, status: 200)
            }
        }
        defer { second.cancel() }

        let third = Task {
            try await registry.execute(for: artistQuota, replay: .idempotent) {
                clock.recordStart()
                return Self.response(url: artistURL, status: 200)
            }
        }
        defer { third.cancel() }

        // Wait until all three callers have entered the executor's deadline timer (30s timeout).
        try await clock.waitForSleep(at: 30, count: 3)
        #expect(clock.starts == [0])

        await gate.finish(Self.response(url: artistURL, status: 200))
        _ = try await first.value

        let spacing = WikipediaInsightPolicy.musicBrainzSpacing
        #expect(spacing >= 1.0)
        try await clock.waitForSleep(at: spacing)
        #expect(clock.starts == [0])

        clock.advance(to: spacing)
        try await clock.waitForSleep(at: spacing * 2)
        #expect(clock.starts == [0, spacing])

        clock.advance(to: spacing * 2)
        _ = try await second.value
        _ = try await third.value
        #expect(clock.starts == [0, spacing, spacing * 2])
    }

    @Test func http503WithShortRetryAfterBacksOffAndRetries() async throws {
        let clock = ControlledClock()
        let registry = RequestQuotaRegistry(timing: clock.timing)
        let url = URL(string: "https://musicbrainz.org/ws/2/artist/?query=test&fmt=json")!
        let quota = try #require(RequestQuota.musicBrainz(for: url))

        let attempts = AttemptCounter()
        let task = Task {
            try await registry.execute(for: quota, replay: .idempotent) {
                clock.recordStart()
                let n = await attempts.next()
                if n == 1 {
                    return Self.response(url: url, status: 503, headers: ["Retry-After": "3"])
                }
                return Self.response(url: url, status: 200)
            }
        }
        defer { task.cancel() }

        try await clock.waitForSleep(at: 3)
        #expect(clock.starts == [0])
        clock.advance(to: 3)
        let result = try await task.value
        #expect(result.response.statusCode == 200)
        #expect(clock.starts == [0, 3])
    }

    @Test func http503WithLongRetryAfterOrWithoutHeaderSetsSharedCooldown() async throws {
        for headers in [["Retry-After": "60"], [:] as [String: String]] {
            let clock = ControlledClock()
            let registry = RequestQuotaRegistry(timing: clock.timing)
            let artistURL = URL(string: "https://musicbrainz.org/ws/2/artist/?query=test&fmt=json")!
            let recordingURL = URL(string: "https://musicbrainz.org/ws/2/recording/?query=test&fmt=json")!
            let artistQuota = try #require(RequestQuota.musicBrainz(for: artistURL))
            let recordingQuota = try #require(RequestQuota.musicBrainz(for: recordingURL))

            let attempts = AttemptCounter()
            do {
                _ = try await registry.execute(for: artistQuota, replay: .idempotent) {
                    _ = await attempts.next()
                    return Self.response(url: artistURL, status: 503, headers: headers)
                }
                Issue.record("Expected HTTP 503 failure")
            } catch let failure as HTTPResponseFailure {
                #expect(failure.statusCode == 503)
            }

            #expect(await registry.isCoolingDown(for: recordingQuota))
            let remaining = await registry.cooldownRemaining(for: recordingQuota)
            let expected = headers["Retry-After"] != nil ? 60.0 : RequestQuota.Service.musicBrainz.policy.defaultCooldown
            #expect(abs(remaining - expected) < 0.01)

            do {
                _ = try await registry.execute(for: recordingQuota, replay: .idempotent) {
                    _ = await attempts.next()
                    return Self.response(url: recordingURL, status: 200)
                }
                Issue.record("Shared cooldown must defer subsequent MusicBrainz callers")
            } catch let failure as HTTPResponseFailure {
                #expect(failure.statusCode == 503)
            }
            #expect(await attempts.count == 1)
        }
    }
}

private actor AttemptCounter {
    private(set) var count = 0
    func next() -> Int {
        count += 1
        return count
    }
}
