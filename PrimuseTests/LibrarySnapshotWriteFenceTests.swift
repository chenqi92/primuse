import CloudKit
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 整份替换 `library-cache.json` 时的写入栅栏回归。
///
/// Apple TV 安装整库快照是用事务整份替换这个文件的, 而那次写入不走
/// `MusicLibrary` 自己的写入链。安装期间本类还会让出主 actor (准备阶段在后台
/// 算), 播放记账与生命周期落盘都能在那段时间里出发自己的后台写入 —— 一笔
/// 早于事务出发、晚于事务落盘的写入会把刚装好的整库覆盖回安装前的内容。
///
/// 这些用例不靠 sleep 排序: 每一步都用真实的完成信号 (屏障落盘的返回、
/// 栅栏的取得与交还) 作为栅栏, 断言的是文件里最终的字节。
@MainActor
final class LibrarySnapshotWriteFenceTests: XCTestCase {
    private static func makeStorageDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseSnapshotFenceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static let sourceID = "source-a"

    private static func makeSong(id: String) -> Song {
        Song(
            id: id,
            title: "Title \(id)",
            albumTitle: "Album",
            artistName: "Artist",
            duration: 180,
            fileFormat: .flac,
            filePath: "/Music/\(id).flac",
            sourceID: sourceID
        )
    }

    private func deltaFixture(in directory: URL, count: Int = 40) async throws -> MusicLibrary {
        let library = MusicLibrary(storageDirectory: directory)
        library.addSongs((0..<count).map { Self.makeSong(id: "delta-\($0)") }, affectedSourceIDs: [Self.sourceID])
        await library.waitForPendingIndex()
        guard case .success = await library.persistNowAndWait() else {
            throw CocoaError(.fileWriteUnknown)
        }
        return library
    }

    func testSmallStateUpdatesKeepTheFullSnapshotAcrossRestart() async throws {
        let directory = try Self.makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try await deltaFixture(in: directory)
        let base = try Data(contentsOf: snapshotURL(in: directory))
        let deltaURL = directory.appendingPathComponent("library-cache.delta.plist")
        for index in 0..<6 {
            library.recordPlayback(of: "delta-\(index)")
            guard case .success = await library.persistNowAndWait(materializePortableSnapshot: false) else {
                return XCTFail("incremental state did not persist")
            }
            XCTAssertLessThan(try Data(contentsOf: deltaURL).count, 8_192)
        }
        XCTAssertEqual(try Data(contentsOf: snapshotURL(in: directory)), base)
        let reopened = MusicLibrary(storageDirectory: directory)
        await reopened.whenReady()
        XCTAssertEqual(reopened.recentlyPlayedSongs().map(\.id), (0..<6).reversed().map { "delta-\($0)" })
        reopened.recordPlayback(of: "delta-6")
        _ = await reopened.persistNowAndWait(materializePortableSnapshot: false)
        XCTAssertEqual(try Data(contentsOf: snapshotURL(in: directory)), base)
        let again = MusicLibrary(storageDirectory: directory)
        await again.whenReady()
        XCTAssertEqual(again.recentlyPlayedSongs().first?.id, "delta-6")
    }

    func testSceneTransitionDoesNotPromoteLowPriorityHistoryToATwoSecondWrite() async throws {
        let directory = try Self.makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try await deltaFixture(in: directory)
        library.beginSceneTransitionQuiescence()
        library.recordPlayback(of: "delta-2")
        library.endSceneTransitionQuiescence()
        try await Task.sleep(for: .milliseconds(2_300))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("library-cache.delta.plist").path))
        _ = await library.persistNowAndWait(materializePortableSnapshot: false)
        let reopened = MusicLibrary(storageDirectory: directory)
        await reopened.whenReady()
        XCTAssertEqual(reopened.recentlyPlayedSongs().first?.id, "delta-2")
    }

    func testDeltaKeepsEarlierFieldsAndClearsHistoryWithoutResurrectingIt() async throws {
        let directory = try Self.makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try await deltaFixture(in: directory)
        let playlist = library.createPlaylist(name: "Delta list", songIDs: ["delta-1", "delta-2"])
        library.recordPlayback(of: "delta-3")
        _ = await library.persistNowAndWait(materializePortableSnapshot: false)
        library.clearPlaybackHistory()
        library.add(songID: "delta-4", toPlaylist: playlist.id)
        _ = await library.persistNowAndWait(materializePortableSnapshot: false)
        let reopened = MusicLibrary(storageDirectory: directory)
        await reopened.whenReady()
        XCTAssertTrue(reopened.recentlyPlayedSongs().isEmpty)
        XCTAssertEqual(reopened.songIDs(forPlaylist: playlist.id), ["delta-1", "delta-2", "delta-4"])
    }

    func testExplicitMaterializationIncludesDeltaAndRetiresIt() async throws {
        let directory = try Self.makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try await deltaFixture(in: directory)
        library.recordPlayback(of: "delta-2")
        _ = await library.persistNowAndWait(materializePortableSnapshot: false)
        let deltaURL = directory.appendingPathComponent("library-cache.delta.plist")
        XCTAssertTrue(FileManager.default.fileExists(atPath: deltaURL.path))
        _ = await library.persistNowAndWait()
        XCTAssertFalse(FileManager.default.fileExists(atPath: deltaURL.path))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: snapshotURL(in: directory))) as? [String: Any])
        XCTAssertEqual(object["recentPlaybackSongIDs"] as? [String], ["delta-2"])
    }

    func testChangingOnePlaylistDoesNotRewriteOtherPlaylistMembers() async throws {
        let directory = try Self.makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try await deltaFixture(in: directory, count: 1_500)
        let large = library.createPlaylist(name: "Large catalog", songIDs: library.songs.map(\.id))
        _ = await library.persistNowAndWait()
        let base = try Data(contentsOf: snapshotURL(in: directory))
        library.toggleLiked(songID: "delta-1")
        _ = await library.persistNowAndWait(materializePortableSnapshot: false)
        XCTAssertEqual(try Data(contentsOf: snapshotURL(in: directory)), base)
        XCTAssertLessThan(try Data(contentsOf: directory.appendingPathComponent("library-cache.delta.plist")).count, 4_096)
        let reopened = MusicLibrary(storageDirectory: directory)
        await reopened.whenReady()
        XCTAssertTrue(reopened.isLiked(songID: "delta-1"))
        XCTAssertEqual(reopened.songIDs(forPlaylist: large.id).count, 1_500)
    }

    func testUnchangedTombstonesDoNotBecomeAWholeSetWriteAfterRestart() async throws {
        let directory = try Self.makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await deltaFixture(in: directory)
        let url = snapshotURL(in: directory)
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let identities = (0..<2_000).map { "removed-source:/old/catalog/removed-track-\($0).flac" }
        object["deletedSongIdentities"] = identities
        let base = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try base.write(to: url, options: .atomic)
        let reopened = MusicLibrary(storageDirectory: directory)
        await reopened.whenReady()
        reopened.recordPlayback(of: "delta-3")
        _ = await reopened.persistNowAndWait(materializePortableSnapshot: false)
        XCTAssertEqual(try Data(contentsOf: url), base)
        XCTAssertLessThan(try Data(contentsOf: directory.appendingPathComponent("library-cache.delta.plist")).count, 4_096)
        let merged = try XCTUnwrap(try JSONSerialization.jsonObject(with: MusicLibrary.persistedSnapshotData(at: url)) as? [String: Any])
        XCTAssertEqual(Set(merged["deletedSongIdentities"] as? [String] ?? []), Set(identities))
        reopened.deleteSongs([try XCTUnwrap(reopened.song(id: "delta-4"))])
        await reopened.waitForPendingIndex()
        _ = await reopened.persistNowAndWait(materializePortableSnapshot: false)
        XCTAssertEqual(try Data(contentsOf: url), base)
        XCTAssertLessThan(try Data(contentsOf: directory.appendingPathComponent("library-cache.delta.plist")).count, 4_096)
        let afterDelete = MusicLibrary(storageDirectory: directory)
        await afterDelete.whenReady()
        XCTAssertNil(afterDelete.song(id: "delta-4"))
        let deleted = try XCTUnwrap(try JSONSerialization.jsonObject(with: MusicLibrary.persistedSnapshotData(at: url)) as? [String: Any])
        XCTAssertEqual((deleted["deletedSongIdentities"] as? [String])?.count, identities.count + 1)
    }

    func testSongMetadataUpdatesAdvanceTheUploadIdentityWithoutRewritingTheBase() async throws {
        let directory = try Self.makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try await deltaFixture(in: directory)
        let url = snapshotURL(in: directory)
        let base = try Data(contentsOf: url)
        let before = MusicLibrary.snapshotDeltaIdentity(for: url)
        var changed = try XCTUnwrap(library.song(id: "delta-1"))
        changed.duration = 193
        library.replaceSong(changed)
        _ = await library.persistNowAndWait(materializePortableSnapshot: false)
        XCTAssertEqual(try Data(contentsOf: url), base)
        XCTAssertNotEqual(MusicLibrary.snapshotDeltaIdentity(for: url), before)
        let reopened = MusicLibrary(storageDirectory: directory)
        await reopened.whenReady()
        XCTAssertEqual(reopened.song(id: changed.id)?.duration, 193)
    }

    func testExternalMergeReadsDeltaAndRejectsAnOlderBaseline() async throws {
        let directory = try Self.makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try await deltaFixture(in: directory)
        let before = MusicLibrary.snapshotDeltaIdentity(for: snapshotURL(in: directory))
        library.recordPlayback(of: "delta-4")
        _ = await library.persistNowAndWait(materializePortableSnapshot: false)
        let after = MusicLibrary.snapshotDeltaIdentity(for: snapshotURL(in: directory))
        XCTAssertNotEqual(before, after)
        let data = try MusicLibrary.persistedSnapshotData(at: snapshotURL(in: directory))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["recentPlaybackSongIDs"] as? [String], ["delta-4"])
        // 原子替换完整基线后，即便旧增量仍在，也不能把旧设备的状态写回来。
        var replacement = object
        replacement["recentPlaybackSongIDs"] = ["delta-7"]
        try JSONSerialization.data(withJSONObject: replacement).write(to: snapshotURL(in: directory), options: .atomic)
        let reopened = MusicLibrary(storageDirectory: directory)
        await reopened.whenReady()
        XCTAssertEqual(reopened.recentlyPlayedSongs().first?.id, "delta-7")
    }

    func testCorruptDeltaDoesNotOverwriteTheRecoveryFiles() async throws {
        let directory = try Self.makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try await deltaFixture(in: directory)
        let base = try Data(contentsOf: snapshotURL(in: directory))
        let deltaURL = directory.appendingPathComponent("library-cache.delta.plist")
        let corrupt = Data("unfinished delta".utf8)
        try corrupt.write(to: deltaURL)
        let reopened = MusicLibrary(storageDirectory: directory)
        await reopened.whenReady()
        reopened.recordPlayback(of: "delta-1")
        guard case .failure = await reopened.persistNowAndWait() else { return XCTFail("corrupt state must be protected") }
        XCTAssertEqual(reopened.songs.count, library.songs.count)
        XCTAssertEqual(try Data(contentsOf: snapshotURL(in: directory)), base)
        XCTAssertEqual(try Data(contentsOf: deltaURL), corrupt)
    }

    func testSourceListStateResolvesCurrentRowsWithoutMaterializingOnRegistration() async throws {
        let directory = try Self.makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try await deltaFixture(in: directory)
        let state = library.sourceSongListState(for: Self.sourceID)
        XCTAssertTrue(library.sourceSongListState(for: Self.sourceID) === state)
        library.releaseRebuildableCaches()
        XCTAssertEqual(state.songs.map(\.id), library.songs.map(\.id))
    }

    func testHiddenOrThrottledLiquidBackdropCannotAnimateColorChanges() {
        XCTAssertTrue(LiquidArtworkBackdrop.allowsAnimation(isVisible: true, isSceneActive: true,
                                                             reduceMotion: false, power: .nominal))
        // 低电量模式只放慢(按「偏热」),不停住。
        XCTAssertTrue(LiquidArtworkBackdrop.allowsAnimation(
            isVisible: true, isSceneActive: true, reduceMotion: false,
            power: PlayerBackdropPowerPolicy.condition(thermal: .nominal, isLowPowerModeEnabled: true)
        ))
        for blocked in 0..<4 {
            XCTAssertFalse(LiquidArtworkBackdrop.allowsAnimation(
                isVisible: blocked != 0, isSceneActive: blocked != 1,
                reduceMotion: blocked == 2, power: blocked == 3 ? .serious : .nominal
            ))
        }
    }

    private func snapshotURL(in directory: URL) -> URL {
        directory.appendingPathComponent("library-cache.json")
    }

    /// 模拟安装事务: 整份替换快照文件, 完全不经过 MusicLibrary 的写入链。
    private func installExternalSnapshot(into directory: URL, marker: String) throws {
        let payload = ["externalInstallMarker": marker]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        try data.write(to: snapshotURL(in: directory), options: .atomic)
    }

    private func externalMarker(in directory: URL) -> String? {
        guard let data = try? Data(contentsOf: snapshotURL(in: directory)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object["externalInstallMarker"] as? String
    }

    /// 在途的后台写入必须在栅栏取得时就已经落完 —— 这正是"早于事务出发、
    /// 晚于事务落盘"的那一笔。取得栅栏之后装上外部快照, 文件里必须是外部
    /// 内容, 而不是被那笔写入盖回去的库内容。
    func testInFlightWriteCannotLandAfterTheExternalInstall() async throws {
        let directory = try Self.makeStorageDirectory()
        let library = MusicLibrary(storageDirectory: directory)
        library.addSongs([Self.makeSong(id: "a")])
        // 不等它落盘: 让这笔写入停在半途, 栅栏负责把它等干净。
        library.persistNow()

        await library.beginExternalSnapshotWrite()
        XCTAssertTrue(library.isExternalSnapshotWriteOwned)
        try installExternalSnapshot(into: directory, marker: "installed")
        library.endExternalSnapshotWrite()

        XCTAssertEqual(externalMarker(in: directory), "installed")
    }

    /// 栅栏期间发出的防抖写入不能落盘, 但也不能被丢掉: 交还之后必须补上,
    /// 而且补的是交还时刻的内存状态。
    func testDebouncedWriteRequestedDuringTheFenceIsDeferredThenHonoured() async throws {
        let directory = try Self.makeStorageDirectory()
        let library = MusicLibrary(storageDirectory: directory)
        library.addSongs([Self.makeSong(id: "a")])
        _ = await library.persistNowAndWait()

        await library.beginExternalSnapshotWrite()
        try installExternalSnapshot(into: directory, marker: "installed")
        // 安装期间的本地改动: 只在内存里, 写入被推迟。
        // 必须用增量形式 —— `addSongs` 默认会把这个源里没带上的歌当作已消失
        // 而剪掉, 那是整源重扫的语义, 不是本地新增一首的语义。
        library.addSongs(
            [Self.makeSong(id: "b")],
            affectedSourceIDs: [Self.sourceID],
            pruneMissingSongs: false
        )
        XCTAssertEqual(externalMarker(in: directory), "installed",
                       "栅栏期间库的写入不能落到刚装好的文件上")

        library.endExternalSnapshotWrite()
        // 交还之后补写, 用屏障落盘把它等干净, 不用 sleep 排序。
        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("交还之后的落盘应当成功")
        }
        XCTAssertNil(externalMarker(in: directory),
                     "交还之后库应当把自己的状态写回去")
        XCTAssertNotNil(library.song(id: "b"), "安装期间的本地改动不能丢")
        XCTAssertNotNil(library.song(id: "a"))
    }

    /// 屏障语义的写入方 (生命周期落盘) 在栅栏期间必须被挡住并等待, 而不是
    /// 空写成功 —— 空写成功会让调用方提交一个磁盘上并不存在的状态。
    func testBarrierWriterBlocksUntilTheFenceIsReleased() async throws {
        let directory = try Self.makeStorageDirectory()
        let library = MusicLibrary(storageDirectory: directory)
        library.addSongs([Self.makeSong(id: "a")])
        _ = await library.persistNowAndWait()

        await library.beginExternalSnapshotWrite()
        try installExternalSnapshot(into: directory, marker: "installed")

        // 生产时序里, 安装之后资料库会重载并把本地改动合并回来, 内存状态因此
        // 发生变化, 交还栅栏之后那次屏障落盘写的就是这份合并结果。这里用一次
        // 真实的本地新增代表那个变化。没有新改动时屏障落盘本来就不该写盘 ——
        // 那正是安装期间想要的行为, 不能拿"用旧内存覆盖刚装好的文件"当契约。
        library.addSongs(
            [Self.makeSong(id: "b")],
            affectedSourceIDs: [Self.sourceID],
            pruneMissingSongs: false
        )

        let blocked = Task { @MainActor in await library.persistNowAndWait() }
        // 真正的同步点: 等到那个调用已经登记为"被挡住", 再断言它没有落盘。
        // 用的是库自己的状态, 不是 sleep。
        var spins = 0
        while library.blockedSnapshotWriterCount == 0 {
            spins += 1
            XCTAssertLessThan(spins, 10_000, "屏障写入没有登记为被挡住")
            await Task.yield()
        }
        XCTAssertEqual(library.blockedSnapshotWriterCount, 1)
        XCTAssertEqual(externalMarker(in: directory), "installed",
                       "被挡住的屏障写入不能在栅栏期间落盘")

        library.endExternalSnapshotWrite()
        guard case .success = await blocked.value else {
            return XCTFail("放行之后被挡住的落盘应当成功")
        }
        XCTAssertNil(externalMarker(in: directory),
                     "放行之后那笔屏障写入才把库状态写回去")
        XCTAssertNotNil(library.song(id: "a"), "导入前就有的歌必须还在")
        XCTAssertNotNil(library.song(id: "b"), "安装期间的本地改动必须还在")
    }

    /// 安装失败时栅栏同样要交还, 后续写入必须恢复正常。
    func testFenceIsReleasedWhenTheInstallFails() async throws {
        let directory = try Self.makeStorageDirectory()
        let library = MusicLibrary(storageDirectory: directory)
        library.addSongs([Self.makeSong(id: "a")])
        _ = await library.persistNowAndWait()

        await library.beginExternalSnapshotWrite()
        // 安装在写文件之前就失败了: 文件没被替换, 栅栏照样交还。
        library.endExternalSnapshotWrite()
        XCTAssertFalse(library.isExternalSnapshotWriteOwned)

        library.addSongs(
            [Self.makeSong(id: "b")],
            affectedSourceIDs: [Self.sourceID],
            pruneMissingSongs: false
        )
        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("交还之后落盘应当恢复正常")
        }
        XCTAssertNotNil(library.song(id: "a"))
        XCTAssertNotNil(library.song(id: "b"))
    }

    /// 嵌套取得: 只有最外层交还才真正放行。
    func testNestedOwnershipReleasesOnlyOnTheOutermostRelease() async throws {
        let directory = try Self.makeStorageDirectory()
        let library = MusicLibrary(storageDirectory: directory)
        library.addSongs([Self.makeSong(id: "a")])
        _ = await library.persistNowAndWait()

        await library.beginExternalSnapshotWrite()
        await library.beginExternalSnapshotWrite()
        try installExternalSnapshot(into: directory, marker: "installed")

        library.endExternalSnapshotWrite()
        XCTAssertTrue(library.isExternalSnapshotWriteOwned, "内层交还不应当放行")
        library.addSongs(
            [Self.makeSong(id: "b")],
            affectedSourceIDs: [Self.sourceID],
            pruneMissingSongs: false
        )
        XCTAssertEqual(externalMarker(in: directory), "installed")

        library.endExternalSnapshotWrite()
        XCTAssertFalse(library.isExternalSnapshotWriteOwned)
        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("最外层交还之后落盘应当成功")
        }
        XCTAssertNil(externalMarker(in: directory))
        XCTAssertNotNil(library.song(id: "a"))
        XCTAssertNotNil(library.song(id: "b"))
    }

    /// 整库型服务器源以最近上传、有这个源的那台设备为准: 旧设备记录里服务端已删的歌不再
    /// 并回电视; 别的源和较新设备没有的源照旧从旧设备补上。
    func testDeviceSnapshotMergeTakesWholeCatalogSourcesFromTheNewestDevice() throws {
        func song(_ id: String, source: String) -> Song {
            var song = Self.makeSong(id: id)
            song.sourceID = source
            return song
        }
        func snapshot(_ songs: [Song]) throws -> Data {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let rows = try JSONSerialization.jsonObject(with: encoder.encode(songs))
            return try JSONSerialization.data(withJSONObject: ["songs": rows, "playlists": [Any]()])
        }
        let newest = try snapshot((0..<8).map { song("nd-\($0)", source: "navidrome") }
            + [song("nas-new", source: "nas")])
        let stale = try snapshot((0..<10).map { song("nd-\($0)", source: "navidrome") }
            + [song("nas-old", source: "nas"), song("jf-0", source: "jellyfin")])

        let merged = try MusicLibrary.mergingDeviceSnapshots(
            [newest, stale],
            wholeCatalogSourceIDs: ["navidrome", "jellyfin"]
        )
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: merged.data) as? [String: Any])
        let ids = Set(try XCTUnwrap(object["songs"] as? [[String: Any]]).compactMap { $0["id"] as? String })
        XCTAssertEqual(ids.filter { $0.hasPrefix("nd-") }.count, 8)
        XCTAssertFalse(ids.contains("nd-8"))
        XCTAssertFalse(ids.contains("nd-9"))
        XCTAssertTrue(ids.isSuperset(of: ["nas-new", "nas-old", "jf-0"]))

        let union = try MusicLibrary.mergingDeviceSnapshots([newest, stale])
        let unionObject = try XCTUnwrap(JSONSerialization.jsonObject(with: union.data) as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(unionObject["songs"] as? [[String: Any]]).count, 13)
    }

    /// 远超传输上限的曲库: 快照不再带歌, 歌由增量库保存; 重开照样读回全部歌曲,
    /// 而传给其它设备的入口拒绝这种快照。
    /// 几台设备的快照各自没超上限、合起来超了：跳过放不下的那台较早的设备，接着合更早的，
    /// 不让整份同步失败（电视上显示成「未找到曲库快照」）。
    func testDeviceSnapshotMergeSkipsOlderDevicesThatWouldExceedTheLimit() throws {
        func snapshot(_ ids: [String]) throws -> Data {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let songs = try JSONSerialization.jsonObject(with: encoder.encode(ids.map { Self.makeSong(id: $0) }))
            return try JSONSerialization.data(withJSONObject: ["songs": songs, "playlists": [Any]()])
        }
        func songIDs(_ data: Data) throws -> Set<String> {
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let songs = try XCTUnwrap(object["songs"] as? [[String: Any]])
            return Set(songs.compactMap { $0["id"] as? String })
        }
        let newest = try snapshot((0..<40).map { "new-\($0)" })
        let large = try snapshot((0..<400).map { "large-\($0)" })
        let small = try snapshot((0..<10).map { "small-\($0)" })

        let bounded = try MusicLibrary.mergingDeviceSnapshots([newest, large, small], byteLimit: newest.count * 2)
        XCTAssertEqual(bounded.skippedDeviceCount, 1)
        XCTAssertLessThanOrEqual(bounded.data.count, newest.count * 2)
        let boundedIDs = try songIDs(bounded.data)
        XCTAssertEqual(boundedIDs.filter { $0.hasPrefix("new-") }.count, 40)
        XCTAssertEqual(boundedIDs.filter { $0.hasPrefix("small-") }.count, 10)
        XCTAssertTrue(boundedIDs.allSatisfy { !$0.hasPrefix("large-") })

        let unbounded = try MusicLibrary.mergingDeviceSnapshots([newest, large, small])
        XCTAssertEqual(unbounded.skippedDeviceCount, 0)
        XCTAssertEqual(try songIDs(unbounded.data).count, 450)
    }

    /// 不带歌的快照要发往 iCloud / Apple TV 时, 由曲库现场导出带歌的整库;
    /// 没接上曲库时照旧拒发, 放不进上限时报出首数。
    func testTransferExportsTheSongsOfASeparatedSnapshot() async throws {
        let directory = try Self.makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        let songs = (0..<40).map { Self.makeSong(id: "song-\($0)") }
        library.addSongs(songs, affectedSourceIDs: [Self.sourceID])
        _ = library.createPlaylist(name: "Kept", songIDs: ["song-3", "song-7"])
        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("snapshot did not persist")
        }
        XCTAssertTrue(MusicLibrary.snapshotKeepsSongsSeparately(try Data(contentsOf: snapshotURL(in: directory))))

        let sync = LibrarySnapshotSync(storageDirectoryURL: directory)
        guard case .failure(.snapshotPreparationFailed) = await sync.libraryDataForTransfer() else {
            return XCTFail("without a library to export from, the separated snapshot must not be sent")
        }

        sync.setFullLibrarySnapshotExporter { [weak library] byteLimit in
            await library?.portableSnapshotIncludingSongs(byteLimit: byteLimit) ?? .unavailable
        }
        guard case .success(let data) = await sync.libraryDataForTransfer() else {
            return XCTFail("the full snapshot was not exported")
        }
        XCTAssertFalse(MusicLibrary.snapshotKeepsSongsSeparately(data))
        XCTAssertTrue(MusicLibrary.isValidSnapshotData(data))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let exportedIDs = ((object["songs"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }
        XCTAssertEqual(Set(exportedIDs), Set(songs.map(\.id)))
        let playlistNames = ((object["playlists"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
        XCTAssertTrue(playlistNames.contains("Kept"))

        guard case .tooLarge(let songCount) = await library.portableSnapshotIncludingSongs(byteLimit: 2_000) else {
            return XCTFail("a library over the limit must be reported as too large")
        }
        XCTAssertEqual(songCount, 40)
    }

    func testAccountAccessDeniedGateSuppressesRetriesUntilAccountChangedNotification() {
        LibrarySnapshotSync.resetAccountAccessGateForTesting()
        defer { LibrarySnapshotSync.resetAccountAccessGateForTesting() }

        let sync = LibrarySnapshotSync.shared
        XCTAssertFalse(sync.isAccountAccessDenied)

        let transient = CKError(.networkUnavailable)
        XCTAssertFalse(sync.noteAccountAccessDeniedIfNeeded(transient))
        XCTAssertFalse(sync.isAccountAccessDenied)

        let denied = CKError(.notAuthenticated)
        XCTAssertTrue(sync.noteAccountAccessDeniedIfNeeded(denied))
        XCTAssertTrue(sync.isAccountAccessDenied)

        NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        XCTAssertFalse(sync.isAccountAccessDenied)
    }
}
