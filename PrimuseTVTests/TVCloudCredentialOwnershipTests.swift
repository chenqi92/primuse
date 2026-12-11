#if os(tvOS)
import Foundation
import os
import PrimuseKit
import XCTest
@testable import PrimuseTV

/// 电视上网盘令牌的两条链:手机经凭据包同步来的共用链,和在这台电视上登录得到的自有链。
@MainActor
final class TVCloudCredentialOwnershipTests: XCTestCase {
    private var sourceIDs: [String] = []

    override func tearDown() async throws {
        for id in sourceIDs {
            CloudCredentialOwnership.setOwnsChain(false, sourceID: id)
            _ = CloudTokenManager.deleteStoredCredentials(for: id)
        }
        sourceIDs = []
        CloudTokenSyncHooks.install(nil)
        TVCloudCredentialSyncSource.setTestPuller(nil)
        _ = TVCredentialStore.clearPairedBundle()
        try await super.tearDown()
    }

    private func makeSource(type: MusicSourceType = .baiduPan) -> MusicSource {
        let id = "tv-owned-" + UUID().uuidString
        sourceIDs.append(id)
        return MusicSource(id: id, name: "Drive", type: type, authType: .oauth)
    }

    private func bundle(for source: MusicSource) -> CredentialBundle {
        CredentialBundle(entries: [
            source.id: CredentialEntry(token: "bundle-access", refreshToken: "bundle-refresh", clientID: "cid"),
        ])
    }

    private func saveDeviceTokens(_ source: MusicSource, access: String, refresh: String) async {
        let saved = await CloudTokenManager(sourceID: source.id).saveTokens(
            CloudTokenManager.Tokens(accessToken: access, refreshToken: refresh)
        )
        XCTAssertTrue(saved)
    }

    func testSharedChainKeepsTheBundleFirst() async {
        let source = makeSource()
        await saveDeviceTokens(source, access: "keychain-access", refresh: "keychain-refresh")
        let credential = TVCredentialStore.credential(for: source, bundle: bundle(for: source))
        XCTAssertEqual(credential.token, "bundle-access")
        XCTAssertEqual(credential.refreshToken, "bundle-refresh")
    }

    func testChainSignedInOnThisTVWinsOverTheBundle() async {
        let source = makeSource()
        CloudCredentialOwnership.setOwnsChain(true, sourceID: source.id)
        await saveDeviceTokens(source, access: "device-access", refresh: "device-refresh")
        let credential = TVCredentialStore.credential(for: source, bundle: bundle(for: source))
        XCTAssertEqual(credential.token, "device-access")
        XCTAssertEqual(credential.refreshToken, "device-refresh")
        XCTAssertEqual(credential.clientID, "cid")

        let shared = TVCredentialStore.credential(for: source, bundle: bundle(for: source), ignoringDeviceChain: true)
        XCTAssertEqual(shared.refreshToken, "bundle-refresh")
    }

    func testDeviceOwnedChainWithoutLocalTokensStillUsesTheBundle() {
        let source = makeSource()
        CloudCredentialOwnership.setOwnsChain(true, sourceID: source.id)
        let credential = TVCredentialStore.credential(for: source, bundle: bundle(for: source))
        XCTAssertEqual(credential.refreshToken, "bundle-refresh")
    }

    func testRejectedDeviceChainFallsBackToTheSyncedChainOnce() async throws {
        let source = makeSource()
        let store = try makeStore()
        store.credentialBundle = bundle(for: source)
        CloudCredentialOwnership.setOwnsChain(true, sourceID: source.id)
        await saveDeviceTokens(source, access: "device-access", refresh: "device-refresh")

        let retry = await TVCloudCredentialRecovery.credentialForRetry(source: source, store: store)
        XCTAssertEqual(retry.refreshToken, "bundle-refresh")
        XCTAssertFalse(CloudCredentialOwnership.ownsChain(sourceID: source.id))
    }

    func testConnectorRefreshUpdatesTheBundleCopyOnlyForTheSharedChain() async throws {
        let source = makeSource()
        let store = try makeStore()
        store.credentialBundle = bundle(for: source)

        CloudCredentialOwnership.setOwnsChain(true, sourceID: source.id)
        store.connectorRefreshedCloudTokens(
            sourceID: source.id,
            tokens: CloudTokenManager.Tokens(accessToken: "device-next", refreshToken: "device-next-refresh")
        )
        XCTAssertEqual(store.credentialBundle?.entries[source.id]?.refreshToken, "bundle-refresh")

        CloudCredentialOwnership.setOwnsChain(false, sourceID: source.id)
        let synced = store.syncedCloudTokens(for: source.id)
        XCTAssertEqual(synced?.refreshToken, "bundle-refresh")
    }

    func testTokenManagerAdoptsTheBundleCopyAfterTheDeviceChainIsRejected() async throws {
        let source = makeSource()
        let store = try makeStore()
        store.credentialBundle = bundle(for: source)
        // 和 `installCloudTokenSyncHooks` 同样的取包与改归属,只是不往 iCloud 回写。
        CloudTokenSyncHooks.install(.init(
            syncedTokens: { id in await store.syncedCloudTokens(for: id) },
            syncedTokensAdopted: { id in CloudCredentialOwnership.setOwnsChain(false, sourceID: id) },
            refreshedTokensPersisted: { _, _ in }
        ))
        CloudCredentialOwnership.setOwnsChain(true, sourceID: source.id)
        await saveDeviceTokens(source, access: "device-access", refresh: "device-dead")

        let manager = CloudTokenManager(sourceID: source.id)
        let tokens = try await manager.refreshDeduped(.force) { tokens in
            if tokens.refreshToken == "device-dead" { throw CloudDriveError.tokenRefreshFailed("invalid_grant") }
            return CloudTokenManager.Tokens(accessToken: "fresh", refreshToken: "next")
        }
        XCTAssertEqual(tokens.accessToken, "bundle-access", "a different synced access token is adopted as is")
        XCTAssertFalse(CloudCredentialOwnership.ownsChain(sourceID: source.id))
    }

    func testPan115RefreshTokenOnlyCredentialWithoutClientIDIsUsableAndEditableOnTV() throws {
        let source = makeSource(type: .pan115)
        XCTAssertTrue(TVSourceEditPolicy.canEdit(source))

        let store = try makeStore()
        try store.sourcesStore.addDurably(source)
        store.credentialBundle = CredentialBundle(entries: [
            source.id: CredentialEntry(token: nil, refreshToken: "iphone-115-rt", clientID: nil),
        ])

        let mapped = store.map(source)
        XCTAssertEqual(mapped.playability, .ok)
        XCTAssertEqual(mapped.status, .connected)
    }

    func testIndependentCredentialSnapshotRefreshUpdatesTVBundleAndRecordsChangeTag() async throws {
        let source = makeSource(type: .pan115)
        let store = try makeStore()
        try store.sourcesStore.addDurably(source)
        store.sourceAuthenticationFailures.insert(source.id)

        // 拉取闭包是 @Sendable 的,记下的标签放进带锁的容器。
        let observedTags = OSAllocatedUnfairLock<[String?]>(initialState: [])
        TVCloudCredentialSyncSource.setTestPuller { installedTag in
            observedTags.withLock { $0.append(installedTag) }
            if installedTag == "cred-tag-2" { return .unchanged }
            return .updated(
                bundle: CredentialBundle(entries: [
                    source.id: CredentialEntry(token: "115-access-v2", refreshToken: "115-rt-v2"),
                ]),
                changeTag: "cred-tag-2"
            )
        }

        let updated = await store.refreshCloudCredentialsIfNeeded()
        XCTAssertTrue(updated)
        XCTAssertEqual(store.credentialBundle?.entries[source.id]?.refreshToken, "115-rt-v2")
        XCTAssertFalse(store.sourceAuthenticationFailures.contains(source.id))

        let second = await store.refreshCloudCredentialsIfNeeded()
        XCTAssertFalse(second)
        XCTAssertEqual(observedTags.withLock { $0 }, [nil, "cred-tag-2"])
    }

    func testSharedChainRejectedRefreshPullsRotatedPan115TokenFromCloudSnapshot() async throws {
        let source = makeSource(type: .pan115)
        let store = try makeStore()
        try store.sourcesStore.addDurably(source)
        store.credentialBundle = CredentialBundle(entries: [
            source.id: CredentialEntry(token: "stale-access", refreshToken: "stale-rt"),
        ])
        await saveDeviceTokens(source, access: "stale-access", refresh: "stale-rt")

        TVCloudCredentialSyncSource.setTestPuller { _ in
            .updated(
                bundle: CredentialBundle(entries: [
                    source.id: CredentialEntry(token: "iphone-rotated-access", refreshToken: "iphone-rotated-rt"),
                ]),
                changeTag: "cred-tag-3"
            )
        }
        store.installCloudTokenSyncHooks()

        let manager = CloudTokenManager(sourceID: source.id, onRefreshedTokensPersisted: { _, _ in })
        let tokens = try await manager.refreshDeduped(.force) { candidate in
            if candidate.refreshToken == "stale-rt" {
                throw CloudDriveError.tokenRefreshFailed("consumed")
            }
            return CloudTokenManager.Tokens(accessToken: "fresh-access", refreshToken: "fresh-rt")
        }
        XCTAssertEqual(tokens.accessToken, "iphone-rotated-access")
        XCTAssertEqual(tokens.refreshToken, "iphone-rotated-rt")
    }

    func testPersistPan115RefreshTokenExchangeMarksDeviceOwnedChain() async {
        let source = makeSource(type: .pan115)
        let saved = await TVCloudConnectorFactory.persistPan115RefreshTokenExchange(
            sourceID: source.id,
            tokens: CloudTokenManager.Tokens(accessToken: "tv-115-access", refreshToken: "tv-115-rt")
        )
        XCTAssertTrue(saved)
        XCTAssertTrue(CloudCredentialOwnership.ownsChain(sourceID: source.id))
        let stored = await CloudTokenManager(sourceID: source.id).getTokens()
        XCTAssertEqual(stored?.refreshToken, "tv-115-rt")
    }

    private func makeStore() throws -> TVStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVCloudCredentialOwnershipTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = "TVCloudCredentialOwnershipTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }
        return TVStore(
            sourcesStore: SourcesStore(storageDirectoryURL: directory),
            library: MusicLibrary(storageDirectory: directory),
            defaults: defaults,
            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        )
    }
}
#endif
