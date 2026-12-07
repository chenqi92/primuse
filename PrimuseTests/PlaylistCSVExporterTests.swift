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
