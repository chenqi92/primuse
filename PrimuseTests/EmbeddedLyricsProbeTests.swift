import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 源里没有歌词文件、本机又没存着内嵌歌词副本时，播放用的兜底当场读一次文件：
/// 读到的存成副本；文件里没有的记下来，文件版本不变就不再读。
final class EmbeddedLyricsProbeTests: XCTestCase {
    private struct Fixture {
        let local: LocalFileSource
        let manager: SourceManager
        let file: URL
        let song: Song
    }

    @MainActor
    func testReadsTheFileWhenNoEmbeddedCopyWasKept() async throws {
        let fixture = try await makeFixture(named: "Reeds.mp3", lyrics: "[00:01.00]A brass reed turns")
        let kept = await MetadataAssetStore.shared.embeddedFallbackLyrics(forSongID: fixture.song.id)
        XCTAssertNil(kept)

        let lines = await probe(fixture.song, fixture)
        XCTAssertEqual(lines?.first { !$0.text.isEmpty }?.text, "A brass reed turns")

        // 读到的存成了副本：文件不在了也不用再读。
        try FileManager.default.removeItem(at: fixture.file)
        let again = await probe(fixture.song, fixture)
        XCTAssertEqual(again?.first { !$0.text.isEmpty }?.text, "A brass reed turns")
    }

    @MainActor
    func testRemembersAFileWithoutLyricsUntilTheFileChanges() async throws {
        let fixture = try await makeFixture(named: "Plain.mp3", lyrics: nil)
        let none = await probe(fixture.song, fixture)
        XCTAssertNil(none)
        XCTAssertTrue(EmbeddedLyricsProbePolicy.hasRecordedMiss(at: Self.recordURL(for: fixture.song), for: fixture.song))

        // 歌上记的文件版本没变：不再读文件，哪怕文件其实已经换了。
        try Self.mp3(lyrics: "[00:01.00]Late words").write(to: fixture.file)
        let skipped = await probe(fixture.song, fixture)
        XCTAssertNil(skipped)

        // 重扫后大小和修改时间变了：再读一次，读到新写进去的歌词。
        var rescanned: Song?
        for try await row in try await fixture.local.scanSongs(from: "/", existingSongs: []) { rescanned = row.song }
        let changed = try XCTUnwrap(rescanned)
        XCTAssertEqual(changed.id, fixture.song.id)
        XCTAssertNotEqual(changed.fileSize, fixture.song.fileSize)
        await MetadataAssetStore.shared.invalidateCaches(forSongIDs: [changed.id])
        let found = await probe(changed, fixture)
        XCTAssertEqual(found?.first { !$0.text.isEmpty }?.text, "Late words")
    }

    @MainActor
    func testUsesTheVersionsTheSourcePageListedWithoutReadingAgain() async throws {
        let fixture = try await makeFixture(named: "Listed.mp3", lyrics: "[00:01.00]Listed once")
        // 歌词来源页列过文件里的几份原文，只记下了这一份清单、没有备用副本。
        let listed = EmbeddedLyricsAlternatives(variants: [
            EmbeddedLyricsVariant(text: "[00:01.00]Listed once"),
            EmbeddedLyricsVariant(text: "[00:01.00]Listed twice"),
        ])
        await MetadataAssetStore.shared.storeEmbeddedLyricsAlternatives(listed, forSongID: fixture.song.id)
        try FileManager.default.removeItem(at: fixture.file)

        let lines = await probe(fixture.song, fixture)
        let text = try XCTUnwrap(lines?.first { !$0.text.isEmpty }?.text)
        XCTAssertTrue(["Listed once", "Listed twice"].contains(text))
        XCTAssertFalse(EmbeddedLyricsProbePolicy.hasRecordedMiss(at: Self.recordURL(for: fixture.song), for: fixture.song))
    }

    @MainActor
    func testLeavesServerLibrariesAndCueTracksAlone() async throws {
        let fixture = try await makeFixture(named: "Server.mp3", lyrics: "[00:01.00]Only on the server")
        let server = await EmbeddedLyricsProbe.fallback(
            for: fixture.song, sourceManager: fixture.manager, sourceType: .jellyfin, backfill: nil
        )
        XCTAssertNil(server)
        var cue = fixture.song
        cue.cueSheetPath = "/Album.cue"
        cue.cueStartTime = 60
        let track = await probe(cue, fixture)
        XCTAssertNil(track)
        XCTAssertFalse(EmbeddedLyricsProbePolicy.hasRecordedMiss(at: Self.recordURL(for: fixture.song), for: fixture.song))
    }

    // MARK: - Fixture

    @MainActor
    private func probe(_ song: Song, _ fixture: Fixture) async -> [LyricLine]? {
        await EmbeddedLyricsProbe.fallback(for: song, sourceManager: fixture.manager, sourceType: .local, backfill: nil)
    }

    @MainActor
    private func makeFixture(named name: String, lyrics: String?) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let media = root.appendingPathComponent("music")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let source = MusicSource(id: UUID().uuidString, name: "Test", type: .local, basePath: media.path)
        let local = LocalFileSource(sourceID: source.id, basePath: media)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in local })
        let file = media.appendingPathComponent(name)
        try Self.mp3(lyrics: lyrics).write(to: file)
        var track: Song?
        for try await row in try await local.scanSongs(from: "/", existingSongs: []) { track = row.song }
        let song = try XCTUnwrap(track)
        let store = MetadataAssetStore.shared
        let record = Self.recordURL(for: song)
        // 扫描时存下的副本清掉：等同于「清除封面与歌词」之后，或解析器还不认这种写法时读过的歌。
        await store.invalidateCaches(forSongIDs: [song.id])
        EmbeddedLyricsProbePolicy.forgetMiss(at: record)
        addTeardownBlock {
            await store.invalidateCaches(forSongIDs: [song.id])
            EmbeddedLyricsProbePolicy.forgetMiss(at: record)
            try? FileManager.default.removeItem(at: root)
        }
        return Fixture(local: local, manager: manager, file: file, song: song)
    }

    private static func recordURL(for song: Song) -> URL {
        let store = MetadataAssetStore.shared
        return EmbeddedLyricsProbePolicy.recordURL(
            in: store.lyricsDirectoryURL, cacheFileName: store.expectedLyricsFileName(for: song.id)
        )
    }

    /// 一个 ID3v2.4 标签加几帧空 MPEG 音频；`lyrics` 不为空时带一个 USLT 帧。
    private static func mp3(lyrics: String?) -> Data {
        func synchsafe(_ count: Int) -> Data {
            Data((0..<4).reversed().map { UInt8((count >> ($0 * 7)) & 127) })
        }
        func frame(_ key: String, _ data: Data) -> Data {
            Data(key.utf8) + synchsafe(data.count) + Data([0, 0]) + data
        }
        var tags = frame("TIT2", Data([3]) + Data("Reeds".utf8))
        if let lyrics {
            tags += frame("USLT", Data([3]) + Data("eng".utf8) + Data([0]) + Data(lyrics.utf8))
        }
        var file = Data([0x49, 0x44, 0x33, 4, 0, 0]) + synchsafe(tags.count) + tags
        for _ in 0..<8 { file += Data([0xff, 0xfb, 0x90, 0x64]) + Data(count: 413) }
        return file
    }
}
