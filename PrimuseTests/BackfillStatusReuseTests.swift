import AVFAudio
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import os
import PrimuseKit
import UniformTypeIdentifiers
import XCTest
@testable import Primuse

@MainActor
final class BackfillStatusReuseTests: XCTestCase {
    func testLargeLibraryReusesCountsAndInvalidatesAfterSongOrSourceChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let library = closingAtTeardown(MusicLibrary(storageDirectory: root.appendingPathComponent("library")))
        let songs = (0..<32_032).map { Song(id: "count-\($0)", title: "Track", fileFormat: .m4a,
            filePath: "/Music/Album\($0 / 50)/\($0).m4a", sourceID: "count-source") }
        library.addSongs(songs)
        var sources: Set<String> = ["count-source"]
        let backfill = stoppingAtTeardown(MetadataBackfillService(library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { sources }, bareOnlySourceIDs: { sources }, storageDirectory: root.appendingPathComponent("state")))
        defer { backfill.stop() }
        let firstStart = Date()
        await backfill.refreshStatusSnapshotOffMain()
        let firstTime = Date().timeIntervalSince(firstStart)
        XCTAssertEqual(backfill.remainingCount(forSource: "count-source"), songs.count)
        let computations = backfill.remainingCountsComputationCount
        let reuseStart = Date()
        async let first: Void = backfill.refreshStatusSnapshotOffMain()
        async let second: Void = backfill.refreshStatusSnapshotOffMain()
        _ = await (first, second)
        backfill.refreshStatusSnapshot()
        XCTAssertEqual(backfill.remainingCountsComputationCount, computations)
        print("BACKFILL_STATUS_32032 first=\(firstTime)s reuse3=\(Date().timeIntervalSince(reuseStart))s")
        var changed = songs[0]
        changed.title = "Updated title"
        library.replaceSongs([changed])
        async let changedFirst: Void = backfill.refreshStatusSnapshotOffMain()
        async let changedSecond: Void = backfill.refreshStatusSnapshotOffMain()
        _ = await (changedFirst, changedSecond)
        XCTAssertEqual(backfill.remainingCountsComputationCount, computations + 1)
        XCTAssertEqual(backfill.statusDisplayItems(forSource: "count-source").first { $0.songID == changed.id }?.title, "Updated title")
        sources = []
        await backfill.refreshStatusSnapshotOffMain()
        XCTAssertEqual(backfill.remainingCount(forSource: "count-source"), 0)
        XCTAssertTrue(backfill.statusDisplayItems(forSource: "count-source").isEmpty)
        sources = ["count-source"]
        await backfill.refreshStatusSnapshotOffMain()
        XCTAssertEqual(backfill.remainingCount(forSource: "count-source"), songs.count)
    }
    /// 起补读的路上不在主线程上数剩余(设备上 5.5 万首时每回到前台,`start()` 在主线程上把整座曲库从目录里流一遍、
    /// 卡 0.3–0.6 s):`start()` 在后台执行器上对账、对完再进来;回到前台接着前台意图的那两步只读算好的数,
    /// 没有意图时当场接着走。
    func testStartPathsCountTheRemainingRowsOffTheMainActor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let library = closingAtTeardown(MusicLibrary(storageDirectory: root.appendingPathComponent("library")))
        let songs = (0..<2_000).map { Song(id: "start-count-\($0)", title: "Track", fileFormat: .m4a,
            filePath: "/Music/Album\($0 / 50)/\($0).m4a", sourceID: "count-source") }
        library.addSongs(songs)
        let backfill = stoppingAtTeardown(MetadataBackfillService(library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { ["count-source"] }, bareOnlySourceIDs: { ["count-source"] },
            storageDirectory: root.appendingPathComponent("state")))
        defer { backfill.stop() }
        let onMainBefore = backfill.mainActorRemainingCountsComputationCount
        XCTAssertTrue(backfill.hasPendingWork)
        // 场景结算、系统唤醒排下一次唤醒时问的「要不要网络」:队列脏着也不在主线程上数(6c 单元 2c,设备上退到后台
        // 约三秒时主线程卡 0.4–1 s 的那一次)。
        _ = backfill.backgroundWakeRequiresNetworkConnectivity
        XCTAssertEqual(backfill.mainActorRemainingCountsComputationCount, onMainBefore)

        backfill.start()
        let deadline = Date().addingTimeInterval(10)
        while backfill.remainingCountsComputationCount == 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(backfill.remainingCountsComputationCount, 0, "start() had the remaining rows counted")
        backfill.stop()
        XCTAssertEqual(backfill.mainActorRemainingCountsComputationCount, onMainBefore,
                       "start() counted off the main actor")

        final class Decision { var ran = false }
        let decision = Decision()
        backfill.whenRemainingCountsAreCurrentForForegroundIntent {
            decision.ran = !backfill.resumeUserInitiatedIfNeeded() && !backfill.resumeAutomaticForegroundIfNeeded()
        }
        XCTAssertTrue(decision.ran, "no foreground intent: the decision runs at once")
        XCTAssertEqual(backfill.mainActorRemainingCountsComputationCount, onMainBefore,
                       "resuming a foreground intent reads the counted numbers only")
    }

    /// `start()` 每次触发至多数一次剩余,数完只走不再数的那一条路。数的时候输入变了(可补读的源换了),这一轮
    /// 不落地:快照里一首不剩就这一次不开工、队列保持脏着,也不接着再数;快照里还有没读的就照样开工。
    func testACountedStartWhoseCountDoesNotLandDoesNotCountAgain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let library = closingAtTeardown(MusicLibrary(storageDirectory: root.appendingPathComponent("library")))
        let songs = (0..<30_000).map { Song(id: "landing-\($0)", title: "Track", fileFormat: .m4a,
            filePath: "/Music/Album\($0 / 50)/\($0).m4a", sourceID: "count-source") }
        library.addSongs(songs)
        var sources: Set<String> = []
        let backfill = stoppingAtTeardown(MetadataBackfillService(library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { sources }, bareOnlySourceIDs: { ["count-source"] },
            storageDirectory: root.appendingPathComponent("state")))
        defer { backfill.stop() }
        let onMainBefore = backfill.mainActorRemainingCountsComputationCount
        func countOnce(changing change: () -> Void) async throws -> Int {
            let before = backfill.remainingCountsComputationCount
            // 没有源的那一次几乎不用时间:让它停在数的当中,输入变了再数完。
            let changed = DispatchSemaphore(value: 0)
            MetadataBackfillService.remainingRowsReadForTesting.withLock { $0.run = { _ = changed.wait(timeout: .now() + 20) } }
            defer { MetadataBackfillService.remainingRowsReadForTesting.withLock { $0.run = nil } }
            backfill.start()
            let deadline = Date().addingTimeInterval(20)
            while backfill.remainingCountsComputationCount == before, Date() < deadline {
                try await Task.sleep(for: .milliseconds(1))
            }
            change()   // 数到一半,输入变了
            changed.signal()
            return before
        }

        // 数的时候没有可补读的源(快照里一首不剩),数到一半源来了:这一次不开工,不再数。
        let first = try await countOnce { sources = ["count-source"] }
        await backfill.waitUntilIdle()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(backfill.remainingCountsComputationCount, first + 1, "one count for this start, no second one")
        XCTAssertFalse(backfill.isRunning, "the start was skipped")
        XCTAssertTrue(backfill.hasPendingWork, "the queue is left dirty for the next trigger")

        // 快照里有没读的,数到一半又多了一个源:没落地,照样开工,同样只数一次。
        let second = try await countOnce { sources = ["count-source", "another-source"] }
        let started = Date().addingTimeInterval(10)
        while !backfill.isRunning, Date() < started { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(backfill.isRunning, "the snapshot still had work: the worker starts")
        XCTAssertEqual(backfill.remainingCountsComputationCount, second + 1)
        backfill.stop()
        XCTAssertEqual(backfill.mainActorRemainingCountsComputationCount, onMainBefore)
    }

    /// 回到前台时有前台意图而剩余数要重数:数完才作决定。数的这一会儿里场景离开了前台,这个决定就作废 ——
    /// 不接着读、不把档位改回标准(后台那一路已经定了自己的)。还在前台就照常决定。
    func testAForegroundDecisionThatLandsAfterTheSceneLeftIsDropped() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let library = closingAtTeardown(MusicLibrary(storageDirectory: root.appendingPathComponent("library")))
        library.addSongs((0..<2_000).map { Song(id: "intent-\($0)", title: "Track", fileFormat: .m4a,
            filePath: "/Music/Album\($0 / 50)/\($0).m4a", sourceID: "count-source") })
        let backfill = stoppingAtTeardown(MetadataBackfillService(library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { ["count-source"] }, bareOnlySourceIDs: { ["count-source"] },
            storageDirectory: root.appendingPathComponent("state")))
        defer { backfill.stop() }
        @MainActor final class Scene { var isActive = true }
        let scene = Scene()
        backfill.foregroundIsActive = { scene.isActive }
        // 用户点了这个源的读取(前台意图),随后工作线程停下(场景切换之类),意图还在。
        _ = backfill.startUserInitiated(sourceID: "count-source")
        backfill.stop()
        let onMainAfterUserStart = backfill.mainActorRemainingCountsComputationCount
        XCTAssertEqual(backfill.userInitiatedSourceID, "count-source")
        XCTAssertEqual(backfill.executionMode, .userInitiated)
        final class Decision { var ran = 0 }
        let decision = Decision()
        // 等数的那个任务本身结束(决定已作完或已作废),不按时间猜:机器很忙时数完到回主线程作决定可能远超百毫秒。
        func decide() -> Task<Void, Never>? {
            backfill.whenRemainingCountsAreCurrentForForegroundIntent {
                decision.ran += 1
                if !backfill.resumeUserInitiatedIfNeeded(), !backfill.resumeAutomaticForegroundIfNeeded() {
                    backfill.setExecutionMode(.standard)
                }
                backfill.stop()
            }
        }

        // 曲库变了(剩余数要重数),场景在数完之前离开了前台。
        library.addSongs([Song(id: "intent-new", title: "New", fileFormat: .m4a, filePath: "/Music/new.m4a",
                               sourceID: "count-source")])
        await library.waitForPendingIndex()
        var before = backfill.remainingCountsComputationCount
        let leavingCount = decide()
        let leaving = try XCTUnwrap(leavingCount, "the count has to be redone first")
        XCTAssertEqual(decision.ran, 0, "the decision waits for the count")
        scene.isActive = false
        await leaving.value
        XCTAssertGreaterThan(backfill.remainingCountsComputationCount, before)
        XCTAssertEqual(decision.ran, 0, "the scene left the foreground: nothing is resumed")
        XCTAssertEqual(backfill.executionMode, .userInitiated, "and the mode is not set back to standard")
        XCTAssertEqual(backfill.userInitiatedSourceID, "count-source")

        // 同样要重数,这回数完时还在前台:照常决定。
        scene.isActive = true
        library.addSongs([Song(id: "intent-newer", title: "Newer", fileFormat: .m4a, filePath: "/Music/newer.m4a",
                               sourceID: "count-source")])
        await library.waitForPendingIndex()
        before = backfill.remainingCountsComputationCount
        let stayingCount = decide()
        let staying = try XCTUnwrap(stayingCount, "the count has to be redone first")
        await staying.value
        XCTAssertGreaterThan(backfill.remainingCountsComputationCount, before)
        XCTAssertEqual(decision.ran, 1, "still in the foreground: the decision runs once the count landed")
        XCTAssertEqual(backfill.mainActorRemainingCountsComputationCount, onMainAfterUserStart,
                       "after the user's own start nothing counts on the main actor")
    }

    func testTruncatedFLACPicturePrefixParsesNativelyWithoutLeakingMemory() async throws {
        let prefix = try makeTruncatedFLACPrefix(declaredPictureBytes: 8 * 1024 * 1024)
        let before = currentPhysicalFootprintBytes()
        for _ in 0..<12 {
            let sessionResult = await FileMetadataReader.RangeReadSession().read(from: prefix, fileExtension: "flac")
            XCTAssertEqual(sessionResult.title, "Harbor Lights")
            XCTAssertEqual(sessionResult.artist, "North Pier")
            XCTAssertEqual(sessionResult.albumTitle, "Evening Tide")
            XCTAssertEqual(sessionResult.sampleRate, 44_100)
            XCTAssertEqual(sessionResult.bitDepth, 16)
            XCTAssertNil(sessionResult.coverArtData)

            let directResult = await FileMetadataReader.read(from: prefix, fileExtension: "flac")
            XCTAssertEqual(directResult.title, "Harbor Lights")
            XCTAssertEqual(directResult.artist, "North Pier")
            XCTAssertNil(directResult.coverArtData)
        }
        try await Task.sleep(for: .milliseconds(100))
        let after = currentPhysicalFootprintBytes()
        let delta = after > before ? after - before : 0
        XCTAssertLessThan(
            delta,
            32 * 1024 * 1024,
            "Truncated FLAC picture prefixes must not enter AVFoundation and leak declared CFData buffers (delta=\(delta))"
        )
    }

    func testDirectFileFLACWithOversizedCoverSkipsFourMegabyteRangeExpansion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let oversizedJPEG = try makeOversizedValidJPEGData(targetBytes: 4_500_000)
        let flacFile = root.appendingPathComponent("oversized-cover.flac")
        let flacData = try makeCompleteFLACData(title: "Harbor Lights", artist: "North Pier", coverJPEG: oversizedJPEG)
        try flacData.write(to: flacFile)

        let source = MusicSource(id: "direct-flac-\(UUID().uuidString)", name: "Local", type: .local)
        let connector = DirectFLACRangeSpyConnector(sourceID: source.id, fileURL: flacFile)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let library = closingAtTeardown(MusicLibrary(storageDirectory: root.appendingPathComponent("library")))
        await library.whenReady()
        let song = Song(
            id: "direct-flac-song-\(UUID().uuidString)",
            title: "oversized-cover",
            duration: 0,
            fileFormat: .flac,
            filePath: "/oversized-cover.flac",
            sourceID: source.id,
            fileSize: Int64(flacData.count)
        )
        defer { MetadataAssetStore.shared.invalidateCoverCacheSync(forSongID: song.id) }
        library.addSongs([song], affectedSourceIDs: [source.id])
        await library.waitForPendingIndex()

        let worker = stoppingAtTeardown(MetadataBackfillService(
            library: library,
            sourceManager: manager,
            backfillableSourceIDs: { [source.id] },
            offlineReadableSourceIDs: { [source.id] },
            directFileSourceIDs: { [source.id] },
            storageDirectory: root.appendingPathComponent("backfill")
        ))
        worker.refreshStatusSnapshot()
        worker.start()
        await worker.waitUntilIdle()
        await library.waitForPendingIndex()
        let stored = library.song(id: song.id)
        worker.stop()

        let result = try XCTUnwrap(stored)
        XCTAssertEqual(result.title, "Harbor Lights")
        XCTAssertEqual(result.artistName, "North Pier")
        XCTAssertGreaterThan(result.duration, 0.5)
        XCTAssertNotNil(result.coverArtFileName, "Complete-file fallback must still recover the >4 MiB cover")
        let requestedOffsets = await connector.requestedOffsets
        XCTAssertEqual(
            requestedOffsets,
            [0],
            "Direct local FLAC with a >4 MiB cover must skip the useless 4 MiB head expansion before complete-file read"
        )
    }

    private func currentPhysicalFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private func makeFLACBlock(type: UInt8, isLast: Bool, payload: Data) -> Data {
        let header = isLast ? (type | 0x80) : (type & 0x7F)
        let length = payload.count
        return Data([header, UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)]) + payload
    }

    private func makeVorbisCommentPayload(_ entries: [String]) -> Data {
        func le32(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).littleEndian) { Data($0) } }
        var out = le32(0) + le32(entries.count)
        for entry in entries { out += le32(entry.utf8.count) + Data(entry.utf8) }
        return out
    }

    private func makeTruncatedFLACPrefix(declaredPictureBytes: Int) throws -> Data {
        func be32(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) } }
        let streamInfo = try XCTUnwrap(Data(base64Encoded: "EgASAAAADgAAEArEQvAAAKxE0rEgGZAZtjnVp+KzRj6clw=="))
        let comments = makeVorbisCommentPayload(["TITLE=Harbor Lights", "ARTIST=North Pier", "ALBUM=Evening Tide"])
        let mime = Data("image/jpeg".utf8)
        let pictureHeader = be32(3) + be32(mime.count) + mime + be32(0) + be32(100) + be32(100) + be32(24) + be32(0) + be32(declaredPictureBytes)
        let declaredBlockLength = pictureHeader.count + declaredPictureBytes
        var out = Data("fLaC".utf8)
        out += makeFLACBlock(type: 0, isLast: false, payload: streamInfo)
        out += makeFLACBlock(type: 4, isLast: false, payload: comments)
        out += Data([0x86, UInt8((declaredBlockLength >> 16) & 0xFF), UInt8((declaredBlockLength >> 8) & 0xFF), UInt8(declaredBlockLength & 0xFF)])
        out += pictureHeader
        out += Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]) + Data("JFIF".utf8) + Data(repeating: 0, count: 1024)
        return out
    }

    private func makeCompleteFLACData(title: String, artist: String, coverJPEG: Data) throws -> Data {
        func be32(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) } }
        let streamInfo = try XCTUnwrap(Data(base64Encoded: "EgASAAAADgAAEArEQvAAAKxE0rEgGZAZtjnVp+KzRj6clw=="))
        let frames = try XCTUnwrap(Data(base64Encoded: "//hZGABrAAAAAAAAEIr/+FkYAWwAAAAAAACH///4WRgCZQAAAAAAAL5l//hZGANiAAAAAAAAKRD/+FkYBHcAAAAAAADNUf/4WRgFcAAAAAAAAFok//hZGAZ5AAAAAAAAY77/+FkYB34AAAAAAAD0y//4WRgIUwAAAAAAACs5//h5GAkKQ3AAAAAAAACYhQ=="))
        let comments = makeVorbisCommentPayload(["TITLE=\(title)", "ARTIST=\(artist)", "ALBUM=Evening Tide"])
        let mime = Data("image/jpeg".utf8)
        let picturePayload = be32(3) + be32(mime.count) + mime + be32(0) + be32(16) + be32(16) + be32(24) + be32(0) + be32(coverJPEG.count) + coverJPEG
        var out = Data("fLaC".utf8)
        out += makeFLACBlock(type: 0, isLast: false, payload: streamInfo)
        out += makeFLACBlock(type: 4, isLast: false, payload: comments)
        out += makeFLACBlock(type: 6, isLast: true, payload: picturePayload)
        out += frames
        return out
    }

    private func makeOversizedValidJPEGData(targetBytes: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16 * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 0.1, green: 0.6, blue: 0.4, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let cgImage = try XCTUnwrap(context.makeImage())
        let encoded = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(encoded, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let base = encoded as Data
        XCTAssertTrue(base.starts(with: [0xFF, 0xD8]))

        // Insert valid JPEG COM (0xFFFE) padding segments immediately after SOI.
        let segmentPayloadLength = 65_530
        let segmentLength = segmentPayloadLength + 2
        let segment = Data([0xFF, 0xFE, UInt8((segmentLength >> 8) & 0xFF), UInt8(segmentLength & 0xFF)])
            + Data(repeating: 0x20, count: segmentPayloadLength)
        let segmentCount = max(1, (targetBytes - base.count + segment.count - 1) / segment.count)
        var padded = Data([0xFF, 0xD8])
        padded.reserveCapacity(base.count + segmentCount * segment.count)
        for _ in 0..<segmentCount { padded.append(segment) }
        padded.append(base.dropFirst(2))
        return padded
    }
}

private actor DirectFLACRangeSpyConnector: MusicSourceConnector {
    let sourceID: String
    private let fileURL: URL
    private(set) var requestedOffsets: [Int64] = []

    init(sourceID: String, fileURL: URL) {
        self.sourceID = sourceID
        self.fileURL = fileURL
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { fileURL }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        requestedOffsets.append(offset)
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let total = try handle.seekToEnd()
        let start = offset < 0 ? max(0, Int64(total) + offset) : offset
        try handle.seek(toOffset: UInt64(max(0, start)))
        return try handle.read(upToCount: Int(max(0, length))) ?? Data()
    }
}
