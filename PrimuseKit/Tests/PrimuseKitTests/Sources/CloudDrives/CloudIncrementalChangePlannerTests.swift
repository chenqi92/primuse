import Foundation
import Testing
@testable import PrimuseKit

@Suite("Cloud incremental change planners")
struct CloudIncrementalChangePlannerTests {
    private func indexedFolder(_ id: String, name: String, parent: String) -> SourceSyncIndexedItem {
        SourceSyncIndexedItem(
            stableKey: id,
            path: id,
            displayName: name,
            parentPath: parent,
            isDirectory: true,
            songIDs: [],
            size: 0,
            modifiedDate: nil,
            revision: nil
        )
    }

    private func indexedFile(_ id: String, path: String, parent: String) -> SourceSyncIndexedItem {
        SourceSyncIndexedItem(
            stableKey: id,
            path: path,
            displayName: (path as NSString).lastPathComponent,
            parentPath: parent,
            isDirectory: false,
            songIDs: ["song-\(id)"],
            size: 128,
            modifiedDate: nil,
            revision: "rev1"
        )
    }

    @Test func googleDriveNewAlbumFolderAndRenameStayIncrementalAndReuseIndexAncestry() async throws {
        var index = SourceSyncIndex()
        index["artist-1"] = indexedFolder("artist-1", name: "Artist", parent: "music-root")
        index["album-old"] = indexedFolder("album-old", name: "Old Album", parent: "artist-1")
        index["track-1"] = indexedFile("track-1", path: "track-1", parent: "album-old")

        let events: [GoogleDriveIncrementalChangePlanner.Event] = [
            .init(fileID: "album-new", name: "New Album", isFolder: true, isRemoved: false, parentID: "artist-1"),
            .init(fileID: "album-old", name: "Renamed Album", isFolder: true, isRemoved: false, parentID: "artist-1"),
            .init(fileID: "track-2", name: "02.flac", isFolder: false, isRemoved: false, parentID: "album-new"),
        ]

        let lookupCounter = LookupCounter()
        let plan = try await GoogleDriveIncrementalChangePlanner.plan(
            events: events,
            roots: ["music-root"],
            accessMode: .personalClient,
            index: index
        ) { parent, _, _ in
            await lookupCounter.increment(parent)
            if parent == "album-new" {
                return (true, ["album-new": true, "artist-1": true])
            }
            return (false, [parent: false])
        }

        #expect(!plan.requiresDeepScan)
        #expect(plan.changedSubtreeRoots == ["album-new"])
        #expect(plan.changedParentPaths.contains("artist-1"))
        #expect(plan.deletedStableKeys.isEmpty)
        // artist-1 is already in index (unmutated) and album-new was cached when created
        let calls = await lookupCounter.parents
        #expect(!calls.contains("artist-1"))
    }

    @Test func googleDriveFolderDeletionAndMoveOutPruneWithoutDeepScan() async throws {
        var index = SourceSyncIndex()
        index["album-del"] = indexedFolder("album-del", name: "Delete Me", parent: "music-root")
        index["album-out"] = indexedFolder("album-out", name: "Move Out", parent: "music-root")

        let events: [GoogleDriveIncrementalChangePlanner.Event] = [
            .init(fileID: "album-del", isFolder: true, isRemoved: true, parentID: "music-root"),
            .init(fileID: "album-out", isFolder: true, isRemoved: false, parentID: "outside-folder"),
        ]

        let plan = try await GoogleDriveIncrementalChangePlanner.plan(
            events: events,
            roots: ["music-root"],
            accessMode: .personalClient,
            index: index
        ) { parent, _, _ in
            (false, [parent: false])
        }

        #expect(!plan.requiresDeepScan)
        #expect(plan.deletedStableKeys == ["album-del", "album-out"])
        #expect(plan.changedParentPaths == ["music-root"])
        #expect(plan.changedSubtreeRoots.isEmpty)
    }

    @Test func googleDrivePickedFilesPreservesFlatReconcileWithoutAncestryWalk() async throws {
        let plan = try await GoogleDriveIncrementalChangePlanner.plan(
            events: [
                .init(fileID: "f1", isFolder: false, isRemoved: false, parentID: "unknown"),
            ],
            roots: ["/"],
            accessMode: .pickedFiles,
            index: SourceSyncIndex()
        ) { _, _, _ in
            Issue.record("Picked-files mode must not walk folder ancestry")
            return (false, [:])
        }

        #expect(plan.requiresDeepScan)
        #expect(plan.changedSubtreeRoots.isEmpty)
    }

    @Test func oneDriveAncestorFolderNoiseAndNewAlbumFolderDoNotTriggerDeepScan() {
        var index = SourceSyncIndex()
        index["artist-1"] = indexedFolder("artist-1", name: "Artist", parent: "music-root")
        index["album-1"] = indexedFolder("album-1", name: "Album 1", parent: "artist-1")
        index["song-1"] = indexedFile("song-1", path: "song-1", parent: "album-1")

        // Graph /delta emits root + ancestor folders with updated mtime/childCount on every child edit
        let items: [OneDriveIncrementalChangePlanner.Item] = [
            .init(id: "music-root", name: "Music", isFolder: true, isDeleted: false, parentID: "drive-root"),
            .init(id: "artist-1", name: "Artist", isFolder: true, isDeleted: false, parentID: "music-root"),
            .init(id: "album-1", name: "Album 1", isFolder: true, isDeleted: false, parentID: "artist-1"),
            .init(id: "song-1", name: "01.flac", isFolder: false, isDeleted: false, parentID: "album-1"),
            .init(id: "album-new", name: "New Album", isFolder: true, isDeleted: false, parentID: "artist-1"),
        ]

        let plan = OneDriveIncrementalChangePlanner.plan(
            items: items,
            roots: ["music-root"],
            index: index
        )

        #expect(!plan.requiresDeepScan)
        #expect(plan.changedParentPaths == ["album-1", "artist-1"])
        #expect(plan.changedSubtreeRoots == ["album-new"])
        #expect(plan.deletedStableKeys.isEmpty)
    }

    @Test func dropboxNewFolderAndBatchDeletionStayIncrementalInSinglePass() {
        var index = SourceSyncIndex()
        index["id:dir1"] = SourceSyncIndexedItem(
            stableKey: "id:dir1", path: "/Music/OldAlbum", displayName: "OldAlbum",
            parentPath: "/Music", isDirectory: true, songIDs: [], size: 0, modifiedDate: nil, revision: nil
        )
        index["id:file1"] = SourceSyncIndexedItem(
            stableKey: "id:file1", path: "/Music/OldAlbum/01.flac", displayName: "01.flac",
            parentPath: "/Music/OldAlbum", isDirectory: false, songIDs: ["s1"], size: 100, modifiedDate: nil, revision: "h1"
        )

        let entries: [DropboxIncrementalChangePlanner.Entry] = [
            .init(tag: .folder, displayPath: "/Music/NewAlbum", providerID: "id:newdir"),
            .init(tag: .file, displayPath: "/Music/NewAlbum/01.flac", providerID: "id:newfile"),
            .init(tag: .deleted, displayPath: "/music/oldalbum/01.flac"),
            .init(tag: .deleted, displayPath: "/music/oldalbum"),
        ]

        let plan = DropboxIncrementalChangePlanner.plan(
            entries: entries,
            roots: ["/Music"],
            index: index
        )

        #expect(!plan.requiresDeepScan)
        #expect(plan.changedSubtreeRoots == ["/Music/NewAlbum"])
        #expect(plan.changedParentPaths.contains("/Music"))
        #expect(plan.deletedStableKeys == ["id:file1", "id:dir1"])
    }

    @Test func googleDriveAncestorMoveOutInvalidatesDescendantTrust() async throws {
        var index = SourceSyncIndex()
        index["artist-1"] = indexedFolder("artist-1", name: "Artist", parent: "music-root")
        index["album-1"] = indexedFolder("album-1", name: "Album", parent: "artist-1")
        index["track-1"] = indexedFile("track-1", path: "track-1", parent: "album-1")

        let events: [GoogleDriveIncrementalChangePlanner.Event] = [
            .init(fileID: "artist-1", isFolder: true, isRemoved: false, parentID: "outside"),
            .init(fileID: "track-1", isFolder: false, isRemoved: false, parentID: "album-1"),
        ]

        let plan = try await GoogleDriveIncrementalChangePlanner.plan(
            events: events,
            roots: ["music-root"],
            accessMode: .personalClient,
            index: index
        ) { parent, _, _ in
            (false, [parent: false])
        }

        #expect(!plan.requiresDeepScan)
        #expect(plan.deletedStableKeys == ["artist-1", "track-1"])
        #expect(plan.changedSubtreeRoots.isEmpty)
    }

    @Test func dropboxFolderRenameWalksNewSubtreeAndSkipsEphemeralDeletedParent() {
        var index = SourceSyncIndex()
        index["id:dir1"] = SourceSyncIndexedItem(
            stableKey: "id:dir1", path: "/Music/OldAlbum", displayName: "OldAlbum",
            parentPath: "/Music", isDirectory: true, songIDs: [], size: 0, modifiedDate: nil, revision: nil
        )

        let entries: [DropboxIncrementalChangePlanner.Entry] = [
            .init(tag: .deleted, displayPath: "/Music/OldAlbum"),
            .init(tag: .folder, displayPath: "/Music/RenamedAlbum", providerID: "id:dir1"),
            .init(tag: .deleted, displayPath: "/Music/TempDir/01.flac"),
            .init(tag: .deleted, displayPath: "/Music/TempDir"),
        ]

        let plan = DropboxIncrementalChangePlanner.plan(
            entries: entries,
            roots: ["/Music"],
            index: index
        )

        #expect(!plan.requiresDeepScan)
        #expect(plan.changedSubtreeRoots == ["/Music/RenamedAlbum"])
        #expect(!plan.changedParentPaths.contains("/Music/TempDir"))
        #expect(plan.changedParentPaths.contains("/Music"))
        #expect(plan.deletedStableKeys.isEmpty)
    }
}

private actor LookupCounter {
    private(set) var parents: [String] = []
    func increment(_ parent: String) { parents.append(parent) }
}
