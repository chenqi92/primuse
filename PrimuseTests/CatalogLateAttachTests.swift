import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 发布那一刻目录还读不了(上次的整库分组重建被打断,这次打开接着做)时,曲库先发布、目录后接上。
/// 这之后改的艺人名设置、专辑艺人文件夹不能丢:目录可读、接上之后照最新的一份做。
@MainActor
final class CatalogLateAttachTests: XCTestCase {
    func testArtistNameSettingChangedAfterOpeningOnAnInterruptedRebuildIsApplied() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try await openedOnAnInterruptedGroupingRebuild(directory)

        library.updateArtistNameConfiguration(Self.split)

        try await waitUntil { library.catalogAttached && library.albums.count == 3 }
        XCTAssertTrue(library.catalogAttached)
        XCTAssertEqual(library.artistNameConfiguration, Self.split.normalized())
        XCTAssertEqual(library.albums.count, 3)
        XCTAssertEqual(Set(library.songs.compactMap(\.albumID)).count, 3)
        await library.stopCatalogMirror()
    }

    func testAlbumArtistFoldersChangedAfterOpeningOnAnInterruptedRebuildAreApplied() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try await openedOnAnInterruptedGroupingRebuild(directory)
        let folders = AlbumArtistFolderIndex(parentsBySource: ["baidu": ["/folder/0/track.mp3": "parent-folder"]])

        library.updateAlbumArtistFolders(folders)

        try await waitUntil { library.catalogAttached && library.albumArtistFolders == folders }
        XCTAssertTrue(library.catalogAttached)
        XCTAssertEqual(library.albumArtistFolders, folders)
        await library.stopCatalogMirror()
    }

    /// 目录接着但此刻读不了:设置先留着,不只换设置、不动歌;目录一可读就补做。
    func testSettingReceivedWhileTheCatalogIsUnreadableIsAppliedOnceItIsReadable() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try await mergedLibrary(directory)
        let mirror = try XCTUnwrap(library.catalogHost?.mirror)

        mirror.setReadable(false)
        library.updateArtistNameConfiguration(Self.split)
        XCTAssertEqual(library.artistNameConfiguration, Self.merged.normalized(), "Waits for a readable catalog")
        mirror.setReadable(true)

        try await waitUntil { library.albums.count == 3 }
        XCTAssertEqual(library.artistNameConfiguration, Self.split.normalized())
        XCTAssertEqual(library.albums.count, 3)
        await library.stopCatalogMirror()
    }

    func testSettingChangedBackWhileTheCatalogIsUnreadableKeepsTheLatestValue() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try await mergedLibrary(directory)
        let mirror = try XCTUnwrap(library.catalogHost?.mirror)

        mirror.setReadable(false)
        library.updateArtistNameConfiguration(Self.split)
        library.updateArtistNameConfiguration(Self.merged)
        mirror.setReadable(true)

        // 可读的通知经主线程转一圈才到曲库:等它到了,确认没有把中间那一份补做回来。
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(library.hasAuthoritativeCatalog)
        XCTAssertEqual(library.artistNameConfiguration, Self.merged.normalized())
        XCTAssertEqual(library.albums.count, 1)
        await library.stopCatalogMirror()
    }

    private static let merged = ArtistNameConfiguration.defaultValue

    private static var split: ArtistNameConfiguration {
        var value = merged
        value.mergesCollaborativeAlbums = false
        return value
    }

    /// 按合并合作专辑建好的一张专辑(三首合作曲)。
    private func mergedLibrary(_ directory: URL) async throws -> MusicLibrary {
        let library = MusicLibrary(storageDirectory: directory, artistNameConfiguration: Self.merged)
        library.addSongs(Self.collaborationSongs(), affectedSourceIDs: ["baidu", "smb"])
        try await waitUntil { library.albums.count == 1 }
        XCTAssertEqual(library.albums.count, 1)
        return library
    }

    /// 落盘后在目录里留下一次做到一半的整库分组重建(进程在重建中途被杀),再重新打开:打开时目录先读不了。
    private func openedOnAnInterruptedGroupingRebuild(_ directory: URL) async throws -> MusicLibrary {
        let seed = try await mergedLibrary(directory)
        _ = await seed.persistNowAndWait()
        await seed.stopCatalogMirror()
        do {
            let catalog = try LibraryCatalog(path: directory.appendingPathComponent("library-catalog.sqlite").path)
            defer { catalog.close() }
            XCTAssertThrowsError(try catalog.setGroupingConfiguration(
                LibraryGroupingConfiguration(unknownArtist: "Interrupted"), isCancelled: { true }
            ))
            XCTAssertTrue(try catalog.groupingRebuildInProgress)
        }
        let library = MusicLibrary(storageDirectory: directory, artistNameConfiguration: Self.merged)
        XCTAssertTrue(library.isReady)
        return library
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseLateAttach-\(UUID().uuidString)", isDirectory: true)
    }

    private static func collaborationSongs() -> [Song] {
        ["A-Tes", "陈拟农", "黄示弘例"].enumerated().map { index, guest in
            let artist = "林小测 & \(guest)"
            var row = Song(
                id: "\(index)", title: "\(index)", albumTitle: "纸船夜航",
                artistName: artist,
                albumArtistName: AlbumGroupingPolicy.resolvedAlbumArtistName(
                    albumArtistName: nil, trackArtistName: artist
                ),
                duration: 180, fileFormat: .mp3, filePath: "/folder/\(index)/track.mp3",
                sourceID: index == 0 ? "baidu" : "smb", genre: nil
            )
            row.trackNumber = index + 1
            return row
        }
    }
}
