import Foundation
import Testing
@testable import PrimuseKit

/// S7e:服务端同步在歌曲模型不在内存里时用的三种流式读法,与目录的整首读法给出同样的行、同样的值、同样的先后:
/// 一个源的 (id, 路径, CUE 标志)、书架分书的 (路径, 书)、可见音乐的 (id, 标题, 艺人, 流派, 年份)。
@Suite("Library catalog streams for server sync", .serialized)
struct LibraryCatalogServerSyncTests {
    private static func generatedCatalog(seed: UInt64, count: Int = 400) throws -> (TemporaryCatalog, [Song]) {
        var rng = CatalogTestRandom(seed: seed)
        let temporary = try TemporaryCatalog()
        let configuration = LibraryGroupingConfiguration(unknownArtist: LibraryGroupingDifferentialTests.unknownArtist)
        try temporary.catalog.setGroupingConfiguration(configuration)
        var songs = (0..<count).map {
            LibraryGroupingDifferentialTests.makeSong(&rng, serial: $0, configuration: configuration)
        }
        // 路径里带 NUL 的一行:目录列里存成 U+FFFD,原值在 extra 里。
        songs.append(Song(id: "nul", title: "Nul", duration: 10, fileFormat: .mp3, filePath: "/songs/a\u{0}b.mp3", sourceID: "server"))
        try temporary.catalog.apply(upserts: songs)
        try temporary.catalog.setSourceEnabled(false, sourceID: "smb")
        return (temporary, songs)
    }

    @Test("A source's ids, paths and CUE flags agree with whole rows, in library order", arguments: [5, 17] as [UInt64])
    func pathsAndCueFlags(seed: UInt64) throws {
        let (temporary, _) = try Self.generatedCatalog(seed: seed)
        let catalog = temporary.catalog
        var sawCue = false
        for source in LibraryGroupingDifferentialTests.sources {
            var streamed: [String] = []
            try catalog.forEachSongPathAndCueFlag(.source(source)) { id, filePath, isCueTrack in
                streamed.append("\(id) \(filePath) \(isCueTrack)")
                sawCue = sawCue || isCueTrack
                return true
            }
            var whole: [String] = []
            try catalog.forEachSong(.source(source)) { _, song in
                whole.append("\(song.id) \(song.filePath) \(song.isCueTrack)")
                return true
            }
            #expect(streamed == whole, "source \(source), the disabled one included")
        }
        #expect(sawCue, "the generator makes CUE tracks")
        var nul: [String] = []
        try catalog.forEachSongPathAndCueFlag(.source("server")) { id, filePath, _ in
            if id == "nul" { nul.append(filePath) }
            return true
        }
        #expect(nul == ["/songs/a\u{0}b.mp3"], "the original path, not the column's replacement character")
        var first: [String] = []
        try catalog.forEachSongPathAndCueFlag(.source("nas")) { id, _, _ in
            first.append(id)
            return first.count < 3
        }
        #expect(first.count == min(3, (try catalog.songIDSet(.source("nas"))).count), "stops when asked")
    }

    @Test("The streamed shelf assignments equal spokenWordBookAssignments", arguments: [3, 11] as [UInt64])
    func shelfAssignments(seed: UInt64) throws {
        let (temporary, _) = try Self.generatedCatalog(seed: seed, count: 500)
        let catalog = temporary.catalog
        var total = 0
        for source in LibraryGroupingDifferentialTests.sources + ["missing"] {
            var streamed: [String] = []
            try catalog.forEachSpokenWordBookAssignment(sourceID: source) { filePath, bookID in
                streamed.append("\(filePath) \(bookID)")
                return true
            }
            let whole = try catalog.spokenWordBookAssignments(sourceID: source).map { "\($0.filePath) \($0.bookID)" }
            #expect(streamed == whole, "source \(source)")
            total += whole.count
        }
        #expect(total > 0, "the generator puts spoken-word items on the shelf")
    }

    @Test("The visible-music taste fields equal the whole visible-music rows, and stop when cancelled")
    func tasteFields() throws {
        let (temporary, _) = try Self.generatedCatalog(seed: 23, count: 1_200)
        let catalog = temporary.catalog
        var streamed: [String] = []
        let complete = try catalog.forEachVisibleMusicTasteFields { id, title, artist, genre, year in
            streamed.append("\(id)|\(title)|\(artist ?? "-")|\(genre ?? "-")|\(year.map(String.init) ?? "-")")
        }
        #expect(complete)
        var whole: [String] = []
        try catalog.forEachSong(.visibleMusic) { _, song in
            whole.append("\(song.id)|\(song.title)|\(song.artistName ?? "-")|\(song.genre ?? "-")|\(song.year.map(String.init) ?? "-")")
            return true
        }
        #expect(!whole.isEmpty)
        #expect(streamed == whole)
        var seen = 0
        let cancelled = try catalog.forEachVisibleMusicTasteFields(isCancelled: { true }) { _, _, _, _, _ in seen += 1 }
        #expect(!cancelled, "a cancelled stream says it is incomplete")
        #expect(seen < whole.count)
    }

    @Test("The path-only stream-descriptor check answers like the song's")
    func streamDescriptorPaths() {
        let expected = ["/x/a.strm": true, "/x/a.STRM/": true, "radio.strm": true, "a.strm.mp3": false, "/songs/1": false, "": false]
        for (path, isDescriptor) in expected {
            let song = Song(id: path, title: "t", fileFormat: .mp3, filePath: path, sourceID: "s")
            #expect(Song.isStreamDescriptor(filePath: path) == isDescriptor, "\(path)")
            #expect(song.isStreamDescriptor == isDescriptor, "\(path)")
        }
    }
}
