import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// S7b:分组输入变了的整行替换在歌曲模型不在内存里时要读的几样 —— 交来 id 的行、几个专辑标题的全部行(跨源,库内顺序,
/// 带推断用的目录)、源的目录权威、第一署名歌数 —— 与目录的普通读法答案相同;同标题的那几行加上目录给的权威,推断出的
/// 专辑艺人与整库口径相同,逐首应有的专辑 id 与整库重新分组的纠正相同。
@Suite("Library catalog reads for regrouped rows", .serialized)
struct LibraryCatalogRegroupedRowsTests {
    static let unknownArtist = "Unknown Artist"

    private static func song(
        _ id: String, album: String?, artist: String?, albumArtist: String? = nil, path: String, source: String = "a",
        track: Int? = nil, year: Int? = nil
    ) -> Song {
        var song = Song(
            id: id, title: "T \(id)", albumTitle: album, artistName: artist, albumArtistName: albumArtist, trackNumber: track,
            duration: 100, fileFormat: .flac, filePath: path, sourceID: source, year: year,
            dateAdded: Date(timeIntervalSince1970: 1_700_000_000)
        )
        LibraryGroupingReference.fillDerivedIDs(&song, unknownArtist: unknownArtist)
        return song
    }

    /// 一个源两张同名专辑(两个目录,一张没有专辑艺人、多数署名一致),一个只有一个目录的源,一张跨源同名的,无专辑的行。
    private static func fixture() -> [Song] {
        [
            song("a1", album: "Blue", artist: "Ada", path: "/M/Ada/Blue/1.flac", track: 1),
            song("a2", album: "Blue", artist: "Ada", path: "/M/Ada/Blue/2.flac", track: 2),
            song("a3", album: "Blue", artist: "Ada feat. Bo", path: "/M/Ada/Blue/3.flac", track: 3),
            song("a4", album: " Blue ", artist: "Cy", albumArtist: "Cy", path: "/M/Cy/Blue/1.flac", track: 1),
            song("a5", album: "Red", artist: "Ada", path: "/M/Ada/Red/1.flac"),
            song("a6", album: nil, artist: "Ada", path: "/M/loose.flac"),
            song("b1", album: "Blue", artist: "Ada", path: "/flat/b1", source: "b"),
            song("b2", album: "Blue", artist: "Dee", albumArtist: "Ada", path: "/flat/b2", source: "b"),
            song("c1", album: "Green", artist: "Eve", path: "c1", source: "c"),
        ]
    }

    @Test("The version reads agree with the ordinary reads")
    func readsAgree() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let songs = Self.fixture()
        try catalog.apply(upserts: songs)
        let (read, _) = try catalog.readingOneVersion { version in
            (
                byID: try version.regroupRows(ids: ["a1", "a4", "b2", "missing"]),
                positions: try version.regroupPositions(ids: ["a1", "a4", "b2", "missing"]),
                blue: try version.regroupRows(albumTitles: ["Blue"]),
                capped: try version.regroupRows(albumTitles: ["Blue"], limit: 3),
                none: try version.regroupRows(albumTitles: ["  "]),
                authority: try version.directoryAuthoritativeSourceIDs(among: ["a", "b", "c", "nobody"]),
                counts: try version.primaryArtistSongCounts(artistIDs: [songs[0].artistID!, songs[3].artistID!, "nobody"])
            )
        }
        #expect(Set(read.byID.keys) == ["a1", "a4", "b2"])
        // 位置(不解整首)与整行读到的一致:行号、源、路径、第一署名、目录。
        #expect(Set(read.positions.keys) == ["a1", "a4", "b2"])
        for (id, row) in read.byID {
            let position = try #require(read.positions[id])
            #expect(position.rowid == row.rowid && position.sourceID == row.song.sourceID && position.filePath == row.song.filePath)
            #expect(position.artistID == row.song.artistID && position.directory == row.directory)
        }
        #expect(read.byID["a1"]?.song == (try catalog.songs(ids: ["a1"])).first)
        let blue = try #require(read.blue)
        #expect(blue.map(\.song.id) == ["a1", "a2", "a3", "a4", "b1", "b2"], "every source, the padded title too, library order")
        #expect(blue.map(\.song) == (try catalog.songs(ids: blue.map(\.song.id))))
        #expect(read.capped == nil, "more rows than the cap is not an answer")
        #expect(read.none?.isEmpty == true)
        // 目录:同一个文件夹同一个,不同文件夹不同。
        let directories = Dictionary(uniqueKeysWithValues: blue.map { ($0.song.id, $0.directory) })
        #expect(directories["a1"] != nil && directories["a1"] == directories["a2"])
        #expect(directories["a1"] != directories["a4"])
        #expect(read.authority == ["a"], "two directories in a, one in b and c")
        // 第一署名就是行上的 `artistID`(同一个解析)。
        let ada = try #require(songs[0].artistID)
        let cy = try #require(songs[3].artistID)
        #expect(read.counts == [ada: songs.filter { $0.artistID == ada }.count, cy: 1, "nobody": 0])
        #expect(read.counts[ada] ?? 0 >= 5)
    }

    @Test("Inference over the same-titled rows with the catalog's authority equals the whole-library inference")
    func scopedInferenceAgrees() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        var songs = Self.fixture()
        try catalog.apply(upserts: songs)
        // 一首改到 "Blue"(Ada 的目录里,署名换成别人):整库口径与「同标题的几行 + 目录的权威」口径推断相同。
        var edited = songs[4]
        edited.albumTitle = "Blue"
        edited.artistName = "Ada & Fay"
        let folders = AlbumArtistFolderIndex.empty
        let whole = LibraryGroupingReference.inferredAlbumArtists(for: [edited], among: songs, folders: folders)
        let (scope, _) = try catalog.readingOneVersion { version in
            (
                rows: try #require(try version.regroupRows(albumTitles: ["Blue", "Red"])),
                byID: try version.regroupRows(ids: [edited.id]),
                authority: try version.directoryAuthoritativeSourceIDs(among: ["a", "b"])
            )
        }
        var directories = Dictionary(uniqueKeysWithValues: scope.rows.map { ($0.song.id, $0.directory) })
        directories[edited.id] = scope.byID[edited.id]?.directory
        let scoped = LibraryGroupingReference.inferredAlbumArtists(
            for: [edited], among: scope.rows.map(\.song), configuration: .defaultValue, knownAuthority: scope.authority
        ) { AlbumArtistInferencePolicy.Track(song: $0, directory: directories[$0.id] ?? nil) }
        #expect(scoped == whole)

        // 应有的专辑 id:同标题的全部行(改过的那一行换上新值)与整库重新分组的纠正相同。
        songs[4] = edited
        let reference = LibraryGroupingReference.computeAlbumsAndArtists(songs: songs, folders: folders, unknownArtist: Self.unknownArtist)
        let blueRows = scope.rows.filter { $0.song.albumTitle?.trimmingCharacters(in: .whitespaces) == "Blue" } + [scope.byID[edited.id]!]
        let ordered = blueRows.map { row in row.song.id == edited.id ? LibraryCatalogRegroupRow(rowid: row.rowid, song: edited, directory: row.directory) : row }
            .sorted { $0.rowid < $1.rowid }
        let expected = LibraryGroupingReference.expectedAlbumIDs(
            songs: ordered.map(\.song),
            tracks: ordered.map { AlbumArtistInferencePolicy.Track(song: $0.song, directory: $0.directory) },
            directoryAuthoritativeSourceIDs: scope.authority, configuration: .defaultValue, unknownArtist: Self.unknownArtist
        )
        for (row, albumID) in zip(ordered, expected) {
            #expect(albumID == (reference.albumIDCorrections[row.song.id] ?? row.song.albumID), "\(row.song.id)")
        }
    }

    @Test("A write committed during the read is not seen")
    func oneVersion() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: Self.fixture())
        let (rows, _) = try catalog.readingOneVersion { version -> [LibraryCatalogRegroupRow]? in
            let first = try version.regroupRows(albumTitles: ["Blue"])
            let committed = DispatchSemaphore(value: 0)
            Thread {
                _ = try? catalog.apply(upserts: [Self.song("a9", album: "Blue", artist: "Ada", path: "/M/Ada/Blue/9.flac")])
                committed.signal()
            }.start()
            committed.wait()
            let second = try version.regroupRows(albumTitles: ["Blue"])
            #expect(first?.map(\.song.id) == second?.map(\.song.id))
            return second
        }
        #expect(rows?.contains { $0.song.id == "a9" } == false)
        #expect((try catalog.readingOneVersion { try $0.regroupRows(albumTitles: ["Blue"]) }).value?.contains { $0.song.id == "a9" } == true)
    }

    @Test("Folder-parent sources decode NULL inferenceDirectory as nil without trapping")
    func folderParentSourceWithNullInferenceDirectory() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setFolderParents(sourceID: "cloud", parents: ["fid-1": "folder-a"])
        try catalog.apply(upserts: [
            Self.song("c-mapped", album: "CloudAlbum", artist: "Ada", path: "fid-1", source: "cloud", track: 1),
            Self.song("c-unmapped", album: "CloudAlbum", artist: "Ada", path: "fid-2", source: "cloud", track: 2),
        ])

        let (read, _) = try catalog.readingOneVersion { version in
            (
                byID: try version.regroupRows(ids: ["c-mapped", "c-unmapped"]),
                positions: try version.regroupPositions(ids: ["c-mapped", "c-unmapped"]),
                byAlbum: try version.regroupRows(albumTitles: ["CloudAlbum"])
            )
        }

        #expect(read.byID["c-mapped"]?.directory == "folder-a")
        #expect(read.byID["c-unmapped"]?.directory == nil)
        #expect(read.positions["c-mapped"]?.directory == "folder-a")
        #expect(read.positions["c-unmapped"]?.directory == nil)
        let albumRows = try #require(read.byAlbum)
        #expect(albumRows.map(\.song.id) == ["c-mapped", "c-unmapped"])
        #expect(albumRows.map(\.directory) == ["folder-a", nil])
    }
}
