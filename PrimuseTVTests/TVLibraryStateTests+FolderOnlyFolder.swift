#if os(tvOS)
import Foundation
import PrimuseKit
import XCTest
@testable import PrimuseTV

extension TVLibraryStateTests {
    /// 手机、Mac 上把一个文件夹标成「其他」(#651),标签经 iCloud 过来之后电视上也只在文件夹页列它里面的歌,
    /// 歌曲列表和整库播放都没有;那边改回来,歌就都回来。电视自己没有标文件夹的菜单。
    @MainActor
    func testAFolderListedOnlyAsAFolderOnAnotherDeviceIsListedOnlyThereHereToo() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var take = fixture.song("take-loop")
        take.filePath = "/Takes/Loops/01.mp3"
        let track = fixture.song("listed-track")
        fixture.library.addSongs([take, track])
        _ = await fixture.library.persistNowAndWait()
        let store = fixture.store()
        store.reload()
        XCTAssertTrue(store.songs.contains { $0.id == take.id }, "fixture")

        let tags = SpokenWordStore.shared
        let key = SpokenWordFolderTag.overrideKey(sourceID: fixture.source.id, path: "/Takes")
        defer { tags.setSpokenWordFolder(false, sourceID: fixture.source.id, path: "/Takes") }
        // 别的设备写的样子:标签写成音乐,另带一份清单。
        func arrives(isFolderOnly: Bool, at stamp: Date) {
            tags.mergeCloudState(SpokenWordSyncPolicy.state(from: SpokenWordLocalRecords(
                overrides: [key: ListeningContentKind.music.rawValue], folderOnlyTags: isFolderOnly ? [key] : [],
                ledger: SpokenWordSyncLedger(overrideChangedAt: [key: stamp], folderOnlyMarkChangedAt: [key: stamp])
            )))
        }
        func settles(listed: Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(8)
            while store.songs.contains(where: { $0.id == take.id }) != listed, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
        }

        arrives(isFolderOnly: true, at: Date())
        try await settles(listed: false)
        XCTAssertFalse(store.songs.contains { $0.id == take.id })
        XCTAssertTrue(store.songs.contains { $0.id == track.id })
        XCTAssertFalse(store.isVisibleMusicSong(take.id))
        XCTAssertTrue(store.isVisibleFolderSong(take.id), "the folder page lists it")
        XCTAssertTrue(store.isVisibleFolderSong(track.id))
        let playable = await store.wholeLibraryPlaybackIDs()
        XCTAssertEqual(try XCTUnwrap(playable), [track.id])

        arrives(isFolderOnly: false, at: Date().addingTimeInterval(1))
        try await settles(listed: true)
        XCTAssertTrue(store.songs.contains { $0.id == take.id })
        XCTAssertTrue(store.isVisibleMusicSong(take.id))
        store.engine.stop()
    }
}
#endif
