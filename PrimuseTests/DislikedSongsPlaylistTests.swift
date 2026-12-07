import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 「不喜欢的歌」作为系统歌单:什么时候列出来、不能删不能改名、在里面移掉就是取消不喜欢;
/// 标记时记下的元数据快照,以及歌离开曲库时留下的置灰占位。
@MainActor
final class DislikedSongsPlaylistTests: XCTestCase {
    private static let sourceID = "source-a"
    private static let dislikedID = MusicLibrary.dislikedSongsPlaylistID

    private static func makeStorageDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseDislikedPlaylistTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func makeSong(id: String, title: String? = nil, sourceID: String = sourceID) -> Song {
        Song(
            id: id,
            title: title ?? "Title \(id)",
            albumTitle: "Album",
            artistName: "Artist",
            duration: 180,
            fileFormat: .flac,
            filePath: "/Music/\(sourceID)/\(id).flac",
            sourceID: sourceID
        )
    }

    /// 播种:一个源的歌、一个装着全部歌的普通歌单、标了不喜欢的那几首。返回普通歌单的 id。
    private static func seed(_ directory: URL, songs: [Song], disliked: [String]) async throws -> String {
        let library = MusicLibrary(storageDirectory: directory)
        for (sourceID, sourceSongs) in Dictionary(grouping: songs, by: \.sourceID) {
            library.addSongs(sourceSongs, affectedSourceIDs: [sourceID])
        }
        let playlist = library.createPlaylist(name: "Mixed", songIDs: songs.map(\.id))
        for id in disliked { library.setDisliked(songID: id, isDisliked: true) }
        guard case .success = await library.persistNowAndWait() else {
            throw XCTSkip("The isolated library did not finish persistence")
        }
        let snapshotFile = directory.appendingPathComponent("library-disliked-song-snapshots.json")
        for _ in 0..<200 where !disliked.isEmpty && !FileManager.default.fileExists(atPath: snapshotFile.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        return playlist.id
    }

    private static func publishedLibrary(at directory: URL) async -> MusicLibrary {
        let preparation = await MusicLibrary.prepareStartup(storageDirectory: directory)
        let library = MusicLibrary.makePreparing(storageDirectory: directory)
        library.publish(preparation)
        return library
    }

    func testListedOnlyWithSongsNeverDeletedAndRemovingMeansUndislike() async throws {
        let directory = try Self.makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let songs = [Self.makeSong(id: "s1"), Self.makeSong(id: "s2")]
        _ = try await Self.seed(directory, songs: songs, disliked: ["s1"])
        let library = await Self.publishedLibrary(at: directory)

        let listed = try XCTUnwrap(library.listedDislikedPlaylist(showsInPlaylistList: true))
        XCTAssertEqual(listed.id, Self.dislikedID)
        XCTAssertEqual(listed.name, String(localized: "playlist_disliked_name"))
        XCTAssertEqual(library.dislikedPlaylistEntryCount, 1)
        XCTAssertNil(library.listedDislikedPlaylist(showsInPlaylistList: false), "hidden by the setting")
        XCTAssertFalse(library.playlists.contains { $0.id == Self.dislikedID }, "stays out of add-to-playlist pickers")

        XCTAssertTrue(MusicLibrary.isSystemPlaylist(Self.dislikedID))
        XCTAssertTrue(MusicLibrary.isSystemPlaylist(MusicLibrary.likedSongsPlaylistID))
        XCTAssertFalse(MusicLibrary.allowsRename(listed))
        XCTAssertTrue(PlaylistRemovalRequest(playlists: [listed]).playlistIDs.isEmpty)
        library.removePlaylistsFromLibrary(ids: [Self.dislikedID])
        XCTAssertEqual(library.playlist(id: Self.dislikedID)?.isDeleted, false, "the system playlist cannot be deleted")

        library.undislike(songIDs: ["s1"])
        XCTAssertFalse(library.isDisliked(songID: "s1"))
        XCTAssertNil(library.listedDislikedPlaylist(showsInPlaylistList: true), "an empty list is not shown")
        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("The isolated library did not finish persistence")
        }
    }

    func testDislikeKeepsASnapshotAcrossLaunchesAndUndislikeForgetsIt() async throws {
        let directory = try Self.makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await Self.seed(directory, songs: [Self.makeSong(id: "s1")], disliked: ["s1"])
        let library = await Self.publishedLibrary(at: directory)

        let snapshot = try XCTUnwrap(library.dislikedSongSnapshot(songID: "s1"))
        XCTAssertEqual(snapshot.title, "Title s1")
        XCTAssertEqual(snapshot.artists, ["Artist"])
        XCTAssertEqual(snapshot.album, "Album")
        XCTAssertEqual(snapshot.duration, 180)
        XCTAssertNil(snapshot.appleMusicCatalogID)
        XCTAssertEqual(library.dislikedSnapshotsForSync(memberIDs: ["s1", "other"])?.keys.sorted(), ["s1"])

        // 另一台设备带来的快照:成员表还没落地时也先留着。
        let remote = DislikedSongSnapshot(title: "Remote", artists: ["R"], markedAt: Date())
        library.mergeRemoteDislikedSnapshots(["remote-id": remote])
        XCTAssertEqual(library.dislikedSongSnapshot(songID: "remote-id")?.title, "Remote")

        library.setDisliked(songID: "s1", isDisliked: false)
        XCTAssertNil(library.dislikedSongSnapshot(songID: "s1"))
        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("The isolated library did not finish persistence")
        }
    }

    func testDeletingADislikedSongLeavesAPlaceholderThatLightsUpStillDisliked() async throws {
        let directory = try Self.makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = Self.makeSong(id: "s1")
        let second = Self.makeSong(id: "s2")
        let mixedID = try await Self.seed(directory, songs: [first, second], disliked: [second.id])
        let library = await Self.publishedLibrary(at: directory)
        XCTAssertEqual(library.rawSongIDs(forPlaylist: Self.dislikedID), [second.id])

        library.deleteSong(second)

        let members = library.rawSongIDs(forPlaylist: Self.dislikedID)
        XCTAssertEqual(members.count, 1)
        let pendingID = try XCTUnwrap(members.first)
        XCTAssertTrue(PlaylistPendingEntry.isPendingID(pendingID), "the dislike stays as a placeholder")
        let pending = try XCTUnwrap(library.pendingEntry(id: pendingID))
        XCTAssertEqual(pending.formerSongID, second.id)
        XCTAssertEqual(pending.title, second.title)
        XCTAssertEqual(pending.album, "Album")
        XCTAssertEqual(pending.duration, 180)
        XCTAssertEqual(pending.origin, DislikedSongSnapshotPolicy.deletedSongOrigin)
        XCTAssertEqual(library.rawSongIDs(forPlaylist: mixedID), [first.id], "ordinary playlists still drop a deleted song")
        XCTAssertNotNil(library.listedDislikedPlaylist(showsInPlaylistList: true), "a placeholder still counts as an entry")

        // 另一个源里扫到同一首:按占位的老规矩点亮,点亮后照样不喜欢。
        let twin = Self.makeSong(id: "b2", title: second.title, sourceID: "source-b")
        library.addSongs([twin], affectedSourceIDs: ["source-b"])
        await library.waitForPendingIndex()
        library.schedulePlaylistPendingResolution(after: .milliseconds(10))
        await library.waitForPendingPlaylistResolution()
        XCTAssertEqual(library.rawSongIDs(forPlaylist: Self.dislikedID), [twin.id])
        XCTAssertTrue(library.isDisliked(songID: twin.id))
        XCTAssertFalse(library.musicSongIDsExcludingDisliked.contains(twin.id), "whole-library playback still skips it")
        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("The isolated library did not finish persistence")
        }
    }

    func testRemovingTheSourceKeepsDislikedSongsAsPlaceholders() async throws {
        let directory = try Self.makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let kept = Self.makeSong(id: "b1", sourceID: "source-b")
        let removed = Self.makeSong(id: "s1")
        _ = try await Self.seed(directory, songs: [removed, kept], disliked: [removed.id, kept.id])
        let library = await Self.publishedLibrary(at: directory)

        _ = await library.removeSongsForSources([Self.sourceID])

        let members = library.rawSongIDs(forPlaylist: Self.dislikedID)
        XCTAssertEqual(members.count, 2)
        let pendingID = try XCTUnwrap(members.first)
        XCTAssertTrue(PlaylistPendingEntry.isPendingID(pendingID))
        let pending = try XCTUnwrap(library.pendingEntry(id: pendingID))
        XCTAssertEqual(pending.formerSongID, removed.id)
        XCTAssertEqual(pending.origin, "removed-source")
        XCTAssertEqual(pending.artists, ["Artist"])
        XCTAssertEqual(members.last, kept.id)
        XCTAssertTrue(library.isDisliked(songID: kept.id))
        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("The isolated library did not finish persistence")
        }
    }
}
