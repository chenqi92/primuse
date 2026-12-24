import Darwin
import Foundation
import XCTest
@testable import PrimuseKit

final class OfflineDownloadFileStoreTests: XCTestCase {
    private var root: URL!
    private var store: OfflineDownloadFileStore!
    private let path = "source/1234567890abcdef.flac"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = OfflineDownloadFileStore(directory: root.appendingPathComponent("Documents/Downloads"),
                                        indexURL: root.appendingPathComponent("Private/index.json"))
    }

    override func tearDownWithError() throws {
        store = nil
        try FileManager.default.removeItem(at: root)
    }

    private func audio(_ name: String = "cache.flac", bytes: UInt8 = 7) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(repeating: bytes, count: 4096).write(to: url)
        return url
    }

    func testCompactFormatSurvivesNamingReplacementAndRestart() throws {
        func compact(_ format: StreamTranscodeFormat) throws -> URL {
            let url = try audio(format.rawValue + ".compact.m4a")
            let record = OfflineCompactArtifactRecord(originalByteCount: 10000, bitRateKbps: 192, format: format)
            let bytes = Array(record.serialized.utf8)
            let status = bytes.withUnsafeBytes {
                setxattr(url.path, OfflineDownloadQualityPolicy.compactRecordAttributeName,
                         $0.baseAddress, $0.count, 0, 0)
            }
            XCTAssertEqual(status, 0)
            return url
        }
        let aac = try store.publish(compact(.aac), for: path, kind: .compact, displayName: "Track")
        let mp3 = try store.publish(compact(.mp3), for: path, kind: .compact, displayName: "Track")
        XCTAssertEqual(mp3.pathExtension, "mp3")
        XCTAssertFalse(FileManager.default.fileExists(atPath: aac.path))
        XCTAssertEqual(store.fileURL(for: path, kind: .compact), mp3)
        let renamed = mp3.deletingLastPathComponent().appendingPathComponent("My Track.mp3")
        try FileManager.default.moveItem(at: mp3, to: renamed)
        XCTAssertEqual(try store.reconcile(), [path])
        let opus = try store.publish(compact(.opus), for: path, kind: .compact)
        XCTAssertEqual(opus.lastPathComponent, "My Track.opus")
        XCTAssertFalse(FileManager.default.fileExists(atPath: renamed.path))
        let restarted = OfflineDownloadFileStore(directory: store.directory,
                                                indexURL: root.appendingPathComponent("Private/index.json"))
        XCTAssertEqual(restarted.fileURL(for: path, kind: .compact), opus)
        try FileManager.default.removeItem(at: opus)
        let restoredAAC = try restarted.publish(compact(.aac), for: path, kind: .compact)
        XCTAssertEqual(restoredAAC.lastPathComponent, "My Track.m4a")
        XCTAssertEqual(restarted.fileURL(for: path, kind: .compact), restoredAAC)
    }

    func testClearingTheEntireCacheDoesNotRemoveTheDownload() throws {
        let cached = try audio()
        let downloaded = try store.publish(cached, for: path, kind: .original, displayName: "歌手 - 歌名")
        let cacheInode = try FileManager.default.attributesOfItem(atPath: cached.path)[.systemFileNumber] as? NSNumber
        let downloadInode = try FileManager.default.attributesOfItem(atPath: downloaded.path)[.systemFileNumber] as? NSNumber
        XCTAssertEqual(cacheInode, downloadInode)
        try FileManager.default.removeItem(at: cached)
        XCTAssertEqual(try store.reconcile(), [])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.fileURL(for: path, kind: .original))),
                       Data(repeating: 7, count: 4096))
        XCTAssertTrue(downloaded.lastPathComponent.contains("歌手 - 歌名"))
        XCTAssertFalse(store.wasExternallyRemoved(path))
    }

    func testRenamingAndMovingInDownloadsSurvivesRestart() throws {
        let downloaded = try store.publish(audio(), for: path, kind: .original)
        let folder = store.directory.appendingPathComponent("我收藏的音乐")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let renamed = folder.appendingPathComponent("自定义歌名.flac")
        try FileManager.default.moveItem(at: downloaded, to: renamed)
        XCTAssertEqual(try store.reconcile(), [path])
        XCTAssertEqual(store.fileURL(for: path, kind: .original), renamed)
        try store.setDisplayName("不应覆盖用户的名字", for: path)
        XCTAssertEqual(store.fileURL(for: path, kind: .original), renamed)

        let restarted = OfflineDownloadFileStore(directory: store.directory,
                                                indexURL: root.appendingPathComponent("Private/index.json"))
        XCTAssertEqual(restarted.fileURL(for: path, kind: .original), renamed)
    }

    func testReassigningKeepsTheVisibleFileInPlaceAfterRestart() throws {
        let visible = try store.publish(audio(), for: path, kind: .original, displayName: "Track")
        let moved = "source/fedcba0987654321.flac"
        XCTAssertTrue(try store.reassign(path, to: moved))
        XCTAssertFalse(store.manages(path))
        XCTAssertNil(store.fileURL(for: path, kind: .original))
        XCTAssertEqual(store.fileURL(for: moved, kind: .original), visible)
        let restarted = OfflineDownloadFileStore(directory: store.directory,
                                                indexURL: root.appendingPathComponent("Private/index.json"))
        XCTAssertEqual(try restarted.paths(), [moved])
        XCTAssertEqual(restarted.fileURL(for: moved, kind: .original), visible)
        XCTAssertEqual(try restarted.reconcile(), [])
    }

    func testReassigningNeverReplacesAnExistingDownload() throws {
        let moved = "source/fedcba0987654321.flac"
        let old = try store.publish(audio(), for: path, kind: .original, displayName: "Old")
        let current = try store.publish(audio("other.flac", bytes: 9), for: moved, kind: .original, displayName: "Current")
        XCTAssertFalse(try store.reassign(path, to: moved))
        XCTAssertFalse(try store.reassign("source/missing.flac", to: "source/anything.flac"))
        XCTAssertEqual(store.fileURL(for: path, kind: .original), old)
        XCTAssertEqual(store.fileURL(for: moved, kind: .original), current)
    }

    func testDeletingInFilesDoesNotRecoverFromTheSurvivingCacheLink() throws {
        let cached = try audio()
        let downloaded = try store.publish(cached, for: path, kind: .original)
        try FileManager.default.removeItem(at: downloaded)
        XCTAssertEqual(try store.reconcile(), [path])
        XCTAssertNil(store.fileURL(for: path, kind: .original))
        XCTAssertFalse(store.manages(path))
        XCTAssertTrue(store.wasExternallyRemoved(path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cached.path))
        let restarted = OfflineDownloadFileStore(directory: store.directory,
                                                indexURL: root.appendingPathComponent("Private/index.json"))
        XCTAssertTrue(restarted.wasExternallyRemoved(path))
        try restarted.publish(cached, for: path, kind: .original)
        XCTAssertFalse(restarted.wasExternallyRemoved(path))
        XCTAssertNotNil(restarted.fileURL(for: path, kind: .original))
    }

    func testDeletingOriginalKeepsCompactDownloadAndItsOwnership() throws {
        let original = try store.publish(audio(), for: path, kind: .original)
        let compact = try store.publish(audio("compact.m4a", bytes: 3), for: path, kind: .compact)
        try FileManager.default.removeItem(at: original)
        _ = try store.reconcile()
        XCTAssertNil(store.fileURL(for: path, kind: .original))
        XCTAssertEqual(store.fileURL(for: path, kind: .compact), compact)
        XCTAssertFalse(store.wasExternallyRemoved(path))
    }

    func testPublishingRefreshRetainsTheUserFilenameAndReplacesTheBytes() throws {
        let original = try store.publish(audio(), for: path, kind: .original)
        let renamed = store.directory.appendingPathComponent("my song.flac")
        try FileManager.default.moveItem(at: original, to: renamed)
        _ = try store.reconcile()
        let updated = try store.publish(audio("refresh.flac", bytes: 9), for: path, kind: .original)
        XCTAssertEqual(updated, renamed)
        XCTAssertEqual(try Data(contentsOf: renamed), Data(repeating: 9, count: 4096))
    }

    func testNamesCannotEscapeDownloadsOrOverwriteUnrelatedFiles() throws {
        let original = try store.publish(audio(), for: path, kind: .original, displayName: "../../Song")
        XCTAssertTrue(original.path.hasPrefix(store.directory.path + "/"))
        try FileManager.default.removeItem(at: original)
        try Data([1, 2, 3]).write(to: original)
        let updated = try store.publish(audio("new.flac", bytes: 9), for: path, kind: .original)
        XCTAssertNotEqual(updated, original)
        XCTAssertEqual(try Data(contentsOf: original), Data([1, 2, 3]))
        XCTAssertEqual(try Data(contentsOf: updated), Data(repeating: 9, count: 4096))
    }

    func testUnreadableIndexNeverTreatsAnExistingDownloadAsUnmanagedCache() throws {
        let downloaded = try store.publish(audio(), for: path, kind: .original)
        try Data("invalid index".utf8).write(to: root.appendingPathComponent("Private/index.json"))
        let restarted = OfflineDownloadFileStore(directory: store.directory,
                                                indexURL: root.appendingPathComponent("Private/index.json"))
        XCTAssertThrowsError(try restarted.reconcile())
        XCTAssertThrowsError(try restarted.remove(path))
        XCTAssertTrue(restarted.manages(path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: downloaded.path))
    }

    func testMissingTransferDoesNotReplaceExistingDownload() throws {
        let downloaded = try store.publish(audio(), for: path, kind: .original)
        XCTAssertThrowsError(try store.publish(root.appendingPathComponent("missing.flac"), for: path, kind: .original))
        XCTAssertEqual(try Data(contentsOf: downloaded), Data(repeating: 7, count: 4096))
    }

    func testInterruptedJournalAppendPreservesCommittedDownloadsAndAcceptsFurtherChanges() throws {
        let downloaded = try store.publish(audio(), for: path, kind: .original)
        let journal = root.appendingPathComponent("Private/index.json.journal")
        let file = try FileHandle(forWritingTo: journal)
        try file.seekToEnd()
        try file.write(contentsOf: Data("{\"path\":\"interrupted".utf8))
        try file.close()
        let restarted = OfflineDownloadFileStore(directory: store.directory,
                                                indexURL: root.appendingPathComponent("Private/index.json"))
        XCTAssertEqual(restarted.fileURL(for: path, kind: .original), downloaded)
        try restarted.remove(path)
        let again = OfflineDownloadFileStore(directory: store.directory,
                                             indexURL: root.appendingPathComponent("Private/index.json"))
        XCTAssertEqual(try again.paths(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloaded.path))
    }

    func testBulkRemovalKeepsOtherBooksAndSkipsUnmanagedFilesAfterRestart() throws {
        let index = root.appendingPathComponent("Private/index.json")
        let original = try store.publish(audio(), for: path, kind: .original)
        let compact = try store.publish(audio("test.m4a"), for: path, kind: .compact)
        let other = try store.publish(audio("other.mp3"), for: "other", kind: .original)
        let journal = index.appendingPathExtension("journal")
        let before = try Data(contentsOf: journal)
        let missing = Set((0..<5200).map { "empty/\($0).mp3" })
        try store.remove(paths: missing, recordRemoval: true)
        XCTAssertEqual(try Data(contentsOf: journal), before)
        try store.remove(paths: missing.union([path]), recordRemoval: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: compact.path))
        let reopened = OfflineDownloadFileStore(directory: store.directory, indexURL: index)
        XCTAssertTrue(reopened.wasExternallyRemoved(path))
        XCTAssertFalse(reopened.wasExternallyRemoved("empty/1.mp3"))
        XCTAssertEqual(reopened.fileURL(for: "other", kind: .original), other)
        XCTAssertEqual(try reopened.paths(), ["other"])
    }

    func testCheckpointAndFollowingJournalBothSurviveRestart() throws {
        let cached = try audio()
        for _ in 0..<256 { try store.publish(cached, for: path, kind: .original) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Private/index.json").path))
        let secondPath = "source/second.flac"
        let second = try store.publish(audio("second.flac"), for: secondPath, kind: .original)
        let restarted = OfflineDownloadFileStore(directory: store.directory,
                                                indexURL: root.appendingPathComponent("Private/index.json"))
        XCTAssertEqual(try restarted.paths(), [path, secondPath])
        XCTAssertEqual(restarted.fileURL(for: secondPath, kind: .original), second)
    }

    func testFastReadsDoNotBlockWhilePrepareDirectoryStalls() throws {
        let indexURL = root.appendingPathComponent("Private/index.json")
        let seeded = try store.publish(audio(), for: path, kind: .original)
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int {
                lock.lock()
                defer { lock.unlock() }
                value += 1
                return value
            }
        }
        let calls = Counter()
        let stalledStore = OfflineDownloadFileStore(
            directory: store.directory,
            indexURL: indexURL
        ) { url, defaultPrepare in
            if calls.next() == 2 {
                started.signal()
                release.wait()
            }
            try defaultPrepare(url)
        }
        // First prepare completes cleanly and populates cache after reading.
        try stalledStore.prepareDirectory()
        XCTAssertEqual(stalledStore.fileURL(for: path, kind: .original), seeded)

        // Second prepare stalls: fast reads must return immediately without blocking on mutationLock.
        DispatchQueue.global(qos: .utility).async {
            try? stalledStore.prepareDirectory()
            finished.signal()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)

        let deadline = Date().addingTimeInterval(0.25)
        XCTAssertEqual(stalledStore.fileURL(for: path, kind: .original), seeded)
        XCTAssertNil(stalledStore.fileURL(for: "missing/item.flac", kind: .original))
        XCTAssertTrue(stalledStore.manages(path))
        XCTAssertFalse(stalledStore.wasExternallyRemoved(path))
        XCTAssertEqual(try stalledStore.paths(), [path])
        XCTAssertLessThan(Date(), deadline)

        release.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
    }

    func testUncachedFileURLReturnsNilImmediatelyWhilePrepareDirectoryStallsAndRecovers() throws {
        let indexURL = root.appendingPathComponent("Private/index.json")
        let published = try store.publish(audio(), for: path, kind: .original)
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let stalledStore = OfflineDownloadFileStore(
            directory: store.directory,
            indexURL: indexURL
        ) { url, defaultPrepare in
            started.signal()
            release.wait()
            try defaultPrepare(url)
        }
        DispatchQueue.global(qos: .utility).async {
            try? stalledStore.prepareDirectory()
            finished.signal()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)

        let deadline = Date().addingTimeInterval(0.25)
        XCTAssertNil(stalledStore.fileURL(for: path, kind: .original))
        XCTAssertLessThan(Date(), deadline)

        release.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(stalledStore.fileURL(for: path, kind: .original), published)
    }

    func testFailedPrepareDirectoryAvoidsDiskProbesUntilRetriedSuccessfully() throws {
        let indexURL = root.appendingPathComponent("Private/index.json")
        let published = try store.publish(audio(), for: path, kind: .original)
        final class AttemptBox: @unchecked Sendable {
            private let lock = NSLock()
            private var attempt = 0
            func next() -> Int {
                lock.lock()
                defer { lock.unlock() }
                attempt += 1
                return attempt
            }
        }
        let attempts = AttemptBox()
        let recoverable = OfflineDownloadFileStore(
            directory: store.directory,
            indexURL: indexURL
        ) { url, defaultPrepare in
            if attempts.next() == 1 {
                throw CocoaError(.fileReadNoPermission)
            }
            try defaultPrepare(url)
        }
        XCTAssertThrowsError(try recoverable.prepareDirectory())
        XCTAssertNil(recoverable.fileURL(for: path, kind: .original))
        try recoverable.prepareDirectory()
        XCTAssertEqual(recoverable.fileURL(for: path, kind: .original), published)
    }

    func testConcurrentReadsAndMutationsDoNotDeadlock() throws {
        let indexURL = root.appendingPathComponent("Private/index.json")
        let sample = try audio()
        let concurrentStore = OfflineDownloadFileStore(directory: store.directory, indexURL: indexURL)
        try concurrentStore.prepareDirectory()

        let group = DispatchGroup()
        for worker in 0..<4 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                for step in 0..<25 {
                    let key = "source/track-\(worker)-\(step % 5).flac"
                    if step.isMultiple(of: 2) {
                        _ = try? concurrentStore.publish(sample, for: key, kind: .original)
                    } else {
                        _ = try? concurrentStore.reconcile()
                    }
                    _ = concurrentStore.fileURL(for: key, kind: .original)
                    _ = concurrentStore.manages(key)
                    _ = concurrentStore.wasExternallyRemoved(key)
                    _ = try? concurrentStore.paths()
                    _ = concurrentStore.byteCount(for: key)
                    if step % 5 == 4 {
                        try? concurrentStore.remove(key)
                    }
                }
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 15), .success)
    }
}
