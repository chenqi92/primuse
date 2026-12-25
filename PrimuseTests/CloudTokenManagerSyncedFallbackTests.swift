import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 刷新令牌被拒、钥匙串里也没有别处换过的那一对时,`CloudTokenManager` 去「同步来的那一份」里取一次。
final class CloudTokenManagerSyncedFallbackTests: XCTestCase {
    private actor Counter {
        private(set) var syncedReads = 0
        private(set) var refreshInputs: [String?] = []
        private(set) var persisted: [String] = []
        func read() { syncedReads += 1 }
        func refreshed(_ refreshToken: String?) { refreshInputs.append(refreshToken) }
        func persist(_ accessToken: String) { persisted.append(accessToken) }
    }

    private struct Rejected: Error {}

    func testProactiveReadsHaveAFixedDeadlineAndNeverCacheErrorsOrExpiredTokens() {
        typealias Tokens = CloudTokenManager.Tokens
        var session = CloudTokenSourceState.Session()
        let start = ContinuousClock.now
        var reads = 0
        func read(_ seconds: Int, _ mode: Bool?, _ result: CloudTokenManager.LookupResult<Tokens>) -> String? {
            session.lookup(reuseForSyncMode: mode, now: start + .seconds(seconds)) {
                reads += 1
                return result
            }.value?.accessToken
        }
        XCTAssertEqual(read(0, true, .found(.init(accessToken: "one"))), "one")
        XCTAssertEqual(read(9, true, .notFound), "one")
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(read(10, true, .found(.init(accessToken: "two"))), "two")
        XCTAssertEqual(read(11, false, .found(.init(accessToken: "local"))), "local")
        XCTAssertNil(read(12, nil, .temporarilyUnavailable(-1)))
        XCTAssertNil(read(12, false, .failed(-1)))
        XCTAssertNil(read(12, false, .notFound))
        XCTAssertEqual(read(12, false, .found(.init(accessToken: "old", expiresAt: .distantPast))), "old")
        XCTAssertEqual(read(12, false, .found(.init(accessToken: "ready"))), "ready")
        XCTAssertEqual(reads, 8)
        var relaunched = CloudTokenSourceState.Session()
        XCTAssertNil(relaunched.lookup(reuseForSyncMode: false) { .notFound }.value)
    }

    func testDirectoryBurstSharesOneReadButRejectionChangeAndLogoutInvalidateIt() async throws {
        let id = UUID().uuidString
        let otherID = UUID().uuidString
        defer {
            _ = CloudTokenManager.deleteStoredCredentials(for: id)
            _ = CloudTokenManager.deleteStoredCredentials(for: otherID)
        }
        let scanner = CloudTokenManager(sourceID: id)
        let player = CloudTokenManager(sourceID: id)
        let other = CloudTokenManager(sourceID: otherID)
        let counter = Counter()
        let refresh = refresher(counter)
        _ = await scanner.saveTokens(.init(accessToken: "account-a"))
        _ = await other.saveTokens(.init(accessToken: "other"))
        try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0..<32 {
                let owner = index.isMultiple(of: 2) ? scanner : player
                group.addTask { try await owner.refreshDeduped(.ifExpired, refresh: refresh).accessToken }
            }
            for try await value in group { XCTAssertEqual(value, "account-a") }
        }
        let scanReads = await scanner.storedTokenReadsForTesting
        let playbackReads = await player.storedTokenReadsForTesting
        XCTAssertEqual(scanReads + playbackReads, 1)
        let distinct = try await other.refreshDeduped(.ifExpired, refresh: refresh)
        XCTAssertEqual(distinct.accessToken, "other")
        _ = try await player.refreshDeduped(.ifMatches("earlier"), refresh: refresh)
        let readsAfterRejection = await player.storedTokenReadsForTesting
        XCTAssertEqual(readsAfterRejection, playbackReads + 1)
        _ = try await scanner.refreshDeduped(.ifExpired, refresh: refresh)
        _ = await player.saveTokens(.init(accessToken: "account-b"))
        let switched = try await scanner.refreshDeduped(.ifExpired, refresh: refresh)
        XCTAssertEqual(switched.accessToken, "account-b")
        XCTAssertTrue(CloudTokenManager.deleteStoredCredentials(for: id))
        do {
            _ = try await scanner.refreshDeduped(.ifExpired, refresh: refresh)
            XCTFail("The deleted credential was reused")
        } catch CloudDriveError.notAuthenticated {}
        let unaffected = try await other.refreshDeduped(.ifExpired, refresh: refresh)
        XCTAssertEqual(unaffected.accessToken, "other")
        let calls = await counter.refreshInputs
        XCTAssertTrue(calls.isEmpty)
    }

    /// Drime 用不会过期的 API 令牌:列一串文件夹只读一次钥匙串(以前每列一个读一次),换了令牌立刻用新的。
    func testListingManyDrimeFoldersReadsTheStoredTokenOnce() async throws {
        let fixture = CloudHTTPFixture(responses: [], responder: { _, _ in
            .init(status: 200, body: Data(#"{"data":[]}"#.utf8))
        })
        let session = fixture.session()
        defer {
            session.invalidateAndCancel()
            fixture.remove()
            _ = CloudTokenManager.deleteStoredCredentials(for: fixture.id)
        }
        let settings = CloudTokenManager(sourceID: fixture.id)
        _ = await settings.saveTokens(.init(accessToken: "first"))
        let source = DrimeSource(sourceID: fixture.id, session: session)
        for folder in 1...8 { _ = try await source.listFiles(at: String(folder)) }
        let reads = await source.helper.tokenManager.storedTokenReadsForTesting
        XCTAssertEqual(reads, 1)
        _ = await settings.saveTokens(.init(accessToken: "second"))
        _ = try await source.listFiles(at: "9")
        XCTAssertEqual(
            fixture.requests.map { $0.value(forHTTPHeaderField: "Authorization") },
            Array(repeating: "Bearer first", count: 8) + ["Bearer second"]
        )
    }

    func testARefreshFinishingAfterReplacementOrDeletionCannotRestoreThePreviousAccount() async throws {
        for replace in [true, false] {
            let id = UUID().uuidString
            defer { _ = CloudTokenManager.deleteStoredCredentials(for: id) }
            let counter = Counter()
            let manager = makeManager(sourceID: id, counter: counter, synced: nil)
            let editor = CloudTokenManager(sourceID: id)
            await seed(manager)
            do {
                _ = try await manager.refreshDeduped(.ifExpired) { _ in
                    if replace { _ = await editor.saveTokens(.init(accessToken: "replacement")) }
                    else { _ = await editor.deleteTokens() }
                    return .init(accessToken: "late", refreshToken: "old-account")
                }
                XCTFail("A superseded refresh returned its old account")
            } catch is CancellationError {}
            let current = await manager.getTokens()
            XCTAssertEqual(current?.accessToken, replace ? "replacement" : nil)
            let propagated = await counter.persisted
            XCTAssertTrue(propagated.isEmpty)
        }
    }

    func testCancelledReaderDoesNotSpendOrCacheItsRefresh() async throws {
        let id = UUID().uuidString
        defer { _ = CloudTokenManager.deleteStoredCredentials(for: id) }
        let counter = Counter()
        let manager = makeManager(sourceID: id, counter: counter, synced: nil)
        await seed(manager)
        let refresh = refresher(counter)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await manager.refreshDeduped(.ifExpired, refresh: refresh)
        }
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError {}
        let calls = await counter.refreshInputs
        XCTAssertTrue(calls.isEmpty)
        let current = await manager.getTokens()
        XCTAssertEqual(current?.accessToken, "a-stale")
    }

    func testAnotherManagerRetriesAnUnpersistedRotationWithoutSpendingItAgain() async throws {
        let id = UUID().uuidString
        defer { _ = CloudTokenManager.deleteStoredCredentials(for: id) }
        let counter = Counter()
        let scanner = makeManager(sourceID: id, counter: counter, synced: nil)
        let player = makeManager(sourceID: id, counter: counter, synced: nil)
        await seed(scanner)
        CloudTokenSourceState.shared(for: id).access {
            $0.finishRotation(.init(accessToken: "new", refreshToken: "rotated"), persisted: false)
        }
        let saved = try await player.refreshDeduped(.ifExpired, refresh: refresher(counter))
        let stored = await scanner.lookupTokens().value
        let refreshes = await counter.refreshInputs
        let propagated = await counter.persisted
        XCTAssertEqual(saved.accessToken, "new")
        XCTAssertEqual(stored?.refreshToken, "rotated")
        XCTAssertEqual(propagated, ["new"])
        XCTAssertTrue(refreshes.isEmpty)
    }

    private func makeManager(
        sourceID: String,
        counter: Counter,
        synced: CloudTokenManager.SyncedTokens?
    ) -> CloudTokenManager {
        CloudTokenManager(
            sourceID: sourceID,
            onRefreshedTokensPersisted: { _, tokens in await counter.persist(tokens.accessToken) },
            syncedTokensProvider: { _ in
                await counter.read()
                try? await Task.sleep(for: .milliseconds(50))
                return synced
            }
        )
    }

    private func seed(_ manager: CloudTokenManager) async {
        let saved = await manager.saveTokens(CloudTokenManager.Tokens(
            accessToken: "a-stale",
            refreshToken: "r-dead",
            expiresAt: Date().addingTimeInterval(-60)
        ))
        XCTAssertTrue(saved)
    }

    /// 只有 r-dead 会被服务端拒绝,别的 refresh_token 换出 a-<那个 token>。
    private func refresher(_ counter: Counter) -> @Sendable (CloudTokenManager.Tokens) async throws -> CloudTokenManager.Tokens {
        { tokens in
            await counter.refreshed(tokens.refreshToken)
            if tokens.refreshToken == "r-dead" { throw CloudDriveError.tokenRefreshFailed("invalid_grant") }
            return CloudTokenManager.Tokens(
                accessToken: "a-from-" + (tokens.refreshToken ?? ""),
                refreshToken: "r-next",
                expiresAt: Date().addingTimeInterval(7200)
            )
        }
    }

    func testDifferentSyncedAccessTokenIsAdoptedWithoutSpendingTheRefreshToken() async throws {
        let sourceID = "synced-adopt-" + UUID().uuidString
        defer { _ = CloudTokenManager.deleteStoredCredentials(for: sourceID) }
        let counter = Counter()
        let manager = makeManager(
            sourceID: sourceID, counter: counter,
            synced: .init(accessToken: "a-synced", refreshToken: "r-synced")
        )
        await seed(manager)
        let tokens = try await manager.refreshDeduped(.ifExpired, refresh: refresher(counter))
        XCTAssertEqual(tokens.accessToken, "a-synced")
        XCTAssertEqual(tokens.refreshToken, "r-synced")
        let refreshInputs = await counter.refreshInputs
        XCTAssertEqual(refreshInputs, ["r-dead"], "the synced refresh token must not be spent")
        let stored = await manager.getTokens()
        XCTAssertEqual(stored?.refreshToken, "r-synced")
        let persisted = await counter.persisted
        XCTAssertEqual(persisted, ["a-synced"])
    }

    func testSyncedRefreshTokenIsUsedOnceWhenThereIsNoNewAccessToken() async throws {
        let sourceID = "synced-refresh-" + UUID().uuidString
        defer { _ = CloudTokenManager.deleteStoredCredentials(for: sourceID) }
        let counter = Counter()
        let manager = makeManager(
            sourceID: sourceID, counter: counter,
            synced: .init(accessToken: nil, refreshToken: "r-synced")
        )
        await seed(manager)
        let tokens = try await manager.refreshDeduped(.force, refresh: refresher(counter))
        XCTAssertEqual(tokens.accessToken, "a-from-r-synced")
        let refreshInputs = await counter.refreshInputs
        XCTAssertEqual(refreshInputs, ["r-dead", "r-synced"])
        let reads = await counter.syncedReads
        XCTAssertEqual(reads, 1)
    }

    func testSameRefreshTokenInTheBundleStillReportsTheFailure() async throws {
        let sourceID = "synced-same-" + UUID().uuidString
        defer { _ = CloudTokenManager.deleteStoredCredentials(for: sourceID) }
        let counter = Counter()
        let manager = makeManager(
            sourceID: sourceID, counter: counter,
            synced: .init(accessToken: "a-other", refreshToken: "r-dead")
        )
        await seed(manager)
        do {
            _ = try await manager.refreshDeduped(.force, refresh: refresher(counter))
            XCTFail("expected the refresh failure")
        } catch CloudDriveError.tokenRefreshFailed {}
        let refreshInputs = await counter.refreshInputs
        XCTAssertEqual(refreshInputs, ["r-dead"])
    }

    func testMissingSyncedTokensStillReportTheFailure() async throws {
        let sourceID = "synced-none-" + UUID().uuidString
        defer { _ = CloudTokenManager.deleteStoredCredentials(for: sourceID) }
        let counter = Counter()
        let manager = makeManager(sourceID: sourceID, counter: counter, synced: nil)
        await seed(manager)
        do {
            _ = try await manager.refreshDeduped(.force, refresh: refresher(counter))
            XCTFail("expected the refresh failure")
        } catch CloudDriveError.tokenRefreshFailed {}
        let reads = await counter.syncedReads
        XCTAssertEqual(reads, 1)
        let persisted = await counter.persisted
        XCTAssertTrue(persisted.isEmpty)
    }

    func testConcurrentRejectionsReadTheBundleOnce() async throws {
        let sourceID = "synced-concurrent-" + UUID().uuidString
        defer { _ = CloudTokenManager.deleteStoredCredentials(for: sourceID) }
        let counter = Counter()
        let first = makeManager(
            sourceID: sourceID, counter: counter,
            synced: .init(accessToken: nil, refreshToken: "r-synced")
        )
        let second = makeManager(
            sourceID: sourceID, counter: counter,
            synced: .init(accessToken: nil, refreshToken: "r-synced")
        )
        await seed(first)
        let refresh = refresher(counter)
        async let a = first.refreshDeduped(.ifExpired, refresh: refresh)
        async let b = second.refreshDeduped(.ifExpired, refresh: refresh)
        let (ta, tb) = try await (a, b)
        XCTAssertEqual(ta.accessToken, tb.accessToken)
        let reads = await counter.syncedReads
        XCTAssertEqual(reads, 1)
        let refreshInputs = await counter.refreshInputs
        XCTAssertEqual(refreshInputs, ["r-dead", "r-synced"])
    }
}
