import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// C3 第一部分:一首带着非有限数(时长 NaN / 无穷、ReplayGain NaN、修改日期 NaN)进来的歌。以前(开关全关的发版构建)
/// 旧库那一批写入失败,之后整个会话的歌曲改动都写不进、恢复写入也写不进,整库快照跟着失败,下次启动这些改动连同喜欢都没了;
/// 日期是 NaN 时写得进、读不回,下次启动旧库整个读不出来。现在歌曲这一层把它们换成「不知道」(时长 0、可选值 nil):
/// 扫描、补读(装着与放掉时)、按行写入都写得进,重开读得回,放掉再装回、目录、整库快照都照常;一次真的写失败之后旧库自己补上。
@MainActor
final class NonFiniteSongPersistenceTests: LibraryReleasedTwinTestCase {
    override func tearDown() async throws {
        IncrementalSongStore.applyFailuresForTesting = 0
        MusicLibrary.songStoreRecoveryDelayForTesting = nil
        try await super.tearDown()
    }

    private static func odd(_ id: String, path: String, _ change: (inout Song) -> Void) -> Song {
        var song = Song(id: id, title: "Odd \(id)", albumTitle: "Odd Numbers", artistName: "Ada", duration: 200,
                        fileFormat: .flac, filePath: path, sourceID: sourceA)
        change(&song)
        return song
    }

    /// 四种进来的值,各一首(扫描那条路构造歌曲时就带着)。
    private static func oddSongs(_ prefix: String) -> [Song] {
        [
            Song(id: "\(prefix)-nan", title: "Odd NaN", albumTitle: "Odd Numbers", artistName: "Ada", duration: .nan,
                 fileFormat: .flac, filePath: "/Music/Odd/nan.flac", sourceID: sourceA),
            Song(id: "\(prefix)-inf", title: "Odd Inf", albumTitle: "Odd Numbers", artistName: "Ada", duration: .infinity,
                 fileFormat: .flac, filePath: "/Music/Odd/inf.flac", sourceID: sourceA, replayGainTrackGain: .nan),
            Song(id: "\(prefix)-date", title: "Odd Date", albumTitle: "Odd Numbers", artistName: "Ada", duration: 180,
                 fileFormat: .flac, filePath: "/Music/Odd/date.flac", sourceID: sourceA,
                 lastModified: Date(timeIntervalSinceReferenceDate: .nan), cueSheetPath: "/Music/Odd/a.cue",
                 cueStartTime: 0, cueEndTime: .infinity),
        ]
    }

    private func storedSongs(_ storage: URL) throws -> [Song] {
        try IncrementalSongStore(path: storage.appendingPathComponent("library-songs.sqlite").path).loadSongs()
    }

    private func waitFor(_ condition: () throws -> Bool, seconds: Int = 15) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while try !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
    }

    /// 放掉;刚写完、刚装回来时整库重建、延后的维护、路上的写还没做完会先拒一下,等它们做完再放(最多 15 秒)。
    private func releaseWhenSettled(_ library: MusicLibrary, _ step: String) async throws -> MusicLibrary.SongModelResidencyStatistics {
        library.songModelResidencyEnabled = true
        let deadline = ContinuousClock.now + .seconds(15)
        var outcome = await releaseOnceShadowVerificationIsDone(library, trigger: step)
        while case .skipped = outcome, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            outcome = await releaseOnceShadowVerificationIsDone(library, trigger: step)
        }
        guard case .released = outcome else {
            XCTFail("\(step): not released: \(outcome)")
            throw CancellationError()
        }
        return library.songModelResidencyStatistics
    }

    func testSongsWithNonFiniteNumbersPersistReloadAndSurviveReleaseAndLoad() async throws {
        let (library, storage) = try makeLaunchedTwin("c3-odd", songs: Self.fixture(prefix: "c3-odd"))
        let odd = Self.oddSongs("c3-odd")
        // 扫描的那一批(装着模型)。
        library.addSongs(odd, affectedSourceIDs: [Self.sourceA], pruneMissingSongs: false)
        // 补读的那条路:一首已有的歌改成 NaN 时长(设置方法)再写回。
        var backfilled = try XCTUnwrap(library.song(id: "c3-odd-blue-1"))
        backfilled.duration = .nan
        backfilled.replayGainAlbumPeak = -.infinity
        library.replaceSongs([backfilled])
        // 之后的一首、一首喜欢:以前这些都跟着丢。
        let after = Self.odd("c3-odd-after", path: "/Music/Odd/after.flac") { _ in }
        library.addSongs([after], affectedSourceIDs: [Self.sourceA], pruneMissingSongs: false)
        library.setLiked(songID: "c3-odd-blue-2", isLiked: true, propagatesServerMutation: false)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("persisted") }
        XCTAssertFalse(library.songStoreRequiresReplacement)

        for id in odd.map(\.id) + ["c3-odd-blue-1"] {
            let song = try XCTUnwrap(library.song(id: id), id)
            XCTAssertTrue(song.duration.isFinite, id)
            XCTAssertTrue(song.lastModified?.timeIntervalSinceReferenceDate.isFinite ?? true, id)
        }
        XCTAssertEqual(library.song(id: "c3-odd-nan")?.duration, 0, "unknown duration")
        XCTAssertNil(library.song(id: "c3-odd-inf")?.replayGainTrackGain)
        XCTAssertNil(library.song(id: "c3-odd-date")?.lastModified)
        XCTAssertNil(library.song(id: "c3-odd-date")?.cueEndTime)
        XCTAssertEqual(library.song(id: "c3-odd-blue-1")?.duration, 0)
        XCTAssertNil(library.song(id: "c3-odd-blue-1")?.replayGainAlbumPeak)

        // 旧库写进去了,也读得回(含日期那首)。
        let stored = try storedSongs(storage)
        let storedIDs = Set(stored.map(\.id))
        for id in odd.map(\.id) + [after.id] { XCTAssertTrue(storedIDs.contains(id), "stored \(id)") }
        XCTAssertEqual(stored.first { $0.id == "c3-odd-blue-1" }?.duration, 0)
        // 目录的行与内存模型相同(影子校验逐行比)。
        await assertShadowMatches(library, "after the non-finite songs")
        guard case .snapshot(let loadedExport) = await library.portableSnapshotIncludingSongs(byteLimit: .max) else {
            return XCTFail("loaded: the whole-library snapshot exports")
        }

        // 放掉:按 id 从目录读出来的是同一份;整库快照从目录编,与装着时逐字节相同。
        let before = try await releaseWhenSettled(library, "c3-odd release")
        XCTAssertEqual(library.song(id: "c3-odd-nan")?.duration, 0)
        XCTAssertEqual(library.song(id: after.id)?.title, after.title)
        guard case .snapshot(let releasedExport) = await library.portableSnapshotIncludingSongs(byteLimit: .max) else {
            return XCTFail("released: the whole-library snapshot exports from the catalog")
        }
        XCTAssertEqual(releasedExport, loadedExport)
        // 放掉时的按行写入(补读把又一首改成无穷时长)。
        var released = try XCTUnwrap(library.song(id: "c3-odd-blue-3"))
        released.duration = .infinity
        library.replaceSongs([released])
        assertNoLoadAndNoArrayRead(library, since: before, "released reads and a row write")
        guard case .success = await library.persistNowAndWait(materializePortableSnapshot: false) else {
            return XCTFail("persisted while released")
        }
        try await waitFor { try self.storedSongs(storage).first { $0.id == "c3-odd-blue-3" }?.duration == 0 }
        XCTAssertEqual(try storedSongs(storage).first { $0.id == "c3-odd-blue-3" }?.duration, 0)

        // 装回来、再放掉、再装回来:每次都齐。
        for cycle in 1...2 {
            let hold = await library.holdSongModel(.legacyPage)
            XCTAssertTrue(library.isReady, "cycle \(cycle)")
            XCTAssertEqual(library.song(id: "c3-odd-blue-3")?.duration, 0, "cycle \(cycle)")
            XCTAssertNotNil(library.song(id: after.id), "cycle \(cycle)")
            XCTAssertNotNil(library.song(id: "c3-odd-date"), "cycle \(cycle)")
            hold.end()
            _ = try await releaseWhenSettled(library, "c3-odd cycle \(cycle)")
        }

        // 重开:旧库读得出,改动与喜欢都在。
        await library.waitForCatalogMirror()
        await library.stopCatalogMirror()
        let reopened = MusicLibrary(
            disabledSourceIDs: [Self.sourceB], storageDirectory: storage, artistNameConfiguration: .defaultValue,
            deferredMaintenanceAllowed: { true }, catalogMirroring: .enabled(startDelay: .zero)
        )
        libraries.append(reopened)
        try await waitUntilReady(reopened)
        XCTAssertTrue(reopened.isReady)
        for id in odd.map(\.id) + [after.id, "c3-odd-blue-3"] { XCTAssertNotNil(reopened.song(id: id), "reopened \(id)") }
        XCTAssertEqual(reopened.song(id: "c3-odd-nan")?.duration, 0)
        XCTAssertEqual(reopened.song(id: "c3-odd-blue-3")?.duration, 0)
        XCTAssertTrue(reopened.isLiked(songID: "c3-odd-blue-2"))
    }

    /// 旧库的一次写真的失败了(像磁盘写不进):写入链在缺口上停下,欠着整份重写;过一会儿自己按内存模型重写一次,
    /// 之后的写照常进旧库,放掉也不再被「store replacement pending」拦住。以前要等下一次后台上传、扫描检查点或传输。
    func testAFailedStoreWriteRecoversByItselfAndNoLongerBlocksTheRelease() async throws {
        MusicLibrary.songStoreRecoveryDelayForTesting = .milliseconds(300)
        let (library, storage) = try makeLaunchedTwin("c3-recover", songs: Self.fixture(prefix: "c3-recover"))
        await assertShadowMatches(library, "fixture")
        IncrementalSongStore.applyFailuresForTesting = 1
        let lost = Self.odd("c3-recover-lost", path: "/Music/Odd/lost.flac") { _ in }
        library.addSongs([lost], affectedSourceIDs: [Self.sourceA], pruneMissingSongs: false)
        try await waitFor { library.songStoreRequiresReplacement }
        XCTAssertTrue(library.songStoreRequiresReplacement, "the failed write leaves the store behind at once")
        XCTAssertEqual(IncrementalSongStore.applyFailuresForTesting, 0)
        try await waitFor { !library.songStoreRequiresReplacement }
        XCTAssertFalse(library.songStoreRequiresReplacement, "recovered without a barrier")
        XCTAssertTrue(try storedSongs(storage).contains { $0.id == lost.id }, "the rewrite carries the song the failed write lost")

        let later = Self.odd("c3-recover-later", path: "/Music/Odd/later.flac") { _ in }
        library.addSongs([later], affectedSourceIDs: [Self.sourceA], pruneMissingSongs: false)
        guard case .success = await library.persistIncrementalNowAndWait() else { return XCTFail("a later write") }
        XCTAssertTrue(try storedSongs(storage).contains { $0.id == later.id })
        await assertShadowMatches(library, "after the recovery")
        _ = try await releaseWhenSettled(library, "c3-recover release")
    }
}
