import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 标成「其他」的文件夹(#651):里面的歌照旧看得见 —— 目录里、歌单里都有,数源里的歌也算 —— 只是不进音乐的列表:歌曲、专辑、艺人、
/// 流派都不列,随机、智能歌单、系统搜索也不拿。标签改回来,原来那几行原样回到各个列表,不用重新扫描。
@Suite("Library catalog folders listed only as folders")
struct LibraryCatalogFolderOnlyTests {
    private typealias Differential = LibraryGroupingDifferentialTests

    private static let nas = MusicSource(id: "nas", name: "NAS", type: .webdav, extraConfig: "[\"/Music\", \"/Takes\"]")

    private static func configuration(
        _ tags: [String: ListeningContentKind], collectionOnly: Set<String> = []
    ) -> LibraryGroupingConfiguration {
        var classification = SpokenWordClassificationInputs.empty
        classification.folderRules = SpokenWordFolderRules(
            folderTags: ["nas": tags], sources: [LibraryFolderSourceDescriptor(source: nas)]
        )
        classification.collectionOnlySongIDs = collectionOnly
        return LibraryGroupingConfiguration(unknownArtist: Differential.unknownArtist, classification: classification)
    }

    private static let untagged = configuration([:])
    private static let tagged = configuration(["/Takes": .folderOnly])
    private static let takes: Set<String> = ["rain-1", "rain-2", "mixed-2"]

    /// 音乐一张专辑;`/Takes` 里一张整个在里面的专辑,和一张只有一首在里面的;另一个源里也有同一位艺人的歌。
    private static func library() -> [Song] {
        func song(
            _ id: String, _ path: String, album: String, artist: String, by albumArtist: String,
            source: String = "nas", track: Int
        ) -> Song {
            var song = Differential.song(
                id, source: source, path: path, album: album, artist: artist, albumArtist: albumArtist, track: track
            )
            song.coverArtFileName = "\(id).jpg"
            song.genre = "Pop"
            song.dateAdded = Date(timeIntervalSinceReferenceDate: Double(track))
            LibraryGroupingReference.fillDerivedIDs(&song, unknownArtist: Differential.unknownArtist)
            return song
        }
        return [
            song("blue-1", "/Music/Blue/1.flac", album: "Blue", artist: "Ada Harbor", by: "Ada Harbor", track: 1),
            song("blue-2", "/Music/Blue/2.flac", album: "Blue", artist: "Ada Harbor", by: "Ada Harbor", track: 2),
            song("rain-1", "/Takes/Rain/1.flac", album: "Rain Takes", artist: "Ada Harbor", by: "Ada Harbor", track: 1),
            song("rain-2", "/Takes/Rain/2.flac", album: "Rain Takes", artist: "Cy Take", by: "Ada Harbor", track: 2),
            song("mixed-1", "/Music/Mixed/1.flac", album: "Mixed", artist: "Bo Loop", by: "Bo Loop", track: 1),
            song("mixed-2", "/Takes/Mixed/2.flac", album: "Mixed", artist: "Bo Loop", by: "Bo Loop", track: 2),
            song("usb-1", "/x/1.flac", album: "Elsewhere", artist: "Ada Harbor", by: "Ada Harbor", source: "usb", track: 1),
        ]
    }

    private static func catalog(_ configuration: LibraryGroupingConfiguration) throws -> TemporaryCatalog {
        let temporary = try TemporaryCatalog()
        try temporary.catalog.setGroupingConfiguration(configuration)
        try temporary.catalog.apply(upserts: library())
        return temporary
    }

    private static func ids(_ catalog: LibraryCatalog, _ list: LibraryRowList) throws -> Set<String> {
        Set(try catalog.songs(rowids: list.rowids).map(\.id))
    }

    // MARK: - What the music lists leave out

    @Test("They stay visible, but songs, albums, artists, genres and their counts leave them out")
    func musicListsLeaveThemOut() throws {
        let temporary = try Self.catalog(Self.tagged)
        let catalog = temporary.catalog
        let all = Set(Self.library().map(\.id)), music = all.subtracting(Self.takes)

        #expect(try Self.ids(catalog, catalog.rowList(.visible)) == all)
        #expect(try catalog.songCount(.visible) == all.count)
        #expect(try catalog.songCountsBySource(.visible) == ["nas": 6, "usb": 1])
        #expect(try catalog.songIDs(["rain-1", "blue-1"], inScope: .visible) == ["rain-1", "blue-1"], "playlists list both")
        #expect(try Self.ids(catalog, catalog.rowList(.visibleMusic)) == music)
        #expect(try catalog.genres().map(\.songCount) == [music.count])

        let albums = try catalog.albums(keys: catalog.albumKeys(visibleOnly: true).keys, visibleCounts: true)
        #expect(Dictionary(uniqueKeysWithValues: albums.map { ($0.title, $0.songCount) }) == ["Blue": 2, "Mixed": 1, "Elsewhere": 1])
        let mixed = try #require(albums.first { $0.title == "Mixed" })
        #expect(mixed.totalDuration == 100)
        #expect(try Self.ids(catalog, catalog.albumSongRowList(albumID: mixed.id)) == ["mixed-1"], "the page lists what it counts")
        #expect(try catalog.playableAlbumTrackOrder(albumIDs: [mixed.id]) == [mixed.id: ["mixed-1"]])
        let rainAlbumID = try #require(try catalog.song(id: "rain-1")?.albumID)
        #expect(try catalog.visibleAlbum(id: rainAlbumID) == nil, "no link leads to an album page without songs")

        let artists = try catalog.artists(keys: catalog.artistKeys(visibleOnly: true).keys, visibleCounts: true)
        #expect(Set(artists.map(\.name)) == ["Ada Harbor", "Bo Loop"])
        let ada = try #require(artists.first { $0.name == "Ada Harbor" })
        let bo = try #require(artists.first { $0.name == "Bo Loop" })
        #expect(ada.songCount == 3)
        #expect(ada.albumCount == 2, "an album that is entirely in the folder does not count for its artist")
        #expect(bo.songCount == 1)
        #expect(try Self.ids(catalog, catalog.artistSongRowList(artistID: bo.id)) == ["mixed-1"])
        #expect(try catalog.matchingVisibleArtists(candidateNames: ["Bo Loop"]).map(\.songCount) == [1])
        #expect(try catalog.artistSourcePresence(artistID: ada.id, sourceID: "nas") == .init(hasSongs: true, songsInSource: true))

        // 艺人在那个源上只剩「其他」里的歌:他的页面上没有这个源的歌。
        let onlyTakes = try TemporaryCatalog()
        try onlyTakes.catalog.setGroupingConfiguration(Self.tagged)
        try onlyTakes.catalog.apply(upserts: Self.library().filter { !$0.id.hasPrefix("blue") })
        #expect(try onlyTakes.catalog.artistSourcePresence(artistID: ada.id, sourceID: "nas") == .init(hasSongs: true, songsInSource: false))
    }

    @Test("What gathers songs by itself leaves them out: smart playlists, system search, recently added albums")
    func automaticPickingLeavesThemOut() throws {
        let temporary = try Self.catalog(Self.tagged)
        let catalog = temporary.catalog
        let music = Set(Self.library().map(\.id)).subtracting(Self.takes)

        #expect(try Self.ids(catalog, catalog.rowList(.gathered)) == music)
        #expect(try catalog.songCount(.gathered) == music.count)
        #expect(try catalog.songs(ids: ["rain-1", "blue-1"], scope: .gathered).map(\.id) == ["blue-1"])
        var candidates = Set<String>()
        try catalog.forEachSmartPlaylistCandidate(.gathered) { song, _ in candidates.insert(song.id); return true }
        #expect(candidates == music)

        let selection = try catalog.searchSelection(prioritySongIDs: ["rain-1", "blue-2"], limit: 100)
        #expect(selection.songs.first?.id == "blue-2")
        #expect(Set(selection.songs.map(\.id)) == music)
        #expect(selection.priorityCount == 1)
        #expect(selection.visibleCount == music.count)
        var searchAlbums: [String: Int] = [:]
        _ = try catalog.readingOneVersion { version in
            var found: [LibraryCatalogSearchAlbum] = []
            try version.forEachVisibleAlbum { found.append($0) }
            for album in found { searchAlbums[album.title] = try version.visibleSongCount(of: album) }
        }
        #expect(searchAlbums == ["Blue": 2, "Mixed": 1, "Elsewhere": 1])

        // 「其他」里刚加进来的一首不把它那张专辑顶到最前面。
        var late = try #require(try catalog.song(id: "mixed-2"))
        late.dateAdded = Date(timeIntervalSinceReferenceDate: 1_000)
        try catalog.apply(upserts: [late])
        func newestAlbum() throws -> String? {
            try catalog.albums(keys: catalog.recentlyAddedAlbumBrowseKeys().keys.prefix(1)).first?.title
        }
        #expect(try newestAlbum() == "Blue")
        try catalog.setGroupingConfiguration(Self.untagged)
        #expect(try newestAlbum() == "Mixed")
    }

    // MARK: - Where they are listed

    @Test("The folders list them, and only when asked for them")
    func folderPages() throws {
        let temporary = try Self.catalog(Self.tagged)
        let catalog = temporary.catalog
        func rain(_ kinds: Set<LibraryCatalogContentKind>?) throws -> [String]? {
            let index = try LibraryFolderIndexBuilder.build(
                sources: [LibraryFolderSourceDescriptor(source: Self.nas)],
                catalog: LibraryFolderCatalogInput(catalog: catalog, kinds: kinds, ordersSpokenWordLikeShelf: false)
            )
            let folder = LibraryFolderNodeID(sourceID: "nas", kind: .folder, normalizedRelativePath: "/takes/rain")
            return index.node(withID: folder) == nil ? nil : index.songIDs(in: folder, scope: .direct)
        }
        #expect(try rain(LibraryCatalogContentKind.folderKinds) == ["rain-1", "rain-2"])
        #expect(try rain(nil) == ["rain-1", "rain-2"])
        #expect(try rain([.music]) == nil)
        for scope in [LibrarySongScope.songList(sourceID: nil), .songList(sourceID: "nas"),
                      .songList(sourceID: "nas", includesSpokenWord: true)] {
            #expect(try rain(scope.kinds) == nil)
            let tracks = try Self.ids(catalog, catalog.rowList(scope))
            #expect(tracks.isDisjoint(with: Self.takes))
            #expect(tracks.contains("blue-1"))
        }
        #expect(try catalog.sourceFolderSongCounts(sourceID: "nas").songCount(inFolder: "/Takes") == 3)
        let queue = try #require(try catalog.sourceFolderQueueRowids(sourceID: "nas", folder: "/Takes/Rain", includesExcluded: false))
        #expect(try catalog.songs(rowids: queue).map(\.id) == ["rain-1", "rain-2"])

        let binding = PlaylistFolderBinding(nodeID: LibraryFolderNodeID(
            sourceID: "nas", kind: .folder, normalizedRelativePath: "/takes/rain"
        ))
        let members = try FolderPlaylistMembershipPolicy.memberships(
            bindings: ["takes": binding], source: Self.nas, catalog: catalog, syncIndex: nil
        )
        #expect(members["takes"] == ["rain-1", "rain-2"], "a playlist made from the folder is the user's own choice")
    }

    @Test("Changing the tag back restores the same rows to every list without a scan or a whole-library regroup")
    func comesBack() throws {
        let untouched = try Self.catalog(Self.untagged)
        let before = try Differential.catalogSnapshot(untouched.catalog)
        let temporary = try Self.catalog(Self.untagged)
        let catalog = temporary.catalog
        let song = try #require(try catalog.song(id: "rain-1"))
        let generation = try catalog.groupingGeneration()

        try catalog.setGroupingConfiguration(Self.tagged)
        #expect(try catalog.contentKind(songID: "rain-1") == .folderOnly)
        #expect(try catalog.song(id: "rain-1") == song)
        // 逐处重判的结果与从头整库分组的一样。
        let changed = try Differential.catalogSnapshot(catalog)
        let taggedFromTheStart = try Self.catalog(Self.tagged)
        let fresh = try Differential.catalogSnapshot(taggedFromTheStart.catalog)
        #expect(changed == fresh, "\(Differential.describeDifference(changed, fresh))")

        // 「其他」与「不放进资料库」之间来回换:也只换类别。
        try catalog.setGroupingConfiguration(Self.configuration(["/Takes": .excluded]))
        #expect(try catalog.songCount(.visible) == 4)
        try catalog.setGroupingConfiguration(Self.tagged)
        #expect(try catalog.songCount(.visible) == 7)

        try catalog.setGroupingConfiguration(Self.untagged)
        let after = try Differential.catalogSnapshot(catalog)
        #expect(after == before, "\(Differential.describeDifference(after, before))")
        #expect(try catalog.groupingGeneration() == generation, "no whole-library regroup either way")
    }

    @Test("A subfolder with its own tag and a file moved outside go back to the music lists; new files follow the folder")
    func nearestTagWinsAndNewSongsFollow() throws {
        let temporary = try Self.catalog(Self.configuration(["/Takes": .folderOnly, "/Takes/Mixed": .music]))
        let catalog = temporary.catalog
        #expect(try catalog.contentKind(songID: "mixed-2") == .music)
        #expect(try catalog.contentKind(songID: "rain-1") == .folderOnly)

        var added = Differential.song("rain-3", path: "/Takes/Rain/New/3.flac", album: "Rain Takes", artist: "Bo Loop", track: 3)
        LibraryGroupingReference.fillDerivedIDs(&added, unknownArtist: Differential.unknownArtist)
        try catalog.apply(upserts: [added])
        #expect(try catalog.contentKind(songID: "rain-3") == .folderOnly)
        #expect(try catalog.songIDs(["rain-3"], inScope: .visibleMusic).isEmpty)
        added.filePath = "/Music/Rain/3.flac"
        try catalog.apply(upserts: [added])
        #expect(try catalog.songIDs(["rain-3"], inScope: .visibleMusic) == ["rain-3"])
    }

    @Test("Playlist-only songs stay playlist-only, and a disabled source hides these like the rest")
    func precedence() throws {
        let playlistOnly: Set<String> = ["rain-1", "blue-1"]
        let temporary = try Self.catalog(Self.configuration(["/Takes": .folderOnly], collectionOnly: playlistOnly))
        let catalog = temporary.catalog
        #expect(try catalog.contentKind(songID: "rain-1") == .collectionOnly)
        #expect(try catalog.contentKind(songID: "rain-2") == .folderOnly)
        #expect(try catalog.songIDSet(LibrarySongScope(kinds: [.folderOnly])) == ["rain-2", "mixed-2"])

        try catalog.setGroupingConfiguration(Self.tagged)
        let snapshot = try catalog.nonMusicClassificationSnapshot()
        #expect(snapshot.folderOnlyIDs == Self.takes)
        #expect(snapshot.ambientIDs.isEmpty && snapshot.spokenOnlyIDs.isEmpty && snapshot.podcastOnlyIDs.isEmpty)
        try catalog.setSourceEnabled(false, sourceID: "nas")
        #expect(try Self.ids(catalog, catalog.rowList(.visible)) == ["usb-1"])
        #expect(try catalog.nonMusicClassificationSnapshot().folderOnlyIDs.isEmpty)
    }

    // MARK: - Query plans

    @Test("Without such songs the statements are the ones from before; with them they keep the same indexes")
    func plans() throws {
        let temporary = try Self.catalog(Self.untagged)
        let catalog = temporary.catalog
        try catalog.pool.write { db in try LibraryCatalogSchema.createDeferredIndexes(db) }
        try catalog.pool.read { db in
            let gathered = try LibrarySongScope.gathered.whereClause(in: db).sql
            let visible = try LibrarySongScope.visible.whereClause(in: db).sql
            #expect(gathered == visible)
        }
        try catalog.setGroupingConfiguration(Self.tagged)
        try catalog.pool.read { db in
            func plan(_ sql: String, _ arguments: StatementArguments = []) throws -> [String] {
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: arguments).map { row -> String in row["detail"] }
            }
            let filter = try LibrarySongScope.gathered.whereClause(in: db, filterOnly: true)
            #expect(filter.sql.contains(LibraryCatalog.gatheredSongTerm))
            let byID = try plan("SELECT s.id FROM song s WHERE s.id IN ('a', 'b', 'c') AND \(filter.sql)", filter.arguments)
            #expect(byID.contains { $0.contains("song_id") || $0.contains("sqlite_autoindex_song") }, "\(byID)")
            let exists = try plan("SELECT EXISTS (SELECT 1 FROM song WHERE kind = 6)")
            #expect(exists.contains { $0.hasPrefix("SEARCH song ") }, "\(exists)")

            // 专辑页、艺人页多去掉一类,走的索引与只去掉「不放进资料库」时一样。
            for sql in [
                "SELECT s.rowid FROM song s WHERE s.effectiveAlbumRef = 1 AND TERM ORDER BY s.discKey, s.trackKey",
                "SELECT s.rowid FROM song s WHERE s.rowid IN (SELECT songRowid FROM songArtistLookup WHERE artistRef = 1) AND TERM",
            ] {
                let before = try plan(sql.replacingOccurrences(of: "TERM", with: LibraryCatalog.shownSongTerm))
                let after = try plan(sql.replacingOccurrences(of: "TERM", with: LibraryCatalog.collectedSongTerm))
                #expect(after == before)
            }
            for (table, column) in [("albumSourceStat", "albumKey"), ("artistSourceStat", "artistRef")] {
                let sql = "SELECT total(songCount) FROM \(table) st WHERE st.\(column) = 1 AND TERM"
                let before = try plan(sql.replacingOccurrences(of: "TERM", with: LibraryCatalog.shownStatTerm))
                let after = try plan(sql.replacingOccurrences(of: "TERM", with: LibraryCatalog.collectedStatTerm))
                #expect(after == before)
                #expect(after.contains { $0.hasPrefix("SEARCH st ") }, "\(after)")
            }
        }
    }
}
