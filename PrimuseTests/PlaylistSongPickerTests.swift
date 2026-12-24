import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// #643:服务器歌单也能从歌单页添加歌曲,并且能点开歌单、专辑、艺人整组挑。
@MainActor
final class PlaylistSongPickerTests: XCTestCase {
    private let serverID = "picker-server-\(UUID().uuidString)"

    private func makeSource(enabled: Bool = true) -> MusicSource {
        MusicSource(id: serverID, name: "Harbor NAS", type: .navidrome, isEnabled: enabled)
    }

    private func song(_ id: String, title: String? = nil, album: String = "Paper Coast", artist: String = "Mock Harbor",
                      track: Int = 1, path: String? = nil, source: String? = nil) -> Song {
        Song(id: id, title: title ?? "Track \(id)", albumTitle: album, artistName: artist, albumArtistName: artist, trackNumber: track,
             fileFormat: .flac, filePath: path ?? "/songs/n-\(id).flac", sourceID: source ?? serverID)
    }

    private func makeLibrary(_ songs: [Song]) async throws -> (library: MusicLibrary, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PlaylistSongPicker-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let library = closingAtTeardown(MusicLibrary(
            storageDirectory: directory.appendingPathComponent("Library"), deferredMaintenanceAllowed: { false }
        ))
        library.addSongs(songs)
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        return (library, directory)
    }

    /// 等的都是后台队列上的活,编译机满载时要很久才轮到;成立就返回,上限放宽不拖慢通过的用例。
    private func waitUntil(_ what: String, _ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while await !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("timed out: \(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func mirrorID(_ playlist: String = "mix") -> String {
        ServerPlaylistIdentity.playlistID(sourceID: serverID, serverPlaylistID: playlist)
    }

    private func pick(_ id: String, source: String = "files") -> LibrarySongPick {
        LibrarySongPick(id: id, sourceID: source)
    }

    // MARK: - 加到哪里

    func testOnlyWritablePlaylistsOfferTheButton() async throws {
        let (library, _) = try await makeLibrary([song("a")])
        let source = makeSource()
        let mirror = Playlist(id: mirrorID(), name: "Mix")
        func resolve(_ playlist: Playlist?, _ sources: [MusicSource], links: [PlaylistServerLink] = []) -> PlaylistSongAdditionTarget? {
            PlaylistSongAdditionTarget.resolve(playlist, sources: sources, links: links)
        }
        XCTAssertEqual(resolve(Playlist(name: "Mine"), []), .local)
        XCTAssertEqual(resolve(mirror, [source]), .server(sourceID: serverID))
        XCTAssertEqual(PlaylistSongAdditionTarget.server(sourceID: serverID).scope, LibrarySongScope(kinds: [.music], sourceID: serverID))
        XCTAssertEqual(PlaylistSongAdditionTarget.local.scope, .visibleMusic)

        XCTAssertNil(resolve(nil, [source]))
        XCTAssertNil(resolve(mirror, []), "the source is gone")
        XCTAssertNil(resolve(mirror, [makeSource(enabled: false)]))
        var deleted = source
        deleted.isDeleted = true
        XCTAssertNil(resolve(mirror, [deleted]))
        let files = MusicSource(id: serverID, name: "Files", type: .smb)
        XCTAssertNil(resolve(mirror, [files]), "this kind of source has no writable playlists")
        XCTAssertNil(resolve(Playlist(id: mirrorID(), name: "Gone", isDeleted: true), [source]))
        for id in [mirrorID(ServerPlaylistWritebackPolicy.starredPseudoPlaylistID),
                   AppleMusicLibraryIdentity.userPlaylistIDPrefix + "mix",
                   MusicLibrary.likedSongsPlaylistID, MusicLibrary.dislikedSongsPlaylistID, MusicLibrary.shuffleLinkNextPlaylistID] {
            XCTAssertNil(resolve(Playlist(id: id, name: "Protected"), [source]), id)
        }

        // 智能歌单、别人的歌单:同步时知道写不了。
        _ = ServerPlaylistMirror.apply(
            snapshot: ServerPlaylistSnapshot(playlists: [
                ServerPlaylist(id: "theirs", name: "Theirs", trackIDs: [], isReadOnly: true),
                ServerPlaylist(id: "mix", name: "Mix", trackIDs: []),
            ]),
            source: source, library: library
        )
        XCTAssertNil(resolve(library.playlist(id: mirrorID("theirs")), [source]))
        XCTAssertEqual(resolve(library.playlist(id: mirrorID()), [source]), .server(sourceID: serverID))
    }

    /// 本机歌单镜像到这张服务器歌单时,直接加进服务器的歌下一次对齐就会被删掉,所以不给加;只追加的关联不删歌,照样能加。
    func testAPlaylistKeptTheSameAsALocalOneIsNotOffered() {
        let source = makeSource()
        let mirror = Playlist(id: mirrorID(), name: "Mix")
        func link(_ mode: PlaylistServerLink.Mode, source: String? = nil, playlist: String = "mix") -> PlaylistServerLink {
            PlaylistServerLink(playlistID: "local", sourceID: source ?? serverID, serverPlaylistID: playlist,
                               serverPlaylistName: "Mix", mode: mode, createdByPrimuse: true)
        }
        func resolve(_ links: [PlaylistServerLink], _ source: MusicSource) -> PlaylistSongAdditionTarget? {
            PlaylistSongAdditionTarget.resolve(mirror, sources: [source], links: links)
        }
        XCTAssertNil(resolve([link(.mirror)], source))
        XCTAssertEqual(resolve([link(.appendOnly)], source), .server(sourceID: serverID))
        XCTAssertEqual(resolve([link(.mirror, source: "other"), link(.mirror, playlist: "another")], source), .server(sourceID: serverID))
        // 这台服务器删不了歌,镜像实际只追加。
        let jellyfin = MusicSource(id: serverID, name: "Harbor NAS", type: .jellyfin)
        XCTAssertEqual(resolve([link(.mirror)], jellyfin), .server(sourceID: serverID))
    }

    // MARK: - 勾选

    func testSelectingGroupsKeepsTheOrderAndSkipsMembers() {
        var draft = PlaylistSongAdditionDraft()
        draft.updateExisting(["b"])
        let album = ["a", "b", "c"].map { pick($0) }
        XCTAssertEqual(draft.groupState(album), .someLeft)
        draft.toggle(song("c", source: "files"))
        draft.select(album)
        XCTAssertEqual(draft.ids, ["c", "a"])
        XCTAssertEqual(draft.groupState(album), .allChosen)
        XCTAssertEqual(draft.groupState([pick("b")]), .nothingToAdd, "every song is already in the playlist")
        XCTAssertEqual(draft.groupState([]), .nothingToAdd)

        draft.select([pick("d"), pick("a"), pick("e")])
        XCTAssertEqual(draft.ids, ["c", "a", "d", "e"])
        draft.deselect(album)
        XCTAssertEqual(draft.ids, ["d", "e"])
        XCTAssertFalse(draft.isSelected("a"))
        XCTAssertEqual(draft.groupState(album), .someLeft)

        // 途中别处把其中一首加进了歌单。
        draft.updateExisting(["b", "d"])
        XCTAssertEqual(draft.ids, ["e"])
        XCTAssertEqual(draft.groupState([pick("d"), pick("e")]), .allChosen)
    }

    /// 点开一位艺人、查找、全选:只勾上查到的那几首。换查找时列表整个换掉,旧的一份不能再拿来全选。
    func testSelectAllAfterSearchingInsideAGroupTakesOnlyTheMatches() async throws {
        let songs = (0..<40).map { song("s\($0)", title: $0.isMultiple(of: 10) ? "Lantern \($0)" : "Tide \($0)", track: $0 + 1) }
        let (library, _) = try await makeLibrary(songs + [song("x", title: "Lantern Elsewhere", artist: "Someone Else")])
        let reader = try XCTUnwrap(library.readableCatalogReader)
        let artist = try await reader.read { catalog in
            try catalog.artists(keys: catalog.artistKeys(visibleOnly: true).keys).first { $0.name == "Mock Harbor" }
        }
        let group = LibrarySongPickerGroup.artist(try XCTUnwrap(artist).id)
        func rows(_ search: String) async -> ArtistSelectionListedRows {
            let list = LibraryListModel(
                query: ArtistSelectionQuery(artistID: nil, search: search, libraryScope: .visibleMusic, group: group),
                reader: reader, revisions: nil, pageSize: 16, prefetchDistance: 16
            )
            await list.reload()
            return ArtistSelectionListedRows(search: search, rowids: list.rowids)
        }

        var draft = PlaylistSongAdditionDraft()
        var listing = PlaylistSongPickerListing()
        XCTAssertNil(listing.action(search: "", draft: draft), "nothing listed yet")
        let whole = await rows("")
        XCTAssertEqual(whole.rowids.count, songs.count)
        listing.show(whole)
        XCTAssertEqual(listing.action(search: "", draft: draft), .unavailable, "the listed songs are still being read")
        let wholePicks = await PlaylistSongPickerListing.picks(for: whole, library: library)
        listing.fill(try XCTUnwrap(wholePicks), for: whole)
        XCTAssertEqual(listing.action(search: "", draft: draft), .select)
        XCTAssertEqual(listing.action(search: "lantern", draft: draft), .unavailable, "the list has not caught up with the typed text")

        let found = await rows("lantern")
        listing.show(found)
        listing.fill(try XCTUnwrap(wholePicks), for: whole)
        XCTAssertEqual(listing.action(search: "lantern", draft: draft), .unavailable, "songs of the previous list are not kept")
        let foundPicks = await PlaylistSongPickerListing.picks(for: found, library: library)
        listing.fill(try XCTUnwrap(foundPicks), for: found)
        listing.apply(.select, to: &draft)
        XCTAssertEqual(draft.ids.sorted(), ["s0", "s10", "s20", "s30"])
        XCTAssertEqual(listing.action(search: "lantern", draft: draft), .deselect)
        listing.apply(.deselect, to: &draft)
        XCTAssertEqual(draft.ids, [])
        draft.updateExisting(["s0", "s10", "s20", "s30"])
        XCTAssertEqual(listing.action(search: "lantern", draft: draft), .unavailable, "all of them are already in the playlist")
    }

    /// 列表按每个查找词各建一个,新旧两个的代数都是 1:换过去那一下也要告诉外面。
    func testTheBrowserReportsTheRowsOfEverySearch() async throws {
        let (library, _) = try await makeLibrary([song("a", title: "Lantern"), song("b", title: "Tide"), song("c", title: "Tide Two")])
        let ids = try await XCTUnwrap(library.readableCatalogReader).read { try $0.rowids(forIDs: ["a", "b", "c"]) }.compactMap { $0 }
        let source = makeSource()
        let manager = SourceManager(sourcesProvider: { [source] })
        let state = PickerBrowserState()
        let host = PickerBrowserHost(state: state, library: library, group: .rows(ContiguousArray(ids)))
            .environment(manager).environment(library)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(rootView: host)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        try await waitUntil("the whole group") { state.listed?.rowids.count == 3 }
        state.search = "tide"
        try await waitUntil("the songs matching the search") { state.listed?.search == "tide" }
        XCTAssertEqual(state.listed.map { Array($0.rowids) }, Array(ids.dropFirst()))
        state.search = ""
        try await waitUntil("the whole group again") { state.listed?.search == "" }
        XCTAssertEqual(state.listed?.rowids.count, 3)
    }

    // MARK: - 列哪些

    func testServerPlaylistsListOnlyThatServersAlbumsAndArtists() async throws {
        let (library, _) = try await makeLibrary([
            song("a", album: "Paper Coast", artist: "Mock Harbor"),
            song("b", album: "Glass River", artist: "Second Tide", source: "files"),
            song("c", album: "Shared Shore", artist: "Third Lantern"),
            song("d", album: "Shared Shore", artist: "Third Lantern", track: 2, source: "files"),
        ])
        let reader = try XCTUnwrap(library.readableCatalogReader)
        func titles(_ kind: FavoriteCandidateCatalogQuery.Kind, _ sourceID: String?, _ search: String = "") async throws -> [String] {
            let query = FavoriteCandidateCatalogQuery(kind: kind, pinnedIDs: [], query: search, sourceID: sourceID)
            let cache = reader.rowCache
            return try await reader.read { catalog in
                let rows = Array(try query.fetchRows(catalog).ids)
                let byRow = try query.materialize(rows, catalog: catalog, rowCache: cache)
                return rows.compactMap { row -> String? in
                    switch byRow[row] {
                    case .album(let album)?: return album.title
                    case .artist(let artist)?: return artist.name
                    case nil: return nil
                    }
                }
            }
        }
        var listed = try await titles(.albums, nil)
        XCTAssertTrue(Set(listed).isSuperset(of: ["Paper Coast", "Glass River", "Shared Shore"]))
        listed = try await titles(.albums, serverID)
        XCTAssertEqual(Set(listed), ["Paper Coast", "Shared Shore"])
        listed = try await titles(.artists, serverID)
        XCTAssertEqual(Set(listed), ["Mock Harbor", "Third Lantern"])
        listed = try await titles(.artists, serverID, "tide")
        XCTAssertEqual(listed, [])
        listed = try await titles(.artists, nil, "tide")
        XCTAssertEqual(listed, ["Second Tide"])
        listed = try await titles(.albums, serverID, "shore")
        XCTAssertEqual(listed, ["Shared Shore"])

        let query = FavoriteCandidateCatalogQuery(kind: .albums, pinnedIDs: [], query: "", sourceID: serverID)
        let songs = ArtistSelectionQuery(artistID: nil, search: "", libraryScope: LibrarySongScope(kinds: [.music], sourceID: serverID))
        func change(_ sources: Set<String>?) -> LibraryCatalogChange {
            LibraryCatalogChange(insertedRowids: [9], updatedRowids: [], deletedRowids: [], touchedSourceIDs: sources,
                                 invalidatesEverything: false, catalogRevision: 2)
        }
        let touching: [Set<String>?] = [[serverID], nil]
        for sources in touching {
            XCTAssertTrue(query.isAffected(by: change(sources)))
            XCTAssertTrue(songs.isAffected(by: change(sources)))
        }
        XCTAssertFalse(query.isAffected(by: change(["files"])), "another source being scanned does not re-read this list")
        XCTAssertFalse(songs.isAffected(by: change(["files"])))
        XCTAssertTrue(query.isAffected(by: .everything()) && songs.isAffected(by: .everything()))

        // 歌单成员的行是给定的:只改了内容、或者多过一批上限时,扫描途中不反复重查。
        func members(_ count: Int32, search: String = "") -> ArtistSelectionQuery {
            ArtistSelectionQuery(artistID: nil, search: search, libraryScope: .visibleMusic, group: .rows(ContiguousArray(1...count)))
        }
        let edited = LibraryCatalogChange(insertedRowids: [], updatedRowids: [1], deletedRowids: [], touchedSourceIDs: nil,
                                          invalidatesEverything: false, catalogRevision: 3)
        let large = Int32(LibraryScale.maxMaterializedRows + 1)
        XCTAssertTrue(members(3).isAffected(by: change(nil)))
        XCTAssertFalse(members(3).isAffected(by: edited))
        XCTAssertTrue(members(3, search: "tide").isAffected(by: edited))
        XCTAssertFalse(members(large).isAffected(by: change(nil)))
        XCTAssertTrue(members(large).isAffected(by: .everything()))
    }

    /// 同一批里还有改名、删除时,目录说不清动了哪些源。那是「不知道」,不是「一个都没动」:限定在一台服务器上的列表也要重查。
    func testABatchThatCannotNameItsSourcesRefreshesTheListsOfOneServer() async throws {
        let (library, _) = try await makeLibrary([song("a")])
        let host = try XCTUnwrap(library.catalogHost)
        let log = CatalogChangeLog()
        let listener = host.revisions.addListener { change in
            log.changes.append(change)
            return true
        }
        defer { host.revisions.removeListener(listener) }
        let arrived = song("late", title: "Tide Late", track: 2)
        let sequence = host.pendingWrites.record(upserts: [arrived], deletingIDs: ["long-gone"])
        host.enqueueAuthoritativeApply(upserts: [arrived], deletingIDs: ["long-gone"], throughSequence: sequence)
        try await waitUntil("the batch was written") { log.changes.contains { !$0.insertedRowids.isEmpty } }

        let change = try XCTUnwrap(log.changes.first { !$0.insertedRowids.isEmpty })
        XCTAssertTrue(change.deletedRowids.isEmpty && !change.invalidatesEverything)
        XCTAssertNil(change.touchedSourceIDs)
        let server = LibrarySongScope(kinds: [.music], sourceID: serverID)
        XCTAssertTrue(ArtistSelectionQuery(artistID: nil, search: "", libraryScope: server).isAffected(by: change))
        XCTAssertTrue(FavoriteCandidateCatalogQuery(kind: .albums, pinnedIDs: [], query: "", sourceID: serverID).isAffected(by: change))
    }

    func testPlaylistSegmentPutsThatServersPlaylistsFirstAndDropsOtherMirrors() {
        let local = Playlist(id: "road", name: "Road Trip")
        let own = Playlist(id: mirrorID("evening"), name: "Evening")
        let target = Playlist(id: mirrorID(), name: "Mix")
        let elsewhere = Playlist(id: ServerPlaylistIdentity.playlistID(sourceID: "elsewhere", serverPlaylistID: "x"), name: "Elsewhere")
        let appleMusic = Playlist(id: AppleMusicLibraryIdentity.userPlaylistIDPrefix + "x", name: "Apple Mix")
        let smart = SmartPlaylist(name: "Recent Road")
        func names(source: String?, excluding: String, _ query: String = "") -> [String] {
            PlaylistSongPickerEntry.entries(
                playlists: [local, elsewhere, target, appleMusic, own], smartPlaylists: [smart],
                excluding: excluding, sourceID: source, query: query
            ).map(\.group.title)
        }
        XCTAssertEqual(names(source: serverID, excluding: target.id), ["Evening", "Road Trip", "Recent Road"])
        XCTAssertEqual(names(source: nil, excluding: local.id), ["Elsewhere", "Mix", "Apple Mix", "Evening", "Recent Road"])
        XCTAssertEqual(names(source: nil, excluding: target.id, "ROAD"), ["Road Trip", "Recent Road"])
    }

    /// 行上的说明只用现成的数:不为它匹配整库,也不去曲库里逐首认 AI 挑的歌。
    func testRowsDescribeSmartPlaylistsWithoutReadingTheCatalog() async throws {
        let (library, _) = try await makeLibrary([song("a"), song("b")])
        let mix = library.createPlaylist(name: "Mix", songIDs: ["a", "b"])
        let picked = ["gone-1", "gone-2"].map { id in
            AISmartPlaylistSelection(identity: SongIdentity(
                songID: id, title: "Lantern \(id)", artistName: nil, duration: 60, cloudAccountID: nil, filePath: "/songs/\(id).flac"
            ))
        }
        let chosen = SmartPlaylist(name: "Quiet Evening", kind: .ai, aiConfiguration: AISmartPlaylistConfiguration(selections: picked))
        let rules = SmartPlaylist(name: "Harbor Tracks", rules: [SmartPlaylistRule(field: .title, op: .contains, value: "Track")])

        try await waitUntil("the count of the playlist") {
            PlaylistSongPickerEntry.playlist(mix).subtitle(in: library) == LibraryCountText.songs(2)
        }
        XCTAssertEqual(PlaylistSongPickerEntry.smart(chosen).subtitle(in: library), LibraryCountText.songs(2),
                       "how many were chosen, whether or not this library has them")
        XCTAssertEqual(PlaylistSongPickerEntry.smart(rules).subtitle(in: library), LibraryCountText.rules(1))
        XCTAssertNil(library.smartPlaylistCatalogMatchRefreshes[rules.id], "a row does not start matching the library")
        XCTAssertNil(library.smartPlaylistCatalogMatchCache[rules.id])
    }

    func testPlaylistMembersFollowThePlaylistPageOrderInsideTheScope() async throws {
        let (library, _) = try await makeLibrary(
            [song("a"), song("b"), song("c", source: "files"), song("d")]
        )
        let mix = library.createPlaylist(name: "Mix", songIDs: ["d", "c", "a"])
        library.likeSongs(["a", "b", "d"])
        let server = LibrarySongScope(kinds: [.music], sourceID: serverID)
        func members(_ group: PlaylistSongPickerGroup, _ scope: LibrarySongScope) async throws -> [String] {
            let answer = await PlaylistSongPickerListing.memberRows(of: group, scope: scope, library: library)
            let rows = try XCTUnwrap(answer)
            return try await XCTUnwrap(library.readableCatalogReader).read { try $0.songPicks(rowids: rows).map(\.id) }
        }
        let group = PlaylistSongPickerGroup(kind: .playlist, entityID: mix.id, title: mix.name)
        var listed = try await members(group, .visibleMusic)
        XCTAssertEqual(listed, ["d", "c", "a"])
        listed = try await members(group, server)
        XCTAssertEqual(listed, ["d", "a"])
        let key = PlaylistSongSortOrderPreference.storageKey(for: MusicLibrary.likedSongsPlaylistID, isLikedSongs: true)
        let saved = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        defer { if let saved { UserDefaults.standard.set(saved, forKey: key) } }
        listed = try await members(.init(kind: .playlist, entityID: MusicLibrary.likedSongsPlaylistID, title: "Liked"), .visibleMusic)
        XCTAssertEqual(listed, library.rawSongIDs(forPlaylist: MusicLibrary.likedSongsPlaylistID).reversed(), "the latest like comes first")
    }

    // MARK: - 写进服务器

    private struct ServerFixture {
        let library: MusicLibrary
        let store: SourcesStore
        let manager: SourceManager
        let server: PickerServer
        let source: MusicSource
    }

    /// 服务器上的歌单「Mix」里已经有 a。`managerSeesSource`:途中源停用、换账户时,连接器那边看到的和歌单页不一样。
    private func makeServer(
        _ songs: [Song], tracks: [String] = ["n-a"], behavior: PickerServer.Behavior = .confirms, managerSeesSource: Bool = true
    ) async throws -> ServerFixture {
        let (library, directory) = try await makeLibrary(songs)
        let source = makeSource()
        let store = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("Sources"))
        store.add(source)
        let server = PickerServer(sourceID: source.id, tracks: tracks, behavior: behavior)
        let visible = makeSource(enabled: managerSeesSource)
        let manager = SourceManager(sourcesProvider: { [visible] }, connectorFactory: { _ in server })
        _ = ServerPlaylistMirror.apply(
            snapshot: ServerPlaylistSnapshot(playlists: [ServerPlaylist(id: "mix", name: "Mix", trackIDs: tracks)]),
            source: source, library: library
        )
        return ServerFixture(library: library, store: store, manager: manager, server: server, source: source)
    }

    private func append(_ draft: PlaylistSongAdditionDraft, _ fixture: ServerFixture) async throws -> PlaylistSongAdditionDraft.ServerOutcome {
        try await draft.append(
            toServerPlaylist: mirrorID(), sourceID: serverID, in: fixture.library,
            sourcesStore: fixture.store, sourceManager: fixture.manager
        )
    }

    func testServerSongsAreSentOnceInOrderAndShowUpInTheMirror() async throws {
        // 歌单里有一首本机没扫到的:对照要走完整个源,落地时留成占位。
        let songs = ["a", "b", "c"].map { song($0) } + [song("odd", path: "/unknown"), song("local", source: "files")]
        let fixture = try await makeServer(songs, tracks: ["n-a", "n-unscanned"])
        XCTAssertEqual(fixture.library.rawSongIDs(forPlaylist: mirrorID()).first, "a")
        var draft = PlaylistSongAdditionDraft()
        draft.updateExisting(Set(fixture.library.rawSongIDs(forPlaylist: mirrorID())))
        for id in ["a", "c", "local", "b", "odd"] { draft.toggle(try XCTUnwrap(songs.first { $0.id == id })) }

        let outcome = try await append(draft, fixture)
        XCTAssertEqual(outcome, .init(added: 2, skipped: 2), "the song from another source and the one without a server id")
        let requests = await fixture.server.requests
        XCTAssertEqual(requests, [["n-c", "n-b"]])
        try await waitUntil("the added songs") { fixture.library.rawSongIDs(forPlaylist: self.mirrorID()).count == 4 }
        let members = fixture.library.rawSongIDs(forPlaylist: mirrorID())
        XCTAssertEqual(members.count, 4)
        XCTAssertEqual(members.first, "a")
        XCTAssertEqual(Array(members.suffix(2)), ["c", "b"])
        XCTAssertEqual(fixture.library.playlist(id: mirrorID())?.name, "Mix")
    }

    /// 扫描正往目录里写着一大批歌:服务器写成就算加上,不跟着等目录;目录写完,加的歌自己出现在歌单里。
    func testAnAddDoesNotWaitForTheCatalogToCatchUp() async throws {
        let fixture = try await makeServer(["a", "b"].map { song($0) })
        let host = try XCTUnwrap(fixture.library.catalogHost)
        // 只登记、不交给目录:目录一直欠着这一批。
        let backlog = try XCTUnwrap(host.pendingWrites.record(upserts: [song("scanned", track: 9)]))
        defer { host.pendingWrites.acknowledge(throughSequence: backlog) }
        var draft = PlaylistSongAdditionDraft()
        draft.toggle(song("b"))

        let started = ContinuousClock.now
        let outcome = try await append(draft, fixture)
        XCTAssertLessThan(started.duration(to: ContinuousClock.now), .seconds(60), "the add waited for the catalog")
        XCTAssertEqual(outcome, .init(added: 1, skipped: 0))
        XCTAssertEqual(fixture.library.rawSongIDs(forPlaylist: mirrorID()), ["a"], "not matched against a catalog that still misses songs")

        host.pendingWrites.acknowledge(throughSequence: backlog)
        try await waitUntil("the added song") { fixture.library.rawSongIDs(forPlaylist: self.mirrorID()) == ["a", "b"] }
    }

    /// 等目录的这一会儿,整轮同步换上了更新的一份,或者歌单在服务器上删掉了:晚到的这一份不能盖回去,也不能把歌单弄回来。
    func testALateRefreshDoesNotReplaceNewerContents() async throws {
        let fixture = try await makeServer(["a", "b", "c"].map { song($0) })
        let library = fixture.library
        let host = try XCTUnwrap(library.catalogHost)
        func sync(_ playlists: [ServerPlaylist]) {
            _ = ServerPlaylistMirror.apply(snapshot: ServerPlaylistSnapshot(playlists: playlists), source: fixture.source, library: library)
        }
        func refreshLate(_ meanwhile: () -> Void) async throws {
            let backlog = try XCTUnwrap(host.pendingWrites.record(upserts: [song("scanned", track: 9)]))
            let late = ServerPlaylistMirror.applyAppendedOffMain(
                ServerPlaylist(id: "mix", name: "Mix", trackIDs: ["n-a", "n-b"]), source: fixture.source, library: library
            )
            meanwhile()
            host.pendingWrites.acknowledge(throughSequence: backlog)
            await late.value
        }

        try await refreshLate {}
        XCTAssertEqual(library.rawSongIDs(forPlaylist: mirrorID()), ["a", "b"])
        try await refreshLate { sync([ServerPlaylist(id: "mix", name: "Mix", trackIDs: ["n-a", "n-b", "n-c"])]) }
        XCTAssertEqual(library.rawSongIDs(forPlaylist: mirrorID()), ["a", "b", "c"], "the sync read the server later")
        try await refreshLate { sync([]) }
        XCTAssertNotEqual(library.playlist(id: mirrorID())?.isDeleted, false, "the playlist is gone from the server")
    }

    /// 目录碰巧读不了:过一会儿再对一次,不把加好的歌悄悄丢掉。
    func testARefreshIsTriedAgainWhenTheCatalogCouldNotBeRead() async throws {
        let fixture = try await makeServer(["a", "b"].map { song($0) })
        let revisions = try XCTUnwrap(fixture.library.catalogHost).revisions
        revisions.setReadable(false)
        let refresh = ServerPlaylistMirror.applyAppendedOffMain(
            ServerPlaylist(id: "mix", name: "Mix", trackIDs: ["n-a", "n-b"]), source: fixture.source, library: fixture.library
        )
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(fixture.library.rawSongIDs(forPlaylist: mirrorID()), ["a"])
        revisions.setReadable(true)
        await refresh.value
        XCTAssertEqual(fixture.library.rawSongIDs(forPlaylist: mirrorID()), ["a", "b"])
    }

    func testAServerThatNoLongerTakesSongsSaysWhy() async throws {
        let fixture = try await makeServer([song("a"), song("b")])
        var draft = PlaylistSongAdditionDraft()
        draft.toggle(song("b"))
        fixture.store.update(serverID) { $0.isEnabled = false }
        do {
            _ = try await append(draft, fixture)
            XCTFail("a disabled source accepted a write")
        } catch {
            XCTAssertEqual(error as? ServerPlaylistTargetError, .sourceUnavailable)
        }
        let requests = await fixture.server.requests
        XCTAssertEqual(requests, [])

        // 歌单页看着还开着,连接器那边已经停用:那边抛「取消」,可是没有人取消过,要当成失败说出来。
        let stale = try await makeServer([song("a"), song("b")], managerSeesSource: false)
        do {
            _ = try await append(draft, stale)
            XCTFail("a source the connector no longer serves accepted a write")
        } catch {
            XCTAssertEqual(error as? ServerPlaylistTargetError, .sourceUnavailable)
            XCTAssertFalse(error is CancellationError)
        }
        let staleRequests = await stale.server.requests
        XCTAssertEqual(staleRequests, [])
        XCTAssertEqual(stale.library.rawSongIDs(forPlaylist: mirrorID()), ["a"])
    }

    func testSongsWrittenBeforeAFailureOrACancelAppearInThePlaylist() async throws {
        let songs = ["a", "b", "c"].map { song($0) }
        var chosen = PlaylistSongAdditionDraft()
        chosen.select([pick("b", source: serverID), pick("c", source: serverID)])
        let draft = chosen

        let broken = try await makeServer(songs, behavior: .breaksAfterFirst)
        do {
            _ = try await append(draft, broken)
            XCTFail("the connection broke half way")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
        }
        try await waitUntil("the song written before the failure") {
            broken.library.rawSongIDs(forPlaylist: self.mirrorID()) == ["a", "b"]
        }

        let slow = try await makeServer(songs, behavior: .hangsAfterFirst)
        let saving = Task { try await self.append(draft, slow) }
        try await waitUntil("the first song reached the server") { await slow.server.tracks.count == 2 }
        saving.cancel()
        do {
            _ = try await saving.value
            XCTFail("the add was cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        try await waitUntil("the song written before the cancel") {
            slow.library.rawSongIDs(forPlaylist: self.mirrorID()) == ["a", "b"]
        }
        let requests = await slow.server.requests
        XCTAssertEqual(requests, [["n-b", "n-c"], []], "one read brings the playlist back in line")
    }

    func testSongsHiddenOnThisDeviceComeBackWithoutARequest() async throws {
        let fixture = try await makeServer([song("a"), song("b")], tracks: ["n-a", "n-b"])
        try fixture.library.setMirrorSongs(["a"], hidden: true, in: mirrorID())
        XCTAssertEqual(fixture.library.playlistMemberIDs(mirrorID()), ["b"])
        var draft = PlaylistSongAdditionDraft()
        draft.updateExisting(["b"])
        draft.toggle(song("a"))
        let outcome = try await append(draft, fixture)
        XCTAssertEqual(outcome, .init(added: 1, skipped: 0))
        let requests = await fixture.server.requests
        XCTAssertEqual(requests, [])
        XCTAssertEqual(fixture.library.playlistMemberIDs(mirrorID()), ["a", "b"])
    }
}

@MainActor
private final class CatalogChangeLog {
    var changes: [LibraryCatalogChange] = []
}

@MainActor
@Observable
private final class PickerBrowserState {
    var search = ""
    var listed: ArtistSelectionListedRows?
}

private struct PickerBrowserHost: View {
    @Bindable var state: PickerBrowserState
    let library: MusicLibrary
    let group: LibrarySongPickerGroup

    var body: some View {
        ArtistSelectionSongBrowser(
            library: library, artistID: nil, search: $state.search, libraryScope: .visibleMusic, group: group,
            selected: { _ in false }, onRows: { state.listed = $0 }
        ) { _ in }
    }
}

private actor PickerServer: ServerPlaylistAppendingConnector {
    enum Behavior {
        case confirms
        /// 写进第一首之后连接断开。
        case breaksAfterFirst
        /// 写进第一首之后一直没有回应,直到被取消。
        case hangsAfterFirst
    }

    nonisolated let sourceID: String
    private(set) var tracks: [String]
    private(set) var requests: [[String]] = []
    private let behavior: Behavior

    init(sourceID: String, tracks: [String], behavior: Behavior) {
        self.sourceID = sourceID
        self.tracks = tracks
        self.behavior = behavior
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw URLError(.unsupportedURL) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { throw URLError(.unsupportedURL) }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func appendToServerPlaylist(id: String, itemIDs: [String]) async throws -> ServerPlaylist {
        requests.append(itemIDs)
        let missing = itemIDs.filter { !tracks.contains($0) }
        switch behavior {
        case .confirms:
            tracks += missing
        case .breaksAfterFirst where !missing.isEmpty:
            tracks.append(missing[0])
            throw URLError(.networkConnectionLost)
        case .hangsAfterFirst where !missing.isEmpty:
            tracks.append(missing[0])
            try await Task.sleep(for: .seconds(60))
        case .breaksAfterFirst, .hangsAfterFirst:
            break
        }
        return ServerPlaylist(id: id, name: "Mix", trackIDs: tracks)
    }
}
