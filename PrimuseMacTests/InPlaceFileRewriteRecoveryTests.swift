import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

final class InPlaceFileRewriteRecoveryTests: XCTestCase {
    private var directory: URL!
    private var backups: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("InPlaceRewriteRecovery-\(UUID().uuidString)", isDirectory: true)
        backups = directory.appendingPathComponent("Backups", isDirectory: true)
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func writeFile(_ name: String, bytes: Data, in folder: URL? = nil) throws -> URL {
        let url = (folder ?? directory).appendingPathComponent(name)
        try bytes.write(to: url)
        return url
    }

    private func backupFiles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: backups.path)) ?? [])
            .filter { $0 != "pending-restores.json" }
    }

    private func writeLegacyPendingRestoreJSON(
        id: String = UUID().uuidString,
        sourceID: String = "fixture",
        fileURL: URL,
        fileBookmark: Data? = nil,
        backupFileName: String,
        originalSize: Int64,
        originalSHA256: String,
        damagedSize: Int64? = nil,
        damagedModified: Date? = nil
    ) throws {
        struct LegacyPendingRestore: Encodable {
            let id: String
            let sourceID: String
            let filePath: String
            let fileBookmark: Data?
            let backupFileName: String
            let originalSize: Int64
            let originalModified: Date?
            let originalSHA256: String
            let damagedSize: Int64?
            let damagedModified: Date?
            let createdAt: Date
        }
        let payload = [
            LegacyPendingRestore(
                id: id,
                sourceID: sourceID,
                filePath: fileURL.path,
                fileBookmark: fileBookmark,
                backupFileName: backupFileName,
                originalSize: originalSize,
                originalModified: nil,
                originalSHA256: originalSHA256,
                damagedSize: damagedSize,
                damagedModified: damagedModified,
                createdAt: Date()
            )
        ]
        let data = try JSONEncoder().encode(payload)
        try data.write(to: backups.appendingPathComponent("pending-restores.json"), options: .atomic)
    }

    func testRestorePendingWithoutDamagedSnapshotDropsBackupOnlyWhenTargetMatchesOriginalSHA256() throws {
        let original = Data(repeating: 0x11, count: 128_000)
        let song = try writeFile("song.flac", bytes: original)
        let backupURL = try writeFile("orig.flac", bytes: original, in: backups)
        let originalSHA = try SHA256FileDigest.hexDigest(at: backupURL)

        try writeLegacyPendingRestoreJSON(
            fileURL: song,
            backupFileName: backupURL.lastPathComponent,
            originalSize: Int64(original.count),
            originalSHA256: originalSHA,
            damagedSize: nil,
            damagedModified: nil
        )

        XCTAssertEqual(InPlaceFileRewrite.restorePending(sourceID: "fixture", backupDirectory: backups), 0)
        XCTAssertEqual(try Data(contentsOf: song), original)
        XCTAssertEqual(backupFiles(), [])
        XCTAssertTrue(InPlaceFileRewrite.pendingRestores(in: backups).isEmpty)
    }

    func testRestorePendingWithoutDamagedSnapshotNeverDeletesBackupForAmbiguousLegacyEntry() throws {
        let original = Data(repeating: 0x11, count: 128_000)
        let unknownContent = Data(repeating: 0x44, count: 96_000)
        let song = try writeFile("song.flac", bytes: unknownContent)
        let backupURL = try writeFile("orig.flac", bytes: original, in: backups)
        let originalSHA = try SHA256FileDigest.hexDigest(at: backupURL)

        try writeLegacyPendingRestoreJSON(
            fileURL: song,
            backupFileName: backupURL.lastPathComponent,
            originalSize: Int64(original.count),
            originalSHA256: originalSHA,
            damagedSize: nil,
            damagedModified: nil
        )

        XCTAssertEqual(InPlaceFileRewrite.restorePending(sourceID: "fixture", backupDirectory: backups), 0)
        XCTAssertEqual(try Data(contentsOf: song), unknownContent, "ambiguous non-empty file is not blindly overwritten")
        XCTAssertEqual(backupFiles(), ["orig.flac"], "the only valid original backup must survive")
        XCTAssertEqual(InPlaceFileRewrite.pendingRestores(in: backups).count, 1)
    }

    func testRestorePendingWithoutDamagedSnapshotRestoresEmptyTruncatedTarget() throws {
        let original = Data(repeating: 0x22, count: 128_000)
        let song = try writeFile("song.flac", bytes: Data())
        let backupURL = try writeFile("orig.flac", bytes: original, in: backups)
        let originalSHA = try SHA256FileDigest.hexDigest(at: backupURL)

        try writeLegacyPendingRestoreJSON(
            fileURL: song,
            backupFileName: backupURL.lastPathComponent,
            originalSize: Int64(original.count),
            originalSHA256: originalSHA,
            damagedSize: nil,
            damagedModified: nil
        )

        XCTAssertEqual(InPlaceFileRewrite.restorePending(sourceID: "fixture", backupDirectory: backups), 1)
        XCTAssertEqual(try Data(contentsOf: song), original)
        XCTAssertEqual(backupFiles(), [])
        XCTAssertTrue(InPlaceFileRewrite.pendingRestores(in: backups).isEmpty)
    }

    func testRestorePendingWithoutDamagedSnapshotRestoresProvenPartialWrite() throws {
        let original = Data(repeating: 0x1A, count: 2_000_000)
        let edited = Data(repeating: 0x2B, count: 3_000_000)
        let song = try writeFile("song.flac", bytes: original)
        let source = try writeFile("edited.flac", bytes: edited)

        XCTAssertThrowsError(try InPlaceFileRewrite.rewrite(
            song,
            with: source,
            sourceID: "fixture",
            backupDirectory: backups,
            faults: .init(failWriteAfterBytes: 1_000_000, failRestore: true, omitDamagedSnapshot: true)
        )) { error in
            guard case InPlaceFileRewrite.Failure.backupKept = error else { return XCTFail("\(error)") }
        }

        let pending = InPlaceFileRewrite.pendingRestores(in: backups)
        XCTAssertEqual(pending.count, 1)
        XCTAssertNil(pending.first?.damagedSize)
        XCTAssertNil(pending.first?.damagedModified)
        XCTAssertNotNil(pending.first?.attemptedWritePrefixSHA256)
        XCTAssertNotEqual(try Data(contentsOf: song), original)

        XCTAssertEqual(InPlaceFileRewrite.restorePending(sourceID: "fixture", backupDirectory: backups), 1)
        XCTAssertEqual(try Data(contentsOf: song), original)
        XCTAssertEqual(backupFiles(), [])
        XCTAssertTrue(InPlaceFileRewrite.pendingRestores(in: backups).isEmpty)
    }

    func testRestorePendingKeepsBackupWhenTargetIsTemporarilyUnreadableOrMissing() throws {
        let original = Data(repeating: 0x33, count: 128_000)
        let song = try writeFile("song.flac", bytes: Data())
        let backupURL = try writeFile("orig.flac", bytes: original, in: backups)
        let originalSHA = try SHA256FileDigest.hexDigest(at: backupURL)

        try writeLegacyPendingRestoreJSON(
            fileURL: song,
            backupFileName: backupURL.lastPathComponent,
            originalSize: Int64(original.count),
            originalSHA256: originalSHA,
            damagedSize: nil,
            damagedModified: nil
        )

        // Make target unreadable so SHA-256 read fails transiently.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: song.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: song.path) }

        XCTAssertEqual(InPlaceFileRewrite.restorePending(sourceID: "fixture", backupDirectory: backups), 0)
        XCTAssertEqual(backupFiles(), ["orig.flac"], "transient read failure must keep the backup")
        XCTAssertEqual(InPlaceFileRewrite.pendingRestores(in: backups).count, 1)

        // Restore permissions and verify recovery succeeds on the next pass.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: song.path)
        XCTAssertEqual(InPlaceFileRewrite.restorePending(sourceID: "fixture", backupDirectory: backups), 1)
        XCTAssertEqual(try Data(contentsOf: song), original)
        XCTAssertEqual(backupFiles(), [])
        XCTAssertTrue(InPlaceFileRewrite.pendingRestores(in: backups).isEmpty)
    }

    func testRestorePendingResolvesSecurityScopedBookmarkAfterTargetMoves() throws {
        let original = Data(repeating: 0x55, count: 128_000)
        let song = try writeFile("song.flac", bytes: Data())
        let bookmark = try song.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let movedSong = directory.appendingPathComponent("renamed-song.flac")
        try FileManager.default.moveItem(at: song, to: movedSong)

        let backupURL = try writeFile("orig.flac", bytes: original, in: backups)
        let originalSHA = try SHA256FileDigest.hexDigest(at: backupURL)

        try writeLegacyPendingRestoreJSON(
            fileURL: song,
            fileBookmark: bookmark,
            backupFileName: backupURL.lastPathComponent,
            originalSize: Int64(original.count),
            originalSHA256: originalSHA,
            damagedSize: nil,
            damagedModified: nil
        )

        XCTAssertEqual(InPlaceFileRewrite.restorePending(sourceID: "fixture", backupDirectory: backups), 1)
        XCTAssertEqual(try Data(contentsOf: movedSong), original)
        XCTAssertEqual(backupFiles(), [])
        XCTAssertTrue(InPlaceFileRewrite.pendingRestores(in: backups).isEmpty)
    }

    /// 写坏、又没放回去之后再改同一首歌:改之前先把原文件放回去。改成了就不能再拿旧备份盖掉它。
    func testLaterEditIsNeverOverwrittenByTheOldBackup() throws {
        let original = Data(repeating: 0x1A, count: 200_000)
        let song = try writeFile("song.flac", bytes: original)
        try damage(song, writing: Data(repeating: 0x2B, count: 300_000))

        try InPlaceFileRewrite.settlePending(for: song, sourceID: "fixture", backupDirectory: backups)
        XCTAssertEqual(try Data(contentsOf: song), original, "先放回原文件,再在它上面改")
        XCTAssertTrue(InPlaceFileRewrite.pendingRestores(in: backups).isEmpty)

        try damage(song, writing: Data(repeating: 0x3C, count: 300_000))
        let edited = Data(repeating: 0x4D, count: 250_000)
        try edited.write(to: song)
        InPlaceFileRewrite.forgetPending(for: song, sourceID: "fixture", in: backups)
        XCTAssertTrue(InPlaceFileRewrite.pendingRestores(in: backups).isEmpty)
        XCTAssertEqual(backupFiles(), [])
        XCTAssertEqual(InPlaceFileRewrite.restorePending(sourceID: "fixture", backupDirectory: backups), 0)
        XCTAssertEqual(try Data(contentsOf: song), edited)
    }

    /// 改别的歌时,这首的备份原样留着。
    func testPendingRestoreOfAnotherSongIsLeftAlone() throws {
        let original = Data(repeating: 0x1A, count: 200_000)
        let damaged = try writeFile("damaged.flac", bytes: original)
        let healthy = try writeFile("healthy.flac", bytes: Data(repeating: 0x55, count: 1_000))
        try damage(damaged, writing: Data(repeating: 0x2B, count: 300_000))

        try InPlaceFileRewrite.settlePending(for: healthy, sourceID: "fixture", backupDirectory: backups)
        InPlaceFileRewrite.forgetPending(for: healthy, sourceID: "fixture", in: backups)
        XCTAssertEqual(InPlaceFileRewrite.pendingRestores(in: backups).count, 1)
        XCTAssertEqual(backupFiles().count, 1)
        XCTAssertEqual(InPlaceFileRewrite.restorePending(sourceID: "fixture", backupDirectory: backups), 1)
        XCTAssertEqual(try Data(contentsOf: damaged), original)
    }

    /// 磁盘换了挂载点,在音乐源里按名字找到一个同名文件,内容却对不上:多半是另一首歌,唯一的备份不能因此删掉。
    func testFileWithTheSameNameNeverDropsTheOnlyBackup() throws {
        let original = Data(repeating: 0x11, count: 128_000)
        let backupURL = try writeFile("orig.flac", bytes: original, in: backups)
        let otherFolder = directory.appendingPathComponent("Harbour Lights", isDirectory: true)
        try FileManager.default.createDirectory(at: otherFolder, withIntermediateDirectories: true)
        let namesake = try writeFile("01.flac", bytes: Data(repeating: 0x77, count: 90_000), in: otherFolder)
        try writeLegacyPendingRestoreJSON(
            fileURL: directory.appendingPathComponent("Paper Boats/01.flac"),
            backupFileName: backupURL.lastPathComponent,
            originalSize: Int64(original.count),
            originalSHA256: try SHA256FileDigest.hexDigest(at: backupURL),
            damagedSize: 60_000,
            damagedModified: Date(timeIntervalSince1970: 1_700_000_000)
        )

        XCTAssertEqual(InPlaceFileRewrite.restorePending(
            sourceID: "fixture", backupDirectory: backups, currentPathResolver: { _ in namesake }
        ), 0)
        XCTAssertEqual(backupFiles(), ["orig.flac"])
        XCTAssertEqual(InPlaceFileRewrite.pendingRestores(in: backups).count, 1)
        XCTAssertEqual(try Data(contentsOf: namesake), Data(repeating: 0x77, count: 90_000))
    }

    /// 写到一半失败,放回也失败:留下一份备份和一笔记录。
    private func damage(_ song: URL, writing edited: Data) throws {
        let source = try writeFile("edited-\(UUID().uuidString).flac", bytes: edited)
        XCTAssertThrowsError(try InPlaceFileRewrite.rewrite(
            song, with: source, sourceID: "fixture", backupDirectory: backups,
            faults: .init(failWriteAfterBytes: 80_000, failRestore: true)
        ))
        XCTAssertEqual(InPlaceFileRewrite.pendingRestores(in: backups).count, 1)
    }
}
