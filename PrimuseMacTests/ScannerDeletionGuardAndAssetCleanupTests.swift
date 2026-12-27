import CoreGraphics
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

    /// 重扫一个文件夹突然一首都没有,或者那里挂着的是另一块磁盘、少了一半以上:留到第二次扫描仍然没有才删。
    /// 平常少几首、只有一两首的文件夹,照旧一次就删。
    func testLocalFolderRescanWaitsForASecondLookWhenEverythingIsGone() {
        func plan(
            missing: Set<String>, of priorCount: Int, listedNothing: Bool, unmounted: Bool = false, counts: [String: Int] = [:]
        ) -> ServerCatalogDeletionConfirmationPolicy.Plan {
            LocalFolderRescanPolicy.removalPlan(
                missing: missing, priorCount: priorCount, listedNothing: listedNothing,
                rootsLookUnmounted: unmounted, previousMissingCounts: counts
            )
        }
        let four: Set<String> = ["s1", "s2", "s3", "s4"]
        let first = plan(missing: four, of: 4, listedNothing: true)
        XCTAssertTrue(first.isEmptyListing)
        XCTAssertTrue(first.holdsMassDisappearance)
        XCTAssertTrue(first.confirmedDeletionSongIDs.isEmpty)
        XCTAssertEqual(plan(missing: four, of: 4, listedNothing: true, counts: first.missingCounts).confirmedDeletionSongIDs, four)

        XCTAssertEqual(plan(missing: ["s2", "s3", "s4"], of: 4, listedNothing: false).confirmedDeletionSongIDs, ["s2", "s3", "s4"])
        XCTAssertEqual(plan(missing: ["s1", "s2"], of: 2, listedNothing: true).confirmedDeletionSongIDs, ["s1", "s2"])

        XCTAssertTrue(plan(missing: four, of: 8, listedNothing: false, unmounted: true).confirmedDeletionSongIDs.isEmpty)
        XCTAssertEqual(plan(missing: four, of: 9, listedNothing: false, unmounted: true).confirmedDeletionSongIDs, four)
        XCTAssertEqual(plan(missing: four, of: 8, listedNothing: false).confirmedDeletionSongIDs, four)
    }

    func testEmptyFolderAndMountPointLookUnmounted() throws {
        let folder = try makeTempDirectory("unmounted")
        XCTAssertTrue(LocalFolderRescanPolicy.looksUnmounted(folder))
        try Data().write(to: folder.appendingPathComponent(".DS_Store"))
        XCTAssertTrue(LocalFolderRescanPolicy.looksUnmounted(folder))
        try Data("x".utf8).write(to: folder.appendingPathComponent("01.flac"))
        XCTAssertFalse(LocalFolderRescanPolicy.looksUnmounted(folder))
        XCTAssertFalse(LocalFolderRescanPolicy.looksUnmounted(folder.appendingPathComponent("01.flac")))
        XCTAssertTrue(LocalFolderRescanPolicy.looksUnmounted(folder.appendingPathComponent("gone")))
        // 挂载点:系统卷上的 /dev 总是另一个文件系统。
        XCTAssertTrue(LocalFolderRescanPolicy.looksUnmounted(URL(fileURLWithPath: "/dev", isDirectory: true)))
    }

    func testBoundedLocalTagSliceReaderReadsBoundedHeadAndTailWithoutWholeFileLoad() async throws {
        let dir = try makeTempDirectory("bounded-slices")
        let fileURL = dir.appendingPathComponent("large.mp3")
        var payload = Data("ID3".utf8)
        payload.append(contentsOf: [4, 0, 0, 0, 0, 4, 0]) // synchsafe 512 B
        payload.append(Data(repeating: 0x41, count: 1_024 * 1_024)) // ~1 MiB body
        let tailMarker = Data("TAIL-MARKER".utf8)
        payload.append(tailMarker)
        try payload.write(to: fileURL)

        let read = await BoundedLocalTagSliceReader.readSlices(from: fileURL, fileExtension: "mp3")
        let slices = try XCTUnwrap(read)
        XCTAssertEqual(slices.fileSize, Int64(payload.count))
        XCTAssertEqual(slices.head.count, BoundedLocalTagSliceReader.initialHeadBytes)
        let tail = try XCTUnwrap(slices.tail)
        XCTAssertEqual(tail.count, BoundedLocalTagSliceReader.initialTailBytes)
        XCTAssertTrue(tail.suffix(tailMarker.count) == tailMarker)
        let missing = await BoundedLocalTagSliceReader.readSlices(
            from: dir.appendingPathComponent("missing.mp3"), fileExtension: "mp3"
        )
        XCTAssertNil(missing)
    }

    /// 音频后面的标签也要读到,而且只取标签那一段:WAV 的 id3 块、M4A 末尾的 moov。
    func testBoundedLocalTagSliceReaderFindsTagsBehindTheAudio() async throws {
        let dir = try makeTempDirectory("tags-behind-audio")
        let audio = Data(count: 3 * 1_024 * 1_024)

        func textFrame(_ id: String, _ text: String) -> Data {
            joined([Data(id.utf8), bigEndian(UInt32(text.utf8.count + 1)), Data([0, 0, 3]), Data(text.utf8)])
        }
        let frames = joined([textFrame("TLAN", "zho"), textFrame("TCOM", "林小测")])
        var id3 = Data("ID3".utf8)
        id3.append(contentsOf: [4, 0, 0])
        for shift in [21, 14, 7, 0] { id3.append(UInt8((frames.count >> shift) & 0x7F)) }
        id3.append(frames)
        if id3.count % 2 == 1 { id3.append(0) }
        func chunk(_ id: String, _ body: Data) -> Data {
            joined([Data(id.utf8), littleEndian(UInt32(body.count)), body])
        }
        let format = joined([Data([1, 0, 2, 0]), littleEndian(44_100), littleEndian(176_400), Data([4, 0, 16, 0])])
        let form = joined([
            Data("WAVE".utf8), chunk("fmt ", format), chunk("data", audio), chunk("id3 ", id3),
            chunk("junk", Data(count: 1_024 * 1_024))
        ])
        let wave = dir.appendingPathComponent("01.wav")
        try chunk("RIFF", form).write(to: wave)
        let waveRead = await BoundedLocalTagSliceReader.readSlices(from: wave, fileExtension: "WAV")
        let waveSlices = try XCTUnwrap(waveRead)
        XCTAssertLessThan(waveSlices.head.count + (waveSlices.tail?.count ?? 0), 1_024 * 1_024)
        let waveTags = try XCTUnwrap(EmbeddedTagMetadataParser.parse(
            head: waveSlices.head, tail: waveSlices.tail, fileExtension: "wav"
        ))
        XCTAssertEqual(waveTags.composer, "林小测")

        func atom(_ type: String, _ parts: [Data]) -> Data {
            let body = joined(parts)
            return joined([bigEndian(UInt32(body.count + 8)), Data(type.unicodeScalars.map { UInt8($0.value) }), body])
        }
        func item(_ type: String, _ text: String) -> Data {
            atom(type, [atom("data", [bigEndian(1), bigEndian(0), Data(text.utf8)])])
        }
        let handler = atom("hdlr", [Data(count: 8), Data("mdirappl".utf8), Data(count: 9)])
        let list = atom("ilst", [item("\u{A9}cmt", "Nora Sample 的留言")])
        let movie = atom("moov", [atom("udta", [atom("meta", [Data(count: 4), handler, list])])])
        let song = dir.appendingPathComponent("02.m4a")
        try joined([atom("ftyp", [Data("M4A ".utf8), bigEndian(0)]), atom("mdat", [audio]), movie]).write(to: song)
        let songRead = await BoundedLocalTagSliceReader.readSlices(from: song, fileExtension: "m4a")
        let songSlices = try XCTUnwrap(songRead)
        XCTAssertLessThan(songSlices.head.count + (songSlices.tail?.count ?? 0), 1_024 * 1_024)
        let songTags = try XCTUnwrap(EmbeddedTagMetadataParser.parse(
            head: songSlices.head, tail: songSlices.tail, fileExtension: "m4a"
        ))
        XCTAssertEqual(songTags.comment, "Nora Sample 的留言")
    }

    private func joined(_ parts: [Data]) -> Data { parts.reduce(into: Data()) { $0.append($1) } }
    private func bigEndian(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
    private func littleEndian(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }

    /// 服务器上重写过标签的文件会比扫描时记下的小一点,照样能下;少得多就是没下完。
    func testDownloadsAcceptRetaggedFilesAndRefuseTruncatedOnes() {
        let listed: Int64 = 100 * 1_024 * 1_024
        XCTAssertNoThrow(try OfflineTransferSizePolicy.validate(actualSize: listed - 40 * 1_024, expectedSize: listed))
        XCTAssertNoThrow(try OfflineTransferSizePolicy.validate(actualSize: listed, expectedSize: listed))
        XCTAssertNoThrow(try OfflineTransferSizePolicy.validate(
            actualSize: listed + OfflineTransferSizePolicy.oversizeToleranceBytes, expectedSize: listed
        ))
        XCTAssertThrowsError(try OfflineTransferSizePolicy.validate(actualSize: 94 * 1_024 * 1_024, expectedSize: listed))
    }

    /// 一份读不出来的 .cue 只影响它自己;登录失效这类整个源的错照旧往上报。
    func testRefusedCueSheetIsLeftUnreadWithoutFailingTheScan() async throws {
        let connector = FailingCueSiblingConnector(sourceID: "src-cue")
        let scanner = ConnectorScanner(connector: connector, sourceID: "src-cue")
        let listing = try await scanner.loadCueTracks(from: try await connector.listFiles(at: "/Album"))
        XCTAssertEqual(listing.sheets.unread, ["/Album/Broken.cue"])
        XCTAssertTrue(listing.awaitsReread)
        XCTAssertTrue(listing.tracks.isEmpty)
        XCTAssertFalse(ConnectorScanner.leavesSheetUnread(
            SourceError.authenticationFailed, path: "/Album/Broken.cue", sourceType: .webdav
        ))
        XCTAssertFalse(ConnectorScanner.leavesSheetUnread(
            CancellationError(), path: "/Album/Broken.cue", sourceType: .webdav
        ))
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

        // 刚写进来的封面先不算没人用(可能是哪首歌正要用的),过了宽限期才清。
        let anHourAgo = Date().addingTimeInterval(-3_600)
        for directory in [assets.artworkDirectoryURL, assets.artworkContentDirectoryURL] {
            for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) where name.hasSuffix(".jpg") {
                try FileManager.default.setAttributes(
                    [.modificationDate: anHourAgo], ofItemAtPath: directory.appendingPathComponent(name).path
                )
            }
        }

        let manager = SourceManager(sourcesProvider: { [] })
        let cutoff = Date()
        manager.enqueueAssetCleanup(
            ofRemovedSongs: [deletedSong1, deletedSong2], songIDs: ["del-1", "del-2"], removedAt: cutoff, assetStore: assets
        )
        await waitForCacheReclamation()
        let lyricsWhileUnready = await assets.cachedLyrics(forSongID: "del-1")
        XCTAssertNotNil(lyricsWhileUnready, "目录答不了的时候不知道留下的歌在用什么,一样都不清")

        manager.catalogReaderForCacheCleanup = { [weak library] in await library?.catalogHost?.readerForCacheCleanup() }
        manager.enqueueAssetCleanup(
            ofRemovedSongs: [deletedSong1, deletedSong2], songIDs: ["del-1", "del-2"], removedAt: cutoff, assetStore: assets
        )
        manager.enqueueArtworkCleanup(ofRemovedSources: ["removed-src"], removedAt: cutoff, assetStore: assets)
        await waitForCacheReclamation()

        let deletedLyrics = await assets.cachedLyrics(forSongID: "del-1")
        XCTAssertNil(deletedLyrics)
        XCTAssertNil(assets.readCoverData(named: orphanEmbeddedRef))
        XCTAssertNil(assets.cachedSourceCover(sourceID: "removed-src", reference: "/remote/cover.jpg", maximumPixels: 480, allowsStale: true))
        XCTAssertNotNil(assets.readCoverData(named: sharedEmbeddedRef))
    }

    func testMacReadsAtFullSpeedAndOpenListGetsFewerConnectionsDuringAScan() async {
        XCTAssertFalse(MetadataReadingMode.offersUserSelection)
        XCTAssertEqual(MetadataReadingMode.resolve(storedValue: "paused", legacyFastEnabled: true), .fast)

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

    func testOffMainDeviceLocalProbeAndWebDAVAddressAddedLater() async throws {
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
        var edited = publicOnly
        edited.connectionConfiguration = SourceConnectionConfiguration(
            localEndpoint: SourceConnectionEndpoint(host: "192.168.1.10", port: 5005, useSsl: false, pathPrefix: "/dav"),
            publicEndpoint: publicOnly.connectionConfiguration?.publicEndpoint
        )
        let addedLAN = edited
        let manager = SourceManager(sourcesProvider: { [addedLAN] })
        let before = MusicSourceSecurityRevision.credentialScopedFingerprint(for: publicOnly)
        let after = MusicSourceSecurityRevision.credentialScopedFingerprint(for: addedLAN)
        XCTAssertNotEqual(before, after)
        manager.knownCredentialScopeFingerprints = ["wdv-1": before]
        manager.recordedAudioCacheCredentialScopeSignatures = ["wdv-1": before]
        manager.carryCredentialScopes(across: .init(["sources": ["wdv-1": addedLAN], "previousSources": ["wdv-1": publicOnly]]))
        XCTAssertEqual(manager.knownCredentialScopeFingerprints["wdv-1"], after)
        XCTAssertEqual(manager.recordedAudioCacheCredentialScopeSignatures["wdv-1"], after, "已下载的音频要跟着留下")

        var otherAccount = addedLAN
        otherAccount.username = "someone-else"
        manager.carryCredentialScopes(across: .init(["sources": ["wdv-1": otherAccount], "previousSources": ["wdv-1": addedLAN]]))
        XCTAssertEqual(manager.recordedAudioCacheCredentialScopeSignatures["wdv-1"], after, "换了账号就不能当成同一份")
    }

    private func waitForCacheReclamation() async {
        await withCheckedContinuation { continuation in
            SourceCacheReclamationQueue.enqueue { continuation.resume() }
        }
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
