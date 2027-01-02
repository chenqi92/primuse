import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// What the MCP bridge leaves out and refuses, against a real catalogue that mixes Apple Music
/// with music of the user's own. All names are invented.
@MainActor
final class MCPBridgePrivacyTests: XCTestCase {
    private nonisolated static let appleMusic = AppleMusicLibraryIdentity.sourceID
    private nonisolated static let itunes = "src-music-app"
    private nonisolated static let local = "src-local"

    private nonisolated static let sources = [
        MusicSource(id: local, name: "Mac Folder", type: .local),
        MusicSource(id: itunes, name: "Music App", type: .appleMusicLibrary),
    ]
    private let policy = MCPSharingPolicy(sources: MCPBridgePrivacyTests.sources)

    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MCPBridgePrivacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func song(
        _ id: String,
        _ title: String,
        artist: String,
        album: String,
        source: String,
        path: String? = nil,
        genre: String = "Folk",
        duration: TimeInterval = 200
    ) -> Song {
        Song(
            id: id,
            title: title,
            albumID: "alb-\(album)",
            artistID: LibraryGroupingReference.hashID(ArtistIdentityPolicy.groupingKey(artist)),
            albumTitle: album,
            artistName: artist,
            duration: duration,
            fileFormat: .flac,
            filePath: path ?? "/music/\(id).flac",
            sourceID: source,
            genre: genre,
            year: 2001
        )
    }

    /// Two songs of the user's own and three Apple Music ones. "Shared Shore" and its artist have
    /// both; "Cloud Only" and its artist exist in Apple Music alone.
    private var mixedSongs: [Song] {
        [
            song("own-1", "Harbour Light", artist: "Tide Keepers", album: "Shared Shore", source: Self.local,
                 path: "/music/zzvault/one.flac", duration: 100),
            song("own-2", "Paper Lantern", artist: "Mill Lane", album: "Small Rooms", source: Self.local, genre: "Jazz"),
            song("am-1", "Harbour Dusk", artist: "Tide Keepers", album: "Shared Shore", source: Self.appleMusic, duration: 900),
            song("am-2", "Cloud Harbour", artist: "Cloud Choir", album: "Cloud Only", source: Self.appleMusic, genre: "Ambient"),
            song("itunes-1", "Harbour Tape", artist: "Cloud Choir", album: "Cloud Only", source: Self.itunes, genre: "Ambient"),
        ]
    }

    private func makeReader(_ songs: [Song]) throws -> LibraryCatalogReader {
        let catalog = try LibraryCatalog(path: directory.appendingPathComponent("\(UUID().uuidString).sqlite").path)
        _ = try catalog.apply(upserts: songs)
        return LibraryCatalogReader(catalog: { catalog })
    }

    private func makeLibrary(_ songs: [Song]) -> MusicLibrary {
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("Library-\(UUID().uuidString)", isDirectory: true))
        library.addSongs(songs)
        return library
    }

    private func assertThrows<T>(
        _ code: MCPToolErrorCode,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ work: () async throws -> T
    ) async {
        do {
            _ = try await work()
            XCTFail("Expected \(code.rawValue)", file: file, line: line)
        } catch let error as MCPToolError {
            XCTAssertEqual(error.code, code, file: file, line: line)
        } catch {
            XCTFail("Unexpected error \(error)", file: file, line: line)
        }
    }

    // MARK: Apple Music in the catalogue

    func testSongSearchLeavesOutAppleMusic() async throws {
        let reader = try makeReader(mixedSongs)
        let found = try await PrimuseMCPBridge.executeSongSearch(
            request: MCPSearchRequest(kind: .song, query: "Harbour"), reader: reader, policy: policy, useSearchIndex: false
        )
        XCTAssertEqual(found.items.map(\.id), ["own-1"])
        XCTAssertEqual(found.totalMatched, 1)

        let browsed = try await PrimuseMCPBridge.executeSongSearch(
            request: MCPSearchRequest(kind: .song, limit: 1), reader: reader, policy: policy, useSearchIndex: false
        )
        XCTAssertEqual(browsed.totalMatched, 2)
        XCTAssertEqual(Set(browsed.facetSummary?.genres.map(\.value) ?? []), ["Folk", "Jazz"])

        // Asking for the source by name does not help.
        let named = try await PrimuseMCPBridge.executeSongSearch(
            request: MCPSearchRequest(kind: .song, filters: MCPSearchFilters(sourceID: Self.appleMusic)),
            reader: reader, policy: policy, useSearchIndex: false
        )
        XCTAssertEqual(named.totalMatched, 0)
    }

    func testAlbumsCountOnlyWhatMayBeShared() async throws {
        let reader = try makeReader(mixedSongs)
        for request in [
            MCPSearchRequest(kind: .album),
            MCPSearchRequest(kind: .album, sort: .title),
            MCPSearchRequest(kind: .album, sort: .durationDesc),
        ] {
            let found = try await PrimuseMCPBridge.executeAlbumSearch(request: request, reader: reader, policy: policy)
            XCTAssertEqual(found.totalMatched, 2)
            XCTAssertEqual(Set(found.items.map(\.title)), ["Shared Shore", "Small Rooms"])
            XCTAssertEqual(found.items.first { $0.title == "Shared Shore" }?.durationSeconds, 100)
        }
        let cloud = try await PrimuseMCPBridge.executeAlbumSearch(
            request: MCPSearchRequest(kind: .album, query: "Cloud"), reader: reader, policy: policy
        )
        XCTAssertEqual(cloud.totalMatched, 0)

        let listed = try await PrimuseMCPBridge.executeAlbumSearch(
            request: MCPSearchRequest(kind: .album, query: "Shared"), reader: reader, policy: policy
        )
        let id = try XCTUnwrap(listed.items.first?.id)
        let album = try await PrimuseMCPBridge.executeAlbumFetch(
            request: MCPFetchRequest(kind: .album, id: id, include: [.tracks]), reader: reader, policy: policy
        )
        XCTAssertEqual(album.metadata["song_count"], .int(1))
        XCTAssertEqual(album.tracks?.map(\.id), ["own-1"])
        XCTAssertEqual(album.tracksTotal, 1)
    }

    func testAppleMusicOnlyAlbumAndArtistAreNotFoundByID() async throws {
        let reader = try makeReader(mixedSongs)
        // Read past the bridge to learn the ids the catalogue gave them.
        let open = try await reader.read { catalog in
            (
                albums: try catalog.albums(keys: catalog.albumKeys(visibleOnly: true).keys),
                artists: try catalog.artists(keys: catalog.artistKeys(visibleOnly: true).keys)
            )
        }
        let albumID = try XCTUnwrap(open.albums.first { $0.title == "Cloud Only" }?.id)
        let artistID = try XCTUnwrap(open.artists.first { $0.name == "Cloud Choir" }?.id)
        await assertThrows(.notFound) { [policy] in
            try await PrimuseMCPBridge.executeAlbumFetch(
                request: MCPFetchRequest(kind: .album, id: albumID), reader: reader, policy: policy
            )
        }
        await assertThrows(.notFound) { [policy] in
            try await PrimuseMCPBridge.executeArtistFetch(
                request: MCPFetchRequest(kind: .artist, id: artistID), reader: reader, policy: policy
            )
        }
    }

    func testArtistsCountOnlyWhatMayBeShared() async throws {
        let reader = try makeReader(mixedSongs)
        for query in [nil, "i"] {
            let found = try await PrimuseMCPBridge.executeArtistSearch(
                request: MCPSearchRequest(kind: .artist, query: query, sort: .title), reader: reader, policy: policy
            )
            XCTAssertEqual(found.items.map(\.title), ["Mill Lane", "Tide Keepers"])
            let artist = try XCTUnwrap(found.items.last)
            XCTAssertEqual(artist.subtitle, "1 album · 1 track")
            let detail = try await PrimuseMCPBridge.executeArtistFetch(
                request: MCPFetchRequest(kind: .artist, id: artist.id, include: [.tracks]), reader: reader, policy: policy
            )
            XCTAssertEqual(detail.metadata["album_count"], .int(1))
            XCTAssertEqual(detail.metadata["song_count"], .int(1))
            XCTAssertEqual(detail.tracks?.map(\.id), ["own-1"])
        }
    }

    func testOverviewAndSourcesLeaveOutAppleMusic() async throws {
        let mixed = try await PrimuseMCPBridge.libraryOverview(reader: makeReader(mixedSongs), policy: policy)
        XCTAssertEqual(mixed.songs, 2)
        XCTAssertEqual(mixed.music, 2)
        XCTAssertEqual(mixed.albums, 2)
        XCTAssertEqual(mixed.artists, 2)
        XCTAssertNil(mixed.genres)

        let own = try await PrimuseMCPBridge.libraryOverview(
            reader: makeReader(mixedSongs.filter { $0.sourceID == Self.local }), policy: policy
        )
        XCTAssertEqual(own.songs, 2)
        XCTAssertEqual(own.genres, 2)

        XCTAssertEqual(PrimuseMCPBridge.sourceSummaries(Self.sources, policy: policy).map(\.id), [Self.local])
    }

    func testIDsForPlaybackKeepOrderAndDropWhatIsUnknownOrExcluded() async throws {
        let reader = try makeReader(mixedSongs)
        let asked = ["own-2", "am-1", "missing", "itunes-1", "own-1", "own-2"]
        let (all, capped, genre) = try await reader.read { [policy] catalog in
            let view = try MCPCatalogView(catalog, policy: policy)
            return (
                try view.shareableIDs(asked),
                try view.shareableIDs(asked, limit: 1),
                try view.songIDs(in: PrimuseMCPBridge.genreRowids(named: "ambient", in: catalog), limit: 10)
            )
        }
        XCTAssertEqual(all, ["own-2", "own-1", "own-2"])
        XCTAssertEqual(capped, ["own-2"])
        XCTAssertEqual(genre, [], "Every ambient song is from Apple Music")
    }

    func testMixedPlaylistPageSkipsWithheldIDsAcrossReadChunks() async throws {
        let reader = try makeReader(mixedSongs)
        let members = ["own-1"] + Array(repeating: "am-1", count: 504) + ["itunes-1", "own-2", "own-1"]
        let page = try await reader.read { [policy] catalog in
            try MCPCatalogView(catalog, policy: policy).memberPage(members, offset: 1, limit: 1)
        }
        XCTAssertEqual(page.total, 3)
        XCTAssertEqual(page.ids, ["own-2"])
    }

    func testNestedDirectoryRulesRequireFoldersIndependentlyOfHistory() throws {
        let directory = SmartPlaylistRule(field: .directory, op: .contains, value: "Archive")
        let nested = SmartPlaylistRuleGroup(subgroups: [SmartPlaylistRuleGroup(rules: [directory])])
        let smart = SmartPlaylist(name: "Selections", ruleGroups: [nested], sortField: .playCount)
        XCTAssertThrowsError(try smart.authorizeMCPAccess(.init(history: true)))
        XCTAssertThrowsError(try smart.authorizeMCPAccess(.init(folders: true)))
        XCTAssertNoThrow(try smart.authorizeMCPAccess(.init(history: true, folders: true)))
    }

    func testPolicyExcludesAppleMusicEvenWithoutItsSource() {
        XCTAssertFalse(MCPSharingPolicy().allows(sourceID: Self.appleMusic))
        XCTAssertFalse(policy.allows(sourceID: Self.itunes))
        XCTAssertTrue(policy.allows(sourceID: Self.local))
    }

    // MARK: Folders

    func testPathOnlyMatchNeedsFolderPermission() async throws {
        let reader = try makeReader(mixedSongs)
        func search(_ query: String, folders: Bool) async throws -> [String] {
            try await PrimuseMCPBridge.executeSongSearch(
                request: MCPSearchRequest(kind: .song, query: query, access: MCPAccessScope(folders: folders)),
                reader: reader, policy: policy, useSearchIndex: false
            ).items.map(\.id)
        }
        let withoutPermission = try await search("zzvault", folders: false)
        XCTAssertEqual(withoutPermission, [])
        let withPermission = try await search("zzvault", folders: true)
        XCTAssertEqual(withPermission, ["own-1"])
        for query in ["harbour light", "Tide Keepers", "shared shore"] {
            let byDetails = try await search(query, folders: false)
            XCTAssertEqual(byDetails, ["own-1"], query)
        }
        await assertThrows(.permissionDenied) { [policy] in
            try await PrimuseMCPBridge.executeFolderFetch(
                request: MCPFetchRequest(kind: .folder, id: "\(Self.local)::/music"), reader: reader, policy: policy
            )
        }
    }

    // MARK: Playback

    func testOnlyQuietingIsPossibleWhileAppleMusicIsLoaded() {
        let refused: [MCPPlaybackRequest] = [
            MCPPlaybackRequest(action: .play), MCPPlaybackRequest(action: .next), MCPPlaybackRequest(action: .previous),
            MCPPlaybackRequest(action: .skipForward), MCPPlaybackRequest(seekSeconds: 3), MCPPlaybackRequest(seekDeltaSeconds: -5),
            MCPPlaybackRequest(shuffle: true), MCPPlaybackRequest(repeatMode: "one"), MCPPlaybackRequest(speed: 1.5),
            MCPPlaybackRequest(outputUDN: "uuid:living-room"), MCPPlaybackRequest(action: .pause, seekSeconds: 1),
        ]
        for request in refused {
            XCTAssertEqual(MCPTransportGate.refusal(for: request, currentItemIsShareable: false)?.code, .contentNotShared)
            XCTAssertNil(MCPTransportGate.refusal(for: request, currentItemIsShareable: true))
            XCTAssertNil(MCPTransportGate.refusal(for: request, currentItemIsShareable: nil))
        }
        for request in [
            MCPPlaybackRequest(action: .pause), MCPPlaybackRequest(action: .stop), MCPPlaybackRequest(volumePercent: 10),
            MCPPlaybackRequest(sleepTimerMinutes: 5), MCPPlaybackRequest(outputUDN: "local"),
        ] {
            XCTAssertNil(MCPTransportGate.refusal(for: request, currentItemIsShareable: false))
        }
    }

    func testSkippingStopsShortOfAppleMusic() {
        let songs = Dictionary(uniqueKeysWithValues: mixedSongs.map { ($0.id, $0) })
        func refusal(_ current: String, _ next: [String]) -> MCPToolErrorCode? {
            MCPTransportGate.refusal(
                forSkippingFrom: songs[current], to: next.compactMap { songs[$0] }, policy: policy
            )?.code
        }
        XCTAssertNil(refusal("own-1", ["own-2", "am-1"]))
        XCTAssertNil(refusal("own-1", []))
        XCTAssertEqual(refusal("own-1", ["am-1", "own-2"]), .contentNotShared)
        // The player steps over the same song twice in a row and would land on the one after it.
        XCTAssertEqual(refusal("own-1", ["own-1", "am-2"]), .contentNotShared)
    }

    func testQueuePositionCountsOnlySharedEntries() {
        let sources = [Self.appleMusic, Self.local, Self.itunes, Self.local]
        func position(_ index: Int) -> [Int?] {
            let found = PrimuseMCPBridge.queuePosition(sourceIDs: sources, currentIndex: index, policy: policy)
            return [found.total, found.current]
        }
        XCTAssertEqual(position(3), [2, 1])
        XCTAssertEqual(position(0), [2, nil])
    }

    func testStartIndexFollowsTheRequestedSong() {
        let request = MCPQueueRequest(action: .playNow, targetType: .song, ids: ["am-1", "own-1", "own-2"], startIndex: 2)
        XCTAssertEqual(PrimuseMCPBridge.startIndex(for: request, targetType: .song, resolvedIDs: ["own-1", "own-2"]), 1)
        let beyond = MCPQueueRequest(action: .playNow, targetType: .album, ids: ["a"], startIndex: 9)
        XCTAssertEqual(PrimuseMCPBridge.startIndex(for: beyond, targetType: .album, resolvedIDs: ["own-1"]), 0)
    }

    // MARK: Playlists

    private func makeAccess(hidden: Set<String> = [], links: PlaylistServerLinkStore? = nil) -> MCPPlaylistAccess {
        MCPPlaylistAccess(
            isHidden: { id, smart in hidden.contains(PlaylistGrouping.reference(id: id, smart: smart)) },
            isLinked: { links?.links(forPlaylist: $0).isEmpty == false }
        )
    }

    func testHiddenPlaylistsDoNotExist() async throws {
        let library = makeLibrary(mixedSongs)
        let reader = try makeReader(mixedSongs)
        let open = library.createPlaylist(name: "Morning")
        let hidden = library.createPlaylist(name: "Private")
        library.saveSmartPlaylist(SmartPlaylist(id: "smart-open", name: "Folk"))
        library.saveSmartPlaylist(SmartPlaylist(id: "smart-hidden", name: "Secret"))
        library.saveSmartPlaylist(SmartPlaylist(
            id: "smart-around-hidden", name: "From Private",
            ruleGroups: [SmartPlaylistRuleGroup(subgroups: [
                SmartPlaylistRuleGroup(rules: [SmartPlaylistRule(field: .isInPlaylist, op: .equals, value: hidden.id)]),
            ])]
        ))
        let access = makeAccess(hidden: ["playlist:\(hidden.id)", "smart:smart-hidden"])

        XCTAssertTrue(access.playlists(in: library).contains { $0.id == open.id })
        XCTAssertFalse(access.playlists(in: library).contains { $0.id == hidden.id })
        XCTAssertNil(access.playlist(id: hidden.id, in: library))
        XCTAssertEqual(access.smartPlaylists(in: library).map(\.id), ["smart-open"])
        XCTAssertNil(access.smartPlaylist(id: "smart-around-hidden", in: library))

        for action in MCPPlaylistAction.allCases where action != .create {
            await assertThrows(.notFound) { [policy] in
                try await PrimuseMCPBridge.executeEditPlaylist(
                    request: MCPPlaylistEditRequest(action: action, playlistID: hidden.id, name: "x", songIDs: ["own-1"]),
                    reader: reader, library: library, policy: policy, access: access
                )
            }
        }
        XCTAssertEqual(library.songIDs(forPlaylist: hidden.id), [])
        XCTAssertEqual(library.playlist(id: hidden.id)?.name, "Private")
        await library.catalogHost?.mirror.stop()
    }

    func testListsThatReachAServerCannotBeEdited() async throws {
        let server = MusicSource(id: "src-server", name: "Server", type: .navidrome)
        let policy = MCPSharingPolicy(sources: Self.sources + [server])
        let fixture = ProcessInfo.processInfo.environment["PRIMUSE_TEST_SERVER_SONG_ID"]
        let itemID = fixture ?? "sample-song"
        let track = song("remote", "Pine", artist: "Tide Keepers", album: "River",
                         source: server.id, path: "/songs/\(itemID).flac")
        XCTAssertEqual(ServerPlaylistIdentity.serverItemID(fromFilePath: track.filePath), itemID)
        if fixture != nil { print("MCP server song fixture loaded") }
        let library = makeLibrary(mixedSongs + [track])
        let reader = try makeReader(mixedSongs + [track])
        let linked = library.createPlaylist(name: "Linked")
        let appendOnly = library.createPlaylist(name: "Append Only")
        let mirror = ServerPlaylistIdentity.playlistID(sourceID: server.id, serverPlaylistID: "1")
        library.ensurePlaylist(id: mirror, name: "Mirror")
        library.ensurePlaylist(id: MusicLibrary.likedSongsPlaylistID, name: "Liked Songs")
        library.ensurePlaylist(id: MusicLibrary.dislikedSongsPlaylistID, name: "Disliked")
        library.ensurePlaylist(id: AppleMusicLibraryIdentity.systemPlaylistID, name: "Apple Music")
        let suite = "MCPPlaylistLinks-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PlaylistServerLinkStore(defaults: defaults, syncsThroughICloud: false)
        let link = PlaylistServerLink(playlistID: linked.id, sourceID: server.id, serverPlaylistID: "1",
                                      serverPlaylistName: "Remote", mode: .mirror, createdByPrimuse: false)
        XCTAssertTrue(store.add(link))
        XCTAssertTrue(store.add(PlaylistServerLink(
            playlistID: appendOnly.id, sourceID: server.id, serverPlaylistID: "2",
            serverPlaylistName: "Append", mode: .appendOnly, createdByPrimuse: false
        )))
        let reloaded = PlaylistServerLinkStore(defaults: defaults, syncsThroughICloud: false)
        let access = makeAccess(links: reloaded)

        let expected: [(String, MCPToolErrorCode)] = [
            (linked.id, .serverWriteBlocked),
            (appendOnly.id, .serverWriteBlocked),
            (MusicLibrary.likedSongsPlaylistID, .serverWriteBlocked),
            (mirror, .readOnlyMirrorPlaylist),
            (MusicLibrary.dislikedSongsPlaylistID, .notFound),
            (AppleMusicLibraryIdentity.systemPlaylistID, .notFound),
        ]
        for (id, code) in expected {
            for action in MCPPlaylistAction.allCases where action != .create {
                await assertThrows(code) { [policy] in
                    try await PrimuseMCPBridge.executeEditPlaylist(
                        request: MCPPlaylistEditRequest(action: action, playlistID: id, name: "x", songIDs: [track.id, "own-1"]),
                        reader: reader, library: library, policy: policy, access: access
                    )
                }
            }
            XCTAssertEqual(library.songIDs(forPlaylist: id), [])
        }
        XCTAssertEqual(library.playlist(id: linked.id)?.name, "Linked")
        reloaded.remove(linkID: link.id)
        let result = try await PrimuseMCPBridge.executeEditPlaylist(
            request: MCPPlaylistEditRequest(action: .append, playlistID: linked.id, songIDs: [track.id]),
            reader: reader, library: library, policy: policy, access: access
        )
        XCTAssertEqual(result.appliedCount, 1)
        XCTAssertEqual(library.songIDs(forPlaylist: linked.id), [track.id])
        XCTAssertNil(access.playlist(id: MusicLibrary.dislikedSongsPlaylistID, in: library))
        XCTAssertNil(access.playlist(id: AppleMusicLibraryIdentity.systemPlaylistID, in: library))
        await library.catalogHost?.mirror.stop()
    }

    func testLocalPlaylistStaysEditableAndTakesNoAppleMusic() async throws {
        let library = makeLibrary(mixedSongs)
        let reader = try makeReader(mixedSongs)
        let access = makeAccess()
        let created = try await PrimuseMCPBridge.executeEditPlaylist(
            request: MCPPlaylistEditRequest(action: .create, name: "Evening", songIDs: ["own-1", "am-1", "missing"]),
            reader: reader, library: library, policy: policy, access: access
        )
        XCTAssertEqual(created.appliedCount, 1)
        XCTAssertEqual(created.invalidIDs, ["am-1", "missing"], "Both are answered the same way")

        let appended = try await PrimuseMCPBridge.executeEditPlaylist(
            request: MCPPlaylistEditRequest(action: .append, playlistID: created.playlistID, songIDs: ["own-2", "itunes-1"]),
            reader: reader, library: library, policy: policy, access: access
        )
        XCTAssertEqual(appended.appliedCount, 1)
        XCTAssertEqual(library.songIDs(forPlaylist: created.playlistID), ["own-1", "own-2"])

        // A song the user added in the app is neither counted nor reported.
        library.replacePlaylistSongs(playlistID: created.playlistID, songIDs: ["own-1", "am-1", "own-2"])
        let removed = try await PrimuseMCPBridge.executeEditPlaylist(
            request: MCPPlaylistEditRequest(action: .remove, playlistID: created.playlistID, songIDs: ["own-2", "am-1"]),
            reader: reader, library: library, policy: policy, access: access
        )
        XCTAssertEqual(removed.removedSongIDs, ["own-2"])
        XCTAssertEqual(removed.songCount, 1)
        XCTAssertEqual(library.songIDs(forPlaylist: created.playlistID), ["own-1", "am-1"])
        await library.catalogHost?.mirror.stop()
    }

    func testSmartPlaylistsBasedOnPlaysAreRecognised() {
        func smart(_ field: SmartPlaylistField, nested: Bool) -> SmartPlaylist {
            let rule = SmartPlaylistRule(field: field, op: .equals, value: "1")
            return nested
                ? SmartPlaylist(name: "s", ruleGroups: [SmartPlaylistRuleGroup(subgroups: [SmartPlaylistRuleGroup(rules: [rule])])])
                : SmartPlaylist(name: "s", rules: [rule])
        }
        for nested in [false, true] {
            XCTAssertTrue(smart(.playCount, nested: nested).mcpDependsOnHistory)
            XCTAssertTrue(smart(.lastPlayedAt, nested: nested).mcpDependsOnHistory)
            XCTAssertFalse(smart(.genre, nested: nested).mcpDependsOnHistory)
        }
        XCTAssertTrue(SmartPlaylist(name: "s", sortField: .playCount).mcpDependsOnHistory)
        XCTAssertTrue(SmartPlaylist(name: "s", sortField: .lastPlayedAt).mcpDependsOnHistory)
        XCTAssertFalse(SmartPlaylist(name: "s", sortField: .title).mcpDependsOnHistory)
    }

    // MARK: Favorites and history

    func testFavoritesThatWouldReachAServerAreBlocked() {
        XCTAssertFalse(MCPFavoriteGuard.blocksSong(sourceType: .local, likedSongsAreLinked: false))
        XCTAssertTrue(MCPFavoriteGuard.blocksSong(sourceType: .local, likedSongsAreLinked: true))
        XCTAssertTrue(MCPFavoriteGuard.blocksSong(sourceType: nil, likedSongsAreLinked: false))
        // Servers that take favorites, and shares whose album.nfo would be rewritten.
        for type in [MusicSourceType.navidrome, .jellyfin, .plex, .songloft, .fnMusic, .smb, .webdav] {
            XCTAssertTrue(MCPFavoriteGuard.blocksSong(sourceType: type, likedSongsAreLinked: false), type.rawValue)
        }

        XCTAssertFalse(MCPFavoriteGuard.blocksCollections(sources: Self.sources))
        var server = MusicSource(id: "src-server", name: "Server", type: .navidrome, isEnabled: false)
        XCTAssertTrue(MCPFavoriteGuard.blocksCollections(sources: Self.sources + [server]))
        server.isDeleted = true
        XCTAssertFalse(MCPFavoriteGuard.blocksCollections(sources: Self.sources + [server]))
    }

    func testHistoryKeepsOnlyPlaysKnownToBeShareable() {
        func play(_ id: String, _ source: String) -> PlayHistoryStore.Entry {
            PlayHistoryStore.Entry(
                songID: id, songTitle: id, artistName: "a", albumTitle: "b",
                playedAt: Date(timeIntervalSinceReferenceDate: 800_000_000), listenedSec: 60, sourceID: source
            )
        }
        let entries = [
            play("own", Self.local), play("am", Self.appleMusic), play("itunes", Self.itunes),
            play("gone", "src-removed-long-ago"), play("episode", PodcastPlaybackSong.sourceID),
            play("old-own", ""), play("old-am", ""), play("old-unknown", ""),
        ]
        let kept = PrimuseMCPBridge.shareableEntries(
            entries, librarySources: ["old-own": Self.local, "old-am": Self.appleMusic], policy: policy
        )
        XCTAssertEqual(kept.map(\.songID), ["own", "episode", "old-own"])
    }
}
