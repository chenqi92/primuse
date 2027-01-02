import Foundation
import Testing
@testable import PrimuseKit

/// S7f:走查问「这个源扫描开始时已有的歌」,由曲库目录作答(`ScanExistingSongs(catalog:)`,开始索引 + 按目录、按 id 现取)
/// 与按数组作答的答案相同;累积表在目录作答时只看 id、不取整首歌;读不出来时进目录、收尾时抛出。
@Suite("Scan start index on the catalog")
struct ScanStartIndexTests {
    private static let source = "nas"
    private static let directories = ["/Music", "/Music/Live", "/Music/Live/Disc 2", "/Music/陈试声", "/Other"]

    private static func library() -> [Song] {
        var rng = CatalogTestRandom(seed: 7)
        var songs: [Song] = []
        for index in 0..<240 {
            let directory = rng.pick(directories)
            let name = rng.chance(6) ? "dup.flac" : "\(index) Track.\(rng.pick(["flac", "mp3"]))"
            songs.append(Song(
                id: "existing-\(index)", title: "Track \(index)", fileFormat: rng.chance(50) ? .flac : .mp3,
                filePath: "\(directory)/\(name)", sourceID: rng.chance(90) ? source : "other"
            ))
        }
        for track in 1...3 {
            songs.append(Song(id: "cue-\(track)", title: "Cue \(track)", duration: 200, fileFormat: .flac,
                              filePath: "/Music/Live/image.flac", sourceID: source, cueSheetPath: "/Music/Live/image.cue",
                              cueStartTime: Double(track - 1) * 200, cueEndTime: Double(track) * 200))
        }
        for track in 1...2 {
            songs.append(Song(id: "sacd-\(track)", title: "SACD \(track)", duration: 180, fileFormat: .sacdISO,
                              filePath: "/Music/Album.iso", sourceID: source, cueSheetPath: "/Music/Album.iso",
                              cueStartTime: Double(track - 1) * 180, cueEndTime: Double(track) * 180, sacdTrackNumber: track))
        }
        songs.append(Song(id: "legacy", title: "Legacy", fileFormat: .flac, filePath: "legacy.flac", sourceID: source))
        return songs
    }

    /// 同 App 的读法:续扫带回来的行在前,目录里这个源的歌(去掉仅歌单的),最后本机删掉的分段。
    private static func startIndex(
        _ catalog: LibraryCatalog, excluded: Set<String>, resumed: [Song], hidden: [Song]
    ) throws -> ScanStartIndex {
        var start = ScanStartIndex(sourceID: source, matchesOriginalPaths: true)
        for song in resumed { start.append(song, isLibraryRow: false) }
        _ = try catalog.readingOneVersion { version in
            try version.forEachScanStartEntry(sourceID: source, excluding: excluded) { entry in
                start.append(id: entry.id, filePath: entry.filePath, isCueTrack: entry.isCueTrack,
                             isDiscImageTrack: entry.isDiscImageTrack, isLibraryRow: true)
                return true
            }
        }
        for song in hidden { start.append(song, isLibraryRow: false) }
        return start
    }

    @Test("A CUE image losing only some of its tracks is reported, a deleted one is not")
    func partlyRemovedCueImages() {
        var start = ScanStartIndex(sourceID: Self.source, matchesOriginalPaths: true)
        for song in Self.library() where song.sourceID == Self.source { start.append(song, isLibraryRow: true) }
        #expect(start.partlyRemovedCueImages(removing: []).isEmpty)
        #expect(start.partlyRemovedCueImages(removing: ["cue-1", "cue-2", "cue-3"]).isEmpty)
        #expect(start.partlyRemovedCueImages(removing: ["legacy"]).isEmpty)
        let images = start.partlyRemovedCueImages(removing: ["cue-3", "legacy", "sacd-1"])
        #expect(images.map(\.path) == ["/Music/Album.iso", "/Music/Live/image.flac"])
        #expect(images.map(\.removed) == [1, 1])
        #expect(images.map(\.kept) == [1, 2])
    }

    @Test("The catalog answers every start-of-scan question like the array")
    func catalogMatchesArray() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let songs = Self.library()
        try catalog.apply(upserts: songs)
        let sourceSongs = songs.filter { $0.sourceID == Self.source }
        let excluded = Set(sourceSongs.prefix(3).map(\.id))
        var resumed = sourceSongs[10]
        resumed.title = "Resumed"
        resumed.filePath = "/Music/Live/resumed.flac"
        let hidden = Song(id: "hidden", title: "Hidden", fileFormat: .flac, filePath: "/Music/Live/hidden.flac", sourceID: Self.source)
        // 路上的一笔写(目录还没确认):改了一首、删了一首。数组那边就是改完的样子。
        let writes = LibraryPendingSongWrites()
        var edited = sourceSongs[20]
        edited.title = "Edited in flight"
        writes.record(upserts: [edited], deletingIDs: [sourceSongs[21].id])
        let liveSource = sourceSongs.filter { !excluded.contains($0.id) && $0.id != sourceSongs[21].id }
            .map { $0.id == edited.id ? edited : $0 }
        let resumedIDs: Set<String> = [resumed.id]
        let array = [resumed] + (liveSource + [hidden]).filter { !resumedIDs.contains($0.id) }
        let arrayLookup = ScanExistingSongs(array, sourceID: Self.source, matchesOriginalPaths: true)

        // App 取开始索引时叠上路上的写:路上删掉的不进索引(这里直接跳过它)。
        let start = try Self.startIndex(catalog, excluded: excluded.union([sourceSongs[21].id]), resumed: [resumed], hidden: [hidden])
        let fromCatalog = ScanExistingSongsFromCatalog(start: start, overrides: [resumed, hidden], catalog: catalog, pendingWrites: writes)
        let catalogLookup = ScanExistingSongs(catalog: fromCatalog)

        #expect(catalogLookup.count == arrayLookup.count)
        var catalogPaths: [String] = []
        catalogLookup.forEachStartPath { catalogPaths.append($0) }
        var arrayPaths: [String] = []
        arrayLookup.forEachStartPath { arrayPaths.append($0) }
        #expect(catalogPaths == arrayPaths)
        for directory in Self.directories {
            try catalogLookup.prepareDirectory(directory)
            #expect(catalogLookup.songIDs(under: directory) { $0.hasPrefix(directory + "/") }
                    == arrayLookup.songIDs(under: directory) { $0.hasPrefix(directory + "/") })
            for song in songs + [resumed, hidden, edited] {
                #expect(catalogLookup[song.id] == arrayLookup[song.id], "song \(song.id) in \(directory)")
            }
        }
        for id in ["missing"] + excluded { #expect(catalogLookup[id] == nil && arrayLookup[id] == nil) }
        let paths = Set(songs.map(\.filePath) + [resumed.filePath, hidden.filePath, "/Music/none.flac"])
        for path in paths.sorted() {
            #expect(catalogLookup.songID(forOriginalPath: path) == arrayLookup.songID(forOriginalPath: path), "path \(path)")
            #expect(catalogLookup.discTracks(atPath: path) == arrayLookup.discTracks(atPath: path), "disc \(path)")
        }
        for song in songs { #expect(catalogLookup.originalFilePath(forID: song.id) == arrayLookup.originalFilePath(forID: song.id)) }

        // 走查改了几行:按 id 取改过的,「原」字头的仍按开始时答。
        var moved = sourceSongs[30]
        moved.filePath = "/Music/Moved/\(moved.id).flac"
        let added = Song(id: "added", title: "Added", fileFormat: .flac, filePath: sourceSongs[31].filePath, sourceID: Self.source)
        for song in [moved, added] {
            catalogLookup.update(song)
            arrayLookup.update(song)
        }
        try catalog.apply(upserts: [moved, added])
        #expect(catalogLookup[moved.id] == moved && catalogLookup[added.id] == added)
        #expect(catalogLookup.originalFilePath(forID: moved.id) == sourceSongs[30].filePath)
        #expect(catalogLookup.songID(forOriginalPath: moved.filePath) == arrayLookup.songID(forOriginalPath: moved.filePath))
        try catalogLookup.compareTerminalDeletions(encountered: [])
        #expect(fromCatalog.failure == nil)
        // 进了目录之后问这个目录里的行不再点查(目录那一次就取来了)。
        try catalogLookup.prepareDirectory("/Music/Live")
        let reads = fromCatalog.pointReads
        for song in liveSource where (song.filePath as NSString).deletingLastPathComponent == "/Music/Live" && song.id != resumed.id {
            _ = catalogLookup[song.id]
        }
        #expect(fromCatalog.pointReads == reads, "rows of the directory came with it")
    }

    /// 网盘的路径只是一个文件 ID,看不出在哪个文件夹;同步索引丢了的时候,整轨的分轨只能按开始索引找回来。
    @Test("CUE tracks are found by their image's path whether or not it names a folder")
    func cueTracksByPath() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        func disc(_ prefix: String, image: String, sheet: String) -> [Song] {
            (1...3).map { track in
                Song(id: "\(prefix)-\(track)", title: "Sample \(track)", fileFormat: .wav, filePath: image, sourceID: Self.source,
                     cueSheetPath: sheet, cueStartTime: Double(track - 1) * 200)
            }
        }
        let byID = disc("id", image: "5501234", sheet: "5501235"), byPath = disc("path", image: "/Music/a.wav", sheet: "/Music/a.cue")
        let whole = Song(id: "whole", title: "Whole", fileFormat: .wav, filePath: "5509999", sourceID: Self.source)
        let resumed = disc("resumed", image: "5507777", sheet: "5507778")
        try catalog.apply(upserts: byID + byPath + [whole])
        let start = try Self.startIndex(catalog, excluded: [], resumed: resumed, hidden: [])
        let fromCatalog = ScanExistingSongsFromCatalog(start: start, overrides: resumed, catalog: catalog, pendingWrites: LibraryPendingSongWrites())
        let lookup = ScanExistingSongs(catalog: fromCatalog)
        let array = ScanExistingSongs(resumed + byID + byPath + [whole], sourceID: Self.source, matchesOriginalPaths: true)
        try lookup.prepareDirectory("folder-9")
        let answers: [(path: String, tracks: [Song])] = [
            ("5501234", byID), ("/Music/a.wav", byPath), ("5507777", resumed), ("5509999", []), ("none", []),
        ]
        for (path, expected) in answers {
            #expect(lookup.cueTracks(atPath: path, sourceID: Self.source).map(\.id) == expected.map(\.id), "\(path)")
            #expect(array.cueTracks(atPath: path, sourceID: Self.source).map(\.id) == expected.map(\.id), "\(path)")
        }
        // 走进文件夹以后预读到的行不再点查。
        try lookup.prepareDirectory("/Music")
        let reads = fromCatalog.pointReads
        #expect(lookup.cueTracks(atPath: "/Music/a.wav", sourceID: Self.source).count == 3)
        #expect(fromCatalog.pointReads == reads)
        // 走查把整张盘挪了路径,之后按新路径找。
        for var track in byID {
            track.filePath = "5508888"
            fromCatalog.overrideStartState(track)
        }
        #expect(lookup.cueTracks(atPath: "5508888", sourceID: Self.source).map(\.id) == byID.map(\.id))
        #expect(lookup.cueTracks(atPath: "5501234", sourceID: Self.source).isEmpty)
    }

    @Test("Root repairs before the walk count as the start state")
    func rootRepairs() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let legacy = Song(id: "legacy", title: "Legacy", fileFormat: .flac, filePath: "legacy.flac", sourceID: Self.source)
        let blocked = Song(id: "blocked", title: "Blocked", fileFormat: .flac, filePath: "blocked.flac", sourceID: Self.source)
        let occupant = Song(id: "occupant", title: "Occupant", fileFormat: .flac, filePath: "/Root/blocked.flac", sourceID: Self.source)
        try catalog.apply(upserts: [legacy, blocked, occupant])
        let start = try Self.startIndex(catalog, excluded: [], resumed: [], hidden: [])
        let fromCatalog = ScanExistingSongsFromCatalog(start: start, overrides: [], catalog: catalog, pendingWrites: LibraryPendingSongWrites())
        var repairedIDs: [String] = []
        _ = SourceFileMovePlan.repairingLegacyRootMoves(in: fromCatalog.rootRepairInput(root: "/Root"), root: "/Root") {
            repairedIDs.append($0.id)
            fromCatalog.overrideStartState($0)
        }
        var arrayRepaired: [String] = []
        _ = SourceFileMovePlan.repairingLegacyRootMoves(in: [legacy, blocked, occupant], root: "/Root") { arrayRepaired.append($0.id) }
        #expect(repairedIDs == arrayRepaired)
        #expect(repairedIDs == ["legacy"], "a target path already taken blocks the repair")
        let lookup = ScanExistingSongs(catalog: fromCatalog)
        #expect(lookup.songID(forOriginalPath: "/Root/legacy.flac") == "legacy")
        #expect(lookup.songID(forOriginalPath: "legacy.flac") == nil)
        #expect(lookup["legacy"]?.filePath == "/Root/legacy.flac")
        #expect(fromCatalog.rootRepairInput(root: nil).isEmpty)
    }

    @Test("The accumulator counts and finds rows by id without reading whole rows")
    func accumulatorOnTheCatalog() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let songs = (0..<50).map { Song(id: "a\($0)", title: "A", fileFormat: .flac, filePath: "/Music/a\($0).flac", sourceID: Self.source) }
        try catalog.apply(upserts: songs)
        let start = try Self.startIndex(catalog, excluded: [], resumed: [], hidden: [])
        let fromCatalog = ScanExistingSongsFromCatalog(start: start, overrides: [], catalog: catalog, pendingWrites: LibraryPendingSongWrites())
        let lookup = ScanExistingSongs(catalog: fromCatalog)
        var accumulator = ScanSongAccumulator(catalog: lookup)
        let new = Song(id: "new", title: "New", fileFormat: .flac, filePath: "/Music/new.flac", sourceID: Self.source)
        accumulator.append(new)
        lookup.update(new)
        #expect(accumulator.count == 51)
        #expect(accumulator.index(ofID: "a7") == 7)
        #expect(accumulator.index(ofID: "new") == 50)
        #expect(accumulator.index(ofID: "nope") == nil)
        #expect(accumulator.countIDs(in: ["a1", "a2", "new", "nope"]) == 3)
        #expect(fromCatalog.pointReads == 0, "counting and finding by id read no rows")
        #expect(accumulator[7] == songs[7])
        #expect(accumulator[50] == new)
        // 数组那一版同样的问题答案相同。
        var array = ScanSongAccumulator(songs)
        array.append(new)
        #expect(array.countIDs(in: ["a1", "a2", "new", "nope"]) == 3)
        #expect(array.index(ofID: "a7") == 7)
    }

    @Test("A read that fails is reported when the walk enters the next directory and at its end")
    func failuresSurface() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: [Song(id: "x", title: "X", fileFormat: .flac, filePath: "/Music/x.flac", sourceID: Self.source)])
        let start = try Self.startIndex(catalog, excluded: [], resumed: [], hidden: [])
        let writes = LibraryPendingSongWrites()
        let fromCatalog = ScanExistingSongsFromCatalog(start: start, overrides: [], catalog: catalog, pendingWrites: writes)
        let lookup = ScanExistingSongs(catalog: fromCatalog)
        writes.suspend()
        #expect(lookup["x"] == nil)
        #expect(fromCatalog.failure != nil)
        #expect(throws: (any Error).self) { try lookup.prepareDirectory("/Music") }
        #expect(throws: (any Error).self) { try lookup.compareTerminalDeletions(encountered: ["x"]) }
    }

    /// 只差 Unicode 写法的两个文件在按路径认歌时是同一个路径,谁都不认;按字节认得出各自的那一首。
    @Test("a byte-exact path lookup tells Unicode twins apart")
    func exactPathTellsTwinsApart() {
        let nfc = "/Music/caf\u{E9}.flac", nfd = "/Music/cafe\u{301}.flac"
        let rows = [("moved", nfd), ("new", nfc), ("plain", "/Music/a.flac"), ("dup-1", "/Music/dup.flac"), ("dup-2", "/Music/dup.flac")].map {
            Song(id: $0.0, title: $0.0, fileFormat: .flac, filePath: $0.1, sourceID: Self.source)
        }
        var index = ScanStartIndex(sourceID: Self.source, matchesOriginalPaths: true)
        for song in rows { index.append(song, isLibraryRow: true) }
        let array = ScanExistingSongs(rows, sourceID: Self.source, matchesOriginalPaths: true)
        #expect(index.songID(forOriginalPath: nfc) == nil && array.songID(forOriginalPath: nfc) == nil)
        for lookup in [{ index.songID(forExactPath: $0) }, { array.songID(forExactPath: $0) }] as [(String) -> String?] {
            #expect(lookup(nfd) == "moved")
            #expect(lookup(nfc) == "new")
            #expect(lookup("/Music/a.flac") == "plain")
            #expect(lookup("/Music/dup.flac") == nil)
            #expect(lookup("/Music/none.flac") == nil)
        }
        // 其中一首改了路径:剩下的那一首按路径又认得出,按字节只认它自己的写法。
        index.overridePath(id: "new", filePath: "/Music/elsewhere.flac")
        #expect(index.songID(forOriginalPath: nfc) == "moved")
        #expect(index.songID(forExactPath: nfc) == nil)
        #expect(index.songID(forExactPath: nfd) == "moved")
        #expect(index.songID(forExactPath: "/Music/elsewhere.flac") == "new")
    }

    /// 服务器换了写法,走查把这首的路径改成新的:`String` 看不出变化,也要记下来。
    @Test("a spelling-only override replaces the stored path")
    func spellingOnlyOverrideIsRecorded() {
        let nfc = "/Music/caf\u{E9}.flac", nfd = "/Music/cafe\u{301}.flac"
        var index = ScanStartIndex(sourceID: Self.source, matchesOriginalPaths: true)
        index.append(Song(id: "one", title: "One", fileFormat: .flac, filePath: nfc, sourceID: Self.source), isLibraryRow: true)
        index.overridePath(id: "one", filePath: nfd)
        #expect(index.originalFilePath(forID: "one").map { Array($0.utf8) } == Array(nfd.utf8))
        #expect(index.songID(forExactPath: nfd) == "one")
        #expect(index.songID(forExactPath: nfc) == nil)
        #expect(index.songID(forOriginalPath: nfc) == "one")
    }

    /// 只差大小写或 Unicode 写法的几个文件,平常的键是同一个;各自的键在索引里分得开。
    @Test("twin files get keys that stay apart in the index")
    func twinKeysStayApart() {
        let paths = ["/Music/caf\u{E9}.flac", "/Music/cafe\u{301}.flac", "/Music/CAF\u{C9}.flac"]
        #expect(Set(paths.map(SourceSyncPathKey.plain)) == ["path:/music/caf\u{E9}.flac"])
        var index = SourceSyncIndex()
        for (number, path) in paths.enumerated() {
            let key = SourceSyncPathKey.distinct(path)
            index[key] = SourceSyncIndexedItem(stableKey: key, path: path, parentPath: "/Music", isDirectory: false,
                                               songIDs: ["song-\(number)"], size: 8, modifiedDate: nil, revision: nil)
        }
        #expect(index.count == paths.count)
        for (number, path) in paths.enumerated() {
            #expect(index[SourceSyncPathKey.distinct(path)]?.songIDs == ["song-\(number)"])
        }
    }
}
