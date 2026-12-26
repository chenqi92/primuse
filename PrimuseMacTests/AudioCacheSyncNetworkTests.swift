import Darwin
import Foundation
import Network
import os
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class AudioCacheSyncNetworkTests: XCTestCase {
    private var librariesToCleanUp: [MusicLibrary] = []
    private var directoriesToCleanUp: [URL] = []

    override func tearDown() async throws {
        for library in librariesToCleanUp {
            await library.stopCatalogMirror()
        }
        librariesToCleanUp.removeAll()
        for directory in directoriesToCleanUp {
            try? FileManager.default.removeItem(at: directory)
        }
        directoriesToCleanUp.removeAll()
        try await super.tearDown()
    }

    // MARK: - LAN address selection, path auto-heal & AWDL teardown

    func testAudioCacheSyncPreferredLocalAddressRequiresRunningAndPrefersRFC1918OverLinkLocal() {
        let upAndRunning = UInt32(IFF_UP | IFF_RUNNING)
        let upOnly = UInt32(IFF_UP)
        let loopback = UInt32(IFF_UP | IFF_RUNNING | IFF_LOOPBACK)

        // Link-local listed before Wi-Fi RFC1918, plus non-running RFC1918 and non-en interfaces.
        let candidates: [AudioCacheSyncInterfaceCandidate] = [
            .init(name: "lo0", address: "127.0.0.1", flags: loopback),
            .init(name: "utun0", address: "10.8.0.2", flags: upAndRunning),
            .init(name: "en0", address: "192.168.1.99", flags: upOnly),
            .init(name: "en2", address: "169.254.42.10", flags: upAndRunning),
            .init(name: "en1", address: "8.8.8.8", flags: upAndRunning),
            .init(name: "en3", address: "172.20.10.4", flags: upAndRunning),
        ]
        XCTAssertEqual(
            AudioCacheSyncNetworkPolicy.preferredLocalAddress(from: candidates),
            "172.20.10.4"
        )

        // 10/8 and 192.168/16 also outrank link-local.
        let tenVsLinkLocal: [AudioCacheSyncInterfaceCandidate] = [
            .init(name: "en0", address: "169.254.1.2", flags: upAndRunning),
            .init(name: "en1", address: "10.0.1.5", flags: upAndRunning),
        ]
        XCTAssertEqual(
            AudioCacheSyncNetworkPolicy.preferredLocalAddress(from: tenVsLinkLocal),
            "10.0.1.5"
        )

        // Falls back to running en* link-local only when no RFC1918 address exists.
        let linkLocalOnly: [AudioCacheSyncInterfaceCandidate] = [
            .init(name: "en0", address: "192.168.0.2", flags: upOnly),
            .init(name: "en4", address: "169.254.9.8", flags: upAndRunning),
        ]
        XCTAssertEqual(
            AudioCacheSyncNetworkPolicy.preferredLocalAddress(from: linkLocalOnly),
            "169.254.9.8"
        )

        // Returns nil when no running en* local IPv4 exists.
        let noneRunning: [AudioCacheSyncInterfaceCandidate] = [
            .init(name: "en0", address: "192.168.1.2", flags: upOnly),
            .init(name: "en1", address: "172.32.0.1", flags: upAndRunning),
            .init(name: "en2", address: "192.169.0.1", flags: upAndRunning),
        ]
        XCTAssertNil(AudioCacheSyncNetworkPolicy.preferredLocalAddress(from: noneRunning))
    }

    func testAudioCacheSyncAutoHealsAfterOfflineStartAndRefreshesCodeOnPathChange() async throws {
        let currentAddress = OSAllocatedUnfairLock<String?>(initialState: nil)
        let service = AudioCacheSyncService(
            advertisesBonjour: false,
            localAddressProvider: { currentAddress.withLock { $0 } }
        )
        defer { service.shutdownForTesting() }

        service.setApplicationActive(true)
        try await waitUntil { service.receiverState == .failed && service.listener == nil }
        XCTAssertEqual(service.receiverIssue, .networkUnavailable)
        XCTAssertNil(service.connectionCode)

        // Network returns: pathGeneration bump rebuilds the failed/nil listener automatically.
        currentAddress.withLock { $0 = "192.168.50.12" }
        NetworkMonitor.shared.simulatePathGenerationBumpForTesting()
        try await waitUntil { service.connectionCode != nil && service.receiverState == .directOnly }
        XCTAssertNil(service.receiverIssue)
        let initialInvitation = try XCTUnwrap(
            service.connectionCode.flatMap(AudioCacheSyncInvitation.parse)
        )
        XCTAssertEqual(initialInvitation.host, "192.168.50.12")

        // Network switches to a different LAN IP: connectionCode updates in place.
        currentAddress.withLock { $0 = "10.0.4.77" }
        NetworkMonitor.shared.simulatePathGenerationBumpForTesting()
        try await waitUntil {
            service.connectionCode.flatMap(AudioCacheSyncInvitation.parse)?.host == "10.0.4.77"
        }

        // Network drops again: receiver transitions cleanly to failed/nil listener for future auto-heal.
        currentAddress.withLock { $0 = nil }
        NetworkMonitor.shared.simulatePathGenerationBumpForTesting()
        try await waitUntil { service.receiverState == .failed && service.listener == nil }
        XCTAssertEqual(service.receiverIssue, .networkUnavailable)
        XCTAssertNil(service.connectionCode)
    }

    /// 收着缓存时换了网络:传着的时候不动监听,收完要马上给出新的连接码,不用等下一次换网络。
    func testAudioCacheSyncRecoversOnceTheTransferThatOutlivedTheNetworkChangeEnds() async throws {
        let address = OSAllocatedUnfairLock<String?>(initialState: "192.168.50.12")
        let service = AudioCacheSyncService(advertisesBonjour: false, localAddressProvider: { address.withLock { $0 } })
        defer { service.shutdownForTesting() }
        service.setApplicationActive(true)
        try await waitUntil { service.connectionCode != nil }
        let connection = service.simulateIncomingConnectionStartForTesting()

        address.withLock { $0 = nil }
        NetworkMonitor.shared.simulatePathGenerationBumpForTesting()
        try await waitUntil { service.receiverState == .failed }
        XCTAssertNotNil(service.listener, "a transfer is still running over it")
        address.withLock { $0 = "10.0.4.77" }
        NetworkMonitor.shared.simulatePathGenerationBumpForTesting()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(service.connectionCode)

        service.finishIncomingConnection(connection)

        try await waitUntil { service.connectionCode.flatMap(AudioCacheSyncInvitation.parse)?.host == "10.0.4.77" }
        XCTAssertNil(service.receiverIssue)
    }

    /// 没有局域网地址时,用 Bonjour 广播着的监听要留着:附近的设备走点对点还能找到这台。
    func testAnAdvertisedListenerStaysWithoutALocalAddress() throws {
        let service = AudioCacheSyncService(advertisesBonjour: false, localAddressProvider: { nil })
        defer { service.shutdownForTesting() }
        let advertised = try NWListener(using: .tcp)
        advertised.service = .init(name: "Primuse Test", type: AudioCacheSyncPolicy.serviceType)
        service.listener = advertised
        service.closeListenerNobodyCanReach()
        XCTAssertTrue(service.listener === advertised)

        service.listener = try NWListener(using: .tcp)
        service.closeListenerNobodyCanReach()
        XCTAssertNil(service.listener)
    }

    func testAudioCacheSyncDisablesAWDLWhenIncomingConnectionsFinishAfterSheetCloses() async throws {
        let service = AudioCacheSyncService(
            advertisesBonjour: false,
            localAddressProvider: { "192.168.88.20" }
        )
        defer { service.shutdownForTesting() }

        service.setApplicationActive(true)
        try await waitUntil { service.connectionCode != nil }
        XCTAssertFalse(service.listenerIncludesPeerToPeer)

        // Presenting the sync interface and restarting networking enables AWDL on the listener.
        service.setSyncInterfacePresented(true)
        service.retryNetworking(discover: false)
        try await waitUntil { service.connectionCode != nil && service.listenerIncludesPeerToPeer }

        // While an incoming connection is active, closing the sheet must NOT tear down the listener.
        let connectionID = service.simulateIncomingConnectionStartForTesting()
        service.setSyncInterfacePresented(false)
        XCTAssertTrue(service.listenerIncludesPeerToPeer)
        XCTAssertFalse(service.shouldRestartListenerWithoutPeerToPeer)

        // Once active incoming connections reach 0, listener restarts with includePeerToPeer = false.
        service.finishIncomingConnection(connectionID)
        XCTAssertEqual(service.activeIncomingConnectionCount, 0)
        XCTAssertFalse(service.listenerIncludesPeerToPeer)
        try await waitUntil { service.connectionCode != nil && service.receiverState == .directOnly }
        XCTAssertFalse(service.listenerIncludesPeerToPeer)
    }

    // MARK: - Idle-sleep activity assertion lifecycle

    func testMacTransferSleepAssertionAcquiresIdempotentlyAndReleasesCleanly() {
        let assertion = MacTransferSleepAssertion()
        XCTAssertFalse(assertion.isHolding)

        assertion.update(holds: true, reason: "Unit test LAN transfer")
        XCTAssertTrue(assertion.isHolding)
        assertion.update(holds: true, reason: "Unit test LAN transfer repeat")
        XCTAssertTrue(assertion.isHolding)

        assertion.update(holds: false, reason: "Unit test LAN transfer")
        XCTAssertFalse(assertion.isHolding)
        assertion.release()
        XCTAssertFalse(assertion.isHolding)
    }

    // MARK: - Plan frame timeout (120s), receive-loop error rethrow & single-point lease release

    func testAudioCacheSyncPlanTimeoutReceiveLoopAbortPolicyAndSinglePointLeaseRelease() async throws {
        XCTAssertEqual(AudioCacheSyncPolicy.planFrameTimeout, 120)
        XCTAssertGreaterThan(AudioCacheSyncPolicy.planFrameTimeout, AudioCacheSyncPolicy.frameIdleTimeout)

        XCTAssertTrue(AudioCacheSyncPolicy.shouldAbortReceiveLoop(for: CancellationError(), isTaskCancelled: false))
        XCTAssertTrue(AudioCacheSyncPolicy.shouldAbortReceiveLoop(for: NWError.posix(.ECONNRESET), isTaskCancelled: false))
        XCTAssertTrue(AudioCacheSyncPolicy.shouldAbortReceiveLoop(for: AudioCacheSyncSocketError.connectionClosed, isTaskCancelled: false))
        XCTAssertTrue(AudioCacheSyncPolicy.shouldAbortReceiveLoop(for: AudioCacheSyncImportError.incomplete, isTaskCancelled: true))
        XCTAssertFalse(AudioCacheSyncPolicy.shouldAbortReceiveLoop(for: AudioCacheSyncImportError.incomplete, isTaskCancelled: false))

        // Verify failing finishAudioCacheSyncImport + subsequent cancelAudioCacheSyncImport releases lease once.
        let root = try makeTempDirectory("cache-sync-single-lease")
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        let offlineDir = root.appendingPathComponent("offline", isDirectory: true)
        let downloadsDir = root.appendingPathComponent("downloads", isDirectory: true)
        for directory in [cacheDir, offlineDir, downloadsDir] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        let source = MusicSource(id: UUID().uuidString, name: "Sync Lease Fixture", type: .navidrome)
        let song = Song(
            id: "lease-song-\(UUID().uuidString)",
            title: "Lease Guard",
            fileFormat: .flac,
            filePath: "/songs/lease.flac",
            sourceID: source.id,
            fileSize: 256
        )
        let library = MusicLibrary(
            storageDirectory: root.appendingPathComponent("library"),
            catalogMirroring: .enabled(startDelay: .zero)
        )
        librariesToCleanUp.append(library)
        await library.whenReady()
        library.addSongs([song], affectedSourceIDs: [source.id])
        await library.waitForCatalogMirror()

        let cacheManager = AudioCacheManager(
            cacheDirectory: cacheDir,
            offlineDirectory: offlineDir,
            downloadsDirectory: downloadsDir
        )
        let manager = SourceManager(sourcesProvider: { [source] })
        manager.catalogReaderProvider = { [weak library] in
            guard let host = library?.catalogHost, host.revisions.isReadable else { return nil }
            return host.reader
        }
        manager.librarySongsAreLoaded = { false }

        let deadline = Date().addingTimeInterval(3)
        while !(await manager.prepareAutomaticOfflineDownload(song: song, forceRedownload: false)) {
            guard Date() < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(20))
        }

        let reservation = try await manager.beginAudioCacheSyncImport(
            for: song,
            expectedByteCount: 256,
            audioCacheManager: cacheManager,
            cacheRootURL: cacheDir
        )
        XCTAssertTrue(reservation.isLeaseHeld)
        // Write truncated staging file (64 bytes instead of 256) so finishAudioCacheSyncImport throws .incomplete.
        try Data(repeating: 0xAA, count: 64).write(to: reservation.stagingURL)

        do {
            try await manager.finishAudioCacheSyncImport(reservation, audioCacheManager: cacheManager)
            XCTFail("Expected incomplete staging file to fail import")
        } catch AudioCacheSyncImportError.incomplete {
            // Expected
        }

        XCTAssertFalse(reservation.isLeaseHeld, "Failed finishAudioCacheSyncImport must consume and release lease once")
        // Simulate handleIncomingConnection calling cancelAudioCacheSyncImport in its catch block:
        await manager.cancelAudioCacheSyncImport(reservation, audioCacheManager: cacheManager)
        XCTAssertNil(reservation.consumeLease())
        XCTAssertFalse(FileManager.default.fileExists(atPath: reservation.stagingURL.path))

        // Path family must now be free to re-acquire cleanly.
        let reacquired = await cacheManager.acquirePathFamilyLease(path: reservation.relativePath, reserveBytes: 0)
        XCTAssertNotNil(reacquired)
        if let reacquired {
            await cacheManager.releasePathFamilyLease(reacquired)
        }
    }

    // MARK: - Helpers

    private func makeTempDirectory(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        directoriesToCleanUp.append(dir)
        return dir
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !predicate() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for expected state")
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
