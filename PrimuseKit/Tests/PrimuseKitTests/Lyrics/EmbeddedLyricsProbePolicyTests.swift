import Foundation
import Testing
@testable import PrimuseKit

@Suite("Reading embedded lyrics when no stored copy exists")
struct EmbeddedLyricsProbePolicyTests {
    private static let modified = Date(timeIntervalSince1970: 1_780_000_000.25)

    private static func song(
        id: String = "song-1",
        path: String = "/Music/Song.mp3",
        sourceID: String = "nas",
        size: Int64 = 4_200_000,
        modified: Date? = EmbeddedLyricsProbePolicyTests.modified,
        revision: String? = nil,
        cueSheetPath: String? = nil,
        cueStartTime: TimeInterval? = nil
    ) -> Song {
        Song(id: id, title: "Song", fileFormat: .mp3, filePath: path, sourceID: sourceID, fileSize: size,
             lastModified: modified, cueSheetPath: cueSheetPath, cueStartTime: cueStartTime, revision: revision)
    }

    @Test("Reads the same files the lyrics source page lists")
    func readsLikeTheSourcePage() {
        #expect(EmbeddedLyricsProbePolicy.readsFile(for: Self.song(), sourceType: .local))
        #expect(EmbeddedLyricsProbePolicy.readsFile(for: Self.song(), sourceType: .webdav))
        #expect(EmbeddedLyricsProbePolicy.readsFile(for: Self.song(), sourceType: .smb))
        // 服务器曲库只认服务端给的歌词。
        #expect(!EmbeddedLyricsProbePolicy.readsFile(for: Self.song(), sourceType: .jellyfin))
        #expect(!EmbeddedLyricsProbePolicy.readsFile(for: Self.song(), sourceType: nil))
        // 整轨里的歌词是整张专辑的，不给分轨。
        let cue = Self.song(cueSheetPath: "/Music/Album.cue", cueStartTime: 120)
        #expect(!EmbeddedLyricsProbePolicy.readsFile(for: cue, sourceType: .local))
        let appleMusic = Self.song(sourceID: AppleMusicLibraryIdentity.sourceID)
        #expect(!EmbeddedLyricsProbePolicy.readsFile(for: appleMusic, sourceType: .local))
        let episode = Self.song(sourceID: PodcastPlaybackSong.sourceID)
        #expect(!EmbeddedLyricsProbePolicy.readsFile(for: episode, sourceType: .local))
        let stream = Self.song(path: "/Radio/Station.strm")
        #expect(!EmbeddedLyricsProbePolicy.readsFile(for: stream, sourceType: .local))
    }

    @Test("A miss covers the same file until it changes or ages out")
    func missRecordFollowsTheFile() {
        let song = Self.song()
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let record = EmbeddedLyricsProbePolicy.recordContents(for: song, at: now)
        #expect(EmbeddedLyricsProbePolicy.recordCovers(record, song: song, now: now.addingTimeInterval(60)))

        #expect(!EmbeddedLyricsProbePolicy.recordCovers(record, song: Self.song(size: 4_200_001), now: now))
        #expect(!EmbeddedLyricsProbePolicy.recordCovers(
            record, song: Self.song(modified: Self.modified.addingTimeInterval(1)), now: now))
        #expect(!EmbeddedLyricsProbePolicy.recordCovers(record, song: Self.song(modified: nil), now: now))
        #expect(!EmbeddedLyricsProbePolicy.recordCovers(record, song: Self.song(revision: "etag-2"), now: now))
        #expect(!EmbeddedLyricsProbePolicy.recordCovers(record, song: Self.song(path: "/Music/Other.mp3"), now: now))

        let expired = now.addingTimeInterval(EmbeddedLyricsProbePolicy.missLifetime + 1)
        #expect(!EmbeddedLyricsProbePolicy.recordCovers(record, song: song, now: expired))
        // 时钟往回拨过的记录不算数。
        #expect(!EmbeddedLyricsProbePolicy.recordCovers(record, song: song, now: now.addingTimeInterval(-60)))
    }

    @Test("Records from an older reader or in another shape are ignored")
    func olderReaderRecordsAreIgnored() {
        let song = Self.song()
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let identity = EmbeddedLyricsProbePolicy.fileIdentity(of: song)
        #expect(identity.hasPrefix("v\(EmbeddedLyricsProbePolicy.readerRevision)\u{1F}"))
        let older = identity.replacingOccurrences(
            of: "v\(EmbeddedLyricsProbePolicy.readerRevision)\u{1F}", with: "v0\u{1F}"
        )
        let olderRecord = Data("\(Int64(now.timeIntervalSince1970))\n\(older)".utf8)
        #expect(!EmbeddedLyricsProbePolicy.recordCovers(olderRecord, song: song, now: now))
        #expect(!EmbeddedLyricsProbePolicy.recordCovers(Data(identity.utf8), song: song, now: now))
        #expect(!EmbeddedLyricsProbePolicy.recordCovers(Data(), song: song, now: now))
    }

    @Test("Records live in their own folder and round-trip on disk")
    func recordsRoundTripOnDisk() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("embedded-probe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = EmbeddedLyricsProbePolicy.recordURL(
            in: directory, cacheFileName: "0123456789abcdef0123456789abcdef.json"
        )
        #expect(url.lastPathComponent == "0123456789abcdef0123456789abcdef.miss")
        #expect(url.deletingLastPathComponent().lastPathComponent == EmbeddedLyricsProbePolicy.recordDirectoryName)

        let song = Self.song()
        let now = Date()
        #expect(!EmbeddedLyricsProbePolicy.hasRecordedMiss(at: url, for: song, now: now))
        EmbeddedLyricsProbePolicy.recordMiss(at: url, for: song, now: now)
        #expect(EmbeddedLyricsProbePolicy.hasRecordedMiss(at: url, for: song, now: now))
        #expect(!EmbeddedLyricsProbePolicy.hasRecordedMiss(at: url, for: Self.song(size: 1), now: now))
        EmbeddedLyricsProbePolicy.forgetMiss(at: url)
        #expect(!EmbeddedLyricsProbePolicy.hasRecordedMiss(at: url, for: song, now: now))
    }
}
