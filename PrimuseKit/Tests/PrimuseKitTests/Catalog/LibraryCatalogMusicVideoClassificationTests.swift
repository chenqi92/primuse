import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// MV 页的曲风、地区在曲库目录上现算。
@Suite("Music video classification on the catalog")
struct LibraryCatalogMusicVideoClassificationTests {
    private static func song(
        _ id: String, _ title: String, _ artist: String?, genre: String? = nil, source: String = "source-a"
    ) -> Song {
        Song(id: id, title: title, albumTitle: "Album", artistName: artist, duration: 200, fileFormat: .flac,
             filePath: "/Music/\(id).flac", sourceID: source, genre: genre)
    }

    /// 扫描出来的独立 MV:歌名就是文件名,没有艺人、没有流派。
    private static func video(
        _ path: String, title: String? = nil, artist: String? = nil, genre: String? = nil, source: String = "source-a"
    ) -> Song {
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        var song = Song(id: path, title: title ?? stem, artistName: artist, duration: 0, fileFormat: .mp3,
                        filePath: path, sourceID: source, genre: genre)
        song.mvPath = path
        return song
    }

    private func classify(_ songs: [Song], disabling source: String? = nil) throws -> [String: MusicVideoClassification] {
        let temporary = try TemporaryCatalog()
        try temporary.catalog.apply(upserts: songs)
        if let source { try temporary.catalog.setSourceEnabled(false, sourceID: source) }
        return try temporary.catalog.musicVideoClassifications(rowids: temporary.catalog.musicVideoRowList().rowids)
    }

    @Test("A bare video takes the genre of the same song, whatever the file is called", arguments: [
        "/MV/周杰伦 - 双截棍.mkv", "/MV/周杰倫 Jay Chou【雙截棍 Nunchucks】Official MV.mp4", "/MV/双截棍-周杰伦-国语-流行.mpg", "/MV/周杰伦/双截棍.mkv",
        "/MV/周杰伦 双截棍.avi",
    ])
    func sameSong(_ path: String) throws {
        let found = try classify([
            Self.song("1", "双截棍 (Live)", "周杰伦", genre: "华语说唱"),
            Self.song("2", "双截棍", "别的歌手", genre: "Jazz"),
            Self.video(path),
        ])
        #expect(found.count == 1)
        // KTV 式的「-国语-流行」太笼统,让位给同一首歌的曲风。
        #expect(found[path]?.styles == [.hipHop])
        #expect(found[path]?.styleEvidence == .sameSong)
        #expect(found[path]?.region == .chinese)
    }

    @Test("Without the same song the artist's main genre decides")
    func artist() throws {
        let path = "/MV/五月天 - 派对动物.mkv"
        var songs = (0..<6).map { Self.song("r\($0)", "歌 \($0)", "五月天", genre: "Rock") }
        songs += (6..<9).map { Self.song("p\($0)", "歌 \($0)", "五月天", genre: "Mandopop") }
        let found = try #require(try classify(songs + [Self.video(path)])[path])
        #expect(found.styles == [.rock])
        #expect(found.styleEvidence == .artist)
        #expect(found.region == .chinese)
        #expect(found.regionEvidence == .artist)
    }

    @Test("Traditional and simplified spellings find the same artist")
    func traditionalArtist() throws {
        let path = "/MV/張學友 - 沒找到的歌.mkv"
        let found = try classify([Self.song("1", "吻别", "张学友", genre: "Cantopop"), Self.video(path)])
        #expect(found[path]?.region == .cantonese)
        #expect(found[path]?.styles == [.pop])
    }

    @Test("A fake genre from a downloader is ignored, a real one is kept")
    func ownTag() throws {
        let fake = "/MV/Eminem - Without Me.mp4"
        let real = "/MV/Somebody - Something.mp4"
        let found = try classify([
            Self.song("1", "Without Me", "Eminem", genre: "Hip-Hop/Rap"),
            Self.video(fake, title: "Eminem - Without Me (Official Music Video)", artist: "EminemMusic", genre: "Music"),
            Self.video(real, genre: "Country"),
        ])
        #expect(found[fake]?.styles == [.hipHop])
        #expect(found[fake]?.styleEvidence == .sameSong)
        #expect(found[real]?.styles == [.country])
        #expect(found[real]?.styleEvidence == .tag)
        #expect(found[real]?.region == nil)
    }

    @Test("Region: western from an artist whose titles are all in Latin letters, script as the last resort")
    func regions() throws {
        let western = "/MV/Taylor Swift - New Song.mkv"
        let unknown = "/MV/Nobody Known - Some Song.mkv"
        let korean = "/MV/누군가 - 노래.mkv"
        let cantonese = "/MV/陈奕迅 - 十年 (粤语版).mkv"
        var songs = ["Blank Space", "Love Story", "Style"].enumerated().map { Self.song("t\($0.offset)", $0.element, "Taylor Swift", genre: "Pop") }
        songs.append(Self.song("e", "十年", "陈奕迅", genre: "Mandopop"))
        let found = try classify(songs + [western, unknown, korean, cantonese].map { Self.video($0) })
        #expect(found[western]?.region == .western)
        #expect(found[western]?.styles == [.pop])
        #expect(found[unknown] == .unclassified)
        #expect(found[korean]?.region == .korean)
        #expect(found[korean]?.regionEvidence == .script)
        #expect(found[cantonese]?.region == .cantonese)
        #expect(found[cantonese]?.regionEvidence == .fileName)
    }

    @Test("Folders named after a genre or region help when nothing else does")
    func folders() throws {
        let path = "/MV/欧美/摇滚/Nobody Known - Some Song.mkv"
        let found = try #require(try classify([Self.video(path)])[path])
        #expect(found.styles == [.rock])
        #expect(found.styleEvidence == .folder)
        #expect(found.region == .western)
        #expect(found.regionEvidence == .folder)
    }

    @Test("An audio song with a video beside it uses its own genre")
    func sidecarVideo() throws {
        var song = Self.song("1", "晴天", "周杰伦", genre: "R&B; 华语")
        song.mvPath = "/Videos/晴天.mp4"
        let found = try classify([song, Self.song("2", "Other", "Other", genre: "Rock")])
        #expect(found == ["1": MusicVideoClassification(styles: [.rnb], styleEvidence: .tag, region: .chinese, regionEvidence: .tag)])
    }

    @Test("Songs of a disabled source and songs by unknown artists are no evidence")
    func hiddenEvidence() throws {
        let path = "/MV/Artist X - Title Y.mkv"
        let nameless = "/MV/nameless.mkv"
        let found = try classify([
            Self.song("1", "Title Y", "Artist X", genre: "Rock", source: "source-b"),
            Self.song("2", "Tune", nil, genre: "Jazz"),
            Self.video(path), Self.video(nameless),
        ], disabling: "source-b")
        #expect(found[path] == .unclassified)
        #expect(found[nameless] == .unclassified)
    }

    @Test("No lookup scans the song table")
    func plans() throws {
        final class Collected: @unchecked Sendable {
            private let lock = NSLock()
            private var items = Set<String>()
            func insert(_ sql: String) { lock.withLock { _ = items.insert(sql) } }
            var all: Set<String> { lock.withLock { items } }
        }
        let temporary = try TemporaryCatalog()
        try temporary.catalog.apply(upserts: (0..<50).map { Self.song("s\($0)", "歌 \($0)", "艺人 \($0 % 7)", genre: "Rock") }
            + [Self.video("/MV/艺人 3 - 歌 3.mkv"), Self.video("/MV/艺人 4 - 没有的歌.mkv")])
        let statements = Collected()
        SlowStatementLogTesting.install(LibraryCatalogSlowStatementLog(threshold: 0) { _, _, sql in statements.insert(sql) })
        defer { SlowStatementLogTesting.uninstall() }
        let traced = try LibraryCatalog(path: temporary.path)
        defer { traced.close() }
        let rowids = try traced.musicVideoRowList().rowids
        let before = statements.all
        let found = try traced.musicVideoClassifications(rowids: rowids)
        #expect(Set(found.values.map(\.styles)) == [[.rock]])

        let lookups = statements.all.subtracting(before).filter { $0.hasPrefix("SELECT") && $0.contains(" IN (?") }
        #expect(lookups.contains { $0.contains("matchKey IN (") })
        #expect(lookups.contains { $0.contains("songArtistLookup l JOIN song") })
        for sql in lookups {
            let arguments = StatementArguments(Array(repeating: DatabaseValue.null, count: sql.filter { $0 == "?" }.count))
            let detail = try traced.pool.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: arguments).map { $0["detail"] as String }
            }
            #expect(!detail.contains { $0 == "SCAN s" || $0.hasPrefix("SCAN s ") || $0.hasPrefix("SCAN l") }, "\(sql) => \(detail)")
        }
    }
}
