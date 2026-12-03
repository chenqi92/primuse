import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class LocalVolumeRecoveryTests: XCTestCase {
    private let timestamp = Date(timeIntervalSince1970: 1_750_000_000)

    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: UInt64

        init(start: UInt64 = 1_000_000_000) {
            self.current = start
        }

        func now() -> UInt64 {
            lock.withLock { current }
        }

        func advance(by nanoseconds: UInt64) {
            lock.withLock { current &+= nanoseconds }
        }
    }

    private final class RootBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: [LocalBookmarkStore.ResolvedReference]

        init(_ value: [LocalBookmarkStore.ResolvedReference]) {
            self.value = value
        }

        func get() -> [LocalBookmarkStore.ResolvedReference] {
            lock.withLock { value }
        }

        func set(_ newValue: [LocalBookmarkStore.ResolvedReference]) {
            lock.withLock { value = newValue }
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func increment() {
            lock.withLock { value += 1 }
        }

        func get() -> Int {
            lock.withLock { value }
        }
    }

    private func write(_ title: String, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        func frame(_ key: String, _ value: String) -> Data {
            let text = Data([0]) + Data(value.utf8)
            return Data(key.utf8) + Data([0, 0, 0, UInt8(text.count), 0, 0]) + text
        }
        var tags = frame("TIT2", title)
        tags.append(Data(repeating: 0, count: 100 - tags.count))
        var bytes = Data([0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, 100]) + tags
        let audio = Data([0xFF, 0xFB, 0x90, 0x64]) + Data(repeating: 0, count: 413)
        for _ in 0..<100 { bytes.append(audio) }
        try bytes.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: file.path)
    }

    private func storeBookmark(for directory: URL, sourceID: String) throws {
        #if os(macOS)
        try LocalBookmarkStore.save(sourceID: sourceID, url: directory)
        #else
        let bookmark = try directory.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        UserDefaults.standard.set(bookmark, forKey: "primuse.localBookmark." + sourceID)
        #endif
    }

    func testLocalFileSourceRecoversAfterLateMountThroughCachedSourceManagerConnector() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let volumeDir = tempRoot.appendingPathComponent("ExternalDisk", isDirectory: true)
        let trackRelPath = "/Album/Track.mp3"
        let file = volumeDir.appendingPathComponent("Album/Track.mp3")
        let fallbackDir = tempRoot.appendingPathComponent("FallbackShouldNotBeUsed", isDirectory: true)
        try write("LateMountTrack", to: file)
        try FileManager.default.createDirectory(at: fallbackDir, withIntermediateDirectories: true)
        let sourceID = "test-late-mount-\(UUID().uuidString)"
        try storeBookmark(for: volumeDir, sourceID: sourceID)
        addTeardownBlock { LocalBookmarkStore.remove(sourceID: sourceID); try? FileManager.default.removeItem(at: tempRoot) }
        try FileManager.default.removeItem(at: volumeDir)
        XCTAssertEqual(LocalBookmarkStore.resolveReferences(sourceID: sourceID)?.isEmpty, true)

        let source = MusicSource(id: sourceID, name: "External SSD", type: .local, basePath: fallbackDir.path,
            extraConfig: MusicSource.encodeScannedDirectories(["/"], into: nil, type: .local))
        let song = Song(id: "song-\(UUID())", title: "LateMountTrack", fileFormat: .mp3, filePath: trackRelPath, sourceID: source.id, fileSize: 4096)
        let local = LocalFileSource(sourceID: sourceID, basePath: fallbackDir)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in local })

        // Repeated probes while unplugged must hit the negative cache without repeated bookmark IPC.
        for _ in 0..<10 {
            let direct = await manager.directLocalFileURL(for: song)
            XCTAssertNil(direct)
            let outcome = try await local.refreshLocalSong(song, notified: false)
            guard case .deferred(.inaccessible) = outcome else {
                return XCTFail("Expected .deferred(.inaccessible) while volume is unplugged")
            }
        }
        let unpluggedCount = await local.referenceResolutionCount
        XCTAssertEqual(unpluggedCount, 1, "Unplugged probes must throttle bookmark resolution")
        do {
            _ = try await manager.resolveURL(for: song, acquirePlaybackCacheLease: false)
            XCTFail("Unmounted bookmarked local source must fail closed")
        } catch SourceError.credentialUnavailable {}

        // Mounting the disk + volume/foreground signal invalidates the negative cache immediately.
        try write("LateMountTrack", to: file)
        #if os(macOS)
        LocalVolumeEventLog.shared.recordVolumeEvent(volumeURL: volumeDir)
        #else
        LocalVolumeEventLog.shared.recordForegroundReturn()
        #endif
        let resolvedAfterMount = try await manager.resolveURL(for: song, acquirePlaybackCacheLease: false)
        XCTAssertEqual(resolvedAfterMount.resolvingSymlinksInPath().path, file.resolvingSymlinksInPath().path)
        let directAfterMount = await manager.directLocalFileURL(for: song)
        XCTAssertEqual(directAfterMount?.resolvingSymlinksInPath().path, file.resolvingSymlinksInPath().path)

        // Monotonic negative-cache cooldown expires deterministically without any OS event.
        let clock = MutableClock()
        let cooldownLocal = LocalFileSource(sourceID: sourceID, basePath: fallbackDir)
        await cooldownLocal.setUptimeProviderForTesting { clock.now() }
        await cooldownLocal.setUnavailableRetryCooldownForTesting(5_000_000_000)
        try FileManager.default.removeItem(at: volumeDir)
        do { try await cooldownLocal.connect() } catch SourceError.credentialUnavailable {}
        try write("LateMountTrack", to: file)
        clock.advance(by: 4_000_000_000)
        do { try await cooldownLocal.connect() } catch SourceError.credentialUnavailable {}
        let beforeCooldownCount = await cooldownLocal.referenceResolutionCount
        XCTAssertEqual(beforeCooldownCount, 1)

        clock.advance(by: 1_000_000_000)
        try await cooldownLocal.connect()
        let afterCooldownCount = await cooldownLocal.referenceResolutionCount
        XCTAssertEqual(afterCooldownCount, 2)
    }

    func testLocalFileSourceThrottlesReResolutionWhileRootStaysUnreachable() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let mountA = tempRoot.appendingPathComponent("UnreachableA", isDirectory: true)
        let mountB = tempRoot.appendingPathComponent("RemountedB", isDirectory: true)
        let fileA = mountA.appendingPathComponent("Album/Track.mp3")
        let fileB = mountB.appendingPathComponent("Album/Track.mp3")
        try write("TrackA", to: fileA)
        addTeardownBlock { try? FileManager.default.removeItem(at: tempRoot) }

        let activeRoots = RootBox([.init(virtualPathComponent: nil, url: mountA, isDirectory: true)])
        let clock = MutableClock()
        let sourceID = "test-unreachable-throttle-\(UUID())"
        let local = LocalFileSource(sourceID: sourceID, basePath: mountA)
        await local.setUptimeProviderForTesting { clock.now() }
        await local.setUnavailableRetryCooldownForTesting(5_000_000_000)
        await local.setReferenceResolverForTesting { _ in activeRoots.get() }
        try await local.connect()
        let initialCount = await local.referenceResolutionCount
        XCTAssertEqual(initialCount, 1)

        // Root disappears while bookmark still resolves to missing mountA: only the first check re-resolves.
        try FileManager.default.removeItem(at: mountA)
        let song = Song(id: "s-\(UUID())", title: "T", fileFormat: .mp3, filePath: "/Album/Track.mp3", sourceID: sourceID, fileSize: 6)
        for _ in 0..<20 {
            do { _ = try await local.localURL(for: "/Album/Track.mp3"); XCTFail("Expected missing file") } catch {}
            _ = try? await local.refreshLocalSong(song, notified: false)
        }
        let throttledCount = await local.referenceResolutionCount
        XCTAssertEqual(throttledCount, 2, "Unreachable root must throttle repeated re-resolutions")

        // Volume/foreground event immediately invalidates the unreachable cooldown and picks up mountB.
        try write("TrackB", to: fileB)
        activeRoots.set([.init(virtualPathComponent: nil, url: mountB, isDirectory: true)])
        #if os(macOS)
        LocalVolumeEventLog.shared.recordVolumeEvent(volumeURL: mountB)
        #else
        LocalVolumeEventLog.shared.recordForegroundReturn()
        #endif
        let recovered = try await local.localURL(for: "/Album/Track.mp3")
        XCTAssertEqual(recovered.resolvingSymlinksInPath().path, fileB.resolvingSymlinksInPath().path)
        let afterEventCount = await local.referenceResolutionCount
        XCTAssertEqual(afterEventCount, 3)

        // Monotonic cooldown expiry re-resolves mountB -> mountA deterministically without an OS event.
        try FileManager.default.removeItem(at: mountB)
        _ = try? await local.localURL(for: "/Album/Track.mp3")
        let beforeExpiryCount = await local.referenceResolutionCount
        XCTAssertEqual(beforeExpiryCount, 4)
        try write("TrackA2", to: fileA)
        activeRoots.set([.init(virtualPathComponent: nil, url: mountA, isDirectory: true)])

        clock.advance(by: 4_000_000_000)
        let stillThrottled = try? await local.localURL(for: "/Album/Track.mp3")
        XCTAssertNil(stillThrottled)
        let duringCooldownCount = await local.referenceResolutionCount
        XCTAssertEqual(duringCooldownCount, 4)

        clock.advance(by: 1_000_000_000)
        let resolvedAfterCooldown = try await local.localURL(for: "/Album/Track.mp3")
        XCTAssertEqual(resolvedAfterCooldown.resolvingSymlinksInPath().path, fileA.resolvingSymlinksInPath().path)
        let finalCount = await local.referenceResolutionCount
        XCTAssertEqual(finalCount, 5)
    }

    func testMultiRootSourceThrottlesForcedScanAndWritebackWhileOneRootIsUnreachable() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let healthyRoot = tempRoot.appendingPathComponent("HealthyRoot", isDirectory: true)
        let unpluggedRoot = tempRoot.appendingPathComponent("UnpluggedRoot", isDirectory: true)
        for index in 0..<12 {
            try write("Track \(index)", to: healthyRoot.appendingPathComponent("Dir\(index)/Track\(index).mp3"))
        }
        try write("External", to: unpluggedRoot.appendingPathComponent("Ext.mp3"))
        addTeardownBlock { try? FileManager.default.removeItem(at: tempRoot) }

        let activeRoots = RootBox([
            .init(virtualPathComponent: "HealthyRoot", url: healthyRoot, isDirectory: true),
            .init(virtualPathComponent: "UnpluggedRoot", url: unpluggedRoot, isDirectory: true),
        ])
        let clock = MutableClock()
        let sourceID = "test-multi-root-throttle-\(UUID())"
        let local = LocalFileSource(sourceID: sourceID, basePath: healthyRoot)
        await local.setUptimeProviderForTesting { clock.now() }
        await local.setUnavailableRetryCooldownForTesting(5_000_000_000)
        await local.setReferenceResolverForTesting { _ in activeRoots.get() }
        try await local.connect()
        let initialCount = await local.referenceResolutionCount
        XCTAssertEqual(initialCount, 1)

        // Unplug one of the two roots while the healthy root stays mounted.
        try FileManager.default.removeItem(at: unpluggedRoot)

        // Scanning N directories on the healthy root must not re-resolve on every listFiles call.
        for index in 0..<12 {
            let items = try await local.listFiles(at: "/HealthyRoot/Dir\(index)")
            XCTAssertEqual(items.count, 1)
        }
        let afterScanCount = await local.referenceResolutionCount
        XCTAssertEqual(afterScanCount, 2, "Directory scans on healthy roots must throttle while another root is unreachable")

        // Batch forced writeback / probe calls across N tracks may bypass the cooldown at most once per window.
        for index in 0..<12 {
            let trackPath = "/HealthyRoot/Dir\(index)/Track\(index).mp3"
            try await local.prepareForMetadataWriteback(at: trackPath)
            let state = try await local.metadataWritebackState(for: trackPath)
            XCTAssertGreaterThan(state.fileSize, 0)
        }
        let afterBatchWritebackCount = await local.referenceResolutionCount
        XCTAssertEqual(afterBatchWritebackCount, 3, "Forced writeback calls must be bounded to one retry per cooldown window")

        // Advancing past the cooldown permits one fresh forced retry, then throttles again.
        clock.advance(by: 5_000_000_000)
        for index in 0..<6 {
            try await local.prepareForMetadataWriteback(at: "/HealthyRoot/Dir\(index)/Track\(index).mp3")
        }
        let afterCooldownForcedCount = await local.referenceResolutionCount
        XCTAssertEqual(afterCooldownForcedCount, 4)

        // A volume/foreground event permits immediate re-resolution and clears throttling once all roots return.
        try write("ExternalBack", to: unpluggedRoot.appendingPathComponent("Ext.mp3"))
        #if os(macOS)
        LocalVolumeEventLog.shared.recordVolumeEvent(volumeURL: unpluggedRoot)
        #else
        LocalVolumeEventLog.shared.recordForegroundReturn()
        #endif
        let restoredItems = try await local.listFiles(at: "/UnpluggedRoot")
        XCTAssertEqual(restoredItems.count, 1)
        let afterRestoreCount = await local.referenceResolutionCount
        XCTAssertEqual(afterRestoreCount, 5)
    }

    func testPreviouslyUnreachableRootReResolvesOnceWithoutVolumeEventWhenReachableAgain() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let healthyRoot = tempRoot.appendingPathComponent("HealthyRoot", isDirectory: true)
        let unpluggedRoot = tempRoot.appendingPathComponent("UnpluggedRoot", isDirectory: true)
        let restoredRoot = tempRoot.appendingPathComponent("RestoredRoot", isDirectory: true)
        try write("Healthy", to: healthyRoot.appendingPathComponent("Keep.mp3"))
        try write("External", to: unpluggedRoot.appendingPathComponent("Ext.mp3"))
        addTeardownBlock { try? FileManager.default.removeItem(at: tempRoot) }

        let activeRoots = RootBox([
            .init(virtualPathComponent: "HealthyRoot", url: healthyRoot, isDirectory: true),
            .init(virtualPathComponent: "UnpluggedRoot", url: unpluggedRoot, isDirectory: true),
        ])
        let clock = MutableClock()
        let sourceID = "test-unreachable-recovery-\(UUID())"
        let recoveries = Counter()
        let observer = NotificationCenter.default.addObserver(
            forName: .primuseLocalReferenceDidRecover,
            object: nil,
            queue: nil
        ) { note in
            if note.userInfo?["sourceID"] as? String == sourceID {
                recoveries.increment()
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let local = LocalFileSource(sourceID: sourceID, basePath: healthyRoot)
        await local.setUptimeProviderForTesting { clock.now() }
        await local.setUnavailableRetryCooldownForTesting(5_000_000_000)
        await local.setReferenceResolverForTesting { _ in activeRoots.get() }
        try await local.connect()
        var count = await local.referenceResolutionCount
        XCTAssertEqual(count, 1)

        try FileManager.default.removeItem(at: unpluggedRoot)
        _ = try await local.listFiles(at: "/HealthyRoot")
        _ = try await local.listFiles(at: "/HealthyRoot")
        count = await local.referenceResolutionCount
        XCTAssertEqual(count, 2)
        XCTAssertEqual(recoveries.get(), 0)

        try write("ExternalBack", to: unpluggedRoot.appendingPathComponent("ExtBack.mp3"))
        let samePathItems = try await local.listFiles(at: "/UnpluggedRoot")
        XCTAssertEqual(samePathItems.map(\.name), ["ExtBack.mp3"])
        count = await local.referenceResolutionCount
        XCTAssertEqual(count, 3)
        XCTAssertEqual(recoveries.get(), 1)

        for _ in 0..<5 {
            _ = try await local.listFiles(at: "/UnpluggedRoot")
            _ = try await local.listFiles(at: "/HealthyRoot")
            try await local.connect()
        }
        clock.advance(by: 10_000_000_000)
        _ = try await local.listFiles(at: "/UnpluggedRoot")
        count = await local.referenceResolutionCount
        XCTAssertEqual(count, 3)
        XCTAssertEqual(recoveries.get(), 1)

        try FileManager.default.removeItem(at: unpluggedRoot)
        _ = try await local.listFiles(at: "/HealthyRoot")
        _ = try await local.listFiles(at: "/HealthyRoot")
        count = await local.referenceResolutionCount
        XCTAssertEqual(count, 4)

        try write("Stale", to: unpluggedRoot.appendingPathComponent("Stale.mp3"))
        try write("Recovered", to: restoredRoot.appendingPathComponent("Recovered.mp3"))
        activeRoots.set([
            .init(virtualPathComponent: "HealthyRoot", url: healthyRoot, isDirectory: true),
            .init(virtualPathComponent: "UnpluggedRoot", url: restoredRoot, isDirectory: true),
        ])
        let replacedItems = try await local.listFiles(at: "/UnpluggedRoot")
        XCTAssertEqual(replacedItems.map(\.name), ["Recovered.mp3"])
        count = await local.referenceResolutionCount
        XCTAssertEqual(count, 5)
        XCTAssertEqual(recoveries.get(), 2)

        _ = try await local.listFiles(at: "/UnpluggedRoot")
        try await local.connect()
        count = await local.referenceResolutionCount
        XCTAssertEqual(count, 5)
        XCTAssertEqual(recoveries.get(), 2)
    }

    func testLocalFileSourceRecoversAfterUnmountAndReconnectAtNewMountPath() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let mountA = tempRoot.appendingPathComponent("MountA", isDirectory: true)
        let mountB = tempRoot.appendingPathComponent("MountB", isDirectory: true)
        let fileB = mountB.appendingPathComponent("Album/Track.mp3")
        try write("TrackA", to: mountA.appendingPathComponent("Album/Track.mp3"))

        let sourceID = "test-remount-\(UUID())"
        try storeBookmark(for: mountA, sourceID: sourceID)
        addTeardownBlock { LocalBookmarkStore.remove(sourceID: sourceID); try? FileManager.default.removeItem(at: tempRoot) }

        let refreshConnector = LocalFileSource(sourceID: sourceID, basePath: mountA)
        let prepareConnector = LocalFileSource(sourceID: sourceID, basePath: mountA)
        let probeConnector = LocalFileSource(sourceID: sourceID, basePath: mountA)
        try await refreshConnector.connect()
        try await prepareConnector.connect()
        try await probeConnector.connect()

        // Mid-session remount to a new mount path BEFORE any track is played.
        try FileManager.default.removeItem(at: mountA)
        try write("TrackB-Remounted", to: fileB)
        try storeBookmark(for: mountB, sourceID: sourceID)

        let fileBValues = try fileB.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let fileBSize = Int64(fileBValues.fileSize ?? 0)
        let matchingSong = Song(id: "song-remount-\(UUID())", title: "Track", fileFormat: .mp3,
            filePath: "/Album/Track.mp3", sourceID: sourceID, fileSize: fileBSize, lastModified: fileBValues.contentModificationDate)
        let refreshOutcome = try await refreshConnector.refreshLocalSong(matchingSong, notified: false)
        guard case .unchanged = refreshOutcome else {
            return XCTFail("refreshLocalSong must re-resolve remounted root before playback, got \(refreshOutcome)")
        }
        try await prepareConnector.prepareForMetadataWriteback(at: "/Album/Track.mp3")
        let probeState = try await probeConnector.metadataWritebackState(for: "/Album/Track.mp3")
        XCTAssertEqual(probeState.fileSize, fileBSize)
        let remountedURL = try await refreshConnector.localURL(for: "/Album/Track.mp3")
        XCTAssertEqual(remountedURL.resolvingSymlinksInPath().path, fileB.resolvingSymlinksInPath().path)
    }

    func testLocalReferenceRefreshServiceReattachesPresenterAfterLateMountRecovery() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let healthyDir = tempRoot.appendingPathComponent("HealthyDisk", isDirectory: true)
        let volumeDir = tempRoot.appendingPathComponent("ExternalDisk", isDirectory: true)
        let unrelatedDMG = tempRoot.appendingPathComponent("UnrelatedImage", isDirectory: true)
        try write("HealthyTrack", to: healthyDir.appendingPathComponent("Keep.mp3"))
        let file = volumeDir.appendingPathComponent("Album/Track.mp3")
        try write("LateWatch", to: file)

        let healthySource = MusicSource(id: "test-healthy-watch-\(UUID())", name: "Healthy", type: .local,
            basePath: healthyDir.path, extraConfig: MusicSource.encodeScannedDirectories(["/"], into: nil, type: .local))
        let source = MusicSource(id: "test-late-watch-\(UUID())", name: "External Watch", type: .local,
            basePath: volumeDir.path, extraConfig: MusicSource.encodeScannedDirectories(["/"], into: nil, type: .local))
        try storeBookmark(for: healthyDir, sourceID: healthySource.id)
        try storeBookmark(for: volumeDir, sourceID: source.id)
        addTeardownBlock {
            LocalBookmarkStore.remove(sourceID: healthySource.id)
            LocalBookmarkStore.remove(sourceID: source.id)
            try? FileManager.default.removeItem(at: tempRoot)
        }

        try FileManager.default.removeItem(at: volumeDir)
        let healthyLocal = LocalFileSource(sourceID: healthySource.id, basePath: healthyDir)
        let local = LocalFileSource(sourceID: source.id, basePath: volumeDir)
        let manager = SourceManager(sourcesProvider: { [healthySource, source] },
            connectorFactory: { $0.id == healthySource.id ? healthyLocal : local })
        let library = MusicLibrary(storageDirectory: tempRoot.appendingPathComponent("Library"))
        let store = SourcesStore(storageDirectoryURL: tempRoot.appendingPathComponent("Sources"))
        store.add(healthySource); store.add(source)
        let scan = ScanService(fileManager: LocalVolumeTestFileManager(root: tempRoot),
            connectorProvider: { $0.id == healthySource.id ? healthyLocal : local },
            diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) })
        let service = LocalReferenceRefreshService(sourcesStore: store, sourceManager: manager, library: library, scanService: scan,
            scraperService: MusicScraperService(sourceManager: manager, checkpointDirectory: tempRoot),
            automaticRefreshEnabled: { _ in true }, automaticWorkAllowed: { true })
        service.start()
        defer { service.stop() }

        func hasPresenter(for path: URL) -> Bool {
            NSFileCoordinator.filePresenters.contains { $0.presentedItemURL?.resolvingSymlinksInPath().path == path.resolvingSymlinksInPath().path }
        }
        for _ in 0..<100 where !hasPresenter(for: healthyDir) { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(hasPresenter(for: healthyDir))
        XCTAssertFalse(hasPresenter(for: volumeDir))

        let healthyPresenterID = try XCTUnwrap(service.presentersBySourceID[healthySource.id]?.first.map(ObjectIdentifier.init))
        #if os(macOS)
        let healthyStreamID = try XCTUnwrap(service.eventStreams[healthySource.id].map(ObjectIdentifier.init))
        #endif

        // Unrelated volume mount/unmount must never tear down healthy presenters or FSEventStreams.
        service.handleVolumeChange(kind: .mounted, volumeURL: unrelatedDMG)
        service.handleVolumeChange(kind: .unmounted, volumeURL: unrelatedDMG)
        let idleDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while service.presenterReconciliationTask != nil, ContinuousClock.now < idleDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(service.presentersBySourceID[healthySource.id]?.first.map(ObjectIdentifier.init), healthyPresenterID)
        #if os(macOS)
        XCTAssertEqual(service.eventStreams[healthySource.id].map(ObjectIdentifier.init), healthyStreamID)
        #endif

        // Late-mount recovery attaches ExternalDisk without recreating HealthyDisk's watcher.
        do { try await local.connect() } catch SourceError.credentialUnavailable {}
        try write("LateWatch", to: file)
        #if os(macOS)
        LocalVolumeEventLog.shared.recordVolumeEvent(volumeURL: volumeDir)
        #else
        LocalVolumeEventLog.shared.recordForegroundReturn()
        #endif
        try await local.connect()

        for _ in 0..<100 where !hasPresenter(for: volumeDir) { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(hasPresenter(for: volumeDir))
        XCTAssertEqual(service.presentersBySourceID[healthySource.id]?.first.map(ObjectIdentifier.init), healthyPresenterID)
        #if os(macOS)
        XCTAssertEqual(service.eventStreams[healthySource.id].map(ObjectIdentifier.init), healthyStreamID)

        // Unmounting ExternalDisk tears down only ExternalDisk and leaves HealthyDisk intact.
        try FileManager.default.removeItem(at: volumeDir)
        service.handleVolumeChange(kind: .unmounted, volumeURL: volumeDir)
        let unmountDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (hasPresenter(for: volumeDir) || service.eventStreams[source.id] != nil), ContinuousClock.now < unmountDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(hasPresenter(for: volumeDir))
        XCTAssertNil(service.eventStreams[source.id])
        XCTAssertEqual(service.presentersBySourceID[healthySource.id]?.first.map(ObjectIdentifier.init), healthyPresenterID)
        XCTAssertEqual(service.eventStreams[healthySource.id].map(ObjectIdentifier.init), healthyStreamID)
        #endif
    }

    func testLexicalVolumePathNormalizationMatchesPrivateAliasWithoutFilesystemIO() {
        let nonExistentVar = URL(fileURLWithPath: "/var/nonexistent-volume-\(UUID().uuidString)/Disk/", isDirectory: true)
        let nonExistentPrivateVar = URL(fileURLWithPath: "/private" + nonExistentVar.path, isDirectory: true)
        let normalizedVar = LocalVolumeEventLog.normalizedPath(for: nonExistentVar)
        let normalizedPrivateVar = LocalVolumeEventLog.normalizedPath(for: nonExistentPrivateVar)
        XCTAssertEqual(normalizedVar, normalizedPrivateVar)
        XCTAssertFalse(normalizedVar.hasSuffix("/"))
        XCTAssertTrue(LocalVolumeEventLog.path(normalizedPrivateVar + "/Music", isInsideVolume: normalizedVar))

        let decomposed = URL(fileURLWithPath: "/Volumes/Cafe\u{0301}", isDirectory: true)
        let precomposed = URL(fileURLWithPath: "/Volumes/Caf\u{00E9}/", isDirectory: true)
        XCTAssertEqual(
            LocalVolumeEventLog.normalizedPath(for: decomposed),
            LocalVolumeEventLog.normalizedPath(for: precomposed)
        )
    }

    #if os(macOS)
    func testMacVolumeEventLogMatchesOnlyAffectedVolumeAndRevalidatesSamePathRemount() async throws {
        let log = LocalVolumeEventLog(observeSystemEvents: false)
        let g0 = log.currentGeneration
        let diskA = URL(fileURLWithPath: "/Volumes/DiskA", isDirectory: true)
        let diskB = URL(fileURLWithPath: "/Volumes/DiskB", isDirectory: true)
        log.recordVolumeEvent(volumeURL: diskA)
        let affected = log.checkForAffectedVolume(since: g0, rootPaths: ["/Volumes/DiskA/Music"])
        XCTAssertTrue(affected.affected); XCTAssertGreaterThan(affected.generation, g0)
        let unaffected = log.checkForAffectedVolume(since: g0, rootPaths: ["/Volumes/DiskB/Music"])
        XCTAssertFalse(unaffected.affected); XCTAssertEqual(unaffected.generation, affected.generation)
        XCTAssertFalse(log.checkForAffectedVolume(since: g0, rootPaths: ["/Volumes/DiskA 2/Music"]).affected)

        let samePathRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let mountDir = samePathRoot.appendingPathComponent("SamePathDisk", isDirectory: true)
        let replacementDir = samePathRoot.appendingPathComponent("ReplacementDisk", isDirectory: true)
        try write("Before", to: mountDir.appendingPathComponent("Track.mp3"))
        try write("After", to: replacementDir.appendingPathComponent("Track.mp3"))
        let sourceID = "test-mac-volume-event-\(UUID())"
        try storeBookmark(for: mountDir, sourceID: sourceID)
        addTeardownBlock { LocalBookmarkStore.remove(sourceID: sourceID); try? FileManager.default.removeItem(at: samePathRoot) }

        let local = LocalFileSource(sourceID: sourceID, basePath: mountDir)
        let initialURL = try await local.localURL(for: "/Track.mp3")
        XCTAssertEqual(initialURL.resolvingSymlinksInPath().path, mountDir.appendingPathComponent("Track.mp3").resolvingSymlinksInPath().path)
        // Unrelated volume mount event must not trigger re-resolution even if bookmark changed behind the scenes.
        try storeBookmark(for: replacementDir, sourceID: sourceID)
        LocalVolumeEventLog.shared.recordVolumeEvent(volumeURL: diskB)
        let stillCachedURL = try await local.localURL(for: "/Track.mp3")
        XCTAssertEqual(stillCachedURL.resolvingSymlinksInPath().path, mountDir.appendingPathComponent("Track.mp3").resolvingSymlinksInPath().path)
        // Volume event covering mountDir forces re-resolution even while mountDir still exists on disk.
        LocalVolumeEventLog.shared.recordVolumeEvent(volumeURL: mountDir)
        let revalidatedURL = try await local.localURL(for: "/Track.mp3")
        XCTAssertEqual(revalidatedURL.resolvingSymlinksInPath().path, replacementDir.appendingPathComponent("Track.mp3").resolvingSymlinksInPath().path)
    }
    #endif
}

private final class LocalVolumeTestFileManager: FileManager, @unchecked Sendable {
    let root: URL
    init(root: URL) { self.root = root; super.init() }
    override func urls(for directory: FileManager.SearchPathDirectory,
                       in domainMask: FileManager.SearchPathDomainMask) -> [URL] { [root] }
}
