import CloudKit
import Foundation
import PrimuseKit
import Security
import XCTest
@testable import Primuse

@MainActor
final class CloudSyncSafetyRegressionTests: XCTestCase {
    // MARK: - 01:P0-1 CloudAccountMigrationService

    func testCloudAccountMigrationNeverMergesUnidentifiedSourcesSharingRootOrPathSignature() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CloudMigrationP01-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func makeOAuthSource(id: String, type: MusicSourceType, dirs: [String]) -> MusicSource {
            var source = MusicSource(id: id, name: id, type: type, authType: .oauth)
            source.extraConfig = MusicSource.encodeScannedDirectories(dirs, into: nil, type: type)
            return source
        }

        let sources = [
            makeOAuthSource(id: "db-a", type: .dropbox, dirs: ["/Music"]),
            makeOAuthSource(id: "db-b", type: .dropbox, dirs: ["/Music"]),
            makeOAuthSource(id: "gd-a", type: .googleDrive, dirs: ["root"]),
            makeOAuthSource(id: "gd-b", type: .googleDrive, dirs: ["root"]),
            makeOAuthSource(id: "u115-a", type: .pan115, dirs: ["0"]),
            makeOAuthSource(id: "u115-b", type: .pan115, dirs: ["0"]),
        ]
        let sourcesStore = SourcesStore(storageDirectoryURL: dir)
        for source in sources { try sourcesStore.addDurably(source) }
        let library = MusicLibrary(storageDirectory: dir)
        await library.whenReady()
        library.addSongs(sources.map {
            Song(id: "song-\($0.id)", title: $0.id, fileFormat: .flac, filePath: "/Music/\($0.id).flac", sourceID: $0.id)
        })
        _ = await library.persistNowAndWait()
        await library.waitForCatalogMirror()

        let sourceManager = SourceManager(sourcesProvider: { [] })

        // Transient offline errors AND dead-credential errors must never merge by folder signature.
        let stats = await CloudAccountMigrationService.run(
            sourcesStore: sourcesStore,
            sourceManager: sourceManager,
            library: library,
            identify: { source in
                if source.type == .dropbox {
                    throw URLError(.notConnectedToInternet)
                }
                throw CloudDriveError.notAuthenticated
            }
        )

        XCTAssertEqual(stats.examined, 6)
        XCTAssertEqual(stats.failed, 6)
        XCTAssertEqual(stats.merged, 0)
        XCTAssertEqual(stats.songsRepointed, 0)
        XCTAssertEqual(sourcesStore.sources.count, 6, "Every unidentified source must survive without soft-delete")
        XCTAssertTrue(sourcesStore.allSources.allSatisfy { !$0.isDeleted })
        XCTAssertEqual(library.storedSong(id: "song-db-b")?.sourceID, "db-b")
        XCTAssertEqual(library.storedSong(id: "song-gd-b")?.sourceID, "gd-b")
        XCTAssertEqual(library.storedSong(id: "song-u115-b")?.sourceID, "u115-b")

        // Positive control: once upstream `(provider, accountUID)` is verified identical,
        // duplicate mounts DO merge and repoint songs cleanly.
        let verifiedStats = await CloudAccountMigrationService.run(
            sourcesStore: sourcesStore,
            sourceManager: sourceManager,
            library: library,
            identify: { source in
                switch source.id {
                case "db-a", "db-b": return "same-dropbox-uid"
                case "gd-a": return "gd-uid-1"
                case "gd-b": return "gd-uid-2"
                default: throw URLError(.timedOut)
                }
            }
        )

        XCTAssertEqual(verifiedStats.merged, 1)
        XCTAssertEqual(verifiedStats.songsRepointed, 1)
        XCTAssertEqual(sourcesStore.source(id: "db-b")?.isDeleted, true)
        XCTAssertEqual(sourcesStore.source(id: "gd-a")?.isDeleted, false)
        XCTAssertEqual(sourcesStore.source(id: "gd-b")?.isDeleted, false)
        XCTAssertEqual(library.storedSong(id: "song-db-b")?.sourceID, "db-a")
    }

    // MARK: - 01:P0-3, 01:P0-2, 01:P1-6 KeychainService & CloudTokenManager

    func testDisablingCredentialsOrLocalFallbackNeverDeletesSynchronizableKeychainItems() {
        let store = InMemoryCredentialKeychainStore()
        let account = "source-p03-\(UUID().uuidString)"
        let syncKey = InMemoryCredentialKeychainStore.Key(
            service: PrimuseConstants.keychainServiceName,
            account: account,
            synchronizable: true
        )
        store.items[syncKey] = .init(data: Data("other-device-secret".utf8))

        let defaults = UserDefaults.standard
        let previousMaster = defaults.object(forKey: CloudSyncChannel.masterDefaultsKey)
        let previousCreds = defaults.object(forKey: CloudSyncChannel.credentials.defaultsKey)
        defer {
            if let previousMaster { defaults.set(previousMaster, forKey: CloudSyncChannel.masterDefaultsKey) }
            else { defaults.removeObject(forKey: CloudSyncChannel.masterDefaultsKey) }
            if let previousCreds { defaults.set(previousCreds, forKey: CloudSyncChannel.credentials.defaultsKey) }
            else { defaults.removeObject(forKey: CloudSyncChannel.credentials.defaultsKey) }
            KeychainService.invalidateCache(for: account)
        }

        CredentialKeychain.withTestDriver(store.driver()) {
            // 1. Turning OFF `.credentials` writes locally without deleting synchronizable: true.
            defaults.set(true, forKey: CloudSyncChannel.masterDefaultsKey)
            defaults.set(false, forKey: CloudSyncChannel.credentials.defaultsKey)
            XCTAssertTrue(KeychainService.setPassword("local-only-edit", for: account))
            XCTAssertEqual(store.items[syncKey]?.data, Data("other-device-secret".utf8),
                           "Disabling .credentials must never delete iCloud Keychain entries of other devices")
            let localKey = InMemoryCredentialKeychainStore.Key(
                service: PrimuseConstants.keychainServiceName,
                account: account,
                synchronizable: false
            )
            XCTAssertEqual(store.items[localKey]?.data, Data("local-only-edit".utf8))

            // 2. Local fallback when synchronizable write fails also preserves synchronizable: true.
            defaults.set(true, forKey: CloudSyncChannel.credentials.defaultsKey)
            store.failSynchronizableWrites = true
            XCTAssertTrue(KeychainService.setPassword("fallback-edit", for: account))
            XCTAssertEqual(store.items[syncKey]?.data, Data("other-device-secret".utf8),
                           "Local-only fallback on transient sync write error must not delete synchronizable: true")
            XCTAssertEqual(store.items[localKey]?.data, Data("fallback-edit".utf8))
        }
    }

    func testCloudTokenManagerRespectsOptOutAndPreservesSynchronizableItemsOnLocalWrites() async {
        let store = InMemoryCredentialKeychainStore()
        let sourceID = "oauth-p02-\(UUID().uuidString)"
        let tokenAccount = CloudCredentialStorageKeyPolicy.tokenKey(sourceID: sourceID)
        let syncKey = InMemoryCredentialKeychainStore.Key(
            service: CloudTokenManager.serviceName,
            account: tokenAccount,
            synchronizable: true
        )
        let originalSyncData = try! JSONEncoder().encode(
            CloudTokenManager.Tokens(accessToken: "sync-access", refreshToken: "sync-refresh")
        )
        store.items[syncKey] = .init(data: originalSyncData)

        let defaults = UserDefaults.standard
        let previousMaster = defaults.object(forKey: CloudSyncChannel.masterDefaultsKey)
        let previousCreds = defaults.object(forKey: CloudSyncChannel.credentials.defaultsKey)
        defer {
            SourceCloudSyncOptOutRegistry.update(optedOutSourceIDs: [])
            if let previousMaster { defaults.set(previousMaster, forKey: CloudSyncChannel.masterDefaultsKey) }
            else { defaults.removeObject(forKey: CloudSyncChannel.masterDefaultsKey) }
            if let previousCreds { defaults.set(previousCreds, forKey: CloudSyncChannel.credentials.defaultsKey) }
            else { defaults.removeObject(forKey: CloudSyncChannel.credentials.defaultsKey) }
        }

        await CredentialKeychain.withTestDriver(store.driver()) {
            // 1. Per-source opt-out blocks legacy migration and isolates writes/deletes to local only.
            SourceCloudSyncOptOutRegistry.update(optedOutSourceIDs: [sourceID])
            defaults.set(true, forKey: CloudSyncChannel.masterDefaultsKey)
            defaults.set(true, forKey: CloudSyncChannel.credentials.defaultsKey)
            XCTAssertFalse(CloudTokenManager.shouldMigrateLegacyItem(account: tokenAccount))
            XCTAssertFalse(CloudTokenManager.shouldMigrateLegacyItem(
                account: CloudCredentialStorageKeyPolicy.appCredentialsKey(sourceID: sourceID)
            ))

            let manager = CloudTokenManager(sourceID: sourceID, onRefreshedTokensPersisted: { _, _ in })
            let saved = await manager.saveTokens(.init(accessToken: "opted-out-local", refreshToken: "local-rt"))
            XCTAssertTrue(saved)
            XCTAssertEqual(store.items[syncKey]?.data, originalSyncData,
                           "Opted-out OAuth source must never touch or delete synchronizable token")
            let readToken = await manager.getAccessToken()
            XCTAssertEqual(readToken, "opted-out-local")

            let deleted = await manager.deleteTokens()
            XCTAssertTrue(deleted)
            XCTAssertEqual(store.items[syncKey]?.data, originalSyncData,
                           "Deleting opted-out OAuth tokens must only delete local variant")

            // 2. Non-opted-out source with `.credentials` disabled must also preserve synchronizable: true.
            SourceCloudSyncOptOutRegistry.update(optedOutSourceIDs: [])
            defaults.set(false, forKey: CloudSyncChannel.credentials.defaultsKey)
            let savedWhileDisabled = await manager.saveTokens(.init(accessToken: "channel-off", refreshToken: "off-rt"))
            XCTAssertTrue(savedWhileDisabled)
            XCTAssertEqual(store.items[syncKey]?.data, originalSyncData,
                           "Disabling .credentials must never delete synchronizable OAuth tokens")
        }
    }

    func testCloudTokenManagerKeepsLANTransferredOAuthLocalOnRefreshAndBlocksMigration() async {
        let store = InMemoryCredentialKeychainStore()
        let sourceID = "oauth-lan-p12-\(UUID().uuidString)"
        let tokenAccount = CloudCredentialStorageKeyPolicy.tokenKey(sourceID: sourceID)
        let syncKey = InMemoryCredentialKeychainStore.Key(
            service: CloudTokenManager.serviceName,
            account: tokenAccount,
            synchronizable: true
        )
        let localKey = InMemoryCredentialKeychainStore.Key(
            service: CloudTokenManager.serviceName,
            account: tokenAccount,
            synchronizable: false
        )
        let appleIDBData = try! JSONEncoder().encode(
            CloudTokenManager.Tokens(accessToken: "apple-id-b-at", refreshToken: "apple-id-b-rt")
        )
        let lanPhoneAData = try! JSONEncoder().encode(
            CloudTokenManager.Tokens(accessToken: "phone-a-at", refreshToken: "phone-a-rt")
        )
        store.items[syncKey] = .init(data: appleIDBData)
        store.items[localKey] = .init(
            data: lanPhoneAData,
            marker: KeychainService.transferredSecretMarker,
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        )

        let defaults = UserDefaults.standard
        let previousMaster = defaults.object(forKey: CloudSyncChannel.masterDefaultsKey)
        let previousCreds = defaults.object(forKey: CloudSyncChannel.credentials.defaultsKey)
        defer {
            if let previousMaster { defaults.set(previousMaster, forKey: CloudSyncChannel.masterDefaultsKey) }
            else { defaults.removeObject(forKey: CloudSyncChannel.masterDefaultsKey) }
            if let previousCreds { defaults.set(previousCreds, forKey: CloudSyncChannel.credentials.defaultsKey) }
            else { defaults.removeObject(forKey: CloudSyncChannel.credentials.defaultsKey) }
        }
        defaults.set(true, forKey: CloudSyncChannel.masterDefaultsKey)
        defaults.set(true, forKey: CloudSyncChannel.credentials.defaultsKey)

        await CredentialKeychain.withTestDriver(store.driver()) {
            XCTAssertFalse(CloudTokenManager.shouldMigrateLegacyItem(account: tokenAccount),
                           "LAN-transferred OAuth item must never migrate to iCloud Keychain")
            let manager = CloudTokenManager(sourceID: sourceID, onRefreshedTokensPersisted: { _, _ in })
            let saved = await manager.saveTokens(.init(accessToken: "phone-a-at-2", refreshToken: "phone-a-rt-2"))
            XCTAssertTrue(saved)
            XCTAssertEqual(store.items[syncKey]?.data, appleIDBData,
                           "Refreshing a LAN-transferred OAuth item must never overwrite Apple ID B's synchronizable token")
            XCTAssertEqual(store.items[localKey]?.marker, KeychainService.transferredSecretMarker,
                           "Refreshed LAN-transferred OAuth item must retain transferredSecretMarker")
            let updatedLocal = try? JSONDecoder().decode(CloudTokenManager.Tokens.self, from: store.items[localKey]!.data)
            XCTAssertEqual(updatedLocal?.refreshToken, "phone-a-rt-2")

            let deleted = await manager.deleteTokens()
            XCTAssertTrue(deleted)
            XCTAssertNil(store.items[localKey])
            XCTAssertEqual(store.items[syncKey]?.data, appleIDBData,
                           "Deleting a LAN-transferred OAuth item must preserve Apple ID B's synchronizable token")
        }
    }

    func testKeychainMemoryCacheIsolatesLocalOnlyAndInvalidatesOnRemoteRotation() {
        let store = InMemoryCredentialKeychainStore()
        let account = "cache-p16-\(UUID().uuidString)"
        let syncKey = InMemoryCredentialKeychainStore.Key(
            service: PrimuseConstants.keychainServiceName,
            account: account,
            synchronizable: true
        )
        store.items[syncKey] = .init(data: Data("v1-from-icloud".utf8))
        KeychainService.invalidateCache(for: account)
        defer { KeychainService.invalidateCache(for: account) }

        CredentialKeychain.withTestDriver(store.driver()) {
            // `passwordLookup` reads synchronizable entry and caches it.
            XCTAssertEqual(KeychainService.passwordLookup(for: account).password, "v1-from-icloud")
            // `localOnlyPasswordLookup` must NOT read the synchronizable cache entry.
            if case .notFound = KeychainService.localOnlyPasswordLookup(for: account) {
                // Expected.
            } else {
                XCTFail("localOnlyPasswordLookup leaked a synchronizable entry from memoryCache")
            }

            // Simulate remote iCloud Keychain rotation from another device.
            store.items[syncKey] = .init(data: Data("v2-rotated-remotely".utf8))
            KeychainService.invalidateCache(for: account)
            XCTAssertEqual(KeychainService.passwordLookup(for: account).password, "v2-rotated-remotely")

            // Transferred secret stores distinct transferred marker so AI migration never promotes it.
            let aiAccount = "ai.provider.\(UUID().uuidString.lowercased()).apiKey"
            XCTAssertTrue(KeychainService.storeTransferredSecret("sk-lan-secret", for: aiAccount))
            let localAIKey = InMemoryCredentialKeychainStore.Key(
                service: PrimuseConstants.keychainServiceName,
                account: aiAccount,
                synchronizable: false
            )
            XCTAssertEqual(store.items[localAIKey]?.marker, KeychainService.transferredSecretMarker)
            KeychainService.invalidateCache(for: aiAccount)
        }
    }

    // MARK: - 01:P0-4 & 01:P1-7 LibrarySnapshotSync

    func testSingletonUploadPreservesRemoteRadioStationsAndMergesConcurrentSources() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnapshotP04-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sync = LibrarySnapshotSync(storageDirectoryURL: dir)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        let localSource = MusicSource(id: "src-local", name: "Local NAS", type: .smb, host: "192.168.1.10")
        let remoteSource = MusicSource(id: "src-remote-tv", name: "TV Edited NAS", type: .smb, host: "192.168.1.20")
        try encoder.encode([localSource]).write(to: dir.appendingPathComponent("sources.json"))
        // Deliberately NO local radio-stations.json on this Mac!

        let existingRadioJSON = Data(#"[{"id":"radio-1","name":"Station 1","streamURL":"https://stream.example/live"}]"#.utf8)
        let existingRadioGz = try XCTUnwrap(LibrarySnapshotSync.gzip(existingRadioJSON))
        let existingSourcesGz = try XCTUnwrap(LibrarySnapshotSync.gzip(try encoder.encode([remoteSource])))

        let record = CKRecord(recordType: sync.recordType, recordID: sync.recordID)
        record["radioStationsGz"] = existingRadioGz as CKRecordValue
        record["sourcesGz"] = existingSourcesGz as CKRecordValue
        record["libraryGz"] = Data([1, 2, 3]) as CKRecordValue

        let manifestEntry = LibrarySnapshotDeviceEntry(
            deviceID: "dev-mac",
            deviceName: "Mac",
            modifiedAt: Date(),
            songCount: 42
        )
        _ = sync.applySingletonCatalogFields(
            to: record,
            libraryKeys: ["libraryGz", "library", "lyricsGz"],
            manifestEntry: manifestEntry,
            uploadsLibrary: true,
            fm: .default
        )

        XCTAssertNil(record["libraryGz"], "Legacy singleton libraryGz must still be retired")
        XCTAssertEqual(record["radioStationsGz"] as? Data, existingRadioGz,
                       "Missing local radio-stations.json must NEVER wipe remote radioStationsGz")
        let mergedSourcesData = try XCTUnwrap(sync.sourcesSnapshotData(from: record, fm: .default))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let mergedSources = try decoder.decode([MusicSource].self, from: mergedSourcesData)
        XCTAssertEqual(Set(mergedSources.map(\.id)), ["src-local", "src-remote-tv"],
                       "Singleton upload must merge remote sources instead of overwriting concurrent edits")
    }

    func testSingletonUploadRestoresRemoteSourcesWhenAttachSourcesFails() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnapshotP04AttachFail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sync = LibrarySnapshotSync(storageDirectoryURL: dir)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        // Build an incompressible payload (> 800 KB inlineGzLimit, < 8 MB maxSourcesRawBytes)
        // so attachSourcesSnapshot must fall back to writing a staged `.sources-sync-*.json`
        // file, then make the directory read-only so staging write fails.
        var rng = SystemRandomNumberGenerator()
        var randomBytes = [UInt8](repeating: 0, count: 900_000)
        for index in randomBytes.indices { randomBytes[index] = UInt8.random(in: 0...255, using: &rng) }
        var hugeLocal = MusicSource(id: "src-huge", name: "Huge", type: .smb, host: "192.168.1.10")
        hugeLocal.extraConfig = Data(randomBytes).base64EncodedString()
        try encoder.encode([hugeLocal]).write(to: dir.appendingPathComponent("sources.json"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }

        let remoteSource = MusicSource(id: "src-remote-preserved", name: "Keep Me", type: .smb, host: "192.168.1.30")
        let existingSourcesGz = try XCTUnwrap(LibrarySnapshotSync.gzip(try encoder.encode([remoteSource])))
        let record = CKRecord(recordType: sync.recordType, recordID: sync.recordID)
        record["sourcesGz"] = existingSourcesGz as CKRecordValue

        let result = sync.applySingletonCatalogFields(
            to: record,
            libraryKeys: ["libraryGz", "library", "lyricsGz"],
            manifestEntry: LibrarySnapshotDeviceEntry(
                deviceID: "dev-mac",
                deviceName: "Mac",
                modifiedAt: Date(),
                songCount: 10
            ),
            uploadsLibrary: true,
            fm: .default
        )

        XCTAssertEqual(result.info, "sources=attach-failed-kept-remote")
        XCTAssertEqual(record["sourcesGz"] as? Data, existingSourcesGz,
                       "When attachSourcesSnapshot fails, previous remote sourcesGz must be restored verbatim")
    }

    func testFetchSingletonRecordFailsClosedOnTransientErrorAndCreatesNewOnlyOnUnknownItem() async {
        let sync = LibrarySnapshotSync()

        let missingDB = StubSnapshotUploadDatabase(fetchResult: .failure(CKError(.unknownItem)))
        switch await sync.fetchSingletonRecordForUpload(in: missingDB) {
        case .success(let record):
            XCTAssertEqual(record.recordID, sync.recordID)
        case .failure(let failure):
            XCTFail("Expected blank CKRecord on .unknownItem, got \(failure)")
        }

        let offlineDB = StubSnapshotUploadDatabase(fetchResult: .failure(CKError(.networkFailure)))
        switch await sync.fetchSingletonRecordForUpload(in: offlineDB) {
        case .success:
            XCTFail("Transient network failure must NOT fabricate a blank CKRecord")
        case .failure(.cloudUploadFailed):
            break
        case .failure(let other):
            XCTFail("Expected .cloudUploadFailed, got \(other)")
        }
    }

    func testRebasedCredentialUploadPreservesConcurrentServerRefreshAndRelayOnConflict() throws {
        let sync = LibrarySnapshotSync()
        let serverBundle = CredentialBundle(
            entries: [
                "src-tv": CredentialEntry(token: "tv-refreshed-access", refreshToken: "tv-refreshed-rt"),
            ],
            relay: RelayEndpoint(host: "192.168.1.9", port: 44444, token: "iphone-relay-token")
        )
        let serverRecord = CKRecord(recordType: sync.credRecordType, recordID: sync.credRecordID)
        serverRecord.encryptedValues["credentials"] = try serverBundle.jsonData()

        let localBundle = CredentialBundle(
            entries: [
                "src-mac": CredentialEntry(username: "alice", password: "pw"),
            ],
            relay: nil
        )
        let context = LibrarySnapshotSync.CredentialUploadMergeContext(
            local: localBundle,
            localOwnsRelay: false
        )
        switch sync.rebasedCredentialUploadBundle(serverRecord: serverRecord, context: context) {
        case .success(let rebased):
            XCTAssertEqual(rebased.entries["src-mac"]?.password, "pw")
            XCTAssertEqual(rebased.entries["src-tv"]?.refreshToken, "tv-refreshed-rt")
            XCTAssertEqual(rebased.relay?.token, "iphone-relay-token")
        case .failure(let failure):
            XCTFail("Unexpected failure: \(failure)")
        }
    }

    // MARK: - 01:P0-5 StreamingReceive per-record error classification

    func testDeviceRecordBatchAbortsOnTransientErrorsAndSkipsOnlyUnknownItem() {
        let macEntry = LibrarySnapshotDeviceEntry(deviceID: "mac", deviceName: "Mac", modifiedAt: Date(), songCount: 100)
        let iphoneEntry = LibrarySnapshotDeviceEntry(deviceID: "iphone", deviceName: "iPhone", modifiedAt: Date(), songCount: 50)
        let macID = CKRecord.ID(recordName: LibrarySnapshotDeviceManifestPolicy.recordName(forDevice: "mac"))
        let iphoneID = CKRecord.ID(recordName: LibrarySnapshotDeviceManifestPolicy.recordName(forDevice: "iphone"))

        let transientErrors: [CKError.Code] = [.serviceUnavailable, .networkFailure, .requestRateLimited, .zoneBusy]
        for code in transientErrors {
            let results: [CKRecord.ID: Result<String, Error>] = [
                macID: .success("mac-record"),
                iphoneID: .failure(CKError(code)),
            ]
            switch LibrarySnapshotSync.resolveDeviceRecordBatch(
                ordered: [macEntry, iphoneEntry],
                ids: [macID, iphoneID],
                results: results
            ) {
            case .resolved:
                XCTFail("Transient \(code) must abort instead of installing partial snapshot")
            case .unavailable(.transient):
                break
            case .unavailable(let other):
                XCTFail("Expected .transient for \(code), got \(other)")
            }
        }

        // Only `.unknownItem` is treated as genuinely absent.
        let unknownItemResults: [CKRecord.ID: Result<String, Error>] = [
            macID: .success("mac-record"),
            iphoneID: .failure(CKError(.unknownItem)),
        ]
        switch LibrarySnapshotSync.resolveDeviceRecordBatch(
            ordered: [macEntry, iphoneEntry],
            ids: [macID, iphoneID],
            results: unknownItemResults
        ) {
        case .resolved(let resolved):
            XCTAssertEqual(resolved.map(\.record), ["mac-record"])
        case .unavailable(let failure):
            XCTFail("Expected .unknownItem to be skipped cleanly, got \(failure)")
        }
    }

    // MARK: - 01:P1-3 AutomaticTransferWatch cancellation

    func testAutomaticTransferWatchWaitReturnsNilImmediatelyOnTaskCancellation() async {
        let watch = AutomaticTransferWatch.shared
        watch.forgetEverythingForTesting()
        defer { watch.forgetEverythingForTesting() }

        let opID = "op-cancel-\(UUID().uuidString)"
        watch.reserve(opID)
        let waiter = Task {
            await watch.wait(opID, timeout: nil)
        }
        try? await Task.sleep(for: .milliseconds(30))
        waiter.cancel()
        let outcome = await waiter.value
        XCTAssertNil(outcome, "Cancelling a task waiting with timeout: nil must wake and return nil")
    }

    // MARK: - 01:P1-4 & 01:P1-5 CloudKVSSync

    func testCloudKVSSyncRapidMergingKeyEditsPreserveFinalValueWithoutRevert() async {
        let suite = "CloudKVSRapid-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: CloudSyncChannel.masterDefaultsKey)
        defaults.set(true, forKey: CloudSyncChannel.settings.defaultsKey)

        final class MockSystemStore: CloudKeyValueStore, @unchecked Sendable {
            private let lock = NSLock()
            private var storage: [String: Any] = [:]
            var dictionaryRepresentation: [String: Any] { lock.withLock { storage } }
            func object(forKey key: String) -> Any? { lock.withLock { storage[key] } }
            func set(_ value: Any?, forKey key: String) { lock.withLock { storage[key] = value } }
            func removeObject(forKey key: String) { lock.withLock { storage.removeValue(forKey: key) } }
            func double(forKey key: String) -> Double { lock.withLock { (storage[key] as? NSNumber)?.doubleValue ?? 0 } }
            func string(forKey key: String) -> String? { lock.withLock { storage[key] as? String } }
            @discardableResult func synchronize() -> Bool { true }
        }

        let system = MockSystemStore()
        let mergeKey = "merging_test_key"
        system.set("V0", forKey: mergeKey)
        system.set(10.0, forKey: mergeKey + "__updatedAt")
        system.set("remote-device", forKey: mergeKey + "__writerID")

        let sync = CloudKVSSync(
            defaults: defaults,
            initialValues: system.dictionaryRepresentation,
            systemStoreFactory: { system }
        )
        await sync.synchronizePendingChanges()
        sync.registerMerging(key: mergeKey) {}

        defaults.set("V1", forKey: mergeKey)
        sync.markChanged(key: mergeKey)
        defaults.set("V2", forKey: mergeKey)
        sync.markChanged(key: mergeKey)
        await sync.synchronizePendingChanges()

        XCTAssertEqual(defaults.string(forKey: mergeKey), "V2", "Superseded V1 task must never revert merging key to V0")
        XCTAssertEqual(system.string(forKey: mergeKey), "V2", "Final V2 edit must commit cleanly to system store")
    }

    func testCloudKVSSyncQuotaViolationPrunesOnlyExplicitRetiredKeysAndPreservesCrossPlatformAndFutureKeys() {
        let suite = "CloudKVSQuota-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: CloudSyncChannel.masterDefaultsKey)
        defaults.set(true, forKey: CloudSyncChannel.settings.defaultsKey)

        let memoryStore = CloudKeyValueMemoryStore()
        // Simulate a platform like Apple TV that registers only a small subset of KVS keys.
        let sync = CloudKVSSync(store: memoryStore, defaults: defaults, observing: nil)
        let activeKey = "active_blob"
        sync.register(key: activeKey) {}

        defaults.set("local-keep", forKey: activeKey)
        memoryStore.set(Data(repeating: 0xAA, count: 920_000), forKey: activeKey)

        // Explicitly retired legacy keys listed in CloudKVSBudgetPolicy.retiredKeys.
        let retiredEndpointKey = PlayerAppearancePreferences.motionArtworkServiceEndpointKey
        let retiredScraperKey = "primuse_scraper_settings_v2"
        memoryStore.set("https://legacy.example", forKey: retiredEndpointKey)
        memoryStore.set(12.0, forKey: "\(retiredEndpointKey)__updatedAt")
        memoryStore.set("old-phone", forKey: "\(retiredEndpointKey)__writerID")
        memoryStore.set(Data([1, 2, 3]), forKey: retiredScraperKey)
        memoryStore.set(15.0, forKey: "\(retiredScraperKey)__updatedAt")

        // Unregistered cross-platform keys (owned by iOS/macOS, absent on Apple TV) and
        // a future-version key: ALL of these MUST survive quota recovery untouched!
        let preservedKeys: [String: Any] = [
            CloudKVSKey.favoriteCollection: Data("favorites-blob".utf8),
            "\(CloudKVSKey.favoriteCollection)__updatedAt": 20.0,
            CloudKVSKey.releaseCategories: Data("release-types".utf8),
            PlaylistServerLinkStore.cloudKey: Data("playlist-links".utf8),
            CloudKVSKey.radioSubscriptions: "radio-subs",
            HomeSectionConfiguration.orderKey: "home-order",
            LibrarySectionLayoutPolicy.orderKey: "library-order",
            "primuse_future_app_version_feature_v9": "future-value",
            "primuse_future_app_version_feature_v9__updatedAt": 99.0,
            "primuse_future_app_version_feature_v9__writerID": "future-device",
        ]
        for (k, v) in preservedKeys { memoryStore.set(v, forKey: k) }

        var trimmerCalled = false
        sync.registerQuotaTrimmer(key: activeKey) {
            trimmerCalled = true
            memoryStore.set(Data(repeating: 0xBB, count: 1_024), forKey: activeKey)
        }

        sync.handleExternalChange(changedKeys: [activeKey], reason: .quotaViolation)

        XCTAssertEqual(defaults.string(forKey: activeKey), "local-keep")
        // Explicitly retired legacy keys + siblings are pruned.
        XCTAssertNil(memoryStore.object(forKey: retiredEndpointKey))
        XCTAssertNil(memoryStore.object(forKey: "\(retiredEndpointKey)__updatedAt"))
        XCTAssertNil(memoryStore.object(forKey: "\(retiredEndpointKey)__writerID"))
        XCTAssertNil(memoryStore.object(forKey: retiredScraperKey))
        XCTAssertNil(memoryStore.object(forKey: "\(retiredScraperKey)__updatedAt"))
        // Every unregistered cross-platform and future-version key is preserved!
        for key in preservedKeys.keys {
            XCTAssertNotNil(
                memoryStore.object(forKey: key),
                "Unregistered cross-platform or future KVS key '\(key)' must NEVER be deleted during quota recovery"
            )
        }
        XCTAssertTrue(trimmerCalled, "Over-budget quotaViolation must invoke registered quota trimmers")
        XCTAssertEqual(sync.quotaViolationCount, 1)

        // Ensure retired allowlist stays strictly disjoint from all active synced keys.
        let activeSyncedKeys = Set(InterfaceLayoutSync.keys).union([
            CloudKVSKey.favoriteCollection,
            CloudKVSKey.releaseCategories,
            CloudKVSKey.radioSubscriptions,
            CloudKVSKey.podcastSubscriptions,
            CloudKVSKey.podcastLikedEpisodes,
            CloudKVSKey.scraperSettings,
            CloudKVSKey.playbackSettings,
            PlaylistServerLinkStore.cloudKey,
        ])
        XCTAssertTrue(CloudKVSBudgetPolicy.retiredKeys.isDisjoint(with: activeSyncedKeys))

        // Pushing a payload that would breach the 1 MB hard limit must be blocked BEFORE mutating KVS,
        // while still preserving unregistered cross-platform and future keys.
        let oversizedKey = "oversized_blob"
        sync.register(key: oversizedKey) {}
        let hugeData = Data(repeating: 0xCC, count: CloudKVSBudgetPolicy.totalByteLimit + 4_096)
        defaults.set(hugeData, forKey: oversizedKey)
        sync.markChanged(key: oversizedKey)
        XCTAssertNil(memoryStore.object(forKey: oversizedKey),
                     "Oversized write must be blocked before writing to KVS store")
        XCTAssertNotNil(memoryStore.object(forKey: CloudKVSKey.favoriteCollection))
        XCTAssertNotNil(memoryStore.object(forKey: "primuse_future_app_version_feature_v9"))
        XCTAssertEqual(sync.quotaViolationCount, 2)
    }

    func testPodcastStoreMergeCloudLikesPreservesOver1500LocalLikesWithoutTruncation() async throws {
        struct SeedLikedLibrary: Codable {
            let document: PodcastLikeDocument
            let snapshots: [PodcastLikedEpisode]
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PodcastLikes2000-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "PodcastLikesDefaults-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let base = Date(timeIntervalSince1970: 1_800_000_000)
        var liked: [String: Date] = [:]
        var snapshots: [PodcastLikedEpisode] = []
        liked.reserveCapacity(2_000)
        snapshots.reserveCapacity(2_000)
        let enclosureURL = URL(string: "https://example.test/episode.mp3")!
        let idPrefix = "podcast:show-0001-feed-identifier:episode-guid-0000000000-"
        for idx in 0..<2_000 {
            let id = "\(idPrefix)\(String(format: "%06d", idx))"
            let likedAt = base.addingTimeInterval(TimeInterval(idx))
            liked[id] = likedAt
            let ep = PodcastEpisode(
                id: id,
                showID: "show-0001",
                guid: "guid-\(idx)",
                title: "Episode \(idx)",
                enclosureURL: enclosureURL,
                firstSeenAt: likedAt
            )
            snapshots.append(PodcastLikedEpisode(
                episode: ep,
                showTitle: "Show",
                showArtworkURL: nil,
                likedAt: likedAt
            ))
        }
        let localDoc = PodcastLikeDocument(liked: liked)
        XCTAssertGreaterThan(localDoc.encoded().utf8.count, PodcastLikeSync.uploadByteBudget)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let seedData = try encoder.encode(SeedLikedLibrary(document: localDoc, snapshots: snapshots))
        try seedData.write(to: dir.appendingPathComponent("liked.json"))

        let store = PodcastStore(defaults: defaults, directory: dir)
        store.loadIfNeeded()
        for _ in 0..<100 where !store.isLoaded {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(store.isLoaded)
        XCTAssertEqual(store.likedEpisodeIDs.count, 2_000)

        // Simulate a budget-trimmed KVS cloud document that only contains the newest subset
        // that fits within `uploadByteBudget`, plus 1 brand-new like from another device.
        var cloudDoc = PodcastLikeSync.uploadDocument(localDoc)
        XCTAssertLessThan(cloudDoc.liked.count, 2_000)
        XCTAssertLessThanOrEqual(cloudDoc.encoded().utf8.count, PodcastLikeSync.uploadByteBudget)
        let remoteEpisodeID = "podcast:show-0002:episode-remote-new"
        cloudDoc.liked[remoteEpisodeID] = base.addingTimeInterval(2_500)
        defaults.set(cloudDoc.encoded(), forKey: CloudKVSKey.podcastLikedEpisodes)

        store.mergeCloudLikes()
        await store.persistenceTask?.value

        // ALL 2,000 local liked episodes (including the oldest #0) PLUS the new remote episode
        // must survive intact in memory and on disk!
        XCTAssertEqual(store.likedEpisodeIDs.count, 2_001)
        XCTAssertTrue(store.isLiked(episodeID: "\(idPrefix)000000"))
        XCTAssertTrue(store.isLiked(episodeID: "\(idPrefix)001999"))
        XCTAssertTrue(store.isLiked(episodeID: remoteEpisodeID))
        XCTAssertEqual(store.likedEpisodes().count, 2_000)

        let reloaded = PodcastStore(defaults: defaults, directory: dir)
        reloaded.loadIfNeeded()
        for _ in 0..<100 where !reloaded.isLoaded {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(reloaded.isLoaded)
        XCTAssertEqual(reloaded.likedEpisodeIDs.count, 2_001)
        XCTAssertTrue(reloaded.isLiked(episodeID: "\(idPrefix)000000"))
        XCTAssertTrue(reloaded.isLiked(episodeID: remoteEpisodeID))
    }

    // MARK: - 01:P1-9 PalveniConnectService signOut vs restoreSession

    func testPalveniConnectSignOutAdvancesGenerationPreventingStaleRestoreAdoption() async {
        let suite = "PalveniSignOut-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("alice", forKey: "palveniConnect.username")

        let service = PalveniConnectService.makeForTesting(
            defaults: defaults,
            keychainService: "com.welape.primuse.test.\(UUID().uuidString)"
        )
        let initialGeneration = service.sessionGeneration
        await service.signOut()
        XCTAssertGreaterThan(service.sessionGeneration, initialGeneration)
        XCTAssertFalse(service.isSignedIn)
        XCTAssertNil(service.client)
    }

    // MARK: - 01:P1-11 Account switch resets LibrarySnapshotSync & CloudKitSyncService state

    func testLibrarySnapshotSyncResetForAccountChangeClearsFingerprintRelayAndPendingStaging() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnapshotReset-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "SnapshotResetDefaults-\(UUID().uuidString)"
        let testDefaults = UserDefaults(suiteName: suite)!
        defer { testDefaults.removePersistentDomain(forName: suite) }

        let previousTestDefaults = LibrarySnapshotSync.automaticUploadDefaultsForTesting
        LibrarySnapshotSync.automaticUploadDefaultsForTesting = testDefaults
        defer { LibrarySnapshotSync.automaticUploadDefaultsForTesting = previousTestDefaults }

        let sync = LibrarySnapshotSync(storageDirectoryURL: dir)
        testDefaults.set(Data([1, 2, 3]), forKey: LibrarySnapshotSync.automaticUploadFingerprintKey)
        UserDefaults.standard.set(true, forKey: LibrarySnapshotSync.relayPublishedFromThisDeviceKey)
        try FileManager.default.createDirectory(at: sync.keptUploadDirectory, withIntermediateDirectories: true)
        let stagedFile = sync.keptUploadDirectory.appendingPathComponent("kept.json")
        try Data("{}".utf8).write(to: stagedFile)

        sync.resetForAccountChange()

        XCTAssertNil(testDefaults.data(forKey: LibrarySnapshotSync.automaticUploadFingerprintKey))
        XCTAssertNil(UserDefaults.standard.object(forKey: LibrarySnapshotSync.relayPublishedFromThisDeviceKey))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedFile.path))
    }
}

// MARK: - Test Doubles

private final class StubSnapshotUploadDatabase: LibrarySnapshotUploadDatabase, @unchecked Sendable {
    let fetchResult: Result<CKRecord, Error>
    init(fetchResult: Result<CKRecord, Error>) { self.fetchResult = fetchResult }

    func fetchUploadRecord(_ recordID: CKRecord.ID) async throws -> CKRecord {
        try fetchResult.get()
    }

    func saveUploadRecord(
        _ record: CKRecord,
        savePolicy: CKModifyRecordsOperation.RecordSavePolicy
    ) async throws -> Result<CKRecord, Error>? {
        .success(record)
    }

    func deleteUploadRecord(_ recordID: CKRecord.ID) async throws {}
}

private final class InMemoryCredentialKeychainStore: @unchecked Sendable {
    struct Key: Hashable {
        let service: String
        let account: String
        let synchronizable: Bool
    }

    struct Entry {
        var data: Data
        var marker: Data?
        var accessible: String?
    }

    private let lock = NSLock()
    var items: [Key: Entry] = [:]
    var failSynchronizableWrites = false

    func driver() -> CredentialKeychain.TestDriver {
        CredentialKeychain.TestDriver(
            copy: { [self] query, _ in
                lock.lock(); defer { lock.unlock() }
                guard let service = query[kSecAttrService as String] as? String,
                      let account = query[kSecAttrAccount as String] as? String else {
                    return (errSecParam, nil)
                }
                let sync = (query[kSecAttrSynchronizable as String] as? Bool) ?? false
                let key = Key(service: service, account: account, synchronizable: sync)
                guard let entry = items[key] else { return (errSecItemNotFound, nil) }
                if query[kSecReturnAttributes as String] as? Bool == true {
                    var dict: [String: Any] = [
                        kSecAttrAccount as String: account,
                        kSecValueData as String: entry.data,
                    ]
                    if let marker = entry.marker { dict[kSecAttrGeneric as String] = marker }
                    if let accessible = entry.accessible { dict[kSecAttrAccessible as String] = accessible }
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
                if sync && failSynchronizableWrites { return errSecMissingEntitlement }
                let key = Key(service: service, account: account, synchronizable: sync)
                if items[key] != nil { return errSecDuplicateItem }
                items[key] = Entry(
                    data: data,
                    marker: query[kSecAttrGeneric as String] as? Data,
                    accessible: query[kSecAttrAccessible as String] as? String
                )
                return errSecSuccess
            },
            update: { [self] query, values in
                lock.lock(); defer { lock.unlock() }
                guard let service = query[kSecAttrService as String] as? String,
                      let account = query[kSecAttrAccount as String] as? String else { return errSecParam }
                let sync = (query[kSecAttrSynchronizable as String] as? Bool) ?? false
                if sync && failSynchronizableWrites { return errSecMissingEntitlement }
                let key = Key(service: service, account: account, synchronizable: sync)
                guard var entry = items[key] else { return errSecItemNotFound }
                if let data = values[kSecValueData as String] as? Data { entry.data = data }
                if let marker = values[kSecAttrGeneric as String] as? Data { entry.marker = marker }
                if let accessible = values[kSecAttrAccessible as String] as? String { entry.accessible = accessible }
                items[key] = entry
                return errSecSuccess
            },
            delete: { [self] query in
                lock.lock(); defer { lock.unlock() }
                guard let service = query[kSecAttrService as String] as? String,
                      let account = query[kSecAttrAccount as String] as? String else { return errSecParam }
                let rawSync = query[kSecAttrSynchronizable as String]
                if let cfStr = rawSync as? String, cfStr == (kSecAttrSynchronizableAny as String) {
                    let removedFalse = items.removeValue(forKey: Key(service: service, account: account, synchronizable: false)) != nil
                    let removedTrue = items.removeValue(forKey: Key(service: service, account: account, synchronizable: true)) != nil
                    return (removedFalse || removedTrue) ? errSecSuccess : errSecItemNotFound
                }
                let sync = (rawSync as? Bool) ?? false
                let key = Key(service: service, account: account, synchronizable: sync)
                return items.removeValue(forKey: key) != nil ? errSecSuccess : errSecItemNotFound
            }
        )
    }
}
