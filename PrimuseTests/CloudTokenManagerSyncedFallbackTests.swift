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
