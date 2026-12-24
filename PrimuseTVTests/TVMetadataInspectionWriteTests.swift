#if os(tvOS)
import Foundation
import PrimuseKit
import XCTest
@testable import PrimuseTV

/// 后台读标签时检查记录一首首变多。写多少跟着新读的几首走,不跟着已经有的两万条走。
final class TVMetadataInspectionWriteTests: XCTestCase {
    private var folder: URL!
    private var url: URL { folder.appendingPathComponent("record.json") }
    private var log: URL { url.appendingPathExtension("log") }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tv-inspections-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func song(_ index: Int) -> Song {
        Song(id: "song-\(index)", title: "Track \(index)", artistName: "Test Artist", duration: 180, fileFormat: .mp3,
             filePath: "/Music/\(index).mp3", sourceID: "inspection-writes")
    }

    /// 不让定时器掺和进来,由测试决定什么时候写。
    private func store() -> TVMetadataInspectionStore { TVMetadataInspectionStore(url: url, flushDelay: .seconds(600)) }

    /// 旧版写下的整份文件。
    @discardableResult
    private func writeOlderVersionFile(entries count: Int) throws -> Data {
        let rows = Dictionary(uniqueKeysWithValues: (0..<count).map { index in
            (TVScanPipelinePolicy.hash32("key-\(index)"),
             ["metadata": TVScanPipelinePolicy.hash32("value-\(index)"), "sidecars": TVScanPipelinePolicy.hash32("sidecar-\(index)")])
        })
        let data = try JSONEncoder().encode(rows)
        try data.write(to: url)
        return data
    }

    /// 电视实测:每分钟约 17 首,5 分钟里把整份重写了 25 次。
    func testFiveMinutesOfTagReadsAppendOnlyTheNewRecords() async throws {
        let base = try writeOlderVersionFile(entries: 20_000)
        let store = store()
        for index in 0..<85 {
            await store.record(song(index), complete: true)
            // 定时器 10 秒一次,正好每三首左右赶上一次。
            if index.isMultiple(of: 3) { await store.flush() }
        }
        await store.flush()
        let bytes = await store.bytesWritten
        let writes = await store.writeCount
        let megabyte = 1_048_576.0
        print(String(format: "INSPECTION_WRITES entries=20000 file=%.2fMB before=%.2fMB/min after=%.4fMB/min writes=%d bytes=%d",
                     Double(base.count) / megabyte, Double(base.count) * 25 / 5 / megabyte,
                     Double(bytes) / 5 / megabyte, writes, bytes))
        XCTAssertLessThan(bytes, 85 * 200)
        XCTAssertEqual(try Data(contentsOf: url), base, "The large file is not rewritten")

        await store.flush()
        await store.record(song(0), complete: true)
        await store.flush()
        let unchanged = await store.writeCount
        XCTAssertEqual(unchanged, writes, "Nothing new, nothing written")

        let reopened = self.store()
        for index in 0..<85 {
            let current = await reopened.isCurrent(song(index))
            XCTAssertTrue(current, "\(index)")
        }
    }

    /// 扫描收尾与进后台都会调 flush:什么都没读过时不该写出(或重写)文件。
    func testExplicitFlushOnlyWritesNewInspections() async throws {
        func exists(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path) }
        let store = store()
        await store.flush()
        XCTAssertFalse(exists(url))
        XCTAssertFalse(exists(log))
        await store.record(song(0), complete: true)
        await store.flush()
        XCTAssertFalse(exists(url), "One record is appended, not a whole file")
        XCTAssertFalse(try Data(contentsOf: log).isEmpty)
        try FileManager.default.removeItem(at: log)
        await store.flush()
        XCTAssertFalse(exists(url), "Nothing new since the last write")
        XCTAssertFalse(exists(log), "Nothing new since the last write")
        let current = await self.store().isCurrent(song(0))
        XCTAssertFalse(current)
    }

    func testAnEndedProcessLosesLessThanOneBatch() async throws {
        let store = store()
        for index in 0..<40 { await store.record(song(index), complete: true) }
        // 没有收尾的 flush。
        let reopened = self.store()
        for index in 0..<32 {
            let current = await reopened.isCurrent(song(index))
            XCTAssertTrue(current, "\(index)")
        }
        let last = await reopened.isCurrent(song(39))
        XCTAssertFalse(last)
    }

    func testRecordsWaitingForABatchAreSavedAfterAShortDelay() async throws {
        let store = TVMetadataInspectionStore(url: url, flushDelay: .milliseconds(20))
        await store.record(song(0), complete: true)
        for _ in 0..<1_000 {
            if await store.writeCount == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let current = await self.store().isCurrent(song(0))
        XCTAssertTrue(current)
    }

    /// 写到一半被结束:只丢残缺的那一条,后来追加的照样读得到。
    func testATornLineDoesNotHideLaterRecords() async throws {
        let first = store()
        for index in 0..<16 { await first.record(song(index), complete: true) }
        var torn = try Data(contentsOf: log)
        torn.removeLast(20)
        try torn.write(to: log)

        let second = store()
        for index in 16..<32 { await second.record(song(index), complete: true) }
        let reopened = store()
        var readable = 0
        for index in 0..<32 where await reopened.isCurrent(song(index)) { readable += 1 }
        XCTAssertEqual(readable, 31)
    }

    func testALongLogIsFoldedIntoTheFileOnce() async throws {
        let count = TVMetadataInspectionStore.minimumLinesToCompact + 40
        let store = store()
        for index in 0..<count { await store.record(song(index), complete: true) }
        await store.flush()
        let folded = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertGreaterThan(folded.count, TVMetadataInspectionStore.minimumLinesToCompact - 1)
        XCTAssertLessThan(try Data(contentsOf: log).count, folded.count * 10, "Only the records after it are left to append")
        let reopened = self.store()
        for index in [0, count / 2, count - 1] {
            let current = await reopened.isCurrent(song(index))
            XCTAssertTrue(current, "\(index)")
        }
    }

    /// 一次扫描换掉的附属文件很多时直接并成一份,不逐条追加。
    func testALargeInventoryChangeIsWrittenOnce() async throws {
        let store = store()
        let index = Dictionary(uniqueKeysWithValues: (0..<5_000).map { number in
            ("file-\(number)", SourceSyncIndexedItem(
                stableKey: "file-\(number)", path: "/Music/\(number).mp3", parentPath: "/Music", isDirectory: false,
                songIDs: ["song-\(number)"], size: 1, modifiedDate: nil, revision: nil, sidecarFingerprint: "cover"
            ))
        })
        await store.observeCommittedIndex(sourceID: "inspection-writes", index: index)
        await store.flush()
        await store.observeCommittedIndex(sourceID: "inspection-writes", index: index)
        await store.flush()
        let writes = await store.writeCount
        XCTAssertEqual(writes, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
    }
}
#endif
