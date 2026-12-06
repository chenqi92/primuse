import Foundation
import Testing
@testable import PrimuseKit

extension ScanCheckpointPreparationTests {
    @Test("Local imports keep a recent checkpoint and start a new batch after 24 hours without a checkpoint")
    func localImportCheckpointAge() throws {
        let start = Date(timeIntervalSinceReferenceDate: Double(723_456_790).nextDown)
        let firstSecond = Date(timeIntervalSinceReferenceDate: 723_456_789)
        let progress = firstSecond.addingTimeInterval(3 * 86_400)
        var checkpoint = ScanCheckpointPreparationPolicy.preparingCheckpoint(
            existing: nil, directories: ["/Music"], mode: .deep, localImportDate: start, now: start
        )
        #expect(checkpoint.localImportDate == firstSecond)
        checkpoint.updatedAt = progress
        checkpoint.directoryState = SourceScanResumeState(pendingDirectories: ["/Music/next"])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try encoder.encode(checkpoint)
        let saved = try decoder.decode(ScanCheckpoint.self, from: data)
        #expect(saved.localImportDate == firstSecond)
        let boundary = progress.addingTimeInterval(86_400)
        func resume(_ checkpoint: ScanCheckpoint, at now: Date) -> ScanCheckpoint {
            ScanCheckpointPreparationPolicy.preparingCheckpoint(
                existing: checkpoint, directories: ["/Music"], mode: .automatic, localImportDate: now, now: now
            )
        }
        #expect(resume(saved, at: boundary.addingTimeInterval(-0.25)).localImportDate == firstSecond)
        #expect(resume(saved, at: boundary).localImportDate == boundary)
        let renewed = resume(saved, at: boundary.addingTimeInterval(0.25))
        #expect(renewed.localImportDate == boundary)
        #expect(renewed.directoryState == saved.directoryState)
        #expect(resume(renewed, at: boundary.addingTimeInterval(60)).localImportDate == boundary)

        var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let storedDate = fields.removeValue(forKey: "localImportDate")
        #expect(storedDate is String)
        let legacy = try decoder.decode(ScanCheckpoint.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(legacy.localImportDate == nil)
        let upgraded = resume(legacy, at: boundary)
        #expect(upgraded.localImportDate == boundary)
        #expect(upgraded.directoryState == saved.directoryState)
    }
}
