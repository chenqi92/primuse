import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

extension BackfillWorkerWithoutTheModelTests {
    func testCompletedFileWithoutCreditsDoesNotReenterBackfill() async throws {
        let name = "legacy-track-credits"
        var old = Self.row("old", "Track", album: "Compilation", artist: "Host", path: "/Album/old.flac")
        old.albumArtistName = "Various Artists"
        old.audioCodec = .flac
        old.bitDepth = 16
        old.coverArtFileName = "cover.jpg"
        var checked = old
        checked.id = "checked"
        checked.filePath = "/Album/checked.flac"
        checked.contentMetadata = .init(artistCredits: [])
        let newFile = bareRows(name, count: 1, folders: 1)[0]
        let (library, _) = try makeLaunchedTwin(name, songs: [old, checked, newFile])
        await library.waitForCatalogMirror()
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)
        let flags = LibraryCatalogMaintenanceDelta(setFlags: [.titleChecked, .albumArtistChecked, .artistChecked])
        try catalog.applyMaintenance([(old.id, flags), (checked.id, flags)])
        addTeardownBlock { @MainActor in
            await library.stopCatalogMirror()
            catalog.close()
        }
        let service = try await backfill(for: library, name)
        defer { service.stop() }
        let pending = await service.pickNextBatchOffMain(limit: 10, allowedSourceIDs: [Self.sourceA])
        XCTAssertEqual(pending.map(\.id), [newFile.id])
        XCTAssertEqual(try catalog.song(id: checked.id)?.contentMetadata?.artistCredits, [])
        guard case .snapshot(let data) = await library.portableSnapshotIncludingSongs(byteLimit: 64 << 20) else {
            return XCTFail("Expected a portable library snapshot")
        }
        let snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try XCTUnwrap(snapshot["songs"] as? [[String: Any]])
        let exported = try XCTUnwrap(rows.first { $0["id"] as? String == checked.id })
        XCTAssertNil(exported["contentMetadata"])
    }
}
