import Foundation
import GRDB
@testable import PrimuseKit

enum CatalogSongFactory {
    static let words = [
        "Love", "night", "Moon", "Ångström", "Élan", "über", "Zebra", "apple", "Apple", "APPLE", "10", "2",
        "某首歌", "纸船", "灯塔", "晚风", "北京", "河岸灯", "예시곡", "さくら", "カタカナ", "Москва", "شمس",
        "😀", "Testora", "Ｆｕｌｌ", "e\u{301}", "\u{E9}", "file10", "file2", "  padded ", "", "intro", "Intro",
    ]
    static let artists = [
        "陈试声", "Nora Sample", "AC/DC", "A/B", "林小测;王样例", "Testora", "testora", "Various Artists",
        "王样例 / 孙示英", "Ólöf Testdóttir", "", "  ", "李样盛、林测莲", "The Mock Quartet", "試野龍一",
    ]
    static let genres = ["Pop", "Rock", "Audiobook", "有声书", "相声", "Jazz; Blues", "Ambient", "Podcast", ""]
    static let formats = AudioFormat.allCases

    static func text(_ rng: inout CatalogTestRandom, allowNUL: Bool = false) -> String {
        var parts: [String] = []
        for _ in 0..<rng.int(1...3) { parts.append(rng.pick(words)) }
        var value = parts.joined(separator: rng.pick([" ", "", "-", "·"]))
        if allowNUL, rng.chance(8) { value += "\0tail" }
        return value
    }

    static func optionalText(_ rng: inout CatalogTestRandom, _ percent: Int, allowNUL: Bool = false) -> String? {
        rng.maybe(percent) { text(&$0, allowNUL: allowNUL) }
    }

    /// 罕见与极端整数:Int32 哨兵值、超出 Int32 的值都会走溢出存储。
    static func number(_ rng: inout CatalogTestRandom, _ percent: Int) -> Int? {
        rng.maybe(percent) { rng in
            rng.pick([
                rng.int(0...30), rng.int(1...2_000), rng.int(-5...5), Int(Int32.min), Int(Int32.min) + 1,
                Int(Int32.max), Int(Int32.max) + 7, Int.max, Int.min, rng.int(1990...2026),
            ])
        }
    }

    static func double(_ rng: inout CatalogTestRandom, exotic: Bool) -> Double {
        if exotic, rng.chance(15) {
            return rng.pick([
                Double.nan, -Double.nan, Double(bitPattern: 0x7FF8_0000_0000_1234), -0.0, Double.infinity,
                -Double.infinity, Double.leastNonzeroMagnitude, Double.greatestFiniteMagnitude,
            ])
        }
        return Double(rng.int(-2_000_000...2_000_000)) / Double(rng.pick([1, 3, 7, 1_000, 1_024]))
    }

    static func date(_ rng: inout CatalogTestRandom, exotic: Bool) -> Date {
        Date(timeIntervalSinceReferenceDate: exotic ? double(&rng, exotic: true) : Double(rng.int(0...900_000_000)) + Double(rng.int(0...999)) / 1_000)
    }

    /// 覆盖 `Song` 的每个字段。`exotic` 打开 NaN/-0.0/无穷与 NUL 字符(JSON 编码不了这些值)。
    static func randomSong(_ rng: inout CatalogTestRandom, index: Int, exotic: Bool) -> Song {
        let sourceID = rng.pick(["src-smb", "src-nas", "primuse.appleMusic.system", "src-サーバ", "src-webdav"])
        let directory = rng.pick(["Music/某首歌", "Music/Testora/1991", "", "a//b", "/abs/path", "nfs::server/x"])
        let fileName = "\(rng.int(1...20)) \(text(&rng)).\(rng.pick(["flac", "mp3", "m4a", "m4b", "iso", "mkv"]))"
        let filePath = rng.chance(5) ? "" : (rng.chance(5) ? "https://host/stream/\(index).mp3" : "\(directory)/\(fileName)")
        let duration = exotic && rng.chance(10) ? double(&rng, exotic: true) : Double(rng.int(0...600_000)) / 1_000
        var song = Song(
            id: exotic && rng.chance(5) ? "id-\(index)-e\u{301}" : String(format: "%016llx-%d", rng.next(), index),
            title: text(&rng, allowNUL: exotic),
            albumID: optionalText(&rng, 60),
            artistID: optionalText(&rng, 60),
            albumTitle: optionalText(&rng, 80, allowNUL: exotic),
            artistName: rng.maybe(85) { $0.pick(artists) },
            sourceArtistNames: rng.maybe(20) { rng in (0..<rng.int(0...3)).map { _ in rng.pick(artists) } },
            albumArtistName: rng.maybe(50) { $0.pick(artists) },
            trackNumber: number(&rng, 80),
            discNumber: number(&rng, 40),
            duration: duration,
            fileFormat: rng.pick(formats),
            filePath: filePath,
            sourceID: sourceID,
            fileSize: Int64(rng.int(0...Int(Int32.max))) * Int64(rng.int(1...4)),
            bitRate: number(&rng, 50),
            sampleRate: number(&rng, 50),
            bitDepth: number(&rng, 50),
            genre: rng.maybe(60) { $0.pick(genres) },
            year: number(&rng, 60),
            lastModified: rng.maybe(70) { date(&$0, exotic: exotic) },
            dateAdded: date(&rng, exotic: exotic),
            serverPlayCount: number(&rng, 30),
            coverArtFileName: optionalText(&rng, 40, allowNUL: exotic),
            artistArtworkFileName: optionalText(&rng, 15),
            lyricsFileName: optionalText(&rng, 30),
            mvPath: rng.maybe(15) { rng in rng.pick([filePath, "mv/\(index).mp4", "stem.vocals.flac", ""]) },
            replayGainTrackGain: rng.maybe(30) { double(&$0, exotic: exotic) },
            replayGainTrackPeak: rng.maybe(30) { double(&$0, exotic: exotic) },
            replayGainAlbumGain: rng.maybe(20) { double(&$0, exotic: exotic) },
            replayGainAlbumPeak: rng.maybe(20) { double(&$0, exotic: exotic) },
            cueSheetPath: rng.maybe(10) { rng in rng.pick(["\(directory)/album.cue", "/fnmusic/cue/1", ""]) },
            cueStartTime: rng.maybe(10) { double(&$0, exotic: exotic) },
            cueEndTime: rng.maybe(10) { double(&$0, exotic: exotic) },
            sacdTrackNumber: rng.maybe(5) { $0.int(-3...99) },
            isoAudioTrack: rng.maybe(5) { rng in
                ISOAudioTrack(
                    kind: rng.chance(50) ? .file : .dvdAudio, path: text(&rng), title: number(&rng, 50),
                    track: number(&rng, 50), format: rng.pick(formats), byteCount: Int64(rng.int(0...1_000_000)),
                    sampleRate: number(&rng, 50), bitDepth: number(&rng, 50),
                    duration: rng.maybe(50) { double(&$0, exotic: false) },
                    albumTitle: optionalText(&rng, 50), albumArtist: optionalText(&rng, 50)
                )
            },
            revision: optionalText(&rng, 30),
            titlePinyin: optionalText(&rng, 5),
            artistPinyin: optionalText(&rng, 5),
            albumPinyin: optionalText(&rng, 5),
            lyricsText: rng.maybe(20) { rng in (0..<rng.int(0...30)).map { _ in text(&rng) }.joined(separator: "\n") },
            userMetadataEditedAt: rng.maybe(10) { date(&$0, exotic: exotic) },
            audioVariants: rng.maybe(10) { rng in (0..<rng.int(0...4)).map { _ in rng.pick(AudioVariant.allCases) } },
            serverLibraryID: optionalText(&rng, 15),
            audioCodec: rng.maybe(30) { $0.pick(formats) },
            effectiveBitDepth: number(&rng, 20),
            serverDateAdded: rng.maybe(30) { date(&$0, exotic: exotic) },
            serverAlbumDateAdded: rng.maybe(15) { date(&$0, exotic: exotic) },
            contentMetadata: rng.maybe(30) { rng in
                var content = SongContentMetadata(
                    iTunesAdvisory: number(&rng, 30),
                    copyright: optionalText(&rng, 30),
                    isFileInspectionComplete: rng.chance(50),
                    releaseType: rng.maybe(30) { $0.pick(["album", "single", "ep", "compilation"]) },
                    embeddedChapterCount: rng.maybe(30) { $0.int(-2...40) },
                    embeddedMediaTracks: rng.maybe(30) { rng in
                        EmbeddedMediaTrackInventory(
                            audioTracks: (0..<rng.int(0...3)).map { ordinal in
                                .init(ordinal: ordinal, name: optionalText(&rng, 50),
                                      stemName: rng.maybe(30) { $0.pick(["vocals", "drums", "bass"]) },
                                      isDefault: rng.chance(50))
                            },
                            hasVideo: rng.chance(30)
                        )
                    }
                )
                // 直接赋值的字段不经初始化方法的规范化,也要原样往返。
                if rng.chance(20) { content.copyright = "  untrimmed  " }
                if rng.chance(10) { content.embeddedChapterCount = -4 }
                return content
            },
            serverCatalogAlbum: rng.maybe(15) { rng in
                ServerCatalogAlbumReference(id: "al-\(rng.int(0...50))", taggedArtist: rng.maybe(50) { $0.pick(artists) })
            },
            isExternal: rng.maybe(10) { $0.chance(50) },
            serverFilePath: rng.maybe(20) { rng in
                rng.pick(["/music/\(index).flac", "//srv/share/a.flac", "C:\\Music\\x.mp3", "//a//b.flac", "x.flac"])
            }
        )
        if rng.chance(5) {
            song.appliedPlaybackRange = AppliedSongPlaybackRange(start: 1, end: 10, songDuration: song.duration)
            song.duration = 10
        }
        return song
    }
}

/// 临时目录里的目录文件,用完删掉。
final class TemporaryCatalog {
    let directory: URL
    let catalog: LibraryCatalog

    init(locale: Locale = .current) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalog-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        catalog = try LibraryCatalog(path: directory.appendingPathComponent("library-catalog.sqlite").path, locale: locale)
    }

    var path: String { catalog.path }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// 进程里共用的慢语句日志在测试里的装卸。Swift Testing 的 `.serialized` 只管一个套件之内,不同套件照样并行:
/// 一个套件卸掉(或换掉)日志时,另一个套件正在开目录抓语句,抓到的就是空的。抓语句的测试都经这里装卸,装上时拿锁、
/// 卸掉时放锁,彼此串行。
enum SlowStatementLogTesting {
    private static let gate = DispatchSemaphore(value: 1)

    /// 拿锁并装上日志,与 `uninstall()` 成对用(写在 `defer` 里)。
    static func install(_ log: LibraryCatalogSlowStatementLog) {
        gate.wait()
        LibraryCatalog.setSlowStatementLog(log)
    }

    /// 卸掉日志并放锁。
    static func uninstall() {
        LibraryCatalog.setSlowStatementLog(nil)
        gate.signal()
    }

    /// 只拿锁、自己装卸的测试(例如测「没装时什么也不记」)用,与 `release()` 成对。
    static func hold() { gate.wait() }
    static func release() { gate.signal() }
}
