#if os(tvOS)
import Foundation
import os
import PrimuseKit
import Security
import XCTest
@testable import PrimuseTV

@MainActor
final class TVCloudSafetyRegressionTests: XCTestCase {
    override func tearDown() async throws {
        TVStore.setRecentlyDeletedClearHooksForTesting(nil)
        _ = TVCredentialStore.clearPairedBundle()
        try await super.tearDown()
    }

    // MARK: - TV-15 Caches purge recovery ignores stale UserDefaults snapshot tags / LAN dates

    func testCloudSnapshotDispositionInstallsAfterCachesPurgeDespiteStaleUserDefaults() async throws {
        let store = try makeStore()
        await store.library.whenReady()
        let now = Date()
        store.defaults.set("tag-same", forKey: TVStore.installedCloudSnapshotTagKey)
        store.defaults.set(now, forKey: TVStore.lastLANInstallKey)

        // With empty catalog (post Library/Caches purge), stale UserDefaults must NOT block install.
        XCTAssertFalse(store.hasLocalCatalogForSnapshotGate)
        XCTAssertEqual(
            store.cloudSnapshotInstallDisposition(
                cloudChangeTag: "tag-same",
                cloudModifiedAt: now.addingTimeInterval(-3600)
            ),
            .install
        )

        // Once a real library is present, matching tag or newer LAN transfer skips reinstall cleanly.
        let source = MusicSource(id: "s-real", name: "NAS", type: .smb, host: "192.168.1.5")
        try store.sourcesStore.addDurably(source)
        store.library.addSongs([
            Song(id: "song-real", title: "Track", fileFormat: .flac, filePath: "/a.flac", sourceID: source.id),
        ])
        _ = await store.library.persistNowAndWait()
        await store.library.waitForCatalogMirror()
        XCTAssertTrue(store.hasLocalCatalogForSnapshotGate)
        XCTAssertEqual(
            store.cloudSnapshotInstallDisposition(
                cloudChangeTag: "tag-same",
                cloudModifiedAt: now.addingTimeInterval(60)
            ),
            .alreadyInstalled
        )
        XCTAssertEqual(
            store.cloudSnapshotInstallDisposition(
                cloudChangeTag: "tag-different",
                cloudModifiedAt: now.addingTimeInterval(-3600)
            ),
            .olderThanLANTransfer
        )
    }

    // MARK: - TV-32 Recently Deleted safety

    func testClearRecentlyDeletedPreservesKeychainAndCatalogWhenPairedBundleSaveFails() async throws {
        let fixture = try await makeRecentlyDeletedFixture(sourceID: "src-bundle-fail", deletedElsewhere: true)
        defer { fixture.cleanup() }
        let store = fixture.store()
        await fixture.library.whenReady()

        let deletedKeychainIDs = OSAllocatedUnfairLock<[String]>(initialState: [])
        var hooks = TVRecentlyDeletedClearHooks()
        hooks.loadPairedBundle = {
            CredentialBundle(entries: ["src-bundle-fail": CredentialEntry(username: "u", password: "p")])
        }
        hooks.savePairedBundle = { _ in false }
        hooks.deleteKeychain = { id, _ in
            deletedKeychainIDs.withLock { $0.append(id) }
            return true
        }
        TVStore.setRecentlyDeletedClearHooksForTesting(hooks)

        let result = await store.clearRecentlyDeletedSources()
        XCTAssertEqual(result.cleared, 0)
        XCTAssertEqual(result.failed, 1)
        XCTAssertTrue(deletedKeychainIDs.withLock { $0 }.isEmpty,
                      "Keychain must NOT be deleted when savePairedBundle fails")
        XCTAssertNotNil(fixture.library.storedSong(id: "song-src-bundle-fail"),
                        "Catalog must remain intact when savePairedBundle fails")
        XCTAssertTrue(store.recentlyDeletedClearMarks.isEmpty)
    }

    func testClearRecentlyDeletedSkipsConcurrentlyRestoredSourceAndPreservesItsKeychain() async throws {
        let fixture = try await makeRecentlyDeletedFixture(sourceID: "src-restored", deletedElsewhere: false)
        defer { fixture.cleanup() }
        let store = fixture.store()
        await fixture.library.whenReady()

        let storedPaired = OSAllocatedUnfairLock<CredentialBundle>(
            initialState: CredentialBundle(entries: ["src-restored": CredentialEntry(username: "u", password: "p")])
        )
        let deletedKeychainIDs = OSAllocatedUnfairLock<[String]>(initialState: [])
        var hooks = TVRecentlyDeletedClearHooks()
        hooks.loadPairedBundle = { storedPaired.withLock { $0 } }
        hooks.savePairedBundle = { bundle in
            storedPaired.withLock { $0 = bundle }
            return true
        }
        hooks.afterPairedBundleSaved = {
            // Simulate user tapping Restore while paired-bundle I/O awaited.
            store.restoreSource("src-restored")
        }
        hooks.deleteKeychain = { id, _ in
            deletedKeychainIDs.withLock { $0.append(id) }
            return true
        }
        TVStore.setRecentlyDeletedClearHooksForTesting(hooks)

        let result = await store.clearRecentlyDeletedSources()
        XCTAssertEqual(result.cleared, 0)
        XCTAssertTrue(deletedKeychainIDs.withLock { $0 }.isEmpty,
                      "Restored source must NOT have its Keychain credentials deleted")
        XCTAssertNotNil(fixture.library.storedSong(id: "song-src-restored"),
                        "Restored source must keep its catalog songs")
        XCTAssertNil(store.recentlyDeletedClearMarks["src-restored"],
                     "Restored source must NOT receive a ClearedSourceMark")
        XCTAssertEqual(storedPaired.withLock { $0 }.entries["src-restored"]?.password, "p",
                       "Restored source entry must be rolled back into paired bundle")
    }

    func testClearRecentlyDeletedPreservesKeychainWhenLibraryPersistFails() async throws {
        let fixture = try await makeRecentlyDeletedFixture(sourceID: "src-persist-fail", deletedElsewhere: true)
        defer { fixture.cleanup() }
        let store = fixture.store()
        await fixture.library.whenReady()

        let storedPaired = OSAllocatedUnfairLock<CredentialBundle>(
            initialState: CredentialBundle(entries: ["src-persist-fail": CredentialEntry(username: "u", password: "p")])
        )
        let deletedKeychainIDs = OSAllocatedUnfairLock<[String]>(initialState: [])
        var hooks = TVRecentlyDeletedClearHooks()
        hooks.loadPairedBundle = { storedPaired.withLock { $0 } }
        hooks.savePairedBundle = { bundle in
            storedPaired.withLock { $0 = bundle }
            return true
        }
        hooks.overridePersistLibrary = { false }
        hooks.deleteKeychain = { id, _ in
            deletedKeychainIDs.withLock { $0.append(id) }
            return true
        }
        TVStore.setRecentlyDeletedClearHooksForTesting(hooks)

        let result = await store.clearRecentlyDeletedSources()
        XCTAssertEqual(result.cleared, 0)
        XCTAssertEqual(result.failed, 1)
        XCTAssertTrue(deletedKeychainIDs.withLock { $0 }.isEmpty)
        XCTAssertTrue(store.recentlyDeletedClearMarks.isEmpty)
        XCTAssertEqual(storedPaired.withLock { $0 }.entries["src-persist-fail"]?.password, "p")
    }

    // MARK: - 01:P1-8 Relay provenance & Caches purge paired-bundle recovery

    func testCloudCredentialUpdateWithNilRelayPreservesLANPairedRelay() throws {
        let store = try makeStore()
        let lanRelay = RelayEndpoint(host: "192.168.1.44", port: 51515, token: "lan-relay-token")
        let lanBundle = CredentialBundle(
            entries: ["s1": CredentialEntry(username: "u", password: "p")],
            relay: lanRelay
        )
        XCTAssertTrue(store.mergeCredentialBundle(lanBundle, persistAsPaired: true))
        XCTAssertEqual(store.credentialBundle?.relay, lanRelay)

        // Mac uploads a cloud credential snapshot with `relay == nil`.
        let cloudBundle = CredentialBundle(
            entries: ["s2": CredentialEntry(username: "u2", password: "p2")],
            relay: nil
        )
        XCTAssertTrue(store.applyIncomingCloudCredentialBundle(cloudBundle, changeTag: "tag-cloud-1"))
        XCTAssertEqual(store.credentialBundle?.relay, lanRelay,
                       "Cloud snapshot with nil relay must not wipe a LAN-paired iPhone relay")
    }

    func testPairedBundleReferenceSurvivesCachesFileEviction() throws {
        let bundle = CredentialBundle(entries: ["s-cache": CredentialEntry(username: "u", password: "pw")])
        let reference = try XCTUnwrap(TVCredentialStore.stagePairedBundle(bundle))
        TVCredentialStore.persistActivePairedBundleReference(reference)
        // Simulate tvOS purging Library/Caches/Primuse/paired-credential-reference.json.
        try? FileManager.default.removeItem(at: TVCredentialStore.pairedBundleReferenceURL)
        let loaded = TVCredentialStore.loadPairedBundle()
        XCTAssertEqual(loaded?.entries["s-cache"]?.password, "pw")
    }

    func testMissingLocalBundleClearsLastLANCredentialInstallGateForCloudRecovery() throws {
        let store = try makeStore()
        store.defaults.set(Date(), forKey: TVStore.lastLANCredentialInstallKey)
        _ = TVCredentialStore.clearPairedBundle()
        store.credentialBundle = nil
        XCTAssertNil(store.lastLANCredentialInstallAt,
                     "Stale UserDefaults timestamp must not block cloud credential recovery when no local bundle exists")
    }

    // MARK: - TV-17 Google Drive Personal OAuth Client on tvOS

    func testGoogleDrivePersonalClientTakesPrecedenceOverBuiltInClientOnTV() async {
        let sourceID = "tv-gdrive-personal-\(UUID().uuidString)"
        defer { _ = CloudTokenManager.deleteStoredCredentials(for: sourceID) }
        let manager = CloudTokenManager(sourceID: sourceID)

        // Seed an older built-in credential first to verify upgrade/override behavior.
        await manager.saveAppCredentials(.init(clientId: "old-builtin-client", clientSecret: nil))
        let personal = SourceCredential(
            token: "at",
            refreshToken: "rt",
            clientID: "my-personal-client.apps.googleusercontent.com",
            clientSecret: "GOCSPX-my-secret"
        )
        await TVCloudConnectorFactory.seedKeychainIfNeeded(
            sourceID: sourceID,
            type: .googleDrive,
            credential: personal
        )
        let stored = await manager.getAppCredentials()
        XCTAssertEqual(stored?.clientId, "my-personal-client.apps.googleusercontent.com")
        XCTAssertEqual(stored?.clientSecret, "GOCSPX-my-secret")
    }

    // MARK: - 01:P1-2 Cross-Apple-ID OAuth isolation in TVCredentialStore.saveOAuthRefresh

    func testSaveOAuthRefreshNeverMergesLocalTransferredTokenIntoSynchronizableItem() throws {
        struct StoreKey: Hashable {
            let service: String
            let account: String
            let synchronizable: Bool
        }
        struct StoreEntry {
            var data: Data
            var marker: Data?
        }
        final class FakeKeychain: @unchecked Sendable {
            let lock = NSLock()
            var items: [StoreKey: StoreEntry] = [:]

            func driver() -> CredentialKeychain.TestDriver {
                CredentialKeychain.TestDriver(
                    copy: { [self] query, _ in
                        lock.lock(); defer { lock.unlock() }
                        guard let service = query[kSecAttrService as String] as? String,
                              let account = query[kSecAttrAccount as String] as? String else { return (errSecParam, nil) }
                        let sync = (query[kSecAttrSynchronizable as String] as? Bool) ?? false
                        guard let entry = items[StoreKey(service: service, account: account, synchronizable: sync)] else {
                            return (errSecItemNotFound, nil)
                        }
                        if query[kSecReturnAttributes as String] as? Bool == true {
                            var dict: [String: Any] = [
                                kSecAttrAccount as String: account,
                                kSecValueData as String: entry.data,
                            ]
                            if let marker = entry.marker { dict[kSecAttrGeneric as String] = marker }
                            return (errSecSuccess, dict as NSDictionary)
                        }
                        return (errSecSuccess, entry.data as NSData)
                    },
                    add: { [self] query in
                        lock.lock(); defer { lock.unlock() }
                        guard let service = query[kSecAttrService as String] as? String,
                              let account = query[kSecAttrAccount as String] as? String,
                              let data = query[kSecValueData as String] as? Data else { return errSecParam }
                        let sync = (query[kSecAttrSynchronizable as String] as? Bool) ?? false
                        let key = StoreKey(service: service, account: account, synchronizable: sync)
                        if items[key] != nil { return errSecDuplicateItem }
                        items[key] = StoreEntry(data: data, marker: query[kSecAttrGeneric as String] as? Data)
                        return errSecSuccess
                    },
                    update: { [self] query, values in
                        lock.lock(); defer { lock.unlock() }
                        guard let service = query[kSecAttrService as String] as? String,
                              let account = query[kSecAttrAccount as String] as? String else { return errSecParam }
                        let sync = (query[kSecAttrSynchronizable as String] as? Bool) ?? false
                        let key = StoreKey(service: service, account: account, synchronizable: sync)
                        guard var entry = items[key] else { return errSecItemNotFound }
                        if let data = values[kSecValueData as String] as? Data { entry.data = data }
                        if let marker = values[kSecAttrGeneric as String] as? Data { entry.marker = marker }
                        items[key] = entry
                        return errSecSuccess
                    },
                    delete: { [self] query in
                        lock.lock(); defer { lock.unlock() }
                        guard let service = query[kSecAttrService as String] as? String,
                              let account = query[kSecAttrAccount as String] as? String else { return errSecParam }
                        let sync = (query[kSecAttrSynchronizable as String] as? Bool) ?? false
                        let key = StoreKey(service: service, account: account, synchronizable: sync)
                        return items.removeValue(forKey: key) != nil ? errSecSuccess : errSecItemNotFound
                    }
                )
            }
        }

        let fake = FakeKeychain()
        let service = CloudTokenManager.serviceName

        try CredentialKeychain.withTestDriver(fake.driver()) {
            // Case 1: Even when an unmarked local item exists alongside a synchronizable item,
            // `saveOAuthRefresh(..., synchronizable: true)` must seed `existing` strictly from
            // `synchronizable: true` and NEVER merge the local item's refreshToken or extra fields.
            let sourceA = "tv-p12-unmarked-\(UUID().uuidString)"
            let accountA = CloudCredentialStorageKeyPolicy.tokenKey(sourceID: sourceA)
            let syncKeyA = StoreKey(service: service, account: accountA, synchronizable: true)
            let localKeyA = StoreKey(service: service, account: accountA, synchronizable: false)
            fake.items[syncKeyA] = StoreEntry(
                data: try JSONEncoder().encode(CloudTokenManager.Tokens(
                    accessToken: "sync-b-at",
                    refreshToken: "sync-b-rt",
                    extra: ["drive_id": "drive-b"]
                ))
            )
            fake.items[localKeyA] = StoreEntry(
                data: try JSONEncoder().encode(CloudTokenManager.Tokens(
                    accessToken: "local-a-at",
                    refreshToken: "local-a-rt",
                    extra: ["drive_id": "drive-a", "leaked_key": "apple-id-a"]
                ))
            )

            let partialRefresh = CloudCredentialRefresh(
                credential: SourceCredential(token: "sync-b-at-2", refreshToken: nil, extra: [:]),
                expiresAt: nil,
                tokenType: nil
            )
            XCTAssertTrue(TVCredentialStore.saveOAuthRefresh(
                sourceID: sourceA,
                refresh: partialRefresh,
                synchronizable: true
            ))
            let savedSyncA = try JSONDecoder().decode(
                CloudTokenManager.Tokens.self,
                from: try XCTUnwrap(fake.items[syncKeyA]?.data)
            )
            XCTAssertEqual(savedSyncA.accessToken, "sync-b-at-2")
            XCTAssertEqual(savedSyncA.refreshToken, "sync-b-rt",
                           "Synchronizable refresh must preserve Apple ID B's refreshToken, not Apple ID A's local one")
            XCTAssertEqual(savedSyncA.extra, ["drive_id": "drive-b"],
                           "Synchronizable refresh must not merge Apple ID A's local extra fields")

            // Case 2: LAN-transferred OAuth item (`transferred: true`) stays local-only even if
            // `saveOAuthRefresh(..., synchronizable: true)` is subsequently invoked on refresh.
            let sourceB = "tv-p12-lan-\(UUID().uuidString)"
            let accountB = CloudCredentialStorageKeyPolicy.tokenKey(sourceID: sourceB)
            let syncKeyB = StoreKey(service: service, account: accountB, synchronizable: true)
            let localKeyB = StoreKey(service: service, account: accountB, synchronizable: false)
            let appleIDBData = try JSONEncoder().encode(CloudTokenManager.Tokens(
                accessToken: "id-b-at",
                refreshToken: "id-b-rt",
                extra: ["drive_id": "drive-b"]
            ))
            fake.items[syncKeyB] = StoreEntry(data: appleIDBData)

            XCTAssertTrue(TVCredentialStore.syncIncomingOAuthCredential(
                sourceID: sourceB,
                sourceType: .baiduPan,
                entry: CredentialEntry(token: "phone-a-at", refreshToken: "phone-a-rt"),
                synchronizable: false,
                transferred: true
            ))
            XCTAssertEqual(fake.items[localKeyB]?.marker, KeychainService.transferredSecretMarker)
            XCTAssertFalse(TVCredentialStore.hasSynchronizableOAuthCredential(sourceID: sourceB),
                           "LAN-transferred local OAuth must suppress synchronizable ownership heuristic")

            let lanRefresh = CloudCredentialRefresh(
                credential: SourceCredential(token: "phone-a-at-2", refreshToken: "phone-a-rt-2"),
                expiresAt: nil,
                tokenType: nil
            )
            XCTAssertTrue(TVCredentialStore.saveOAuthRefresh(
                sourceID: sourceB,
                refresh: lanRefresh,
                synchronizable: true
            ))
            XCTAssertEqual(fake.items[syncKeyB]?.data, appleIDBData,
                           "Refreshing a LAN-transferred OAuth token must NEVER overwrite Apple ID B's synchronizable item")
            XCTAssertEqual(fake.items[localKeyB]?.marker, KeychainService.transferredSecretMarker)
            let updatedLocalB = try JSONDecoder().decode(
                CloudTokenManager.Tokens.self,
                from: try XCTUnwrap(fake.items[localKeyB]?.data)
            )
            XCTAssertEqual(updatedLocalB.refreshToken, "phone-a-rt-2")
        }
    }

    // MARK: - 01:P1-10 tvOS Palveni Connect dead loopback recovery

    func testTVPalveniConnectDirectoryListerInvalidatesDeadLoopbackPortAndRetries() async throws {
        let binding = PalveniConnectBinding(
            controlURL: "https://connect.example",
            nodeID: "node-1",
            nodeName: "Home",
            serviceID: "svc-1",
            serviceName: "NAS",
            scheme: "http"
        )
        var source = MusicSource(id: "tv-pc-1", name: "NAS", type: .webdav, host: "10.0.0.5", port: 5005)
        source.palveniConnect = binding
        let candidate = SourceConnectionCandidate(kind: .palveniConnect, endpoint: nil)

        actor FakePorts: PalveniConnectPortProvider {
            private var nextPort: UInt16 = 41001
            private(set) var invalidated: [UInt16] = []
            func loopbackPort(for binding: PalveniConnectBinding) async throws -> UInt16 { nextPort }
            func invalidateLoopbackPort(_ port: UInt16, for binding: PalveniConnectBinding) async {
                invalidated.append(port)
                nextPort = 41002
            }
        }
        actor FakeLister: TVClosableDirectoryLister {
            let port: Int
            let onClose: @Sendable () async -> Void
            init(port: Int, onClose: @escaping @Sendable () async -> Void) {
                self.port = port
                self.onClose = onClose
            }
            func close() async { await onClose() }
            func list(_ path: String) async throws -> [TVDirEntry] {
                if port == 41001 { throw URLError(.cannotConnectToHost) }
                return [TVDirEntry(name: "song.flac", isDir: false, size: 123, path: "/song.flac")]
            }
        }

        let ports = FakePorts()
        let closedPorts = OSAllocatedUnfairLock<[Int]>(initialState: [])
        let lister = TVPalveniConnectDirectoryLister(source: source, candidate: candidate, ports: ports) { resolved in
            let p = resolved.port ?? 0
            return FakeLister(port: p) {
                closedPorts.withLock { $0.append(p) }
            }
        }

        let entries = try await lister.list("/")
        XCTAssertEqual(entries.map(\.name), ["song.flac"])
        let invalidated = await ports.invalidated
        XCTAssertEqual(invalidated, [41001])
        XCTAssertEqual(closedPorts.withLock { $0 }, [41001])
    }

    // MARK: - 01:P1-12 TVConfigServer AAD & replay protection

    func testTVConfigServerRejectsReplayedCiphertextAndCrossStageReplay() throws {
        let server = TVConfigServer()
        let activeKey = LANSyncCrypto.randomKey()
        server.setPairingKeyForTesting(activeKey)

        let seq = "seq-1"
        let sourcesAAD = LANSyncRequestAuthentication.associatedData(path: "/v2/sources", sequence: seq)
        let body = try XCTUnwrap(LANSyncCrypto.seal(Data(#"{"sourcesGz":"AQ=="}"#.utf8), key: activeKey, authenticating: sourcesAAD))
        let headers = ["x-primuse-seq": seq]

        // 1. Cross-stage replay to `/v2/finish` must fail AAD check.
        XCTAssertNil(server.openAuthenticatedBody(body, path: "/v2/finish", headers: headers))
        // 2. First valid delivery to `/v2/sources` succeeds.
        XCTAssertNotNil(server.openAuthenticatedBody(body, path: "/v2/sources", headers: headers))
        // 3. Replay of identical ciphertext/nonce must be rejected.
        XCTAssertNil(server.openAuthenticatedBody(body, path: "/v2/sources", headers: headers))
    }

    // MARK: - Fixtures

    private struct RecentlyDeletedFixture {
        let directory: URL
        let defaults: UserDefaults
        let defaultsName: String
        let sources: SourcesStore
        let library: MusicLibrary

        @MainActor func store() -> TVStore {
            TVStore(sourcesStore: sources, library: library, defaults: defaults,
                    sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        }

        func cleanup() {
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func makeRecentlyDeletedFixture(sourceID: String, deletedElsewhere: Bool) async throws -> RecentlyDeletedFixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVCloudSafety-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var source = MusicSource(id: sourceID, name: sourceID, type: .smb, host: "192.168.1.99")
        if deletedElsewhere {
            source.isDeleted = true
            source.deletedAt = Date().addingTimeInterval(-35 * 86_400)
            source.modifiedAt = source.deletedAt ?? Date()
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([source]).write(to: directory.appendingPathComponent("sources.json"))
        let defaultsName = "TVCloudSafety.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        if !deletedElsewhere { defaults.set([sourceID], forKey: "tv.removedSourceIDs") }
        let library = MusicLibrary(storageDirectory: directory)
        library.addSongs([
            Song(id: "song-\(sourceID)", title: "Track", fileFormat: .mp3, filePath: "/Music/\(sourceID).mp3", sourceID: sourceID),
        ])
        _ = await library.persistNowAndWait()
        await library.waitForCatalogMirror()
        return RecentlyDeletedFixture(
            directory: directory, defaults: defaults, defaultsName: defaultsName,
            sources: SourcesStore(storageDirectoryURL: directory), library: library
        )
    }

    private func makeStore() throws -> TVStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVCloudSafetyStore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = "TVCloudSafetyStore.\(UUID().uuidString)"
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
