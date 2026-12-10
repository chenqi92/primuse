#if os(tvOS)
import Foundation
import PrimuseKit
import XCTest
@testable import PrimuseTV

/// 电视「最近删除」的清除:只动这台电视(歌、本机登录信息),那一行源记录不删、不往云端写,
/// 清过的不再出现在列表里;只有别的设备删掉满 30 天的才自动清。
@MainActor
final class TVRecentlyDeletedClearTests: XCTestCase {
    private struct Fixture {
        let directory: URL
        let defaults: UserDefaults
        let defaultsName: String
        let sources: SourcesStore
        let library: MusicLibrary

        @MainActor func store() -> TVStore {
            TVStore(sourcesStore: sources, library: library, defaults: defaults,
                    sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        }

        func cleanup() {
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func makeFixture(sources rows: [MusicSource], removedHere: [String]) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVRecentlyDeletedClearTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(rows).write(to: directory.appendingPathComponent("sources.json"))
        let defaultsName = "TVRecentlyDeletedClearTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defaults.set(removedHere, forKey: "tv.removedSourceIDs")
        let library = MusicLibrary(storageDirectory: directory)
        library.addSongs(rows.map {
            Song(id: "song-" + $0.id, title: "Track", fileFormat: .mp3, filePath: "/Music/\($0.id).mp3", sourceID: $0.id)
        })
        _ = await library.persistNowAndWait()
        await library.waitForCatalogMirror()
        return Fixture(
            directory: directory, defaults: defaults, defaultsName: defaultsName,
            sources: SourcesStore(storageDirectoryURL: directory), library: library
        )
    }

    private func tombstone(_ id: String, deletedDaysAgo days: Double) -> MusicSource {
        var source = MusicSource(id: id, name: id, type: .smb, host: "nas.invalid")
        source.isDeleted = true
        source.deletedAt = Date().addingTimeInterval(-days * 86_400)
        source.modifiedAt = source.deletedAt ?? Date()
        return source
    }

    func testClearAllHidesBothKindsAndRemovesTheirSongsFromThisTVOnly() async throws {
        let active = MusicSource(id: "active", name: "Active", type: .smb, host: "nas.invalid")
        let removedHere = MusicSource(id: "removed-here", name: "Removed", type: .smb, host: "nas2.invalid")
        let fixture = try await makeFixture(
            sources: [active, removedHere, tombstone("deleted-elsewhere", deletedDaysAgo: 2)],
            removedHere: ["removed-here"]
        )
        defer { fixture.cleanup() }
        let store = fixture.store()
        await fixture.library.whenReady()
        XCTAssertEqual(Set(store.deletedSources.map(\.id)), ["removed-here", "deleted-elsewhere"])

        let result = await store.clearRecentlyDeletedSources()
        XCTAssertEqual(result.cleared, 2)
        XCTAssertEqual(result.failed, 0)
        XCTAssertTrue(store.deletedSources.isEmpty)
        XCTAssertEqual(store.sources.map(\.id), ["active"], "a source removed on this TV stays hidden")
        // 那一行源记录不删:它还在 iCloud 快照和删除账本里,这台电视只是不再显示它。
        XCTAssertNotNil(fixture.sources.source(id: "deleted-elsewhere"))
        XCTAssertNotNil(fixture.sources.source(id: "removed-here"))

        _ = await fixture.library.persistNowAndWait()
        await fixture.library.waitForCatalogMirror()
        XCTAssertNotNil(fixture.library.storedSong(id: "song-active"))
        XCTAssertNil(fixture.library.storedSong(id: "song-removed-here"))
        XCTAssertNil(fixture.library.storedSong(id: "song-deleted-elsewhere"))

        // 换一个实例(下次启动)照样不出现。
        XCTAssertTrue(fixture.store().deletedSources.isEmpty)
    }

    /// 在这台电视上移除的源不在文件夹页里留一个空的源和扫描根目录:清除之后也不会再出现,恢复之后照常列出。
    func testFolderPageDoesNotListSourcesRemovedOnThisTV() async throws {
        var active = MusicSource(id: "active", name: "Active", type: .smb, host: "nas.invalid")
        active.extraConfig = MusicSource.encodeScannedDirectories(["/Music"], into: nil, type: .smb)
        var removedHere = MusicSource(id: "removed-here", name: "Removed", type: .smb, host: "nas2.invalid")
        removedHere.extraConfig = MusicSource.encodeScannedDirectories(["/Music"], into: nil, type: .smb)
        let fixture = try await makeFixture(sources: [active, removedHere], removedHere: ["removed-here"])
        defer { fixture.cleanup() }
        let store = fixture.store()
        await fixture.library.whenReady()

        let beforeClear = await store.makeFolderIndex().sourceNodes.map(\.id.sourceID)
        XCTAssertEqual(beforeClear, ["active"])
        _ = await store.clearRecentlyDeletedSources()
        let afterClear = await store.makeFolderIndex().sourceNodes.map(\.id.sourceID)
        XCTAssertEqual(afterClear, ["active"])

        store.restoreSource("removed-here")
        let afterRestore = await store.makeFolderIndex().sourceNodes.map(\.id.sourceID)
        XCTAssertEqual(Set(afterRestore), ["active", "removed-here"])
    }

    func testOnlyTombstonesOlderThanTheRetentionWindowAreClearedAutomatically() async throws {
        let removedHere = MusicSource(id: "removed-here", name: "Removed", type: .smb, host: "nas2.invalid")
        let fixture = try await makeFixture(
            sources: [
                removedHere,
                tombstone("old", deletedDaysAgo: Double(RecoverableDeletionPolicy.retentionDays) + 10),
                tombstone("recent", deletedDaysAgo: 3),
            ],
            removedHere: ["removed-here"]
        )
        defer { fixture.cleanup() }
        let store = fixture.store()
        await fixture.library.whenReady()

        await store.clearExpiredRecentlyDeletedSources()
        XCTAssertEqual(Set(store.deletedSources.map(\.id)), ["removed-here", "recent"])
        _ = await fixture.library.persistNowAndWait()
        await fixture.library.waitForCatalogMirror()
        XCTAssertNil(fixture.library.storedSong(id: "song-old"))
        XCTAssertNotNil(fixture.library.storedSong(id: "song-recent"))
    }
}
#endif
