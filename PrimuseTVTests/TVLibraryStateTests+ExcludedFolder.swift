#if os(tvOS)
import Foundation
import PrimuseKit
import XCTest
@testable import PrimuseTV

extension TVLibraryStateTests {
    /// 手机、Mac 上把一个文件夹标成「不放进资料库」(#651),标签经 iCloud 过来之后电视上也不列、不放它里面的歌;
    /// 那边改回来,歌就都回来。电视自己没有标文件夹的菜单。
    @MainActor
    func testAFolderKeptOutOfTheLibraryOnAnotherDeviceIsKeptOutHereToo() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var sample = fixture.song("sample-loop")
        sample.filePath = "/Samples/Loops/01.mp3"
        let track = fixture.song("library-track")
        fixture.library.addSongs([sample, track])
        _ = await fixture.library.persistNowAndWait()
        let store = fixture.store()
        store.reload()
        XCTAssertTrue(store.songs.contains { $0.id == sample.id }, "fixture")

        let tags = SpokenWordStore.shared
        let key = SpokenWordFolderTag.overrideKey(sourceID: fixture.source.id, path: "/Samples")
        defer { tags.setSpokenWordFolder(false, sourceID: fixture.source.id, path: "/Samples") }
        // 别的设备写的样子:标签写成音乐,另带一份清单。
        func arrives(isExcluded: Bool, at stamp: Date) {
            tags.mergeCloudState(SpokenWordSyncPolicy.state(from: SpokenWordLocalRecords(
                overrides: [key: ListeningContentKind.music.rawValue], excludedFolderTags: isExcluded ? [key] : [],
                ledger: SpokenWordSyncLedger(overrideChangedAt: [key: stamp], excludedMarkChangedAt: [key: stamp])
            )))
        }
        func settles(listed: Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(8)
            while store.songs.contains(where: { $0.id == sample.id }) != listed, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
        }

        arrives(isExcluded: true, at: Date())
        try await settles(listed: false)
        XCTAssertFalse(store.songs.contains { $0.id == sample.id })
        XCTAssertTrue(store.songs.contains { $0.id == track.id })
        XCTAssertNotNil(fixture.library.storedSong(id: sample.id), "the row stays: nothing is deleted or scanned again")
        let playable = await store.wholeLibraryPlaybackIDs()
        XCTAssertEqual(try XCTUnwrap(playable), [track.id])

        arrives(isExcluded: false, at: Date().addingTimeInterval(1))
        try await settles(listed: true)
        XCTAssertTrue(store.songs.contains { $0.id == sample.id })
        store.engine.stop()
    }
}
#endif
