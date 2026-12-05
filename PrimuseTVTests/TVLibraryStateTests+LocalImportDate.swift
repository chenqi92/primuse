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
        let started = await store.runScan(source: source, lister: InterruptedListing(path: roots[1]), dirs: roots)
        XCTAssertTrue(started)
        guard case .failed = store.scanner.phase else { return XCTFail("The second root should interrupt the scan") }
        let firstDate = try row(roots[0] + "/Track.wav").dateAdded
        XCTAssertEqual(firstDate.timeIntervalSince1970, floor(firstDate.timeIntervalSince1970))
        XCTAssertGreaterThanOrEqual(firstDate.timeIntervalSince1970, floor(before.timeIntervalSince1970))

        // Make the previous completion and this unfinished queue ambiguous at source-store precision.
        let completionSecond = Date(timeIntervalSince1970: floor(firstDate.timeIntervalSince1970))
        try fixture.sources.updateLocalDurably(source.id) { $0.lastScannedAt = completionSecond }
        let current = try XCTUnwrap(fixture.sources.source(id: source.id))
        let checkpoint = fixture.directory.appendingPathComponent("scan-checkpoints/\(TVScanPipelinePolicy.hash32(source.id)).json")
        try FileManager.default.setAttributes([.modificationDate: completionSecond.addingTimeInterval(0.75)], ofItemAtPath: checkpoint.path)
        let untilNextSecond = completionSecond.addingTimeInterval(1).timeIntervalSinceNow
        if untilNextSecond > 0 { try await Task.sleep(for: .seconds(untilNextSecond)) }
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
        let copyDate = try row(roots[1] + "/Copy.wav").dateAdded
        XCTAssertEqual(copyDate.timeIntervalSince1970, floor(copyDate.timeIntervalSince1970))
        XCTAssertGreaterThanOrEqual(copyDate.timeIntervalSince1970, floor(beforeCopyScan.timeIntervalSince1970))
        XCTAssertGreaterThan(copyDate, firstDate)
        XCTAssertEqual(try row(roots[1] + "/Track.wav").dateAdded, firstDate)
    }

    @MainActor
    func testReceivedFileFirstSeenAfterTwoDaysGetsTheResumeDate() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        let source = try store.prepareTransferSource()
        let root = "/" + UUID().uuidString
        let directory = try TVLocalTransferSource.url(for: root)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let started = await store.runScan(source: source, lister: InterruptedListing(path: root), dirs: [root])
        XCTAssertTrue(started)
        guard case .failed = store.scanner.phase else { return XCTFail("The first directory should interrupt the scan") }

        let checkpoint = fixture.directory.appendingPathComponent("scan-checkpoints/\(TVScanPipelinePolicy.hash32(source.id)).json")
        var saved = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: checkpoint)) as? [String: Any])
        let old = floor(Date().timeIntervalSinceReferenceDate) - 2 * 86_400
        saved["localImportDate"] = old
        try JSONSerialization.data(withJSONObject: saved).write(to: checkpoint, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceReferenceDate: old + 60)], ofItemAtPath: checkpoint.path)
        let path = root + "/New.wav"
        try waveFixture().write(to: TVLocalTransferSource.url(for: path))
        let before = floor(Date().timeIntervalSince1970)
        let resumed = fixture.store()
        resumed.reload()
        let ran = await resumed.runScan(source: source, lister: TVLocalDirectoryLister(), dirs: [root])
        XCTAssertTrue(ran)
        XCTAssertEqual(resumed.scanner.phase, .done)
        let id = TVScanPipelinePolicy.songID(sourceID: source.id, path: path)
        let added = try XCTUnwrap(fixture.library.song(id: id)).dateAdded.timeIntervalSince1970
        XCTAssertEqual(added, floor(added))
        XCTAssertGreaterThanOrEqual(added, before)
        XCTAssertLessThanOrEqual(added, Date().timeIntervalSince1970)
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
