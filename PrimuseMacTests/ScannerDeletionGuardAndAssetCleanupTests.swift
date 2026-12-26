import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import PrimuseKit
import UniformTypeIdentifiers
import XCTest
@testable import Primuse

@MainActor
final class ScannerDeletionGuardAndAssetCleanupTests: XCTestCase {
    private var librariesToCleanUp: [MusicLibrary] = []
    private var directoriesToCleanUp: [URL] = []

    override func tearDown() async throws {
        for library in librariesToCleanUp {
            await library.waitForCatalogMirror()
            await library.stopCatalogMirror()
            library.catalogHost?.link.owner = nil
        }
        librariesToCleanUp.removeAll()
        for directory in directoriesToCleanUp {
            try? FileManager.default.removeItem(at: directory)
        }
        directoriesToCleanUp.removeAll()
        try await super.tearDown()
    }

    private func bindLoopbackListener() throws -> (fd: Int32, port: Int) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bindRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindRC, 0)
        XCTAssertEqual(Darwin.listen(fd, 8), 0)
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRC = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        XCTAssertEqual(nameRC, 0)
        return (fd, Int(UInt16(bigEndian: bound.sin_port)))
    }

    func testRoutedConnectorPreservesDeletionConfirmationAndWritebackCacheInvalidation() async throws {
        let listener = try bindLoopbackListener()
        defer { Darwin.close(listener.fd) }
        let source = MusicSource(
            id: UUID().uuidString,
            name: "Dual-Route WebDAV",
            type: .webdav,
            connectionConfiguration: SourceConnectionConfiguration(
                localEndpoint: SourceConnectionEndpoint(host: "127.0.0.1", port: listener.port, useSsl: false, pathPrefix: "/dav"),
                publicEndpoint: SourceConnectionEndpoint(host: "127.0.0.1", port: listener.port, useSsl: false, pathPrefix: "/dav")
            ),
            username: "listener"
        )
        let spy = RoutedCapabilitySpyConnector(sourceID: source.id)
        let manager = SourceManager(
            sourcesProvider: { [source] },
            connectorFactory: { _ in spy }
        )
        let routed = manager.connector(for: source)
        let confirming = try XCTUnwrap(routed as? any DestructiveDirectoryListingConfirmingConnector)

        let confirmed = try await confirming.listFiles(
            at: "/Music",
            confirmingPreviouslyObservedPaths: ["/Music/01.flac"]
        )
        XCTAssertEqual(confirmed.map(\.path), ["/Music/01.flac"])
        let observedPaths = await spy.confirmedMissingChecks
        XCTAssertEqual(observedPaths, [Set(["/Music/01.flac"])])

        let song = Song(id: "s1", title: "Track", fileFormat: .flac, filePath: "/Music/01.flac", sourceID: source.id)
        await manager.invalidateReadCachesAfterSidecarWrite(
            for: song,
            paths: ["/Music/01.lrc", "/Music/01.flac", "/Music/01.lrc"]
        )
        let invalidated = await spy.invalidatedPaths
        XCTAssertEqual(Set(invalidated), ["/Music/01.lrc", "/Music/01.flac"])
        XCTAssertEqual(invalidated.count, 2)
    }

    func testTotalWipeoutAndLocalFolderRescanGuardsSuppressSingleShotDeletion() {
        let smallExisting: Set<String> = ["s1", "s2", "s3", "s4"]
        let wipeoutPlan = ServerCatalogDeletionConfirmationPolicy.plan(
            existingSongIDs: smallExisting,
            authoritativeSongIDs: [],
            previousMissingCounts: [:],
            previousEvidenceRevision: nil,
            currentRevision: "walk-1",
            authority: .authoritative
        )
        XCTAssertTrue(wipeoutPlan.isMassDisappearance)
        XCTAssertTrue(wipeoutPlan.holdsMassDisappearance)
        XCTAssertTrue(wipeoutPlan.confirmedDeletionSongIDs.isEmpty)

        let partialSmallEdit = ServerCatalogDeletionConfirmationPolicy.plan(
            existingSongIDs: smallExisting,
            authoritativeSongIDs: ["s1"],
            previousMissingCounts: [:],
            previousEvidenceRevision: nil,
            currentRevision: "walk-1",
            authority: .authoritative
        )
        XCTAssertFalse(partialSmallEdit.isMassDisappearance)
        XCTAssertEqual(partialSmallEdit.confirmedDeletionSongIDs, ["s2", "s3", "s4"])

        let stableSnap = LocalFolderRescanRootSnapshot(
            exists: true, isDirectory: true, isEmptyDirectory: false, deviceID: 42, inode: 100, isMountPoint: false
        )
        XCTAssertTrue(LocalFolderRescanSafety.shouldSuppressSingleShotPrune(
            priorScopedCount: 8, visitedCount: 0, removedCount: 8,
            preSnapshots: ["/NAS": stableSnap], postSnapshots: ["/NAS": stableSnap]
        ))
        let remountedSnap = LocalFolderRescanRootSnapshot(
            exists: true, isDirectory: true, isEmptyDirectory: false, deviceID: 99, inode: 100, isMountPoint: true
        )
        XCTAssertTrue(LocalFolderRescanSafety.shouldSuppressSingleShotPrune(
            priorScopedCount: 4, visitedCount: 3, removedCount: 1,
            preSnapshots: ["/NAS": stableSnap], postSnapshots: ["/NAS": remountedSnap]
        ))
        XCTAssertFalse(LocalFolderRescanSafety.shouldSuppressSingleShotPrune(
            priorScopedCount: 4, visitedCount: 3, removedCount: 1,
            preSnapshots: ["/Album": stableSnap], postSnapshots: ["/Album": stableSnap]
        ))
    }

    func testBoundedLocalTagSliceReaderReadsBoundedHeadAndTailWithoutWholeFileLoad() throws {
        let dir = try makeTempDirectory("bounded-slices")
        let fileURL = dir.appendingPathComponent("large.mp3")
        var payload = Data("ID3".utf8)
        payload.append(contentsOf: [4, 0, 0, 0, 0, 4, 0]) // synchsafe 512 B
        payload.append(Data(repeating: 0x41, count: 1_024 * 1_024)) // ~1 MiB body
        let tailMarker = Data("TAIL-MARKER-APETAGEX".utf8)
        payload.append(tailMarker)
        try payload.write(to: fileURL)

        let slices = try XCTUnwrap(BoundedLocalTagSliceReader.readSlices(from: fileURL))
        XCTAssertEqual(slices.fileSize, Int64(payload.count))
        XCTAssertEqual(slices.head.count, BoundedLocalTagSliceReader.baselineHeadBytes)
        let tail = try XCTUnwrap(slices.tail)
        XCTAssertEqual(tail.count, BoundedLocalTagSliceReader.maximumTailBytes)
        XCTAssertTrue(tail.suffix(tailMarker.count) == tailMarker)
        XCTAssertNil(BoundedLocalTagSliceReader.readSlices(from: dir.appendingPathComponent("missing.mp3")))
    }

    func testOfflineTransferSizePolicyRejectsFivePercentTruncatedLosslessPayloads() {
        let hundredMiB: Int64 = 100 * 1_024 * 1_024
        XCTAssertEqual(OfflineTransferSizePolicy.minimumAllowedBytes(expectedSize: hundredMiB), hundredMiB)
        XCTAssertThrowsError(try OfflineTransferSizePolicy.validate(
            actualSize: 96 * 1_024 * 1_024,
            expectedSize: hundredMiB
        ))
        XCTAssertNoThrow(try OfflineTransferSizePolicy.validate(
            actualSize: hundredMiB,
            expectedSize: hundredMiB
        ))
        XCTAssertNoThrow(try OfflineTransferSizePolicy.validate(
            actualSize: hundredMiB + OfflineTransferSizePolicy.oversizeToleranceBytes,
            expectedSize: hundredMiB
        ))
    }

    func testCueErrorIsolationAndCanonicalNFCCueSongIDs() async throws {
        let connector = FailingCueSiblingConnector(sourceID: "src-cue")
        let scanner = ConnectorScanner(connector: connector, sourceID: "src-cue")
        let siblings = try await connector.listFiles(at: "/Album")
        let listing = try await scanner.loadCueTracks(from: siblings)
        XCTAssertEqual(listing.failedCueSheetPaths, ["/Album/Broken.cue"])
        XCTAssertTrue(listing.hasDeferredCueRead)
        XCTAssertEqual(ConnectorScanner.classifyCueLoadFailure(SourceError.authenticationFailed), .rethrowSourceWide)
        XCTAssertEqual(ConnectorScanner.classifyCueLoadFailure(CancellationError()), .rethrowCancellation)

        let nfcPath = "/Music/ポラリス.flac"
        let nfdPath = "/Music/" + "ポラリス.flac".decomposedStringWithCanonicalMapping
        let nfcCue = "/Music/ポラリス.cue"
        let nfdCue = "/Music/" + "ポラリス.cue".decomposedStringWithCanonicalMapping
        let hashFn: (String) -> String = { input in
            SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let fromNFC = ConnectorScanner.canonicalCueSongIDCandidates(
            sourceID: "s1", itemIdentity: nfcPath, cuePath: nfcCue, trackIdentityKey: "1@0", hash: hashFn
        )
        let fromNFD = ConnectorScanner.canonicalCueSongIDCandidates(
            sourceID: "s1", itemIdentity: nfdPath, cuePath: nfdCue, trackIdentityKey: "1@0", hash: hashFn
        )
        XCTAssertEqual(fromNFC.nfcID, fromNFD.nfcID)
        let legacyRawNFD = hashFn("s1:\(nfdPath)#cue:\(nfdCue)#track:1@0")
        XCTAssertTrue(fromNFC.legacyFallbackIDs.contains(legacyRawNFD))
        XCTAssertTrue(fromNFD.legacyFallbackIDs.contains(legacyRawNFD))
    }

    func testDeletedSourcePurgesOrphanedMetadataAssetsViaCatalogReaderWhilePreservingSharedCovers() async throws {
        let root = try makeTempDirectory("asset-cleanup")
        let library = MusicLibrary(
            storageDirectory: root.appendingPathComponent("library"),
            catalogMirroring: .enabled(startDelay: .zero)
        )
        librariesToCleanUp.append(library)
        await library.whenReady()

        let assets = MetadataAssetStore(storageDirectory: root.appendingPathComponent("assets"))
        let orphanCoverBytes = try makeJPEG(red: 0.9, green: 0.1, blue: 0.2)
        let sharedCoverBytes = try makeJPEG(red: 0.1, green: 0.8, blue: 0.3)
        let mirrorCoverBytes = try makeJPEG(red: 0.2, green: 0.3, blue: 0.9)

        let rawOrphanRef = await assets.storeAttributedCover(orphanCoverBytes, songID: "del-1", origin: .embedded)
        let rawSharedRef = await assets.storeAttributedCover(sharedCoverBytes, songID: "del-2", origin: .embedded)
        let orphanEmbeddedRef = try XCTUnwrap(rawOrphanRef)
        let sharedEmbeddedRef = try XCTUnwrap(rawSharedRef)
        _ = await assets.cacheLyrics([LyricLine(timestamp: 0, text: "goodbye")], forSongID: "del-1")
        _ = await assets.cacheSourceCover(mirrorCoverBytes, songID: "del-1", sourceID: "removed-src", reference: "/remote/cover.jpg", maximumPixels: 480)

        let survivingSong = Song(
            id: "keep-1", title: "Keep", fileFormat: .flac, filePath: "/keep.flac",
            sourceID: "surviving-src", coverArtFileName: sharedEmbeddedRef
        )
        let deletedSong1 = Song(
            id: "del-1", title: "Del1", fileFormat: .flac, filePath: "/del1.flac",
            sourceID: "removed-src", coverArtFileName: orphanEmbeddedRef
        )
        let deletedSong2 = Song(
            id: "del-2", title: "Del2", fileFormat: .flac, filePath: "/del2.flac",
            sourceID: "removed-src", coverArtFileName: sharedEmbeddedRef
        )
        library.addSongs([survivingSong, deletedSong1, deletedSong2], affectedSourceIDs: ["surviving-src", "removed-src"])
        await library.waitForCatalogMirror()
        _ = await library.removeSongsForSourcesReportingFailure(["removed-src"])
        await library.waitForCatalogMirror()

        var catalogReadable = true
        let manager = SourceManager(sourcesProvider: { [] })
        manager.librarySongsAreLoaded = { false }
        manager.catalogReaderProvider = { [weak library] in
            guard catalogReadable, let host = library?.catalogHost, host.revisions.isReadable else { return nil }
            return host.reader
        }

        let cutoff = Date()
        catalogReadable = false
        await manager.purgeRemovedSongsMetadataAssets(
            sourceIDs: ["removed-src"], songs: [], songIDs: ["del-1", "del-2"], removedAt: cutoff, assetStore: assets
        )
        let lyricsWhileUnready = await assets.cachedLyrics(forSongID: "del-1")
        XCTAssertNotNil(lyricsWhileUnready, "must skip destructive cleanup when catalog reader is unready")

        catalogReadable = true
        await manager.purgeRemovedSongsMetadataAssets(
            sourceIDs: ["removed-src"], songs: [], songIDs: ["del-1", "del-2"], removedAt: cutoff, assetStore: assets
        )
        await manager.purgeRemovedSourceArtworkAssets(
            sourceIDs: ["removed-src"], removedAt: cutoff, assetStore: assets
        )

        let deletedLyrics = await assets.cachedLyrics(forSongID: "del-1")
        XCTAssertNil(deletedLyrics)
        XCTAssertNil(assets.readCoverData(named: orphanEmbeddedRef))
        XCTAssertNil(assets.cachedSourceCover(sourceID: "removed-src", reference: "/remote/cover.jpg", maximumPixels: 480, allowsStale: true))
        XCTAssertNotNil(assets.readCoverData(named: sharedEmbeddedRef))
    }

    func testMacMetadataReadingModeAndOpenListActiveScanConcurrencyCaps() async {
        XCTAssertTrue(MetadataReadingMode.offersUserSelection)
        XCTAssertEqual(MetadataReadingMode.resolve(storedValue: "paused", legacyFastEnabled: true), .paused)
        XCTAssertEqual(MetadataReadingMode.resolve(storedValue: "energySaving", legacyFastEnabled: true), .energySaving)

        let desktop = MetadataReadingDeviceProfile(platform: .desktop, activeProcessorCount: 10, physicalMemory: 16 * 1_024 * 1_024 * 1_024)
        let openListFast = MetadataBackfillExecutionPolicy.limits(
            for: .standard, preference: .fast,
            environment: MetadataReadingEnvironment(pooledHTTPRemoteSource: true, device: desktop, sourceType: .openList)
        )
        XCTAssertEqual(openListFast.workerCount, 2)

        let openListDuringScan = MetadataBackfillExecutionPolicy.limits(
            for: .standard, preference: .fast,
            environment: MetadataReadingEnvironment(
                pooledHTTPRemoteSource: true, device: desktop, sourceType: .openList, activeSourceScanInProgress: true
            )
        )
        XCTAssertEqual(openListDuringScan.workerCount, 1)

        let webdavDuringScan = MetadataBackfillExecutionPolicy.limits(
            for: .standard, preference: .fast,
            environment: MetadataReadingEnvironment(
                pooledHTTPRemoteSource: true, device: desktop, sourceType: .webdav, activeSourceScanInProgress: true
            )
        )
        XCTAssertEqual(webdavDuringScan.workerCount, 3)

        let gate = MetadataPerSourceConcurrencyGate()
        let result = await gate.withPermit(sourceID: "openlist-1", limitProvider: { 2 }) { 42 }
        XCTAssertEqual(result, 42)
    }

    func testOffMainDeviceLocalProbeAndStableMultiRouteWebDAVCredentialScope() async throws {
        XCTAssertTrue(DeviceLocalMountPathSafety.isUnmountedExternalVolumePath(
            "/Volumes/UnpluggedSSD/Music/01.flac", mountedVolumePaths: ["/Volumes/Macintosh HD"]
        ))
        XCTAssertFalse(DeviceLocalMountPathSafety.isUnmountedExternalVolumePath(
            "/Volumes/MountedSSD/Music/01.flac", mountedVolumePaths: ["/Volumes/MountedSSD"]
        ))

        let root = try makeTempDirectory("offmain-probe")
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        librariesToCleanUp.append(library)
        await library.whenReady()
        let song = Song(id: "local-1", title: "Track", fileFormat: .flac, filePath: "/01.flac", sourceID: "local-src")
        library.addSongs([song], affectedSourceIDs: ["local-src"])
        await library.waitForCatalogMirror()
        library.deleteSongs([song], sourceFileDeleted: true)
        await library.waitForCatalogMirror()
        XCTAssertNil(library.storedSong(id: song.id))

        var mainProbeCalled = false
        library.deviceLocalFilePresenceProbe = { _ in
            mainProbeCalled = true
            return []
        }
        library.offMainDeviceLocalFilePresenceProbe = { candidates in
            XCTAssertFalse(Thread.isMainThread)
            return Set(candidates.map(\.id))
        }
        let prepared = await library.prepareIncomingSongsOffMain([song])
        library.addSongs(prepared, affectedSourceIDs: ["local-src"], mergeServerCatalogRows: false, indexMaintenance: .immediate)
        await library.waitForCatalogMirror()
        XCTAssertFalse(mainProbeCalled)
        XCTAssertNotNil(library.storedSong(id: song.id))

        let publicOnly = MusicSource(
            id: "wdv-1", name: "NAS", type: .webdav,
            connectionConfiguration: SourceConnectionConfiguration(
                publicEndpoint: SourceConnectionEndpoint(host: "nas.example.com", port: 443, useSsl: true, pathPrefix: "/proxy/dav")
            ),
            username: "listener"
        )
        var addedLAN = publicOnly
        addedLAN.connectionConfiguration = SourceConnectionConfiguration(
            localEndpoint: SourceConnectionEndpoint(host: "192.168.1.10", port: 5005, useSsl: false, pathPrefix: "/dav"),
            publicEndpoint: publicOnly.connectionConfiguration?.publicEndpoint
        )
        XCTAssertTrue(MusicSourceScopeFingerprint.sharesCredentialScope(previous: publicOnly, current: addedLAN))
        XCTAssertEqual(
            MusicSourceScopeFingerprint.credentialScope(for: addedLAN, preservingPrevious: publicOnly),
            MusicSourceScopeFingerprint.credentialScope(for: publicOnly)
        )
        XCTAssertTrue(SourceScanContentScopePolicy.contentUnchanged(previous: publicOnly, current: addedLAN))
    }

    private func makeTempDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("primuse-w5-\(label)-\(UUID().uuidString)", isDirectory: true)
        directoriesToCleanUp.append(url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeJPEG(red: CGFloat, green: CGFloat, blue: CGFloat) throws -> Data {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        context.setFillColor(red: 1 - red, green: 1 - green, blue: 1 - blue, alpha: 1)
        context.fill(CGRect(x: 4, y: 4, width: 8, height: 8))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }
}

private actor RoutedCapabilitySpyConnector: DestructiveDirectoryListingConfirmingConnector, EmbeddedMetadataWritebackAdapter {
    let sourceID: String
    private(set) var confirmedMissingChecks: [Set<String>] = []
    private(set) var invalidatedPaths: [String] = []

    init(sourceID: String) { self.sourceID = sourceID }
    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        [RemoteFileItem(name: "01.flac", path: "\(path)/01.flac", isDirectory: false, size: 1024, modifiedDate: nil)]
    }
    func listFiles(at path: String, confirmingPreviouslyObservedPaths paths: Set<String>) async throws -> [RemoteFileItem] {
        confirmedMissingChecks.append(paths)
        return try await listFiles(at: path)
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
    func metadataWritebackState(for path: String) async throws -> EmbeddedMetadataRemoteFileState {
        throw SourceError.fileNotFound(path)
    }
    func replaceMetadataFile(at path: String, with localURL: URL, expected: EmbeddedMetadataRemoteFileState) async throws {}
    func invalidateMetadataWritebackCache(for path: String) async {
        invalidatedPaths.append(path)
    }
}

private actor FailingCueSiblingConnector: MusicSourceConnector {
    let sourceID: String
    init(sourceID: String) { self.sourceID = sourceID }
    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        [
            RemoteFileItem(name: "Broken.cue", path: "/Album/Broken.cue", isDirectory: false, size: 512, modifiedDate: nil),
            RemoteFileItem(name: "01.flac", path: "/Album/01.flac", isDirectory: false, size: 4096, modifiedDate: nil),
        ]
    }
    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        if path.hasSuffix(".cue") {
            throw RemoteDirectoryHTTPStatusError(service: "WebDAV", statusCode: 403)
        }
        return Data(count: Int(length))
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}
