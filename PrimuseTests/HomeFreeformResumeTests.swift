#if os(iOS) || os(macOS)
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class HomeFreeformResumeTests: XCTestCase {
    func testFreeformBlockAndCollectionResumeKeysAndOffers() throws {
        let suiteName = "primuse.test.freeformResume.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let ledger = PlaylistResumeLedger(defaults: defaults)

        let blockID = HomeFreeformPlaybackCoordinator.blockResumeID("blk-1")
        XCTAssertTrue(blockID.hasPrefix(PlaylistResumeTracking.freeformContainerPrefix))

        let playlistItem = HomeFreeformCardItem(
            id: "pl-item", title: "Mix", subtitle: "", badge: nil, tintHex: nil,
            symbolName: "music.note.list", coverSongs: [],
            payload: .playlist(Playlist(id: "pl-1", name: "Mix"), songCount: 3)
        )
        let albumItem = HomeFreeformCardItem(
            id: "alb-item", title: "Album", subtitle: "", badge: nil, tintHex: nil,
            symbolName: "square.stack", coverSongs: [],
            payload: .album(Album(id: "alb-1", title: "Album"))
        )
        let artistItem = HomeFreeformCardItem(
            id: "art-item", title: "Artist", subtitle: "", badge: nil, tintHex: nil,
            symbolName: "person", coverSongs: [],
            payload: .artist(Artist(id: "art-1", name: "Artist"))
        )
        XCTAssertEqual(HomeFreeformPlaybackCoordinator.itemResumeID(playlistItem), "pl-1")
        XCTAssertEqual(HomeFreeformPlaybackCoordinator.itemResumeID(albumItem), "freeform:album:alb-1")
        XCTAssertEqual(HomeFreeformPlaybackCoordinator.itemResumeID(artistItem), "freeform:artist:art-1")

        let recorder = PlaylistResumeRecorder(ledger: ledger)
        recorder.begin(playlistID: blockID)
        recorder.songChanged(to: "s2", isMember: true, duration: 240)
        recorder.progress(songID: "s2", position: 75, duration: 240, force: true)

        let offer = try XCTUnwrap(
            PlaylistResumePolicy.offer(point: ledger.point(for: blockID), songIDs: ["s1", "s2", "s3"], currentSongID: nil)
        )
        XCTAssertEqual(offer.songID, "s2")
        XCTAssertEqual(offer.index, 1)
        XCTAssertEqual(offer.position, 75, accuracy: 0.1)
        XCTAssertTrue(HomeFreeformPlaybackCoordinator.hasSavedResumePoint(for: albumItem, ledger: ledger) == false)

        ledger.save(PlaylistResumePoint(playlistID: "freeform:album:alb-1", songID: "s2", position: 42, duration: 200))
        XCTAssertTrue(HomeFreeformPlaybackCoordinator.hasSavedResumePoint(for: albumItem, ledger: ledger))
    }
}
#endif
