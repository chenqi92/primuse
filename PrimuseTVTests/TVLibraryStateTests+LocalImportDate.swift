#if os(tvOS)
import Foundation
import PrimuseKit
import XCTest
@testable import PrimuseTV

extension TVLibraryStateTests {
    @MainActor
    func testReceivedFileImportDatesSurviveAnInterruptedScanAndALaterCopy() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        let source = try store.prepareTransferSource()
        let name = UUID().uuidString
        let folder = TVLocalTransferSource.root.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: folder) }
        let roots = ["/\(name)/A", "/\(name)/B"]
        let old = Date(timeIntervalSince1970: 1_420_070_400)
        for root in roots {
            let dir = try TVLocalTransferSource.url(for: root)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("Track.wav")
            try waveFixture().write(to: url)
            try FileManager.default.setAttributes([.creationDate: old, .modificationDate: old], ofItemAtPath: url.path)
        }
        func row(_ path: String) throws -> Song {
            try XCTUnwrap(fixture.library.song(id: TVScanPipelinePolicy.songID(sourceID: source.id, path: path)))
        }
        let before = Date()
        let previousScan = Date(timeIntervalSince1970: floor(before.timeIntervalSince1970))
        try fixture.sources.updateLocalDurably(source.id) { $0.lastScannedAt = previousScan }
        let current = try XCTUnwrap(fixture.sources.source(id: source.id))
        let started = await store.runScan(source: current, lister: InterruptedListing(path: roots[1]), dirs: roots)
        XCTAssertTrue(started)
        guard case .failed = store.scanner.phase else { return XCTFail("The second root should interrupt the scan") }
        let firstDate = try row(roots[0] + "/Track.wav").dateAdded
        XCTAssertGreaterThanOrEqual(firstDate, before)

        // The previous scan finished in the same persisted second as this checkpoint.
        let checkpoint = fixture.directory.appendingPathComponent("scan-checkpoints/\(TVScanPipelinePolicy.hash32(source.id)).json")
        try FileManager.default.setAttributes([.modificationDate: previousScan.addingTimeInterval(0.75)], ofItemAtPath: checkpoint.path)
        let duringPause = roots[0] + "/DuringPause.wav"
        try waveFixture().write(to: TVLocalTransferSource.url(for: duringPause))
        let resumedStore = fixture.store()
        resumedStore.reload()
        let resumed = await resumedStore.runScan(source: current, lister: TVLocalDirectoryLister(), dirs: roots)
        XCTAssertTrue(resumed)
        XCTAssertEqual(resumedStore.scanner.phase, .done)
        XCTAssertEqual(try row(roots[0] + "/Track.wav").dateAdded, firstDate)
        XCTAssertEqual(try row(roots[1] + "/Track.wav").dateAdded, firstDate)
        XCTAssertEqual(try row(duringPause).dateAdded, firstDate)

        try FileManager.default.copyItem(at: TVLocalTransferSource.url(for: roots[1] + "/Track.wav"),
                                         to: TVLocalTransferSource.url(for: roots[1] + "/Copy.wav"))
        let beforeCopyScan = Date()
        let latest = try XCTUnwrap(fixture.sources.source(id: source.id))
        let rescanned = await resumedStore.runScan(source: latest, lister: TVLocalDirectoryLister(), dirs: roots)
        XCTAssertTrue(rescanned)
        XCTAssertEqual(resumedStore.scanner.phase, .done)
        XCTAssertGreaterThanOrEqual(try row(roots[1] + "/Copy.wav").dateAdded, beforeCopyScan)
        XCTAssertGreaterThan(try row(roots[1] + "/Copy.wav").dateAdded, firstDate)
        XCTAssertEqual(try row(roots[1] + "/Track.wav").dateAdded, firstDate)
    }

    private struct InterruptedListing: TVDirectoryLister {
        let path: String
        func list(_ directory: String) async throws -> [TVDirEntry] {
            if directory == path { throw CocoaError(.fileReadUnknown) }
            return try await TVLocalDirectoryLister().list(directory)
        }
    }
}
#endif
