import Foundation
import GRDB
import os
import Testing
@testable import PrimuseKit

/// 标成「不放进资料库」的文件夹(#651):里面的歌行照旧留在目录里,给人看的查询都不给它们,扫描、同步、按 id 找歌照给;
/// 标签改回来,原来那几行连同标签、封面原样回来,不用重新扫描。
@Suite("Library catalog folders kept out of the library", .serialized)
struct LibraryCatalogExclusionTests {
    private typealias Differential = LibraryGroupingDifferentialTests

    private static let nas = MusicSource(id: "nas", name: "NAS", type: .webdav, extraConfig: "[\"/Music\", \"/Samples\"]")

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
    private static let excluded = configuration(["/Samples": .excluded])
    private static let hiddenIDs: Set<String> = ["rain-1", "rain-2", "mixed-2"]

    /// 音乐一张专辑;`/Samples` 里一张整个在里面的专辑,和一张只有一首在里面的;另一个源里也有同一位艺人的歌。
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
            song("rain-1", "/Samples/Rain/1.flac", album: "Rain Loops", artist: "Ada Harbor", by: "Ada Harbor", track: 1),
            song("rain-2", "/Samples/Rain/2.flac", album: "Rain Loops", artist: "Bo Loop", by: "Ada Harbor", track: 2),
            song("mixed-1", "/Music/Mixed/1.flac", album: "Mixed", artist: "Bo Loop", by: "Bo Loop", track: 1),
            song("mixed-2", "/Samples/Mixed/2.flac", album: "Mixed", artist: "Bo Loop", by: "Bo Loop", track: 2),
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

    // MARK: - What disappears, what stays

    @Test("Songs, albums, artists, counts and artwork leave out an excluded folder")
    func listsLeaveItOut() throws {
        let temporary = try Self.catalog(Self.excluded)
        let catalog = temporary.catalog
        let shown = Set(Self.library().map(\.id)).subtracting(Self.hiddenIDs)

        #expect(try catalog.songCount(.visible) == shown.count)
        #expect(try catalog.songCount(.visibleMusic) == shown.count)
        #expect(try Self.ids(catalog, catalog.rowList(.visible)) == shown)
        #expect(try Self.ids(catalog, catalog.rowList(LibrarySongScope(sourceID: "nas"))) == shown.subtracting(["usb-1"]))
        #expect(try catalog.songIDs(["rain-1", "blue-1"], inScope: .visible) == ["blue-1"])
        #expect(try catalog.genres().map(\.songCount) == [shown.count])

        let albums = try catalog.albums(keys: catalog.albumKeys(visibleOnly: true).keys, visibleCounts: true)
        #expect(Dictionary(uniqueKeysWithValues: albums.map { ($0.title, $0.songCount) }) == ["Blue": 2, "Mixed": 1, "Elsewhere": 1])
        let mixed = try #require(albums.first { $0.title == "Mixed" })
        #expect(try Self.ids(catalog, catalog.albumSongRowList(albumID: mixed.id)) == ["mixed-1"])
        #expect(try catalog.preferredArtworkSongID(albumID: mixed.id) == "mixed-1")
        #expect(try catalog.visibleAlbumIDs(forSongIDs: ["mixed-2", "mixed-1"]) == ["mixed-1": mixed.id])

        let artists = try catalog.artists(keys: catalog.artistKeys(visibleOnly: true).keys, visibleCounts: true)
        let ada = try #require(artists.first { $0.name == "Ada Harbor" })
        let bo = try #require(artists.first { $0.name == "Bo Loop" })
        #expect(ada.songCount == 3)
        #expect(ada.albumCount == 2, "an album that is entirely in the folder does not count for its artist")
        #expect(bo.songCount == 1)
        #expect(try Self.ids(catalog, catalog.artistSongRowList(artistID: bo.id)) == ["mixed-1"])

        #expect(try catalog.excludedSongIDs(among: Self.library().map(\.id)) == Self.hiddenIDs)
        #expect(try catalog.areAllExcluded(["rain-1", "rain-2"]))
        #expect(try !catalog.areAllExcluded(["rain-1", "blue-1"]))
        #expect(try !catalog.areAllExcluded(["rain-1", "not-in-the-library"]), "a waiting entry keeps its playlist listed")
        #expect(try !catalog.areAllExcluded([]))
    }

    @Test("Scans, sync, history and by-id reads keep every row; the per-source counts say how many are hidden")
    func everythingKeepsIt() throws {
        let temporary = try Self.catalog(Self.excluded)
        let catalog = temporary.catalog
        let all = Set(Self.library().map(\.id))

        #expect(try catalog.songCount(.everything) == all.count)
        #expect(try Self.ids(catalog, catalog.rowList(.source("nas"))) == all.subtracting(["usb-1"]))
        #expect(try catalog.song(id: "rain-1")?.coverArtFileName == "rain-1.jpg")
        var scanStart = Set<String>()
        _ = try catalog.readingOneVersion { version in
            try version.forEachScanStartEntry(sourceID: "nas", excluding: []) { scanStart.insert($0.id); return true }
        }
        #expect(scanStart == all.subtracting(["usb-1"]), "a scan that does not see them would treat the files as deleted")

        let counts = try catalog.songAndPlayableCountsBySource()
        #expect(counts["nas"] == LibrarySourceSongCounts(total: 6, playable: 3, excluded: 3))
        #expect(counts["usb"] == LibrarySourceSongCounts(total: 1, playable: 1))
        #expect(counts.excludedCounts == ["nas": 3])
        #expect(counts.totals == (try catalog.songCountsBySource(.everything)))
        #expect(counts.playableCounts == (try catalog.songCountsBySource(LibrarySongScope(playableOnly: true))))
        #expect(try catalog.excludedSongCountsBySource() == ["nas": 3])
        #expect(try catalog.countsOverview().visibleCountBySource == ["nas": 3, "usb": 1])

        // 读标签、查重这类拿整库的歌来做事的,连停用的源一起,只是不碰它们。
        #expect(try Self.ids(catalog, catalog.rowList(catalog.everythingListed())) == all.subtracting(Self.hiddenIDs))
        #expect(try Self.ids(catalog, catalog.rowList(catalog.everythingListed(sourceID: "nas"))) == ["blue-1", "blue-2", "mixed-1"])
        func walked(_ scope: LibrarySongScope) throws -> [String] {
            var ids: [String] = []
            try catalog.forEachSongMaintenance(scope) { _, song, _ in ids.append(song.id); return true }
            return ids
        }
        #expect(try walked(catalog.everythingListed()) == ["blue-1", "blue-2", "mixed-1", "usb-1"])
        #expect(try walked(catalog.everythingListed(sourceID: "nas")) == ["blue-1", "blue-2", "mixed-1"])
        #expect(try Set(walked(.everything)) == all)
        func listedCountsMatch() throws -> Bool {
            try [nil, "nas", "usb", "nowhere"].allSatisfy { source in
                try catalog.listedSongCount(sourceID: source) == catalog.songCount(catalog.everythingListed(sourceID: source))
            }
        }
        #expect(try listedCountsMatch())
        #expect(try catalog.listedSongCount() == 4)
        try catalog.setGroupingConfiguration(Self.untagged)
        #expect(try listedCountsMatch())
        #expect(try catalog.listedSongCount() == all.count)
        #expect(try catalog.everythingListed() == .everything, "without excluded songs the statements do not change")
        #expect(try catalog.everythingListed(sourceID: "nas") == .source("nas"))
        #expect(try catalog.songAndPlayableCountsBySource()["nas"] == LibrarySourceSongCounts(total: 6, playable: 6))
    }

    @Test("Changing the tag back restores the same rows, with their tags and artwork, without a scan")
    func comesBack() throws {
        let untouched = try Self.catalog(Self.untagged)
        let before = try Differential.catalogSnapshot(untouched.catalog)
        let song = try #require(try untouched.catalog.song(id: "rain-1"))
        let albumID = try #require(song.albumID)
        #expect(try untouched.catalog.visibleAlbum(id: albumID)?.songCount == 2)

        let temporary = try Self.catalog(Self.untagged)
        let catalog = temporary.catalog
        let generation = try catalog.groupingGeneration()
        try catalog.setGroupingConfiguration(Self.excluded)
        #expect(try catalog.visibleAlbum(id: albumID) == nil)
        #expect(try catalog.song(id: "rain-1") == song, "the row keeps everything it knew while it is hidden")

        try catalog.setGroupingConfiguration(Self.untagged)
        let after = try Differential.catalogSnapshot(catalog)
        #expect(after == before, "\(Differential.describeDifference(after, before))")
        #expect(try catalog.rowList(.visible).rowids == untouched.catalog.rowList(.visible).rowids)
        #expect(try catalog.song(id: "rain-1") == song)
        #expect(try catalog.groupingGeneration() == generation, "no whole-library regroup either way")
    }

    @Test("A subfolder with its own tag stays in the library, and songs scanned into an excluded folder stay out")
    func nearestTagWinsAndNewSongsFollow() throws {
        let temporary = try Self.catalog(Self.configuration(["/Samples": .excluded, "/Samples/Mixed": .music]))
        let catalog = temporary.catalog
        #expect(try catalog.contentKind(songID: "mixed-2") == .music)
        #expect(try catalog.contentKind(songID: "rain-1") == .excluded)

        var added = Differential.song("rain-3", path: "/Samples/Rain/New/3.flac", album: "Rain Loops", artist: "Bo Loop", track: 3)
        LibraryGroupingReference.fillDerivedIDs(&added, unknownArtist: Differential.unknownArtist)
        try catalog.apply(upserts: [added])
        #expect(try catalog.contentKind(songID: "rain-3") == .excluded)
        #expect(try catalog.songIDs(["rain-3"], inScope: .visible).isEmpty)
        // 文件挪到外面就回来。
        added.filePath = "/Music/Rain/3.flac"
        try catalog.apply(upserts: [added])
        #expect(try catalog.contentKind(songID: "rain-3") == .music)
        #expect(try catalog.songIDs(["rain-3"], inScope: .visible) == ["rain-3"])
    }

    @Test("An excluded folder outranks playlist-only songs, and a disabled source keeps hiding the rest")
    func excludedOutranksCollectionOnly() throws {
        let playlistOnly: Set<String> = ["rain-1", "blue-1"]
        let temporary = try Self.catalog(Self.configuration(["/Samples": .excluded], collectionOnly: playlistOnly))
        let catalog = temporary.catalog
        #expect(try catalog.contentKind(songID: "rain-1") == .excluded)
        #expect(try catalog.contentKind(songID: "blue-1") == .collectionOnly)
        try catalog.setGroupingConfiguration(Self.configuration([:], collectionOnly: playlistOnly))
        #expect(try catalog.contentKind(songID: "rain-1") == .collectionOnly)

        try catalog.setGroupingConfiguration(Self.excluded)
        try catalog.setSourceEnabled(false, sourceID: "nas")
        #expect(try Self.ids(catalog, catalog.rowList(.visible)) == ["usb-1"])
        #expect(try catalog.songAndPlayableCountsBySource()["nas"] == LibrarySourceSongCounts(total: 6, playable: 0, excluded: 3))
        #expect(try catalog.songCount(.everything) == 7)
    }

    /// 歌单列表在主线程上问每张歌单是不是整张都在这种文件夹里:有一首看得见的,问头几首就答完,不把上万个成员都查一遍。
    @Test("Whether a whole playlist is excluded is settled by its first few members, unless all of them are")
    func playlistProbe() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(Self.excluded)
        try catalog.apply(upserts: (0..<1_300).map { index in
            Differential.song("s\(index)", path: "\(index < 1_200 ? "/Samples" : "/Music")/\(index).flac", album: "A", artist: "Bo", track: index)
        })
        let asked = OSAllocatedUnfairLock(initialState: [Int]())
        try catalog.pointRead { db in
            db.trace(options: .statement) { event in
                guard case let .statement(statement) = event, statement.sql.contains("+s.kind = 5") else { return }
                let ids = statement.sql.filter { $0 == "?" }.count
                asked.withLock { $0.append(ids) }
            }
        }
        func questions(_ ids: [String]) throws -> (isAllExcluded: Bool, asked: [Int]) {
            asked.withLock { $0 = [] }
            return (try catalog.areAllExcluded(ids), asked.withLock { $0 })
        }
        let shownFirst = try questions((1_190..<1_300).reversed().map { "s\($0)" })
        #expect(!shownFirst.isAllExcluded)
        #expect(shownFirst.asked == [8])
        let shownLast = try questions((0..<1_201).map { "s\($0)" })
        #expect(!shownLast.isAllExcluded)
        let all = try questions((0..<1_200).map { "s\($0)" })
        #expect(all.isAllExcluded)
        #expect(all.asked == [8, 500, 500, 192])
        #expect(try questions(["s3", "s3"]).isAllExcluded, "a song listed twice counts once")
        #expect(try questions(["s3"] + (0..<9).map { _ in "s1250" }).isAllExcluded == false)
        withExtendedLifetime(temporary) {}
    }

    // MARK: - Folders, the files page, folder playlists

    @Test("An excluded scan folder leaves no empty folder behind; a tagged subfolder brings it back")
    func folderIndex() throws {
        let temporary = try Self.catalog(Self.excluded)
        let catalog = temporary.catalog
        func roots(includesExcluded: Bool = false) throws -> Set<String> {
            let index = try LibraryFolderIndexBuilder.build(
                sources: [LibraryFolderSourceDescriptor(source: Self.nas)],
                catalog: LibraryFolderCatalogInput(
                    catalog: catalog, kinds: nil, ordersSpokenWordLikeShelf: false, includesExcluded: includesExcluded
                )
            )
            return Set(["/music", "/samples"].filter { path in
                index.node(withID: LibraryFolderNodeID(sourceID: "nas", kind: .scanRoot, normalizedRelativePath: path)) != nil
            })
        }
        #expect(try roots() == ["/music"])
        #expect(try roots(includesExcluded: true) == ["/music", "/samples"])
        try catalog.setGroupingConfiguration(Self.configuration(["/Samples": .excluded, "/Samples/Mixed": .music]))
        #expect(try roots() == ["/music", "/samples"])
    }

    @Test("The files page still finds the rows of an excluded folder and can play it; the folders above leave it out")
    func filesPage() throws {
        let temporary = try Self.catalog(Self.excluded)
        let catalog = temporary.catalog
        let files = ["/Samples/Rain/1.flac", "/Music/Blue/1.flac"]
        #expect(try catalog.songs(sourceID: "nas", filePaths: files)?.map(\.id) == ["blue-1", "rain-1"])
        let counts = try catalog.sourceFolderSongCounts(sourceID: "nas")
        #expect(counts.songCount(inFolder: "/Samples") == 0)
        #expect(counts.songCount(inFolder: "/") == 3)
        func queue(_ folder: String, includesExcluded: Bool) throws -> [String] {
            let rowids = try catalog.sourceFolderQueueRowids(sourceID: "nas", folder: folder, includesExcluded: includesExcluded)
            return try catalog.songs(rowids: try #require(rowids)).map(\.id)
        }
        #expect(try queue("/Samples/Rain", includesExcluded: true) == ["rain-1", "rain-2"])
        #expect(try queue("/Samples/Rain", includesExcluded: false).isEmpty)
        #expect(try Set(queue("/", includesExcluded: false)) == ["blue-1", "blue-2", "mixed-1"])
        // 队列按 id 接着放的那一批。
        let playable = LibrarySongScope(playableOnly: true)
        #expect(try catalog.songs(ids: ["rain-1"], scope: playable).isEmpty)
        let queued = LibrarySongScope(playableOnly: true, includesExcluded: true)
        #expect(try catalog.songs(ids: ["rain-1"], scope: queued).map(\.id) == ["rain-1"])
    }

    @Test("A folder playlist keeps its members while the folder is excluded and after it is included again")
    func folderPlaylistKeepsItsMembers() throws {
        let temporary = try Self.catalog(Self.untagged)
        let catalog = temporary.catalog
        let binding = PlaylistFolderBinding(nodeID: LibraryFolderNodeID(
            sourceID: "nas", kind: .folder, normalizedRelativePath: "/samples/rain"
        ))
        func members() throws -> [String]? {
            try FolderPlaylistMembershipPolicy.memberships(
                bindings: ["samples": binding], source: Self.nas, catalog: catalog, syncIndex: nil
            )["samples"]
        }
        #expect(try members() == ["rain-1", "rain-2"])
        try catalog.setGroupingConfiguration(Self.excluded)
        #expect(try members() == ["rain-1", "rain-2"], "a scan that ends now must not empty the playlist")
        try catalog.setGroupingConfiguration(Self.untagged)
        #expect(try members() == ["rain-1", "rain-2"])
    }

    // MARK: - Query plans

    @Test("The kind check is one index step, by-id reads keep the id index and counting stays inside an index")
    func plans() throws {
        let temporary = try Self.catalog(Self.excluded)
        let catalog = temporary.catalog
        try catalog.pool.write { db in try LibraryCatalogSchema.createDeferredIndexes(db) }
        try catalog.pool.read { db in
            func plan(_ sql: String, _ arguments: StatementArguments = []) throws -> [String] {
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: arguments).map { row -> String in row["detail"] }
            }
            let filter = try LibrarySongScope.visible.whereClause(in: db, filterOnly: true)
            #expect(filter.sql.contains(LibraryCatalog.shownSongTerm))
            let byID = try plan("SELECT s.id FROM song s WHERE s.id IN ('a', 'b', 'c') AND \(filter.sql)", filter.arguments)
            #expect(byID.contains { $0.contains("song_id") || $0.contains("sqlite_autoindex_song") }, "\(byID)")

            let exists = try plan("SELECT EXISTS (SELECT 1 FROM song WHERE kind = 5)")
            #expect(exists.contains { $0.hasPrefix("SEARCH song ") }, "\(exists)")

            let visible = try LibrarySongScope.visible.whereClause(in: db)
            let count = try plan("SELECT count(*) FROM song s WHERE \(visible.sql)", visible.arguments)
            #expect(count.contains { $0.hasPrefix("SCAN s USING COVERING INDEX") || $0.hasPrefix("SEARCH s USING COVERING INDEX") }, "\(count)")
        }
        try catalog.setGroupingConfiguration(Self.untagged)
        try catalog.pool.read { db in
            let sql = try LibrarySongScope.visible.whereClause(in: db).sql
            #expect(!sql.contains("kind"), "without excluded songs the statement is the one from before: \(sql)")
        }
    }

    /// 读标签选批、数还剩几首,一批批按行号走整库或一个源。条件里多了类别,也不能改走类别打头的索引:那样每一批都要把后面的整个库
    /// 另排一遍序。
    @Test("Walking the listed songs for tag reading stays in row order, for the whole library and for one source")
    func walksInRowOrder() throws {
        let temporary = try Self.catalog(Self.excluded)
        let statements = OSAllocatedUnfairLock(initialState: Set<String>())
        SlowStatementLogTesting.install(LibraryCatalogSlowStatementLog(threshold: 0) { _, _, sql in
            statements.withLock { _ = $0.insert(sql) }
        })
        defer { SlowStatementLogTesting.uninstall() }
        // 新开一份句柄:连接是在装上日志之后准备的,语句才抓得到。
        let traced = try LibraryCatalog(path: temporary.path)
        defer { traced.close() }
        try traced.forEachSongMaintenance(traced.everythingListed()) { _, _, _ in true }
        try traced.forEachSongMaintenance(traced.everythingListed(sourceID: "nas")) { _, _, _ in true }
        let walks = statements.withLock { $0 }.filter { $0.contains("JOIN songMaintenance") && $0.contains("kind IN (0,1,2,3,4,6)") }
        #expect(walks.count >= 2)
        for sql in walks {
            let plan = try traced.pool.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: [0, 100]).map { row -> String in row["detail"] }
            }
            #expect(!plan.contains { $0.contains("TEMP B-TREE") }, "\(plan)")
        }
        withExtendedLifetime(temporary) {}
    }
}
