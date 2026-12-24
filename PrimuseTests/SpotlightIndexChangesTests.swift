import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 系统搜索平时只写变过的条目（`SpotlightIndexService+Changes.swift`）。
@MainActor
final class SpotlightIndexChangesTests: LibraryReleasedTwinTestCase {
    /// 改了什么就只写什么:每改一样,按变更流水与记着的内容挑出来的条目写进去之后,与从头收录一遍的结果相同;没改就一条不写。
    func testSpotlightWritesOnlyTheItemsThatChanged() async throws {
        let (library, _) = try makeTwin("dl9s", songs: Self.fixture(prefix: "dl9s"))
        await assertShadowMatches(library, "fixture")
        let list = library.createPlaylist(name: "Quiet evening")
        let service = SpotlightIndexService(directory: directory.appendingPathComponent("spotlight", isDirectory: true))
        var contents: [String: String] = [:]
        var cursor: LibraryCatalogChangeCursor?
        var inputs: [SpotlightIndexInputs] = []

        func pass(_ step: String) async throws -> (written: Set<String>, removed: Set<String>, readEverySong: Bool) {
            await library.waitForPendingIndex()
            await library.waitForCatalogMirror()
            let made = await service.changeRequest(library: library)
            let request = try XCTUnwrap(made, step)
            let read = try await SpotlightIndexService.readChanges(request, contents: contents, since: cursor)
            for identifier in read.removed { contents[identifier] = nil }
            for record in read.prepared.records { contents[record.identifier] = record.signature }
            let everything = await SpotlightIndexService.productionRecordsForTesting(library: library)
            XCTAssertEqual(contents, try XCTUnwrap(everything, step), step)
            XCTAssertEqual(read.total, contents.count, step)
            XCTAssertEqual(Set(read.prepared.payloadsByIdentifier.keys), Set(read.prepared.records.map(\.identifier)), step)
            XCTAssertEqual(read.playlists, contents.filter { $0.key.hasPrefix("playlist:") }, step)
            cursor = read.cursor
            inputs.append(request.inputs)
            return (Set(read.prepared.records.map(\.identifier)), Set(read.removed), read.readEverySong)
        }
        /// 换停用的源要等目录写完。
        func disable(_ sources: Set<String>, leaving count: Int) async throws {
            library.updateDisabledSourceIDs(sources)
            let reader = try XCTUnwrap(LibraryCatalogAccess.reader(for: library))
            for _ in 0..<200 {
                await library.waitForCatalogMirror()
                if await reader.spotlightContentKey()?.songCount == count { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            let seen = await reader.spotlightContentKey()?.songCount
            XCTFail("disabling \(sources.sorted()) left \(String(describing: seen)) songs instead of \(count)")
        }
        func title(_ id: String, _ title: String) {
            var song = library.song(id: id)!
            song.title = title
            library.replaceSongs([song])
        }

        let first = try await pass("first")
        XCTAssertTrue(first.readEverySong && first.removed.isEmpty)
        XCTAssertTrue(first.written.isSuperset(of: ["song:dl9s-blue-1", "song:dl9s-loose", "playlist:\(list.id)"]))
        let again = try await pass("nothing changed")
        XCTAssertFalse(again.readEverySong, "the change feed was not followed")
        XCTAssertTrue(again.written.isEmpty && again.removed.isEmpty)
        XCTAssertEqual(inputs[0], inputs[1])

        XCTAssertTrue(library.renamePlaylist(id: list.id, to: "Loud morning"))
        let renamed = try await pass("playlist renamed")
        XCTAssertEqual(renamed.written, ["playlist:\(list.id)"])
        title("dl9s-blue-3", "Blue three")
        let retitled = try await pass("song retitled")
        XCTAssertEqual(retitled.written, ["song:dl9s-blue-3"])
        XCTAssertTrue(retitled.removed.isEmpty && !retitled.readEverySong)
        XCTAssertNotEqual(inputs[2].catalog, inputs[3].catalog)

        library.addSongs([Song(id: "dl9s-new", title: "New arrival", albumTitle: "New arrival", artistName: "Newcomer",
                               fileFormat: .mp3, filePath: "/new.mp3", sourceID: Self.sourceA)], pruneMissingSongs: false)
        let added = try await pass("song added")
        XCTAssertTrue(added.written.contains("song:dl9s-new") && added.removed.isEmpty, "\(added)")
        XCTAssertFalse(added.written.contains { $0.hasPrefix("album:") }, "a single named like its only song is not listed twice")
        XCTAssertTrue(added.written.isDisjoint(with: first.written), "\(added.written)")
        title("dl9s-new", "Second title")
        let split = try await pass("the single no longer repeats its song")
        XCTAssertEqual(split.written.filter { $0.hasPrefix("album:") }.count, 1)
        try library.removeSongsFromThisDevice([library.song(id: "dl9s-new")!])
        let deleted = try await pass("song deleted")
        XCTAssertTrue(deleted.removed.contains("song:dl9s-new") && deleted.written.isEmpty)
        XCTAssertEqual(deleted.removed.filter { $0.hasPrefix("album:") || $0.hasPrefix("artist:") }.count, 2)

        try await disable([Self.sourceA, Self.sourceB], leaving: 0)
        let off = try await pass("source disabled")
        XCTAssertTrue(off.removed.isSuperset(of: ["song:dl9s-blue-1", "song:dl9s-loose"]) && off.written.isEmpty, "\(off)")
        try await disable([], leaving: Self.fixture(prefix: "dl9s").count)
        let on = try await pass("sources enabled")
        XCTAssertTrue(on.written.isSuperset(of: ["song:dl9s-blue-1", "song:dl9s-blueb-1"]) && !on.readEverySong, "\(on)")

        // 系统那边丢了的、只写了文字的,没变过也重写。
        contents["song:dl9s-loose"] = SpotlightIndexCheckpoint.unconfirmedSignature
        contents["song:dl9s-cue-1"]? += SpotlightIndexCheckpoint.textOnlySignatureSuffix
        contents["artist:gone"] = "left behind"
        let repaired = try await pass("unconfirmed")
        XCTAssertEqual(repaired.written, ["song:dl9s-loose", "song:dl9s-cue-1"])
        XCTAssertEqual(repaired.removed, ["artist:gone"])
    }
}
