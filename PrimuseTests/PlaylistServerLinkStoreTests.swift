import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 「保持同步」关联的本机存储:建立、解除、上限、每条关联的上次结果,以及重新打开 App 后都还在。
@MainActor
final class PlaylistServerLinkStoreTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "PlaylistServerLinkStoreTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func link(_ playlistID: String, mode: PlaylistServerLink.Mode = .mirror) -> PlaylistServerLink {
        PlaylistServerLink(
            playlistID: playlistID, sourceID: "navidrome", serverPlaylistID: "srv-\(playlistID)",
            serverPlaylistName: "不喜欢 · Primuse", mode: mode, createdByPrimuse: true
        )
    }

    func testLinksAndStatusesSurviveRelaunchAndUnlinkForgetsTheStatus() throws {
        let store = PlaylistServerLinkStore(defaults: defaults, syncsThroughICloud: false)
        let disliked = link(MusicLibrary.dislikedSongsPlaylistID)
        XCTAssertTrue(store.add(disliked))
        XCTAssertTrue(store.add(link("mine", mode: .appendOnly)))
        store.recordFailure(linkID: disliked.id, reason: "offline")
        XCTAssertEqual(store.status(forLink: disliked.id)?.lastFailureReason, "offline")
        store.recordSuccess(linkID: disliked.id, added: 3, removed: 1)

        let reopened = PlaylistServerLinkStore(defaults: defaults, syncsThroughICloud: false)
        XCTAssertEqual(reopened.links(forPlaylist: MusicLibrary.dislikedSongsPlaylistID).map(\.id), [disliked.id])
        XCTAssertEqual(reopened.link(id: disliked.id)?.mode, .mirror)
        let status = try XCTUnwrap(reopened.status(forLink: disliked.id))
        XCTAssertNil(status.lastFailureReason, "a later success clears the failure")
        XCTAssertEqual(status.lastAddedCount, 3)
        XCTAssertNotNil(status.lastSyncedAt)

        reopened.remove(linkID: disliked.id)
        XCTAssertNil(reopened.link(id: disliked.id))
        XCTAssertNil(reopened.status(forLink: disliked.id))
        XCTAssertEqual(reopened.activeLinks.map(\.playlistID), ["mine"])
        // 解除留下的记录还在文档里,同步给别的设备时它们才会跟着解除。
        XCTAssertTrue(reopened.document.links.contains { $0.id == disliked.id && $0.isRemoved })
    }

    func testTheNumberOfLinksIsCapped() {
        let store = PlaylistServerLinkStore(defaults: defaults, syncsThroughICloud: false)
        for index in 0..<PlaylistServerLinkDocument.maximumActiveLinks {
            XCTAssertTrue(store.add(link("p\(index)")))
        }
        XCTAssertFalse(store.canAddLink)
        XCTAssertFalse(store.add(link("one-more")))
        XCTAssertEqual(store.activeLinks.count, PlaylistServerLinkDocument.maximumActiveLinks)
    }

    func testOnlyOrdinaryPlaylistsAndDislikedCanKeepInSync() {
        func eligible(_ playlist: Playlist) -> Bool {
            PlaylistServerLinkPolicy.isEligible(
                playlistID: playlist.id, allowsManualSongMembership: playlist.allowsManualSongMembership,
                likedPlaylistID: MusicLibrary.likedSongsPlaylistID, dislikedPlaylistID: MusicLibrary.dislikedSongsPlaylistID
            )
        }
        XCTAssertTrue(eligible(Playlist(name: "Mine")))
        XCTAssertTrue(eligible(Playlist(id: MusicLibrary.dislikedSongsPlaylistID, name: "Disliked")))
        XCTAssertFalse(eligible(Playlist(id: MusicLibrary.likedSongsPlaylistID, name: "Liked")))
        XCTAssertFalse(eligible(Playlist(
            id: ServerPlaylistIdentity.playlistID(sourceID: "navidrome", serverPlaylistID: "p"), name: "Mirror"
        )))
    }
}
