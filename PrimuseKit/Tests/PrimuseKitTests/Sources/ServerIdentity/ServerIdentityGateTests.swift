import Foundation
import Testing
@testable import PrimuseKit

/// 按预设回答身份读取，并记下被问了几次。
private actor ScriptedIdentityFetcher: ServerIdentityFetching {
    enum Answer: Sendable {
        case identity(String)
        case absent
        case unreachable
    }

    private var answer: Answer
    private var delay: Duration?
    private(set) var calls = 0

    init(_ answer: Answer, delay: Duration? = nil) {
        self.answer = answer
        self.delay = delay
    }

    func set(_ answer: Answer) { self.answer = answer }

    func fetchIdentity(for target: ServerIdentityTarget) async throws -> ServerIdentityPinPolicy.Observation {
        calls += 1
        if let delay { try await Task.sleep(for: delay) }
        switch answer {
        case .identity(let value): return .identity(value)
        case .absent: return .absent
        case .unreachable: throw URLError(.cannotConnectToHost)
        }
    }
}

private final class GenerationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: UInt64 = 1
    var value: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return current
    }
    func advance() {
        lock.lock()
        current += 1
        lock.unlock()
    }
}

@Suite("Server identity gate")
struct ServerIdentityGateTests {
    private let store = ServerIdentityPinStore(
        defaults: UserDefaults(suiteName: "ServerIdentityGateTests.\(UUID().uuidString)")!,
        notificationCenter: NotificationCenter()
    )
    private let generation = GenerationBox()

    private func makeGate() -> ServerIdentityGate {
        let generation = generation
        return ServerIdentityGate(store: store, routeGeneration: { generation.value })
    }

    private func target(
        _ url: String,
        type: MusicSourceType = .jellyfin,
        authenticated: Bool = false,
        sourceID: String = "source-1"
    ) -> ServerIdentityTarget {
        ServerIdentityTarget(
            sourceID: sourceID,
            sourceType: type,
            baseURL: URL(string: url)!,
            transportAuthenticatesServer: authenticated
        )
    }

    private let lan = "http://192.168.1.10:8096"

    @Test("Public, authenticated and uncovered routes are not checked and fetch nothing")
    func notRequired() async throws {
        let gate = makeGate()
        let fetcher = ScriptedIdentityFetcher(.identity("aaaa1111"))
        #expect(try await gate.verifyBeforeCredentials(target("http://nas.example.com:8096"), fetcher: fetcher) == .notRequired)
        #expect(try await gate.verifyBeforeCredentials(target("https://192.168.1.10:8920", authenticated: true), fetcher: fetcher) == .notRequired)
        #expect(try await gate.verifyBeforeCredentials(target("http://100.100.1.1:8096"), fetcher: fetcher) == .notRequired)
        #expect(try await gate.verifyBeforeCredentials(target("http://192.168.1.10:445", type: .smb), fetcher: fetcher) == .notRequired)
        #expect(await fetcher.calls == 0)
    }

    @Test("First use learns the identity only after authentication succeeds")
    func firstUse() async throws {
        let gate = makeGate()
        let fetcher = ScriptedIdentityFetcher(.identity("aaaa1111"))
        #expect(try await gate.verifyBeforeCredentials(target(lan), fetcher: fetcher) == .firstUse)
        #expect(store.pin(for: "source-1") == nil)
        await gate.noteAuthenticated(target(lan), fetcher: fetcher)
        #expect(store.pin(for: "source-1")?.identity == "aaaa1111")
        #expect(store.pin(for: "source-1")?.strength == .firstUse)
        #expect(await fetcher.calls == 1)
    }

    @Test("A failed login teaches nothing")
    func noLearningWithoutAuthentication() async throws {
        let gate = makeGate()
        let fetcher = ScriptedIdentityFetcher(.identity("aaaa1111"))
        _ = try await gate.verifyBeforeCredentials(target(lan), fetcher: fetcher)
        #expect(store.pin(for: "source-1") == nil)
    }

    @Test("One check per network generation; a new generation checks again")
    func cachedPerGeneration() async throws {
        let gate = makeGate()
        let fetcher = ScriptedIdentityFetcher(.identity("aaaa1111"))
        _ = try await gate.verifyBeforeCredentials(target(lan), fetcher: fetcher)
        await gate.noteAuthenticated(target(lan), fetcher: fetcher)
        // 同一代次里不再读;登录成功后这条线路已经算核对过。
        #expect(try await gate.verifyBeforeCredentials(target(lan), fetcher: fetcher) == .match)
        #expect(await fetcher.calls == 1)
        generation.advance()
        #expect(try await gate.verifyBeforeCredentials(target(lan), fetcher: fetcher) == .match)
        #expect(try await gate.verifyBeforeCredentials(target(lan), fetcher: fetcher) == .match)
        #expect(await fetcher.calls == 2)
    }

    @Test("A different server is refused before credentials, recorded, and refused again from cache")
    func mismatch() async throws {
        let gate = makeGate()
        store.learn(ServerIdentityPin(family: "mediabrowser", identity: "aaaa1111", strength: .firstUse, learnedAt: Date()), for: "source-1")
        let stranger = ScriptedIdentityFetcher(.identity("bbbb2222"))
        await #expect(throws: ServerIdentityMismatchError.self) {
            try await gate.verifyBeforeCredentials(target(lan), fetcher: stranger)
        }
        await #expect(throws: ServerIdentityMismatchError.self) {
            try await gate.verifyBeforeCredentials(target(lan), fetcher: stranger)
        }
        #expect(await stranger.calls == 1)
        let notice = try #require(store.visibleNotices(for: "source-1").first)
        #expect(notice.address == "192.168.1.10:8096")
        #expect(notice.observedIdentity == "bbbb2222")
        #expect(notice.pinnedIdentity == "aaaa1111")
        // 对不上时不学:钉不变。
        await gate.noteAuthenticated(target(lan), fetcher: stranger)
        #expect(store.pin(for: "source-1")?.identity == "aaaa1111")
    }

    @Test("A pinned server that answers without an identity is not the same server")
    func absentWhilePinned() async throws {
        let gate = makeGate()
        store.learn(ServerIdentityPin(family: "plex", identity: "aaaa1111", strength: .firstUse, learnedAt: Date()), for: "source-1")
        let router = ScriptedIdentityFetcher(.absent)
        await #expect(throws: ServerIdentityMismatchError.self) {
            try await gate.verifyBeforeCredentials(target("http://192.168.1.1:32400", type: .plex), fetcher: router)
        }
        #expect(store.visibleNotices(for: "source-1").first?.observedIdentity == nil)
    }

    @Test("Transport failures propagate unchanged and are not cached")
    func transportFailure() async throws {
        let gate = makeGate()
        let fetcher = ScriptedIdentityFetcher(.unreachable)
        await #expect(throws: URLError.self) {
            try await gate.verifyBeforeCredentials(target(lan), fetcher: fetcher)
        }
        await fetcher.set(.identity("aaaa1111"))
        #expect(try await gate.verifyBeforeCredentials(target(lan), fetcher: fetcher) == .firstUse)
        #expect(await fetcher.calls == 2)
        #expect(store.allVisibleNotices().isEmpty)
    }

    @Test("Trusting the new server lets the next connection through")
    func trustRepins() async throws {
        let gate = makeGate()
        store.learn(ServerIdentityPin(family: "mediabrowser", identity: "aaaa1111", strength: .authenticatedTransport, learnedAt: Date()), for: "source-1")
        let replaced = ScriptedIdentityFetcher(.identity("cccc3333"))
        await #expect(throws: ServerIdentityMismatchError.self) {
            try await gate.verifyBeforeCredentials(target(lan), fetcher: replaced)
        }
        let notice = try #require(store.visibleNotices(for: "source-1").first)
        await gate.trust(notice)
        #expect(try await gate.verifyBeforeCredentials(target(lan), fetcher: replaced) == .match)
        #expect(store.pin(for: "source-1")?.strength == .userConfirmed)
        #expect(store.visibleNotices(for: "source-1").isEmpty)
    }

    @Test("Keep not connecting hides the notice and keeps refusing")
    func keepNotConnecting() async throws {
        let gate = makeGate()
        store.learn(ServerIdentityPin(family: "mediabrowser", identity: "aaaa1111", strength: .firstUse, learnedAt: Date()), for: "source-1")
        let stranger = ScriptedIdentityFetcher(.identity("bbbb2222"))
        await #expect(throws: ServerIdentityMismatchError.self) {
            try await gate.verifyBeforeCredentials(target(lan), fetcher: stranger)
        }
        await gate.keepNotConnecting(try #require(store.visibleNotices(for: "source-1").first))
        generation.advance()
        await #expect(throws: ServerIdentityMismatchError.self) {
            try await gate.verifyBeforeCredentials(target(lan), fetcher: stranger)
        }
        #expect(store.visibleNotices(for: "source-1").isEmpty)
    }

    @Test("Coming back to the real server clears that address's notice")
    func matchClearsNotice() async throws {
        let gate = makeGate()
        store.learn(ServerIdentityPin(family: "mediabrowser", identity: "aaaa1111", strength: .firstUse, learnedAt: Date()), for: "source-1")
        let fetcher = ScriptedIdentityFetcher(.identity("bbbb2222"))
        _ = try? await gate.verifyBeforeCredentials(target(lan), fetcher: fetcher)
        #expect(store.visibleNotices(for: "source-1").count == 1)
        generation.advance()
        await fetcher.set(.identity("aaaa1111"))
        #expect(try await gate.verifyBeforeCredentials(target(lan), fetcher: fetcher) == .match)
        #expect(store.visibleNotices(for: "source-1").isEmpty)
    }

    @Test("An authenticated public HTTPS route teaches the strongest pin in the background")
    func learnsOverAuthenticatedRoute() async throws {
        let gate = makeGate()
        store.learn(ServerIdentityPin(family: "mediabrowser", identity: "aaaa1111", strength: .firstUse, learnedAt: Date()), for: "source-1")
        let fetcher = ScriptedIdentityFetcher(.identity("dddd4444"))
        let publicRoute = target("https://music.example.com", authenticated: true)
        #expect(try await gate.verifyBeforeCredentials(publicRoute, fetcher: fetcher) == .notRequired)
        await gate.noteAuthenticated(publicRoute, fetcher: fetcher)
        await gate.noteAuthenticated(publicRoute, fetcher: fetcher)
        await gate.waitForBackgroundLearning()
        #expect(store.pin(for: "source-1")?.identity == "dddd4444")
        #expect(store.pin(for: "source-1")?.strength == .authenticatedTransport)
        #expect(await fetcher.calls == 1)
    }

    @Test("Concurrent connections share one read")
    func coalesced() async throws {
        let gate = makeGate()
        let fetcher = ScriptedIdentityFetcher(.identity("aaaa1111"), delay: .milliseconds(100))
        async let first = gate.verifyBeforeCredentials(target(lan), fetcher: fetcher)
        async let second = gate.verifyBeforeCredentials(target(lan), fetcher: fetcher)
        let results = try await [first, second]
        #expect(results == [.firstUse, .firstUse])
        #expect(await fetcher.calls == 1)
    }

    @Test("The connection check reads again instead of using the cached verdict")
    func refresh() async throws {
        let gate = makeGate()
        let fetcher = ScriptedIdentityFetcher(.identity("aaaa1111"))
        _ = try await gate.verifyBeforeCredentials(target(lan), fetcher: fetcher)
        _ = try await gate.verifyBeforeCredentials(target(lan), fetcher: fetcher, refresh: true)
        #expect(await fetcher.calls == 2)
    }

    @Test("The mismatch error names the address")
    func errorDescription() {
        let error = ServerIdentityMismatchError(sourceID: "s", address: "192.168.1.10:8096")
        #expect(error.localizedDescription.contains("192.168.1.10:8096"))
    }
}
