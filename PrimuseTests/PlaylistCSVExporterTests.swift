import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 歌单导出成 CSV:歌和置灰的占位按先后各占一行,带 UTF-8 BOM,有 ISRC 才写。
@MainActor
final class PlaylistCSVExporterTests: XCTestCase {
    func testRowsKeepPlaceholdersAndTheirIdentifiers() throws {
        let song = Song(
            id: "s1", title: "Hello, World", albumTitle: "Album", artistName: "Artist", duration: 199.6,
            fileFormat: .flac, filePath: "/a.flac", sourceID: "source"
        )
        let pending = DislikedSongSnapshot(
            title: "Gone", artists: ["A", "B"], album: nil, duration: 61, isrc: "USRC17607839", markedAt: Date()
        ).pendingEntry(formerSongID: "s2", origin: DislikedSongSnapshotPolicy.deletedSongOrigin)
        let rows = [
            PlaylistExporter.csvRow(for: song, isrc: nil),
            PlaylistExporter.csvRow(for: pending),
        ]
        let url = try PlaylistExporter.exportCSV(playlist: Playlist(name: "Disliked/Songs"), rows: rows)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(url.pathExtension, "csv")
        XCTAssertEqual(url.deletingPathExtension().lastPathComponent, "Disliked_Songs")
        let data = try Data(contentsOf: url)
        XCTAssertEqual(Array(data.prefix(3)), [0xEF, 0xBB, 0xBF])
        XCTAssertEqual(
            String(decoding: data.dropFirst(3), as: UTF8.self),
            "Title,Artist,Album,Duration,ISRC\r\n\"Hello, World\",Artist,Album,200,\r\nGone,A / B,,61,USRC17607839\r\n"
        )
        XCTAssertEqual(PlaylistExporter.Format.csv.mimeType, "text/csv")
    }
}

final class PlaylistExportNameTests: XCTestCase {
    private func share(_ title: String, _ ext: String = "csv", _ serial: Int = 1) -> URL {
        PlaylistExportStaging(
            title: title, fileExtension: ext, root: URL(fileURLWithPath: "/fixture", isDirectory: true),
            id: UUID(uuidString: "00000000-0000-0000-0000-00000000000\(serial)")!
        ).file
    }

    func testSimultaneousSharesKeepReadableNamesInTheirOwnDirectories() {
        let a = share("Blue/Moon")
        let b = share("Blue:Moon", "csv", 2)
        let c = share("Blue/Moon", "csv", 3)
        XCTAssertEqual(a.lastPathComponent, "Blue_Moon.csv")
        XCTAssertEqual(a.lastPathComponent, b.lastPathComponent)
        XCTAssertEqual(Set([a, b, c]).count, 3)
        XCTAssertEqual(share("  ..N\night\u{0}Sky...  ", "json").lastPathComponent, "N_ight_Sky.json")
        XCTAssertEqual(share(" \t.. \n").lastPathComponent, "playlist.csv")
    }

    func testLeafReservesExtensionWithoutSplittingACharacter() {
        let family = "👨‍👩‍👧‍👦"
        let leaf = share(String(repeating: family, count: 20), "m3u8").lastPathComponent
        XCTAssertEqual(leaf, String(repeating: family, count: 10) + ".m3u8")
        XCTAssertEqual(leaf.utf8.count, 255)
        XCTAssertEqual(share("X" + String(repeating: "\u{301}", count: 200)).lastPathComponent, "playlist.csv")
        XCTAssertEqual(share(String(repeating: "A", count: 90)).deletingPathExtension().lastPathComponent.count, 80)
    }
}
