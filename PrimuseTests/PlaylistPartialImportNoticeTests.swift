import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

final class PlaylistPartialImportNoticeTests: XCTestCase {
    func testBothPlatformPreviewsExplainQuotaAndRemainingWait() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let tracks = [ExternalPlaylistTrack(title: "Fixture", artists: [])]
        let quota = ExternalPlaylist(name: "Fixture", platform: .youtube, tracks: tracks,
            partialReason: .rateLimited(statusCode: 503, retryAt: now.addingTimeInterval(86400)))
        let notice = try XCTUnwrap(PlaylistPartialImportNotice(playlist: quota, platformName: "YouTube"))
        let before = notice.message(at: now)
        let remaining = HTTPResponseFailure(statusCode: 503, retryAfter: 86400).localizedDescription
        XCTAssertTrue(before.contains(remaining), "The preview must display the actual server wait")
        XCTAssertFalse(notice.reason.canRetry(at: now))
        XCTAssertTrue(notice.reason.canRetry(at: now.addingTimeInterval(86400)))
        XCTAssertNotEqual(before, notice.message(at: now.addingTimeInterval(86400)))
        let preview = ExternalPlaylist(name: "Fixture", platform: .spotify, tracks: tracks, isPartial: true)
        let publicNotice = try XCTUnwrap(PlaylistPartialImportNotice(playlist: preview, platformName: "Spotify"))
        XCTAssertNotEqual(before, publicNotice.message(at: now), "Quota failures must not use the public-preview explanation")
        XCTAssertFalse(publicNotice.reason.canRetry(at: now))
    }
    func testCompleteImportHasNoPartialWarningAndGenericFailureIsDistinct() throws {
        let complete = ExternalPlaylist(name: "Fixture", platform: .youtube, tracks: [])
        XCTAssertNil(PlaylistPartialImportNotice(playlist: complete, platformName: "YouTube"))
        let incomplete = ExternalPlaylist(name: "Fixture", platform: .youtube, tracks: [], partialReason: .incomplete)
        let notice = try XCTUnwrap(PlaylistPartialImportNotice(playlist: incomplete, platformName: "YouTube"))
        XCTAssertFalse(notice.message().isEmpty)
        XCTAssertTrue(notice.reason.canRetry())
    }
}

@MainActor
final class PlaylistImportOrderTests: XCTestCase {
    private func song(_ id: String) -> Song {
        Song(id: "local-\(id)", title: id.uppercased(), artistName: "Artist", duration: 180,
             fileFormat: .flac, filePath: "/\(id).flac", sourceID: "source")
    }

    private func identity(_ id: String) -> SongIdentity {
        let song = song(id)
        return SongIdentity(songID: "remote-\(id)", title: song.title, artistName: song.artistName,
                            duration: song.duration, cloudAccountID: "account", filePath: song.filePath)
    }

    func testImportKeepsInterleavedMissingSongsInFileOrder() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        library.addSongs([song("a"), song("b")])
        await library.waitForPendingIndex()
        let input = "#EXTM3U\n#EXTINF:180,Artist - C\nc.flac\n#EXTINF:180,Artist - B\nb.flac\n#EXTINF:180,Artist - D\nd.flac\n#EXTINF:180,Artist - A\na.flac\n"
        let file = directory.appendingPathComponent("order.m3u8")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try input.write(to: file, atomically: true, encoding: .utf8)
        let preview = try PlaylistImporter.parseAndMatch(fileURL: file, library: library)
        XCTAssertEqual(preview.entries.map(\.displayTitle), ["C", "B", "D", "A"])
        XCTAssertEqual(preview.entries.compactMap { $0.matchedSong?.id }, ["local-b", "local-a"])

        let complete = PlaylistImporter.createPlaylist(from: preview, named: "Complete", keepingMissing: true, library: library)
        let matched = PlaylistImporter.createPlaylist(from: preview, named: "Matched", keepingMissing: false, library: library)
        func titles(_ library: MusicLibrary) -> [String] {
            library.entries(forPlaylist: complete.id).map { entry in
                switch entry {
                case .song(let song): song.title
                case .pending(let pending): pending.title
                }
            }
        }
        XCTAssertEqual(titles(library), ["C", "B", "D", "A"])
        XCTAssertEqual(library.songs(forPlaylist: matched.id).map(\.id), ["local-b", "local-a"])
        let liked = MusicLibrary.likedSongsPlaylistID
        var writes: [String] = []
        library.likedStateMutationHandler = { song, _, liked in if liked { writes.append(song.id) } }
        PlaylistImporter.addToLikedSongs(from: preview, library: library)
        PlaylistImporter.addToLikedSongs(from: preview, library: library)
        XCTAssertEqual(writes, ["local-b", "local-a"])
        XCTAssertEqual(library.pendingEntryCount(forPlaylist: liked), 2)
        let counts = await library.songCountsOffTheMain(forPlaylists: [liked, complete.id, matched.id])
        XCTAssertEqual(counts, [liked: 4, complete.id: 4, matched.id: 2])
        XCTAssertEqual(library.playableSongCount(forPlaylist: liked), 2)
        XCTAssertEqual(library.songSummary(forPlaylist: liked).first?.id, "local-b")
        XCTAssertEqual(library.playlistBrowseSummary(forPlaylist: liked, artworkCandidateLimit: 4).count, 4)
        library.replaceLikedSongs(fromSourceID: "source", with: ["local-b", "local-a"])
        XCTAssertEqual(library.entries(forPlaylist: liked).count, 4)
        let entries = library.entries(forPlaylist: complete.id)
        library.addSongs([song("d"), song("c")], pruneMissingSongs: false)
        await library.waitForPendingIndex()
        library.resolvePendingEntry(entries[2].id, inPlaylist: complete.id, with: "local-d")
        library.resolvePendingEntry(entries[0].id, inPlaylist: complete.id, with: "local-c")
        library.schedulePlaylistPendingResolution(after: .zero)
        await library.waitForPendingPlaylistResolution()
        XCTAssertEqual(library.songs(forPlaylist: liked).map(\.id), ["local-c", "local-b", "local-d", "local-a"])
        XCTAssertEqual(writes, ["local-b", "local-a", "local-c", "local-d"])
        XCTAssertEqual(library.pendingEntryCount(forPlaylist: liked), 0)
        XCTAssertEqual(library.songCount(forPlaylist: liked), 4)
        XCTAssertEqual(titles(library), ["C", "B", "D", "A"])
        XCTAssertEqual(library.songs(forPlaylist: complete.id).map(\.id), ["local-c", "local-b", "local-d", "local-a"])
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Persistence failed") }
    }

    func testReimportRepairsBothListsOnlyOnceAndSurvivesReload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        library.addSongs([song("b"), song("d"), song("x")])
        await library.waitForPendingIndex()
        let file = directory.appendingPathComponent("Mix.m3u8")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let rows = ["a", "b", "c", "d", "e"].map { "#EXTINF:180,Artist - \($0.uppercased())\n\($0).flac\n" }
        try ("#EXTM3U\n" + rows.joined()).write(to: file, atomically: true, encoding: .utf8)
        func read() throws -> PlaylistImporter.ImportPreview {
            try PlaylistImporter.parseAndMatch(fileURL: file, library: library)
        }
        let original = try read()
        let mix = PlaylistImporter.createPlaylist(from: original, named: "Mix", keepingMissing: false, library: library)
        let liked = MusicLibrary.likedSongsPlaylistID
        PlaylistImporter.addToLikedSongs(from: original, keepingMissing: false, library: library)
        library.add(songID: "local-x", toPlaylist: mix.id)
        library.addSongs([song("c")], pruneMissingSongs: false)
        await library.waitForPendingIndex()
        var likes: [String] = []
        library.likedStateMutationHandler = { song, _, liked in if liked { likes.append(song.id) } }
        let preview = try read()
        let members = PlaylistImporter.members(of: preview, keepingMissing: true)
        let plan = try XCTUnwrap(library.playlistImportMergePlan(members, intoPlaylist: mix.id))
        XCTAssertEqual(plan.appendedSongCount, 1)
        XCTAssertEqual(plan.appendedPendingIDs.count, 2)
        XCTAssertEqual(plan.alreadyPresentCount, 2)
        let a = try XCTUnwrap(plan.appendedPendingIDs.first)
        let e = try XCTUnwrap(plan.appendedPendingIDs.last)
        let expected = [a, "local-b", "local-c", "local-d", "local-x", e]
        XCTAssertEqual(plan.memberIDs, expected)
        library.importPlaylists([.merge(members: members, playlistID: mix.id), .likedSongs(members: members)])
        let repeated = try read()
        PlaylistImporter.mergePlaylist(from: repeated, into: mix.id, keepingMissing: true, library: library)
        PlaylistImporter.addToLikedSongs(from: repeated, library: library)
        XCTAssertEqual(library.rawSongIDs(forPlaylist: mix.id), expected)
        XCTAssertEqual(library.rawSongIDs(forPlaylist: liked), expected.filter { $0 != "local-x" })
        XCTAssertEqual(likes, ["local-c"])
        XCTAssertEqual(library.pendingEntry(id: a)?.title, "A")
        XCTAssertEqual(library.pendingEntry(id: e)?.title, "E")
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Persistence failed") }
        let reopened = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        XCTAssertEqual(reopened.rawSongIDs(forPlaylist: mix.id), expected)
        XCTAssertEqual(reopened.rawSongIDs(forPlaylist: liked), expected.filter { $0 != "local-x" })
        guard case .success = await reopened.persistNowAndWait() else { return XCTFail("Persistence failed") }
    }

    func testReimportUsesCloudAndIDOnlyPlaceholdersAsExistingMembers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        library.addSongs([song("a"), song("c"), song("chosen")])
        await library.waitForPendingIndex()
        let cloud = Playlist(id: "from-cloud", name: "Cloud", syncRevision: 3)
        library.applyRemotePlaylist(cloud, songIDs: [], identities: [identity("b")])
        let b = PlaylistPendingEntry(title: "B", artists: ["Artist"], duration: 180)
        library.mergeImportedPlaylist([.song("local-a"), .pending(b), .song("local-c")], intoPlaylist: cloud.id)
        XCTAssertEqual(library.rawSongIDs(forPlaylist: cloud.id), ["local-a", "remote-b", "local-c"])
        XCTAssertEqual(library.pendingSongIdentities(forPlaylist: cloud.id), [identity("b")])

        let slot = PlaylistPendingEntry(title: "", artists: [], origin: "netease", externalID: "42")
        let mix = library.createPlaylist(name: "Mix", members: [.pending(slot)])
        func reimport(_ title: String, matched: Song? = nil) {
            let entry = PlaylistPendingEntry(title: title, artists: [], origin: "netease", externalID: "42")
            let preview = PlaylistImporter.ImportPreview(suggestedName: "Mix", entries: [
                .init(displayTitle: "A", displayArtist: nil, matchedSong: song("a"), matchKind: .songID),
                .init(displayTitle: title, displayArtist: nil, matchedSong: matched, matchKind: nil, pendingTemplate: entry),
                .init(displayTitle: "C", displayArtist: nil, matchedSong: song("c"), matchKind: .songID),
            ])
            PlaylistImporter.mergePlaylist(from: preview, into: mix.id, keepingMissing: true, library: library)
        }
        reimport("")
        reimport("Details")
        XCTAssertEqual(library.rawSongIDs(forPlaylist: mix.id), ["local-a", slot.id, "local-c"])
        XCTAssertEqual(library.pendingEntry(id: slot.id)?.title, "Details")
        reimport("Details", matched: song("chosen"))
        reimport("Details", matched: song("chosen"))
        XCTAssertEqual(library.rawSongIDs(forPlaylist: mix.id), ["local-a", "local-chosen", "local-c"])
        XCTAssertNil(library.pendingEntry(id: slot.id))
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Persistence failed") }
    }

    func testRenamedUTF16PlaylistMatchesWindowsAndEncodedPathsWithoutChoosingAmbiguousSongs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        let tracks = [
            Song(id: "window", title: "纸舟", artistName: "青岚", duration: 180, fileFormat: .flac,
                 filePath: "/music/青岚 - 纸舟.flac", sourceID: "source"),
            Song(id: "encoded", title: "夜行", artistName: "青岚", duration: 180, fileFormat: .flac,
                 filePath: "/music/青岚 - 夜行.flac", sourceID: "source"),
            Song(id: "ambiguous-a", title: "回声", artistName: "甲", duration: 180, fileFormat: .flac,
                 filePath: "/a/回声.flac", sourceID: "source"),
            Song(id: "ambiguous-b", title: "回声", artistName: "乙", duration: 180, fileFormat: .flac,
                 filePath: "/b/回声.flac", sourceID: "source")
        ]
        library.addSongs(tracks)
        await library.waitForPendingIndex()
        let encodedPath = URL(fileURLWithPath: "/other/青岚 - 夜行.flac").absoluteString
        let input = "#extm3u\r\nC:\\Music\\青岚 - 纸舟.flac\r\n\(encodedPath)\r\nD:\\Music\\回声.flac\r\n"
        let file = directory.appendingPathComponent("renamed.txt")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try XCTUnwrap(input.data(using: .utf16LittleEndian)).write(to: file)
        let preview = try PlaylistImporter.parseAndMatch(fileURL: file, library: library)
        XCTAssertEqual(preview.entries.map(\.displayTitle), ["纸舟", "夜行", "回声"])
        XCTAssertEqual(preview.entries.map { $0.matchedSong?.id }, ["window", "encoded", nil])
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Persistence failed") }
    }

    func testFileWithoutDurationNeedsOneExactTitleAndArtistMatch() {
        let entry = PlaylistImporter.filePlaceholder("A", "Artist", duration: -1)
        var another = song("a")
        another.id = "another"
        let match = { (songs: [Song]) in
            MusicLibrary.matchPendingEntries([entry.id: entry], against: songs, keyCache: nil).resolved[entry.id]
        }
        XCTAssertNil(match([song("a"), another]))
        XCTAssertEqual(match([song("a")]), "local-a")
        another.artistName = "Other"
        XCTAssertNil(match([another]))
    }

    func testAllMissingLikedBatchCanBeKeptAndMatchedByHand() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        library.addSongs([song("a")])
        await library.waitForPendingIndex()
        let preview = PlaylistImporter.ImportPreview(suggestedName: "", entries: [
            .init(displayTitle: "Missing", displayArtist: nil, matchedSong: nil, matchKind: nil)
        ])
        func write(_ keep: Bool) -> MusicLibrary.PlaylistImportWrite? {
            PlaylistImporter.write(from: preview, destination: .likedSongs, named: "", mergeTargetID: nil, keepingMissing: keep)
        }
        XCTAssertNil(write(false))
        let liked = MusicLibrary.likedSongsPlaylistID
        var writes: [String] = []
        library.likedStateMutationHandler = { song, _, _ in writes.append(song.id) }
        library.importPlaylists([try XCTUnwrap(write(true)), try XCTUnwrap(write(true))])
        XCTAssertEqual(library.songCount(forPlaylist: liked), 1)
        XCTAssertEqual(library.playableSongCount(forPlaylist: liked), 0)
        XCTAssertTrue(writes.isEmpty)
        let slot = try XCTUnwrap(library.entries(forPlaylist: liked).first)
        library.resolvePendingEntry(slot.id, inPlaylist: liked, with: "local-a")
        XCTAssertEqual(library.rawSongIDs(forPlaylist: liked), ["local-a"])
        XCTAssertEqual(writes, ["local-a"])
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Persistence failed") }
    }

    func testCloudPlaceholdersSurviveAgeAndDoNotReturnAfterRemovalOrManualMatch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        library.addSongs([song("x")])
        await library.waitForPendingIndex()
        let list = Playlist(id: "mixed", name: "Mixed", syncRevision: 2)
        let identities = [identity("a"), identity("b"), identity("c")]
        library.applyRemotePlaylist(list, songIDs: [], identities: identities)
        library.pendingPlaylistIdentities[list.id]?[0].firstSeenAt = .distantPast
        library.flushPendingIdentitiesForTesting(exactIDOnly: false)
        XCTAssertEqual(library.pendingSongIdentities(forPlaylist: list.id), identities)
        XCTAssertEqual(library.songCount(forPlaylist: list.id), 3)
        library.remove(songID: "remote-b", fromPlaylist: list.id)
        library.resolvePendingEntry("remote-c", inPlaylist: list.id, with: "local-x")
        library.mergeRemotePlaylist(list, baseSongIDs: identities.map(\.songID), additionalIdentities: identities)
        XCTAssertEqual(library.pendingSongIdentities(forPlaylist: list.id), [identity("a")])
        library.addSongs([song("b"), song("c")], pruneMissingSongs: false)
        await library.waitForPendingIndex()
        library.flushPendingIdentitiesForTesting(exactIDOnly: false)
        XCTAssertEqual(library.entries(forPlaylist: list.id).map(\.id), ["remote-a", "local-x"])
        XCTAssertEqual(library.songCount(forPlaylist: list.id), 2)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Persistence failed") }
    }

    func testSyncedPlaylistPreservesOrderThroughPartialScansAndReload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        library.sourceIdentityResolver = { _ in "account" }
        library.addSongs([song("b")])
        await library.waitForPendingIndex()
        let playlist = Playlist(id: "imported", name: "Imported", syncRevision: 3)
        let identities = [identity("c"), identity("a"), identity("b")]
        library.applyRemotePlaylist(playlist, songIDs: identities.map(\.songID), identities: identities)
        XCTAssertEqual(library.rawSongIDs(forPlaylist: playlist.id), ["remote-c", "remote-a", "local-b"])
        let entries = library.entries(forPlaylist: playlist.id)
        XCTAssertEqual(entries.map(\.id), ["remote-c", "remote-a", "local-b"])
        guard case .pending(let first) = entries.first else { return XCTFail("Expected grey row") }
        XCTAssertEqual(first.title, "C")
        XCTAssertEqual(first.artistLine, "Artist")
        XCTAssertEqual(library.pendingEntryCount(forPlaylist: playlist.id), 2)
        let counts = await library.songCountsOffTheMain(forPlaylists: [playlist.id])
        XCTAssertEqual(counts?[playlist.id], 3)
        XCTAssertEqual(library.playableSongCount(forPlaylist: playlist.id), 1)
        XCTAssertEqual(library.songs(forPlaylist: playlist.id).map(\.id), ["local-b"])
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Persistence failed") }

        let reopened = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        reopened.sourceIdentityResolver = { _ in "account" }
        XCTAssertEqual(reopened.entries(forPlaylist: playlist.id).map(\.id), entries.map(\.id))
        for id in ["a", "c"] {
            reopened.addSongs([song(id)], pruneMissingSongs: false)
            await reopened.waitForPendingIndex()
            reopened.flushPendingIdentitiesForTesting(exactIDOnly: false)
            XCTAssertEqual(reopened.songCount(forPlaylist: playlist.id), 3)
        }
        XCTAssertEqual(reopened.songs(forPlaylist: playlist.id).map(\.id), ["local-c", "local-a", "local-b"])
        XCTAssertTrue(reopened.pendingSongIdentities(forPlaylist: playlist.id).isEmpty)
        // 同步基线也必须换成本机 id，否则下一次冲突合并会把补齐的歌当作已删除。
        reopened.mergeRemotePlaylist(playlist, baseSongIDs: reopened.rawSongIDs(forPlaylist: playlist.id), additionalIdentities: identities)
        XCTAssertEqual(reopened.songs(forPlaylist: playlist.id).map(\.id), ["local-c", "local-a", "local-b"])
        guard case .success = await reopened.persistNowAndWait() else { return XCTFail("Persistence failed") }
    }

    func testSyncMergeKeepsSlotsWhenScanCompletesBeforePendingRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        library.sourceIdentityResolver = { _ in "account" }
        library.addSongs([song("a")])
        await library.waitForPendingIndex()
        let playlist = Playlist(id: "imported", name: "Imported", syncRevision: 3)
        let identities = [identity("c"), identity("a"), identity("b")]
        library.applyRemotePlaylist(playlist, songIDs: identities.map(\.songID), identities: identities)
        library.addSongs([song("b"), song("c")], pruneMissingSongs: false)
        await library.waitForPendingIndex()
        library.mergeRemotePlaylist(playlist, baseSongIDs: library.rawSongIDs(forPlaylist: playlist.id), additionalIdentities: identities)
        XCTAssertEqual(library.songs(forPlaylist: playlist.id).map(\.id), ["local-c", "local-a", "local-b"])
        XCTAssertTrue(library.pendingSongIdentities(forPlaylist: playlist.id).isEmpty)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Persistence failed") }
    }

    func testSyncConflictPreservesNewerRemotePinAcrossReload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        library.sourceIdentityResolver = { _ in "account" }
        library.addSongs([song("a"), song("b"), song("c")])
        await library.waitForPendingIndex()
        let initial = Playlist(id: "pin-conflict", name: "Pinned", syncRevision: 3)
        let original = [identity("a"), identity("b"), identity("c")]
        library.applyRemotePlaylist(initial, songIDs: original.map(\.songID), identities: original)

        var remote = initial
        remote.syncRevision += 1
        let pinned = [identity("c"), identity("a"), identity("b")]
        library.mergeRemotePlaylist(remote,
            baseSongIDs: library.rawSongIDs(forPlaylist: initial.id), additionalIdentities: pinned)
        XCTAssertEqual(library.songs(forPlaylist: initial.id).map(\.id), ["local-c", "local-a", "local-b"])
        XCTAssertEqual(library.playlist(id: initial.id)?.syncRevision, remote.syncRevision)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Persistence failed") }

        let reopened = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        await reopened.waitForPendingIndex()
        XCTAssertEqual(reopened.songs(forPlaylist: initial.id).map(\.id), ["local-c", "local-a", "local-b"])
    }

    func testSyncConflictKeepsPinMadeWhileOlderOrderWasUploading() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        library.sourceIdentityResolver = { _ in "account" }
        library.addSongs([song("a"), song("b"), song("c"), song("d")])
        await library.waitForPendingIndex()
        let initial = Playlist(id: "pin-conflict", name: "Pinned", syncRevision: 3)
        let original = [identity("a"), identity("b"), identity("c")]
        library.applyRemotePlaylist(initial, songIDs: original.map(\.songID), identities: original)
        let uploadingIDs = library.rawSongIDs(forPlaylist: initial.id)
        XCTAssertTrue(library.pinSongs(["local-c"], inPlaylist: initial.id))
        library.mergeRemotePlaylist(initial,
            baseSongIDs: uploadingIDs,
            additionalIdentities: original + [identity("d")])
        XCTAssertEqual(library.songs(forPlaylist: initial.id).map(\.id), ["local-c", "local-a", "local-b", "local-d"])
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Persistence failed") }
    }

    /// 置顶随歌单记录同步(#412): 对方记的是它那边的歌曲 id, 这里借身份表翻成本机 id;
    /// 成员先后不动, 更新的远端版本连置顶一起以它为准。
    func testRemotePinsTranslateToThisDevicesSongs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        library.sourceIdentityResolver = { _ in "account" }
        library.addSongs([song("a"), song("b"), song("c")])
        await library.waitForPendingIndex()
        let identities = [identity("a"), identity("b"), identity("c")]
        var remote = Playlist(id: "remote-pins", name: "Pinned", syncRevision: 3, pinnedSongIDs: ["remote-c"])
        library.applyRemotePlaylist(remote, songIDs: identities.map(\.songID), identities: identities)
        XCTAssertEqual(library.pinnedSongIDs(forPlaylist: remote.id), ["local-c"])
        XCTAssertEqual(library.rawSongIDs(forPlaylist: remote.id), ["local-a", "local-b", "local-c"])
        XCTAssertEqual(library.songs(forPlaylist: remote.id).map(\.id), ["local-c", "local-a", "local-b"])

        remote.syncRevision += 1
        remote.pinnedSongIDs = ["remote-b"]
        library.mergeRemotePlaylist(remote,
            baseSongIDs: library.rawSongIDs(forPlaylist: remote.id), additionalIdentities: identities)
        XCTAssertEqual(library.songs(forPlaylist: remote.id).map(\.id), ["local-b", "local-a", "local-c"])
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Persistence failed") }

        let reopened = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        await reopened.waitForPendingIndex()
        XCTAssertEqual(reopened.songs(forPlaylist: remote.id).map(\.id), ["local-b", "local-a", "local-c"])
    }

    func testSyncConflictCombinesRemotePinWithLocalRemovalAsNewRevision() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        library.sourceIdentityResolver = { _ in "account" }
        library.addSongs([song("a"), song("b"), song("c"), song("d")])
        await library.waitForPendingIndex()
        let initial = Playlist(id: "pin-conflict", name: "Pinned", syncRevision: 3)
        let original = [identity("a"), identity("b"), identity("c"), identity("d")]
        library.applyRemotePlaylist(initial, songIDs: original.map(\.songID), identities: original)
        library.remove(songID: "local-b", fromPlaylist: initial.id)
        var remote = initial
        remote.syncRevision = try XCTUnwrap(library.playlist(id: initial.id)).syncRevision + 1
        let pinned = [identity("c"), identity("a"), identity("b"), identity("d")]
        library.mergeRemotePlaylist(remote,
            baseSongIDs: library.rawSongIDs(forPlaylist: initial.id), additionalIdentities: pinned)
        XCTAssertEqual(library.songs(forPlaylist: initial.id).map(\.id), ["local-c", "local-a", "local-d"])
        let merged = try XCTUnwrap(library.playlist(id: initial.id))
        XCTAssertGreaterThan(merged.syncRevision, remote.syncRevision)
        library.applyRemotePlaylist(remote, songIDs: pinned.map(\.songID), identities: pinned)
        XCTAssertEqual(library.songs(forPlaylist: initial.id).map(\.id), ["local-c", "local-a", "local-d"])
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Persistence failed") }
    }
}
