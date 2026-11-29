import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// C3:歌曲里的浮点数只收有限值。以前一首时长是 NaN 的歌让旧库的整批写入失败、之后的写入与恢复都写不进;日期是 NaN 时
/// 写得进、读不回(下次启动旧库整个读不出来)。这里钉住:每条进来的路(构造、设置方法、解码)都把它们换成「不知道」,
/// 换完之后旧库、曲库目录、快照用的编码器都写得出、读得回。
@Suite("Song keeps only finite numbers")
struct SongFiniteNumbersTests {
    private static let nonFinite: [Double] = [.nan, -.nan, Double(bitPattern: 0x7FF8_0000_0000_1234), .infinity, -.infinity]

    private static func song(_ id: String, _ value: Double) -> Song {
        let date = Date(timeIntervalSinceReferenceDate: value)
        return Song(
            id: id, title: "t", duration: value, fileFormat: .flac, filePath: "Music/\(id).flac", sourceID: "src",
            lastModified: date, dateAdded: date, replayGainTrackGain: value, replayGainTrackPeak: value,
            replayGainAlbumGain: value, replayGainAlbumPeak: value, cueSheetPath: "Music/a.cue",
            cueStartTime: value, cueEndTime: value,
            isoAudioTrack: ISOAudioTrack(kind: .file, path: "a.iso", format: .dsf, byteCount: 1, duration: value),
            userMetadataEditedAt: date, serverDateAdded: date, serverAlbumDateAdded: date
        )
    }

    private static func expectUnknown(_ song: Song, _ label: String) {
        #expect(song.duration == 0, "\(label) duration")
        #expect(song.lastModified == nil, "\(label) lastModified")
        #expect(song.dateAdded == Date(timeIntervalSinceReferenceDate: 0), "\(label) dateAdded")
        #expect(song.replayGainTrackGain == nil && song.replayGainTrackPeak == nil, "\(label) track gain")
        #expect(song.replayGainAlbumGain == nil && song.replayGainAlbumPeak == nil, "\(label) album gain")
        #expect(song.cueStartTime == nil && song.cueEndTime == nil, "\(label) cue")
        #expect(song.isoAudioTrack?.duration == nil && song.isoAudioTrack?.path == "a.iso", "\(label) iso track")
        #expect(song.userMetadataEditedAt == nil, "\(label) edited")
        #expect(song.serverDateAdded == nil && song.serverAlbumDateAdded == nil, "\(label) server dates")
    }

    private static func storeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        return encoder
    }

    @Test("Construction and every setter turn non-finite numbers into unknown values")
    func constructionAndSetters() {
        for (index, value) in Self.nonFinite.enumerated() {
            Self.expectUnknown(Self.song("init-\(index)", value), "init \(value.bitPattern)")
            var edited = Self.song("set-\(index)", 120)
            edited.duration = value
            edited.lastModified = Date(timeIntervalSinceReferenceDate: value)
            edited.dateAdded = Date(timeIntervalSinceReferenceDate: value)
            edited.replayGainTrackGain = value
            edited.replayGainTrackPeak = value
            edited.replayGainAlbumGain = value
            edited.replayGainAlbumPeak = value
            edited.cueStartTime = value
            edited.cueEndTime = value
            edited.isoAudioTrack = ISOAudioTrack(kind: .file, path: "a.iso", format: .dsf, byteCount: 1, duration: value)
            edited.userMetadataEditedAt = Date(timeIntervalSinceReferenceDate: value)
            edited.serverDateAdded = Date(timeIntervalSinceReferenceDate: value)
            edited.serverAlbumDateAdded = Date(timeIntervalSinceReferenceDate: value)
            Self.expectUnknown(edited, "setters \(value.bitPattern)")
        }
        // 有限值原样留着(含 -0.0 与极值),逐位相同。
        for value in [0, -0.0, 1.5, -6.25, Double.leastNonzeroMagnitude, Double.greatestFiniteMagnitude] {
            let song = Self.song("finite", value)
            #expect(song.duration.bitPattern == value.bitPattern)
            #expect(song.replayGainTrackGain?.bitPattern == value.bitPattern)
            #expect(song.cueEndTime?.bitPattern == value.bitPattern)
            #expect(song.isoAudioTrack?.duration?.bitPattern == value.bitPattern)
            #expect(song.lastModified?.timeIntervalSinceReferenceDate.bitPattern == value.bitPattern)
            #expect(song.serverAlbumDateAdded?.timeIntervalSinceReferenceDate.bitPattern == value.bitPattern)
        }
    }

    @Test("A playing copy's whole-song length is encoded finite too")
    func appliedRangeEncodesFinite() throws {
        var song = Self.song("range", 200)
        song.appliedPlaybackRange = AppliedSongPlaybackRange(start: 1, end: 2, songDuration: .nan)
        let data = try Self.storeEncoder().encode(song)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode(Song.self, from: data).duration == 0)
    }

    @Test("The song store writes, reloads and replaces songs that arrived with non-finite numbers")
    func songStoreRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("c3-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("library-songs.sqlite").path
        let store = try IncrementalSongStore(path: path)
        let good = (0..<3).map { Self.song("good-\($0)", Double(100 + $0)) }
        try store.replaceAll(with: good)
        let bad = Self.nonFinite.enumerated().map { Self.song("bad-\($0.offset)", $0.element) }
        let revision = try store.apply(upserts: bad)
        #expect(revision > 0)
        let reloaded = try IncrementalSongStore(path: path).loadSongs()
        #expect(reloaded.map(\.id) == good.map(\.id) + bad.map(\.id))
        for song in reloaded.suffix(bad.count) { Self.expectUnknown(song, "reloaded \(song.id)") }
        // 整份替换(恢复写入走它)也写得进、读得回。
        try store.replaceAll(with: reloaded)
        #expect(try IncrementalSongStore(path: path).loadSongs().map(\.id) == reloaded.map(\.id))
        // 升级扫描器与按 ID 读取那条路同样解得出。
        let scanner = try IncrementalSongStoreScanner(path: path)
        #expect(try scanner.rows(after: nil, limit: 100).count == reloaded.count)
        #expect(try IncrementalSongPageReader.savedQueueSongs(at: path, ids: reloaded.map(\.id), minimumMigration: 0).count == reloaded.count)
    }

    @Test("The catalog row and the portable snapshot encoder carry the normalized song unchanged")
    func catalogRowAndSnapshotEncoding() throws {
        let temporary = try TemporaryCatalog()
        let songs = Self.nonFinite.enumerated().map { Self.song("row-\($0.offset)", $0.element) }
        try temporary.catalog.apply(upserts: songs)
        let restored = try temporary.catalog.songs(ids: songs.map(\.id))
        #expect(restored.count == songs.count)
        let encoder = Self.storeEncoder()
        for (song, row) in zip(songs, restored) {
            #expect(row == song)
            #expect(try encoder.encode(row) == encoder.encode(song))
        }
        // 快照与旧库用同一套编码设置:一整个数组写得出、读得回。
        let data = try encoder.encode(songs)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode([Song].self, from: data) == songs)
    }
}
