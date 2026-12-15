import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

final class PlaylistSongOrderDraftTests: XCTestCase {
    func testUnchangedDraftDoesNotReplaceTheStoredOrder() {
        var draft = PlaylistSongOrderDraft(["c", "a", "b"])
        let available: Set<String> = ["a", "b", "c"]
        XCTAssertNil(draft.changedOrder(availableIDs: available))

        draft.move(fromOffsets: IndexSet(integer: 0), toOffset: 3, availableIDs: available)
        draft.move(fromOffsets: IndexSet(integer: 2), toOffset: 0, availableIDs: available)
        XCTAssertNil(draft.changedOrder(availableIDs: available))
    }

    func testFilteredReorderKeepsUnlistedMembersAndPendingEntries() throws {
        var draft = PlaylistSongOrderDraft(["a", "c"])
        let available: Set<String> = ["a", "b", "c", "pending"]
        draft.move(fromOffsets: IndexSet(integer: 1), toOffset: 0, availableIDs: available)

        let order = try XCTUnwrap(draft.changedOrder(availableIDs: available))
        XCTAssertEqual(
            PlaylistMemberOrderPolicy.reordered(["a", "hidden", "b", "pending", "c"], listedOrder: order),
            ["c", "hidden", "b", "pending", "a"]
        )
    }

    func testVisiblePendingEntriesCanMoveWithoutLosingHiddenMembers() throws {
        var draft = PlaylistSongOrderDraft(["a", "pending", "b"])
        let available: Set<String> = ["a", "pending", "b"]
        draft.move(fromOffsets: IndexSet(integer: 1), toOffset: 0, availableIDs: available)

        let order = try XCTUnwrap(draft.changedOrder(availableIDs: available))
        XCTAssertEqual(
            PlaylistMemberOrderPolicy.reordered(["a", "hidden", "pending", "b"], listedOrder: order),
            ["pending", "hidden", "a", "b"]
        )
    }

    func testConcurrentRemovalDoesNotResurrectADeletedMember() {
        var draft = PlaylistSongOrderDraft(["a", "b", "c"])
        draft.move(fromOffsets: IndexSet(integer: 2), toOffset: 0, availableIDs: ["a", "b", "c"])
        XCTAssertEqual(draft.changedOrder(availableIDs: ["a", "c"]), ["c", "a"])
        XCTAssertNil(PlaylistSongOrderDraft(["a", "b", "c"]).changedOrder(availableIDs: ["a", "c"]))
    }

    func testDragUsesTheRowsStillVisibleAfterConcurrentRemoval() {
        var draft = PlaylistSongOrderDraft(["a", "b", "c"])
        draft.move(fromOffsets: IndexSet(integer: 1), toOffset: 0, availableIDs: ["a", "c"])
        XCTAssertEqual(draft.changedOrder(availableIDs: ["a", "c"]), ["c", "a"])
    }

    func testConcurrentAdditionKeepsItsOwnPosition() throws {
        var draft = PlaylistSongOrderDraft(["a", "b", "c"])
        draft.move(fromOffsets: IndexSet(integer: 2), toOffset: 0, availableIDs: ["a", "b", "c", "new"])
        let order = try XCTUnwrap(draft.changedOrder(availableIDs: ["a", "b", "c", "new"]))
        XCTAssertEqual(
            PlaylistMemberOrderPolicy.reordered(["a", "new", "b", "c"], listedOrder: order),
            ["c", "new", "a", "b"]
        )
    }

    func testInvalidDragOffsetsLeaveTheOrderUnchanged() {
        var draft = PlaylistSongOrderDraft(["a", "b"])
        draft.move(fromOffsets: IndexSet(integer: 2), toOffset: 0, availableIDs: ["a", "b"])
        draft.move(fromOffsets: IndexSet(integer: 1), toOffset: 3, availableIDs: ["a", "b"])
        XCTAssertNil(draft.changedOrder(availableIDs: ["a", "b"]))
    }
}

@MainActor
final class FolderPlaylistSongOrderTests: XCTestCase {
    private let source = MusicSource(id: "files", name: "Files", type: .local, extraConfig: "[\"/\"]")

    private func track(_ id: String) -> Song {
        Song(id: id, title: id, fileFormat: .mp3, filePath: "/Live/\(id).mp3", sourceID: source.id)
    }

    private func makePlaylist(_ library: MusicLibrary) async -> Playlist {
        library.addSongs(["a", "b", "c"].map { track($0) }, affectedSourceIDs: [source.id])
        await library.waitForPendingIndex()
        let node = LibraryFolderNodeID(sourceID: source.id, kind: .folder, normalizedRelativePath: "/Live")
        return library.createFolderPlaylist(name: "Live", nodeID: node, cloudAccountID: nil, songIDs: ["a", "b", "c"])
    }

    func testManualOrderSurvivesReloadAndRescanWithoutAllowingMembershipEdits() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        let playlist = await makePlaylist(library)
        let id = playlist.id
        let bindings = library.folderPlaylistBindings(for: source)
        library.reorderPlaylistSongs(playlistID: id, listedOrder: ["a", "b", "c"])
        XCTAssertEqual(library.playlist(id: id), playlist, "An unchanged order must keep following the folder")
        var draft = PlaylistSongOrderDraft(library.entries(forPlaylist: id).map(\.id))
        let available: Set<String> = ["a", "b", "c"]
        draft.move(fromOffsets: IndexSet(integer: 2), toOffset: 0, availableIDs: available)
        library.reorderPlaylistSongs(playlistID: id, listedOrder: try XCTUnwrap(draft.changedOrder(availableIDs: available)))
        XCTAssertEqual(library.playlistSongs(id).map(\.id), ["c", "a", "b"])
        XCTAssertEqual(library.folderPlaylistBindings(for: source), bindings)
        XCTAssertTrue(try XCTUnwrap(library.playlist(id: id)).usesManualFolderOrder)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Failed to save the order") }
        await library.stopCatalogMirror()

        let restored = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        await restored.waitForPendingIndex()
        XCTAssertEqual(restored.rawSongIDs(forPlaylist: id), ["c", "a", "b"])
        XCTAssertFalse(restored.applyFolderPlaylistMemberships([id: ["a", "b", "c"]], expectedBindings: bindings))
        let previous = [id: restored.rawSongIDs(forPlaylist: id)]
        restored.addSongs(["a", "c", "d", "e"].map { track($0) }, affectedSourceIDs: [source.id])
        await restored.waitForPendingIndex()
        restored.remove(songID: "a", fromPlaylist: id)
        restored.add(songIDs: ["d"], toPlaylist: id)
        restored.replacePlaylistSongs(playlistID: id, songIDs: ["e"])
        XCTAssertFalse(restored.pinSongs(["a"], inPlaylist: id))
        XCTAssertEqual(restored.rawSongIDs(forPlaylist: id).filter { $0 != "b" }, ["c", "a"])
        let scan = [id: ["d", "a", "e", "c"]]
        XCTAssertTrue(restored.applyFolderPlaylistMemberships(scan, expectedBindings: bindings, previousMemberships: previous))
        XCTAssertEqual(restored.playlistSongs(id).map(\.id), ["c", "a", "d", "e"])
        XCTAssertFalse(restored.applyFolderPlaylistMemberships(scan, expectedBindings: bindings))
        XCTAssertTrue(restored.applyFolderPlaylistMemberships([id: []], expectedBindings: bindings))
        XCTAssertEqual(restored.rawSongIDs(forPlaylist: id), [])
        XCTAssertEqual(restored.playlist(id: id)?.folderBinding, playlist.folderBinding)
        await restored.stopCatalogMirror()
    }

    func testRestoreUsesTheFolderIndexAndRejectsAnOutdatedOrder() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, catalogMirroring: .enabled(startDelay: .zero))
        let playlist = await makePlaylist(library)
        let id = playlist.id
        await library.waitForCatalogMirror()
        let bindings = library.folderPlaylistBindings(for: source)
        let folder = try XCTUnwrap(FolderPlaylistMembershipPolicy.memberships(
            bindings: bindings, source: source, songs: ["a", "b", "c"].map { track($0) }, syncIndex: nil
        )[id])
        XCTAssertEqual(Set(folder), ["a", "b", "c"])
        library.reorderPlaylistSongs(playlistID: id, listedOrder: ["b", "a", "c"])
        let stale = try XCTUnwrap(library.playlist(id: id))
        library.reorderPlaylistSongs(playlistID: id, listedOrder: ["c", "b", "a"])
        let rejected = await library.restoreFolderPlaylistOrder(stale, source: source, syncIndex: nil)
        XCTAssertFalse(rejected)
        XCTAssertEqual(library.rawSongIDs(forPlaylist: id), ["c", "b", "a"])
        let current = try XCTUnwrap(library.playlist(id: id))
        let didRestore = await library.restoreFolderPlaylistOrder(current, source: source, syncIndex: nil)
        XCTAssertTrue(didRestore)
        XCTAssertEqual(library.rawSongIDs(forPlaylist: id), folder)
        XCTAssertFalse(try XCTUnwrap(library.playlist(id: id)).usesManualFolderOrder)
        let next = Array(folder.reversed())
        library.applyFolderPlaylistMemberships([id: next], expectedBindings: bindings)
        XCTAssertEqual(library.rawSongIDs(forPlaylist: id), next)
        await library.stopCatalogMirror()
    }
}
