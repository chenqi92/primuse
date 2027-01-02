import Foundation
import Testing
@testable import PrimuseKit

/// 不分大小写的卷上 `/Mix/Live` 和 `/mix/live` 是同一个文件夹:删歌词、封面之前要找得到那边的歌,
/// 但浏览、按目录取歌仍只认原来的写法。
@Suite("LibraryCatalog respelled folders")
struct LibraryCatalogRespelledFoldersTests {
    private static func catalog(_ paths: [String], source: String = "nas") throws -> TemporaryCatalog {
        let temporary = try TemporaryCatalog()
        // 一首一首写:同一批里只差组合形式的两个文件夹会记成先来的那一个。
        for path in paths { try temporary.catalog.apply(upserts: [song(path, source: source)]) }
        return temporary
    }

    private static func song(_ path: String, source: String = "nas") -> Song {
        Song(id: "\(source):\(path)", title: path, fileFormat: .flac, filePath: path, sourceID: source)
    }

    private static func respelled(_ catalog: LibraryCatalog, _ folders: Set<String>) throws -> [String] {
        try catalog.songsInRespelledFolders(["nas": folders]).map(\.filePath)
    }

    @Test("Every level may differ in case, and nothing else is picked up")
    func findsTheOtherSpelling() throws {
        let temporary = try Self.catalog([
            "/Mix/Live/Track.flac", "/mix/live/track.mp3", "/MIX/Live/Other.flac",
            "/mix/live/Bonus/track.mp3", "/mix/track.mp3", "/mix/live 2/track.mp3", "/other/live/track.mp3",
        ])
        let catalog = temporary.catalog
        try catalog.apply(upserts: [Self.song("/mix/live/track.ogg", source: "other")])

        #expect(try Self.respelled(catalog, ["/Mix/Live"]) == ["/mix/live/track.mp3", "/MIX/Live/Other.flac"])
        #expect(try Self.respelled(catalog, ["/Mix/Live/"]) == ["/mix/live/track.mp3", "/MIX/Live/Other.flac"])
        #expect(try Self.respelled(catalog, ["/Mix"]) == ["/mix/track.mp3"])
        #expect(try Self.respelled(catalog, ["/other/live", "/", "/missing", ""]).isEmpty)
        #expect(try catalog.songsInRespelledFolders(["unknown": ["/Mix/Live"]]).isEmpty)
    }

    @Test("Folders already asked for are left out, whichever spellings are in the batch")
    func leavesOutRequestedFolders() throws {
        let temporary = try Self.catalog(["/Mix/Live/a.flac", "/mix/live/b.flac", "/mix/LIVE/c.flac"])
        #expect(try Self.respelled(temporary.catalog, ["/Mix/Live", "/mix/live"]) == ["/mix/LIVE/c.flac"])
    }

    @Test("Case and composition differ in any script, but accents still count")
    func unicodeSpellings() throws {
        let composed = "/Été/ЖИВОЙ/ΟΔΟΣ", decomposed = "/e\u{301}te\u{301}/живой/οδος"
        let temporary = try Self.catalog(["\(composed)/1.flac", "\(decomposed)/1.mp3", "/ete/живой/οδος/1.ogg"])
        #expect(try Self.respelled(temporary.catalog, [composed]).map { Array($0.utf8) } == [Array("\(decomposed)/1.mp3".utf8)])
        #expect(try Self.respelled(temporary.catalog, [decomposed]) == ["\(composed)/1.flac"])
    }

    @Test("Sidecar paths compare without case or composition, and only those")
    func comparisonPath() {
        let same = SourceFileDeletionPolicy.sidecarComparisonPath
        #expect(same("/Mix/Live/Track.lrc") == same("/mix/live/track.LRC"))
        #expect(same("/ÉTÉ/ЖИВОЙ.lrc") == same("/e\u{301}te\u{301}/живой.lrc"))
        #expect(same("/Café/1.lrc") != same("/Cafe/1.lrc"))
        #expect(same("/Mix/Live/Track.lrc") != same("/Mix/Live/Track .lrc"))
    }

    @Test("File identity compares bytes while lyrics and covers stay shared")
    func fileIdentityComparesBytes() {
        typealias FileKey = SourceFileDeletionPolicy.FileKey
        var composed = Self.song("/Café/Disc.flac"), decomposed = Self.song("/Cafe\u{301}/Disc.flac")
        (composed.id, composed.cueStartTime) = ("composed", 0)
        (decomposed.id, decomposed.cueStartTime) = ("decomposed", 0)
        #expect(composed.filePath == decomposed.filePath)
        #expect(FileKey(composed) != FileKey(decomposed))
        #expect(Set([composed, decomposed, composed].map(FileKey.init)).count == 2)
        #expect(SourceFileDeletionPolicy.wholeFileWarning(for: [composed, composed]) == .file(named: "Disc.flac"))
        #expect(SourceFileDeletionPolicy.wholeFileWarning(for: [composed, decomposed]) == .selectionIncludesSegments)
        #expect(SourceFileDeletionPolicy.sidecarComparisonPath(composed.filePath)
            == SourceFileDeletionPolicy.sidecarComparisonPath(decomposed.filePath))
    }

    @Test("A whole-file deletion finds exactly its own tracks, in one scan or two", arguments: [true, false], [true, false])
    func wholeFileDeletionStaysOnItsOwnFile(oneScan: Bool, composedFirst: Bool) throws {
        let composed = "/Café/Disc.flac", decomposed = "/Cafe\u{301}/Disc.flac"
        let tracks = (composedFirst ? [composed, decomposed] : [decomposed, composed]).flatMap { path in
            (0..<3).map { track in
                var song = Self.song(path)
                song.id = "\(path.utf8.count == composed.utf8.count ? "composed" : "decomposed")-\(track)"
                song.cueStartTime = Double(track) * 60
                return song
            }
        }
        let temporary = try TemporaryCatalog()
        if oneScan { try temporary.catalog.apply(upserts: tracks) } else { for track in tracks { try temporary.catalog.apply(upserts: [track]) } }
        for (name, path) in [("composed", composed), ("decomposed", decomposed)] {
            let folder = (path as NSString).deletingLastPathComponent
            let rows = try temporary.catalog.rowList(sourceID: "nas", directory: folder, recursive: false)
            let listed = try temporary.catalog.songs(rowids: rows.rowids) + temporary.catalog.songsInRespelledFolders(["nas": [folder]])
            #expect(listed.count == 6, "both spellings stay visible to the lyrics and cover check")
            let picked = try #require(tracks.first { $0.id == "\(name)-1" })
            let affected = SourceFileDeletionPolicy.affectedSongs(deleting: [picked], in: listed)
            #expect(Set(affected.map(\.id)) == ["\(name)-0", "\(name)-1", "\(name)-2"])
        }
    }

    @Test("Browsing and exact file lookups keep the stored spelling")
    func exactLookupsAreUnchanged() throws {
        let temporary = try Self.catalog(["/Café/a.flac", "/Cafe\u{301}/a.flac", "/café/a.flac"])
        let catalog = temporary.catalog
        for path in ["/Café", "/Cafe\u{301}", "/café"] {
            let rows = try catalog.rowList(sourceID: "nas", directory: path, recursive: false)
            #expect(try catalog.songs(rowids: rows.rowids).map { Array($0.filePath.utf8) } == [Array("\(path)/a.flac".utf8)])
            #expect(try catalog.rowList(sourceID: "nas", filePath: "\(path)/a.flac").rowids == rows.rowids)
            #expect(try Self.respelled(catalog, [path]).count == 2)
        }
    }
}
