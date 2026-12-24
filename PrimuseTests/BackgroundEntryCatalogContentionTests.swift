import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 退到后台时读连接争用(SYQ 真机 40.7 万首):整库快照导出在主线程上同步读目录修订号,两条读连接被整库的活占着时主线程等了
/// 6.4 秒;导出光凭首数就超限时也照样列整库行号;首页文件夹区每次重画都把置顶重新解析一遍(1 秒)。
/// 这里看:导出读的目录都不在主线程上、答案不变;数一数就超限的不列行号;置顶在索引建好时解析,body 只取结果。
@MainActor
final class BackgroundEntryExportOffTheMainTests: LibraryReleasedTwinTestCase {
    override func tearDown() async throws {
        LibraryCatalog.mainThreadPooledStatementsForTesting = nil
        try await super.tearDown()
    }

    private static func exportedIDs(_ data: Data) throws -> [String] {
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return ((object["songs"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }
    }

    private static func exportEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    /// 修订号、本机移除过的歌在不在目录里、有歌的源:都在主线程外读;导出的与原来相同(本机移除的那首跟着快照走)。
    func testTheWholeLibraryExportReadsTheCatalogOffTheMainThread() async throws {
        let songs = Self.fixture(prefix: "bgx")
        let (library, _) = try makeLaunchedTwin("bgx", songs: songs)
        try library.removeSongsFromThisDevice([songs[6]])
        await assertShadowMatches(library, "fixture")

        // 对照:主线程上读一次修订号,记录器看得见(没有它,下面一条什么也证明不了)。
        LibraryCatalog.mainThreadPooledStatementsForTesting = []
        _ = try library.lookupOutsideTheModel?.catalog.revision()
        XCTAssertTrue((LibraryCatalog.mainThreadPooledStatementsForTesting ?? []).contains { $0.contains("catalogMeta") })

        LibraryCatalog.mainThreadPooledStatementsForTesting = []
        let export = await library.portableSnapshotIncludingSongs(byteLimit: 64 << 20)
        let pooledOnMain = LibraryCatalog.mainThreadPooledStatementsForTesting ?? []
        LibraryCatalog.mainThreadPooledStatementsForTesting = nil
        guard case .snapshot(let data) = export else { return XCTFail("not exported: \(export)") }
        XCTAssertFalse(pooledOnMain.contains { $0.contains("catalogMeta") }, "the revision was read on the main thread: \(pooledOnMain)")
        XCTAssertFalse(pooledOnMain.contains { $0.contains("GROUP BY s.sourceKey") }, "counted on the main thread: \(pooledOnMain)")
        XCTAssertEqual(Set(try Self.exportedIDs(data)), Set(songs.map(\.id)), "the song removed on this device travels with the snapshot")
    }

    /// 光凭首数就超过上限时不列整库行号，只有完整大小才超的则逐页编码到超限为止。
    func testALibraryOverTheLimitByItsSongCountIsNotListed() async throws {
        let songs = Self.fixture(prefix: "bgf")
        let (library, _) = try makeLaunchedTwin("bgf", songs: songs)
        await assertShadowMatches(library, "fixture")
        func listings() -> Int { MusicLibrary.catalogExportRowidListingsForTesting.withLock { $0 } }

        let before = listings()
        guard case .tooLarge(let counted) = await library.portableSnapshotIncludingSongs(byteLimit: 100) else {
            return XCTFail("a hundred bytes cannot hold the library")
        }
        XCTAssertEqual(counted, songs.count)
        XCTAssertEqual(listings(), before, "counted, not listed")

        guard case .snapshot(let data) = await library.portableSnapshotIncludingSongs(byteLimit: 64 << 20) else {
            return XCTFail("not exported")
        }
        XCTAssertEqual(listings(), before + 1)
        guard case .tooLarge(let measured) = await library.portableSnapshotIncludingSongs(byteLimit: data.count - 1) else {
            return XCTFail("one byte short must be too large")
        }
        XCTAssertEqual(measured, songs.count)

        // 下限不超过真导出:按真导出的大小问,数不出超限。
        let catalog = try XCTUnwrap(library.lookupOutsideTheModel?.catalog)
        let encoder = Self.exportEncoder()
        let atTheRealSize = try catalog.readingOneVersion { read in
            try MusicLibrary.songCountPastTheLimit(read: read, retained: [], byteLimit: data.count, encoder: encoder)
        }.value
        XCTAssertNil(atTheRealSize)
    }

    func testUnevenLyricsFitAtExactSnapshotSizeAcrossPages() async throws {
        // 先单独写进第一行。每隔两首抽一首时，这份长歌词会被算两次。
        let first = Song(
            id: "long", title: "Long", fileFormat: .mp3, filePath: "/long.mp3", sourceID: Self.sourceA,
            lyricsText: String(repeating: "一行歌词\n", count: 10_000)
        )
        let library = try makeLaunchedTwin("lyrics", songs: [first]).library
        let others = (1..<1_024).map { i in
            Song(id: "s\(i)", title: "Track \(i)", fileFormat: .mp3, filePath: "/\(i).mp3", sourceID: Self.sourceA)
        }
        library.addSongs(others, affectedSourceIDs: [Self.sourceA], pruneMissingSongs: false)
        await assertShadowMatches(library, "uneven lyrics")

        guard case .snapshot(let full) = await library.portableSnapshotIncludingSongs(byteLimit: 64 << 20),
              case .snapshot(let exact) = await library.portableSnapshotIncludingSongs(byteLimit: full.count) else {
            return XCTFail("the complete snapshot fits at its encoded byte count")
        }
        XCTAssertEqual(exact, full)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let exported = try decoder.decode(MusicLibrary.Snapshot.self, from: exact).songs
        XCTAssertEqual(exported.count, others.count + 1)
        XCTAssertEqual(Set(exported.map(\.id)), Set(others.map(\.id)).union([first.id]))
        XCTAssertEqual(exported.first?.lyricsText, first.lyricsText)

        guard case .tooLarge(let count) = await library.portableSnapshotIncludingSongs(byteLimit: full.count - 1) else {
            return XCTFail("one byte short must reject the entire snapshot")
        }
        XCTAssertEqual(count, others.count + 1)
    }

    /// 每首歌编出来至少有下限那么多字节:各种歌(含空字段、极端的加入时间、最短的格式名)都不比它短。
    func testEverySongEncodesToAtLeastTheMinimum() throws {
        let encoder = Self.exportEncoder()
        let minimum = try MusicLibrary.minimumEncodedSongBytes(encoder)
        XCTAssertGreaterThan(minimum, 100)
        var songs = Self.fixture(prefix: "bgm")
        for date in [Date.distantPast, .distantFuture, Date(timeIntervalSince1970: 0), Date(timeIntervalSinceReferenceDate: -1)] {
            for format in AudioFormat.allCases {
                songs.append(Song(id: "", title: "", duration: 0, fileFormat: format, filePath: "", sourceID: "", fileSize: 0, dateAdded: date))
            }
        }
        for song in songs {
            XCTAssertGreaterThanOrEqual(try encoder.encode(song).count, minimum, "\(song.id) \(song.dateAdded)")
        }
    }
}

/// 首页文件夹区的置顶:索引建好时(主线程外)解析好一起发布,首页每次重画只取结果;置顶改了才重算一次。
@MainActor
final class HomeFolderPinsOffTheBodyTests: XCTestCase {
    func testTheFoldersSectionReadsThePinsResolvedWithTheIndex() {
        let sources = (1...4).map {
            LibraryFolderSourceDescriptor(sourceID: "bgp\($0)", displayName: "NAS \($0)", scanRoots: ["/Music"], pathSemantics: .hierarchical)
        }
        let songs = (1...4).flatMap { source in
            (0..<3).map { folder in
                Song(id: "bgp\(source)-\(folder)", title: "Song \(folder)", fileFormat: .flac,
                     filePath: "/Music/Folder \(folder)/\(folder).flac", sourceID: "bgp\(source)")
            }
        }
        let index = LibraryFolderIndexBuilder.build(sources: sources, songs: songs)
        let defaults = UserDefaults.standard
        let savedCount = defaults.object(forKey: HomeFolderPinStorage.displayCountKey)
        defaults.set(3, forKey: HomeFolderPinStorage.displayCountKey)
        defer { defaults.set(savedCount, forKey: HomeFolderPinStorage.displayCountKey) }

        let expected = HomeFolderPinStorage.resolvedPins("", index: index, defaultCount: 3)
        XCTAssertEqual(expected.count, 3)
        let resolved = HomeFolderResolvedPins(HomeFolderCoverPrewarm.Pins(raw: "", displayCount: 3), in: index)
        XCTAssertEqual(resolved.ids, expected, "resolved off the main thread the same way")

        let model = HomeDiscoveryModel()
        let request = HomeDiscoveryModel.Request(collection: 0, playlists: 0, hierarchy: 0, names: 0, sources: [])
        model.publish(index: index, songs: [:], covers: [:], request: request, metadataToken: UUID(), directoryNames: [:],
                      resolvedPins: resolved)
        for _ in 0..<5 {
            XCTAssertEqual(model.homeNodes(pinsRawValue: "", displayCount: 3)?.map(\.id), expected)
        }
        XCTAssertEqual(model.pinResolutionsForTesting, 0, "the body only read what was resolved with the index")

        let pinned = HomeFolderPinStorage.encode(Array(expected.reversed()))
        for _ in 0..<3 {
            XCTAssertEqual(model.homeNodes(pinsRawValue: pinned, displayCount: 3)?.map(\.id), Array(expected.reversed()))
        }
        XCTAssertEqual(model.pinResolutionsForTesting, 1, "edited pins: resolved once, then kept")

        model.publish(index: index, songs: [:], covers: [:], request: request, metadataToken: UUID(), directoryNames: [:])
        XCTAssertEqual(model.homeNodes(pinsRawValue: "", displayCount: 3)?.map(\.id), expected)
        XCTAssertEqual(model.pinResolutionsForTesting, 2, "a new index without a resolution is resolved again")
    }

    /// 目录页在等第一份索引时,扫描每提交一批不让它从头再建(以前一直取消重来,页面一直转圈);换了音乐源才重来。
    /// 建好之后内容变了照旧补一次;首页的索引被内存告警放掉后不当成还没建过。
    func testAScanDoesNotRestartTheFirstFolderIndex() {
        func request(_ step: Int, sources: [String] = ["a"]) -> HomeDiscoveryModel.Request {
            HomeDiscoveryModel.Request(
                collection: step, playlists: step, hierarchy: step, names: step,
                sources: sources.map {
                    LibraryFolderSourceDescriptor(sourceID: $0, displayName: $0, scanRoots: ["/Music"], pathSemantics: .hierarchical)
                },
                catalogMembership: UInt64(step)
            )
        }
        let model = HomeDiscoveryModel()
        for requiresIndex in [true, false] {
            XCTAssertTrue(model.awaitsFirstIndex(requiresIndex: requiresIndex))
            XCTAssertEqual(model.rebuildContent(request(1), requiresIndex: requiresIndex),
                           model.rebuildContent(request(2), requiresIndex: requiresIndex), "a scan batch keeps the build running")
            XCTAssertNotEqual(model.rebuildContent(request(1), requiresIndex: requiresIndex),
                              model.rebuildContent(request(1, sources: ["a", "b"]), requiresIndex: requiresIndex))
        }
        let index = LibraryFolderIndexBuilder.build(sources: request(1).sources, songs: [])
        model.publish(index: index, songs: [:], covers: [:], request: request(1), metadataToken: UUID(), directoryNames: [:])
        XCTAssertFalse(model.awaitsFirstIndex(requiresIndex: true))
        XCTAssertEqual(model.rebuildContent(request(2), requiresIndex: true), request(2), "what changed meanwhile is built next")

        model.releaseRebuildableIndex()
        XCTAssertNil(model.index)
        XCTAssertFalse(model.awaitsFirstIndex(requiresIndex: false), "Home keeps its cards and rebuilds when something changes")
        XCTAssertTrue(model.awaitsFirstIndex(requiresIndex: true), "an open folder page needs it back")
    }
}

/// 诊断模式抓主线程栈:走到异步函数的帧时顺着异步上下文链抄出等着它的调用方(原来栈停在执行器那一帧,看不出是谁)。
final class MainThreadStackSamplerAsyncTests: XCTestCase {
    func testAnAsyncFrameIsFollowedUpItsAwaitingCallers() throws {
        #if arch(arm64)
        let probe = SamplerProbe()
        _ = Task.detached { await SamplerProbe.outerAwaitingCaller(probe) }
        XCTAssertEqual(probe.blocked.wait(timeout: .now() + 10), .success)
        let frames = MainThreadStackSampler.capture(thread: probe.thread)
        probe.released.signal()
        XCTAssertEqual(probe.finished.wait(timeout: .now() + 10), .success)
        let stack = frames.map(MainThreadStackSampler.describe)
        let text = stack.joined(separator: " < ")
        XCTAssertLessThanOrEqual(frames.count, MainThreadStackSampler.maximumFrames)
        XCTAssertTrue(stack.contains { $0.contains("blockedInsideAnAsyncCall") }, text)
        XCTAssertTrue(stack.contains { $0.contains("outerAwaitingCaller") }, "the awaiting caller is not on the thread's stack: \(text)")
        #else
        throw XCTSkip("the frame walk is arm64 only")
        #endif
    }
}

final class SamplerProbe: @unchecked Sendable {
    let blocked = DispatchSemaphore(value: 0)
    let released = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    private(set) var thread: thread_t = 0

    @inline(never)
    static func outerAwaitingCaller(_ probe: SamplerProbe) async {
        await innerAsyncStep(probe)
        probe.finished.signal()
    }

    @inline(never)
    static func innerAsyncStep(_ probe: SamplerProbe) async {
        probe.blockedInsideAnAsyncCall()
    }

    @inline(never)
    func blockedInsideAnAsyncCall() {
        thread = pthread_mach_thread_np(pthread_self())
        blocked.signal()
        released.wait()
    }
}

#if os(iOS)
/// Siri 快捷指令挑歌:挑完输入已经变了(曲库还在动)时隔一会儿再看,越等越久,最多 30 秒。
@MainActor
final class SiriSongRefreshQuietWaitTests: XCTestCase {
    func testTheWaitGrowsAndIsCapped() {
        let waits = (1...7).map { SiriSongSuggestionCache.quietWait(afterUnsettledRounds: $0) }
        XCTAssertEqual(waits, [.seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30), .seconds(30), .seconds(30)])
        XCTAssertEqual(SiriSongSuggestionCache.quietWait(afterUnsettledRounds: 0), .seconds(2))
    }
}
#endif
