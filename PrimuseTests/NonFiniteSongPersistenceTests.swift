import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 一首带着非有限数(时长 NaN / 无穷、ReplayGain NaN、修改日期 NaN)进来的歌:
/// 歌曲层把它们归化为「未知」(时长 0、可选值 nil),扫描、补读、按行写入都能持久落进
/// `library-catalog.sqlite`,整库导出与重开后全部一致保留。
@MainActor
final class NonFiniteSongPersistenceTests: LibraryReleasedTwinTestCase {
    private static func odd(_ id: String, path: String, _ change: (inout Song) -> Void) -> Song {
        var song = Song(id: id, title: "Odd \(id)", albumTitle: "Odd Numbers", artistName: "Ada", duration: 200,
                        fileFormat: .flac, filePath: path, sourceID: sourceA)
        change(&song)
        return song
    }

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

    private func catalogSongs(_ storage: URL) throws -> [Song] {
        let catalog = try LibraryCatalog(path: storage.appendingPathComponent("library-catalog.sqlite").path)
        var loaded: [Song] = []
        try catalog.forEachSong(.everything) { _, song in
            loaded.append(song)
            return true
        }
        return loaded
    }

    func testSongsWithNonFiniteNumbersPersistReloadAndExportCleanly() async throws {
        let (library, storage) = try makeLaunchedTwin("c3-odd", songs: Self.fixture(prefix: "c3-odd"))
        let odd = Self.oddSongs("c3-odd")
        library.addSongs(odd, affectedSourceIDs: [Self.sourceA], pruneMissingSongs: false)

        var backfilled = try XCTUnwrap(library.song(id: "c3-odd-blue-1"))
        backfilled.duration = .nan
        backfilled.replayGainAlbumPeak = -.infinity
        library.replaceSongs([backfilled])

        let after = Self.odd("c3-odd-after", path: "/Music/Odd/after.flac") { _ in }
        library.addSongs([after], affectedSourceIDs: [Self.sourceA], pruneMissingSongs: false)
        library.setLiked(songID: "c3-odd-blue-2", isLiked: true, propagatesServerMutation: false)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("persisted") }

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

        let stored = try catalogSongs(storage)
        let storedIDs = Set(stored.map(\.id))
        for id in odd.map(\.id) + [after.id] { XCTAssertTrue(storedIDs.contains(id), "stored \(id)") }
        XCTAssertEqual(stored.first { $0.id == "c3-odd-blue-1" }?.duration, 0)

        guard case .snapshot(let firstExport) = await library.portableSnapshotIncludingSongs(byteLimit: .max) else {
            return XCTFail("the whole-library snapshot exports from the catalog")
        }
        XCTAssertFalse(firstExport.isEmpty)

        var updatedBlue3 = try XCTUnwrap(library.song(id: "c3-odd-blue-3"))
        updatedBlue3.duration = .infinity
        library.replaceSongs([updatedBlue3])
        guard case .success = await library.persistNowAndWait(materializePortableSnapshot: false) else {
            return XCTFail("persisted after row update")
        }
        XCTAssertEqual(try catalogSongs(storage).first { $0.id == "c3-odd-blue-3" }?.duration, 0)

        await library.waitForCatalogMirror()
        await library.stopCatalogMirror()
        let reopened = MusicLibrary(
            disabledSourceIDs: [Self.sourceB], storageDirectory: storage, artistNameConfiguration: .defaultValue,
            deferredMaintenanceAllowed: { true }, catalogMirroring: .enabled(startDelay: .zero)
        )
        libraries.append(reopened)
        try await waitUntilReady(reopened)
        XCTAssertTrue(reopened.isUsable)
        for id in odd.map(\.id) + [after.id, "c3-odd-blue-3"] { XCTAssertNotNil(reopened.song(id: id), "reopened \(id)") }
        XCTAssertEqual(reopened.song(id: "c3-odd-nan")?.duration, 0)
        XCTAssertEqual(reopened.song(id: "c3-odd-blue-3")?.duration, 0)
        XCTAssertTrue(reopened.isLiked(songID: "c3-odd-blue-2"))
    }
}
