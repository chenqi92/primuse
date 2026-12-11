import Foundation
import PrimuseKit
import XCTest
@testable import PrimuseTV

@MainActor
final class TVRecordingCreditTests: XCTestCase {
    func testNaturalReadUpdatesCreditsAndAReopenedInspectionSurvivesSnapshotTransfer() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let song = Song(id: "flac", title: "Track", artistName: "Host", duration: 42, fileFormat: .flac,
                        filePath: "/track.flac", sourceID: "source")
        var metadata = FileMetadataReader.Metadata()
        metadata.contentMetadata = .init(artistCredits: [.init(name: "Guest", role: "Vocals")])
        let credited = TVMetadataEnricher.applying(metadata, to: song, duration: song.duration)
        XCTAssertEqual(credited.contentMetadata?.artistCredits, [.init(name: "Guest", role: "Vocals")])
        metadata.contentMetadata = .init(artistCredits: [])
        let cleared = TVMetadataEnricher.applying(metadata, to: credited, duration: song.duration)
        XCTAssertEqual(cleared.contentMetadata?.artistCredits, [])
        let inspections = TVMetadataInspectionStore(url: url)
        await inspections.record(cleared, complete: true)
        await inspections.flush()
        let transferred = try JSONDecoder().decode(Song.self, from: JSONEncoder().encode(cleared))
        XCTAssertNil(transferred.contentMetadata)
        let reopened = TVMetadataInspectionStore(url: url)
        let current = await reopened.isCurrent(transferred)
        XCTAssertTrue(current)
    }
}
