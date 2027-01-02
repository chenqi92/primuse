#if os(tvOS)
import Foundation
import PrimuseKit
import UIKit
import XCTest
@testable import PrimuseTV

/// 电视上撤销一次匹配（#746）：曲库回到之前，本机改动台账也跟着改，手机快照再来时不会又补回刮到的值。
@MainActor
final class TVScrapeUndoTests: XCTestCase {
    func testUndoRestoresTheRowAndDropsTheLedgerEntry() async throws {
        let fixture = try TVLibraryStateTests.Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        var song = fixture.song("undo-\(UUID().uuidString)")
        song.albumTitle = "Harbour Notes"
        fixture.library.addSongs([song], affectedSourceIDs: [fixture.source.id])
        let songID = song.id
        addTeardownBlock { @MainActor in
            ScrapeUndoStore.shared.remove(songIDs: [songID])
            await TVMetadataOverrideStore.shared.remove(songID: songID)
            await MetadataAssetStore.shared.invalidateCoverCache(forSongID: songID)
        }

        var draft = ScrapeReviewDraft.manualOnly(song: song, settings: ScraperSettings(sources: []))
        var form = ScrapeManualMetadataForm(draft: draft)
        form.setText("Wrong Song", for: .title)
        form.setText("Wrong Album", for: .album)
        XCTAssertTrue(draft.applyManualEdits(from: form))
        let applied = await store.metadataScraper.apply(draft, coverData: nil)
        XCTAssertTrue(applied)
        XCTAssertEqual(fixture.library.song(id: songID)?.title, "Wrong Song")
        XCTAssertNotNil(ScrapeUndoStore.shared.records[songID])

        let undone = await store.metadataScraper.undoScrape(songID: songID)
        XCTAssertTrue(undone)
        let restored = try XCTUnwrap(fixture.library.song(id: songID))
        XCTAssertEqual(restored.title, song.title)
        XCTAssertEqual(restored.albumTitle, "Harbour Notes")
        XCTAssertNil(restored.userMetadataEditedAt)
        XCTAssertNil(ScrapeUndoStore.shared.records[songID])
        let ledger = await TVMetadataOverrideStore.shared.allEntries()
        XCTAssertFalse(ledger.contains { $0.songID == songID })

        await store.metadataScraper.replayOverrides()
        XCTAssertEqual(fixture.library.song(id: songID)?.title, song.title)
        let again = await store.metadataScraper.undoScrape(songID: songID)
        XCTAssertFalse(again, "there is nothing left to undo")
    }
}
#endif
