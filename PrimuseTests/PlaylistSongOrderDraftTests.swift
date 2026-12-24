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
final class PlaylistRowsCacheTests: XCTestCase {
    /// 歌单页一次重画里只读一遍整张歌单;内容变了就重读;曲库此刻答不全的那次不记。
    func testRowsAreReadOncePerContentAndAnIncompleteReadIsNotKept() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, catalogMirroring: .enabled(startDelay: .zero))
        library.addSongs(["a", "b", "c"].map {
            Song(id: $0, title: $0, fileFormat: .mp3, filePath: "/Live/\($0).mp3", sourceID: "files")
        }, affectedSourceIDs: ["files"])
        await library.waitForCatalogMirror()
        let playlist = library.createPlaylist(name: "Quay", songIDs: ["c", "a"])
        let cache = PlaylistRowsCache()
        var reads = 0
        func key() -> PlaylistRowsCache.Key { .init(library: library, playlistID: playlist.id) }
        func read() -> PlaylistRowsCache.Read {
            reads += 1
            return PlaylistRowsCache.read(library, playlistID: playlist.id)
        }
        func rows() -> [String] { cache.entries(for: key()) { read() }.map(\.id) }
        func songs() -> [Song] { cache.songs(for: key()) { read() } }

        let stored = library.entries(forPlaylist: playlist.id)
        XCTAssertEqual(stored.count, 2)
        let partial = cache.entries(for: key()) { (entries: Array(stored.prefix(1)), isComplete: false) }
        XCTAssertEqual(partial.count, 1)
        XCTAssertEqual(rows(), stored.map(\.id), "a read that could not answer everything is asked again")
        XCTAssertEqual(songs().map(\.id), library.playlistSongs(playlist.id).map(\.id))
        _ = rows()
        XCTAssertEqual(reads, 1, "one read serves every use of the same content")

        library.add(songID: "b", toPlaylist: playlist.id)
        XCTAssertEqual(Set(songs().map(\.id)), ["a", "b", "c"])
        XCTAssertEqual(rows(), library.entries(forPlaylist: playlist.id).map(\.id))
        XCTAssertTrue(library.pinSongs(["b"], inPlaylist: playlist.id))
        XCTAssertEqual(rows().first, "b", "pinning moves the song up at once")
        var renamed = try XCTUnwrap(library.song(id: "a"))
        renamed.title = "Mooring"
        library.replaceSong(renamed)
        XCTAssertTrue(songs().contains { $0.title == "Mooring" }, "an edited song is read again")
        library.updateDisabledSourceIDs(["files"])
        XCTAssertTrue(songs().isEmpty, "songs of a source that was switched off leave at once")
        await library.stopCatalogMirror()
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

@MainActor
final class PlaylistSongAdditionTests: XCTestCase {
    private func track(_ id: String, artist: String = "North", source: String = "files") -> Song {
        Song(id: id, title: "Track \(id)", artistName: artist, fileFormat: .mp3, filePath: "/\(id).mp3", sourceID: source)
    }

    func testPickerOnlyOffersOrdinaryWritablePlaylists() {
        XCTAssertTrue(PlaylistSongAdditionDraft.allows(Playlist(name: "Empty")))
        XCTAssertFalse(PlaylistSongAdditionDraft.allows(nil))
        XCTAssertFalse(PlaylistSongAdditionDraft.allows(Playlist(name: "Deleted", isDeleted: true)))
        XCTAssertFalse(PlaylistSongAdditionDraft.allows(Playlist(name: "Purged", isPurged: true)))
        let node = LibraryFolderNodeID(sourceID: "files", kind: .folder, normalizedRelativePath: "/Live")
        XCTAssertFalse(PlaylistSongAdditionDraft.allows(Playlist(name: "Live", folderBinding: .init(nodeID: node))))
        var selection = Playlist(name: "Artist")
        selection.artistSelectionKey = "artist"
        XCTAssertFalse(PlaylistSongAdditionDraft.allows(selection))
        for id in [MusicLibrary.likedSongsPlaylistID, MusicLibrary.dislikedSongsPlaylistID,
                   MusicLibrary.shuffleLinkNextPlaylistID, MusicLibrary.shuffleLinkPreviousPlaylistID,
                   AppleMusicLibraryIdentity.systemPlaylistID, AppleMusicLibraryIdentity.userPlaylistIDPrefix + "mix",
                   ServerPlaylistIdentity.playlistID(sourceID: "server", serverPlaylistID: "mix")] {
            XCTAssertFalse(PlaylistSongAdditionDraft.allows(Playlist(id: id, name: "Protected")), id)
        }
    }

    func testSelectionPersistsAcrossPagesAndArtistSearchWithoutLoadingTheWholeCatalog() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        let songs = (0..<512).map { track(String($0)) }
        let guest = track("guest", artist: "South", source: "other")
        library.addSongs(songs + [guest, track("hidden", artist: "South", source: "muted")])
        await library.waitForPendingIndex()
        library.updateDisabledSourceIDs(["muted"])
        await library.waitForCatalogMirror()
        let reader = try XCTUnwrap(library.readableCatalogReader)
        func browser(_ text: String) async -> LibraryListModel<ArtistSelectionQuery> {
            let list = LibraryListModel(query: ArtistSelectionQuery(artistID: nil, search: text, libraryScope: .visibleMusic),
                                        reader: reader, revisions: nil, pageSize: 64, prefetchDistance: 64)
            await list.reload()
            return list
        }
        let target = library.createPlaylist(name: "Mix")
        var draft = PlaylistSongAdditionDraft()
        let all = await browser("")
        XCTAssertEqual(all.count, 513)
        let page = await all.waitForItem(at: 384)
        let first = try XCTUnwrap(page)
        draft.toggle(first)
        XCTAssertLessThan(all.materializedCount, all.count)
        all.deactivate()
        let filtered = await browser("South")
        XCTAssertEqual(filtered.count, 1)
        let hit = await filtered.waitForItem(at: 0)
        let second = try XCTUnwrap(hit)
        XCTAssertEqual(second.id, guest.id)
        draft.toggle(second)
        filtered.deactivate()
        XCTAssertTrue(draft.isSelected(first.id))
        XCTAssertEqual(library.rawSongIDs(forPlaylist: target.id), [])
        try await draft.append(to: target.id, in: library)
        XCTAssertEqual(library.rawSongIDs(forPlaylist: target.id), [first.id, second.id])
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Persistence failed") }
        await library.stopCatalogMirror()
    }

    func testAppendPreservesPendingRowsAndRechecksSourcesAndConcurrentEdits() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        let a = track("a"), b = track("b"), c = track("c"), d = track("d"), hidden = track("e", source: "other")
        library.addSongs([a, b, c, d, hidden])
        await library.waitForPendingIndex()
        let pending = PlaylistPendingEntry(title: "Missing", artists: [])
        let mix = library.createPlaylist(name: "Mix", members: [.song(a.id), .pending(pending)])
        var draft = PlaylistSongAdditionDraft()
        draft.updateExisting(Set(library.rawSongIDs(forPlaylist: mix.id)))
        for item in [a, c, b, c, hidden, d, c] { draft.toggle(item) }
        XCTAssertEqual(draft.ids, [b.id, hidden.id, d.id, c.id])
        library.add(songID: d.id, toPlaylist: mix.id)
        library.updateDisabledSourceIDs(["other"])
        await library.waitForCatalogMirror()
        try await draft.append(to: mix.id, in: library)
        let after = library.playlist(id: mix.id)
        XCTAssertEqual(library.rawSongIDs(forPlaylist: mix.id), [a.id, pending.id, d.id, b.id, c.id])
        try await draft.append(to: mix.id, in: library)
        XCTAssertEqual(library.playlist(id: mix.id), after)
        XCTAssertEqual(library.pendingEntry(id: pending.id), pending)
        draft.updateExisting(Set(library.rawSongIDs(forPlaylist: mix.id)))
        XCTAssertEqual(draft.ids, [hidden.id])
        library.deletePlaylist(id: mix.id)
        draft.toggle(track("next"))
        do {
            try await draft.append(to: mix.id, in: library)
            XCTFail("Deleted playlist accepted a write")
        } catch LibraryCatalogReaderError.unavailable {}
        XCTAssertTrue(library.playlist(id: mix.id)?.isDeleted == true)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Persistence failed") }
        await library.stopCatalogMirror()
    }
}
