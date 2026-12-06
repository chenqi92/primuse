import XCTest
import PrimuseKit
@testable import Primuse

final class QuarantinedAudioCachePruneTests: XCTestCase {
    func testPruneQuarantinedAudioCacheEvictsExpiredAndRedundantRecords() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quarantine-prune-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let formatter = ISO8601DateFormatter()

        func makeRecord(
            sourceID: String,
            recordID: String,
            age: TimeInterval,
            includeMetadata: Bool = true,
            payloadBytes: Int = 4_096
        ) throws -> URL {
            let recordDir = root
                .appendingPathComponent(sourceID, isDirectory: true)
                .appendingPathComponent(recordID, isDirectory: true)
            let payloadDir = recordDir.appendingPathComponent("payload", isDirectory: true)
            try FileManager.default.createDirectory(at: payloadDir, withIntermediateDirectories: true)
            try Data(repeating: 0x5A, count: payloadBytes)
                .write(to: payloadDir.appendingPathComponent("track.flac"))
            let timestamp = now.addingTimeInterval(-age)
            if includeMetadata {
                let json = #"{"quarantinedAt":"\#(formatter.string(from: timestamp))"}"#
                try Data(json.utf8).write(to: recordDir.appendingPathComponent("metadata.json"))
            } else {
                try FileManager.default.setAttributes(
                    [.modificationDate: timestamp],
                    ofItemAtPath: recordDir.path
                )
            }
            return recordDir
        }

        let sourceAOld = try makeRecord(sourceID: "source-a", recordID: "older", age: 3 * 86_400)
        let sourceANew = try makeRecord(sourceID: "source-a", recordID: "newer", age: 3_600)
        let sourceAWriting = try makeRecord(
            sourceID: "source-a",
            recordID: "writing",
            age: 30,
            includeMetadata: false
        )
        let sourceBExpired = try makeRecord(
            sourceID: "source-b",
            recordID: "expired",
            age: AudioCacheQuarantineRetentionPolicy.retentionInterval + 60
        )
        let leftoverStaged = root.appendingPathComponent(
            "\(SourceFileCacheLayout.stagedDeletionPrefix)quarantine-interrupted",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: leftoverStaged, withIntermediateDirectories: true)
        try Data(repeating: 0x33, count: 8_192)
            .write(to: leftoverStaged.appendingPathComponent("leftover.flac"))

        let sizeBefore = SourceManager.quarantinedAudioCacheSize(under: root)
        XCTAssertGreaterThan(sizeBefore, 0)
        let sizeWithoutStaged = SourceManager.allocatedFileBytes(under: sourceAOld)
            + SourceManager.allocatedFileBytes(under: sourceANew)
            + SourceManager.allocatedFileBytes(under: sourceAWriting)
            + SourceManager.allocatedFileBytes(under: sourceBExpired)
        XCTAssertEqual(sizeBefore, sizeWithoutStaged)

        let outcome = await SourceManager.pruneQuarantinedAudioCache(at: root, now: now)
        XCTAssertEqual(outcome.evictedRecords, 2)
        XCTAssertEqual(outcome.resumedStagedCount, 1)

        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceAOld.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceANew.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceAWriting.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceBExpired.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("source-b").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftoverStaged.path))

        let sizeAfter = SourceManager.quarantinedAudioCacheSize(under: root)
        XCTAssertEqual(
            sizeAfter,
            SourceManager.allocatedFileBytes(under: sourceANew)
                + SourceManager.allocatedFileBytes(under: sourceAWriting)
        )

        // 手动清除只删活跃记录，不碰后台正在回收的 staged 目录并回报其存在。
        let inProgressStaged = root.appendingPathComponent(
            "\(SourceFileCacheLayout.stagedDeletionPrefix)quarantine-active",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: inProgressStaged, withIntermediateDirectories: true)
        try Data(repeating: 0x11, count: 4_096)
            .write(to: inProgressStaged.appendingPathComponent("deleting.flac"))

        let clearResult = SourceManager.clearActiveQuarantinedAudioCache(at: root)
        XCTAssertEqual(clearResult.failedCount, 0)
        XCTAssertEqual(clearResult.freedBytes, sizeAfter)
        XCTAssertTrue(clearResult.hasStagedDeletions)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceANew.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceAWriting.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: inProgressStaged.path))
        XCTAssertEqual(SourceManager.quarantinedAudioCacheSize(under: root), 0)

        let finalOutcome = await SourceManager.pruneQuarantinedAudioCache(at: root, now: now)
        XCTAssertEqual(finalOutcome.evictedRecords, 0)
        XCTAssertEqual(finalOutcome.resumedStagedCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }
}
