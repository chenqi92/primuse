import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

final class SpokenTranscriptImportSaveTests: XCTestCase {
    /// #738:字幕工具写的 LRC 里有一个字截断成几个替换符,整份就存不进去,界面只说「已导入 0 份」。
    @MainActor
    func testTranscriptWithAFewBrokenCharactersIsImported() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MetadataAssetStore(storageDirectory: directory)
        func file(_ name: String, _ lines: [String]) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            return url
        }
        var lines = (0..<50).map { "[00:\(String(format: "%02d", $0)).00]Sentence \($0) of the episode" }
        lines[20] = "[00:20.00]Sentence 20 \u{FFFD}\u{FFFD} of the episode"
        let broken = try file("episode.lrc", lines)
        let garbled = try file("garbled.lrc", (0..<9).map { "[00:0\($0).00]\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}" })

        let asWritten = LyricsContentParser.parseText(lines.joined(separator: "\n"))
        let savedAsWritten = await store.cacheLyrics(asWritten, forSongID: "raw", force: true, origin: .user)
        XCTAssertFalse(savedAsWritten, "The store still refuses damaged text, so the importer has to clean it first")

        let loaded = await SpokenTranscriptImportReader.read([broken, garbled])
        let usable = try XCTUnwrap(loaded[0].lines)
        XCTAssertEqual(usable.count, 50)
        XCTAssertFalse(loaded[0].isGarbled)
        XCTAssertNil(loaded[1].lines)
        XCTAssertTrue(loaded[1].isGarbled)

        func row(_ id: String) -> SpokenTranscriptImportPlan.Row {
            .init(
                song: Song(id: id, title: id, duration: 60, fileFormat: .mp3, filePath: "/\(id).mp3", sourceID: "podcast"),
                fileName: "episode.lrc",
                lines: SpokenTranscriptImportPolicy.importedDocument(usable, fileName: "episode.lrc"),
                replacesUserTranscript: false
            )
        }
        // 第二章正被另一处保存占着:没存成的要交回来,给人看、能再试。
        let held = await store.beginLyricsMutation(forSongID: "busy", expectedFingerprint: nil)
        let failed = await SpokenTranscriptImportWriter.save([row("episode"), row("busy")], store: store)
        XCTAssertEqual(failed.map(\.id), ["busy"])
        let stored = await store.cachedLyrics(forSongID: "episode")
        XCTAssertEqual(stored?.count, 50)
        XCTAssertEqual(stored?.first { $0.timestamp == 20 }?.text.contains("\u{FFFD}"), false)
        await store.cancelLyricsMutation(forSongID: "busy", token: try XCTUnwrap(held))
        let retried = await SpokenTranscriptImportWriter.save(failed, store: store)
        XCTAssertTrue(retried.isEmpty)
    }
}
