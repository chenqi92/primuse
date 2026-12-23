import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 分页暂存库:最后一份暂存清掉之后文件回到接近空;有扫描拥有暂存时不动。
@Suite("Paged catalog staging disk reclaim")
struct PagedSongCatalogStagingDiskReclaimTests {
    private static let plentyOfDisk: @Sendable () -> Int64? = { 1 << 40 }

    private static func bloat(_ store: PagedSongCatalogStagingStore) throws {
        try store.database.write { db in
            try db.execute(sql: "CREATE TABLE scratch (payload BLOB NOT NULL)")
            for _ in 0..<40 { try db.execute(sql: "INSERT INTO scratch VALUES (zeroblob(200000))") }
        }
        try store.database.write { db in try db.execute(sql: "DROP TABLE scratch") }
        try store.database.writeWithoutTransaction { db in _ = try SQLiteDiskReclaim.truncateWAL(in: db) }
    }

    private static func temporaryPath() throws -> (directory: URL, path: String) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("staging-reclaim-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (directory, directory.appendingPathComponent("paged-catalog-staging.sqlite").path)
    }

    @Test("With no stage left the file goes back to near empty and stays usable")
    func emptyStoreShrinks() throws {
        let (directory, path) = try Self.temporaryPath()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try PagedSongCatalogStagingStore(path: path)
        try Self.bloat(store)
        let before = SQLiteDiskReclaim.fileSizes(atPath: path)
        #expect(before.database > 4 << 20)

        let outcome = store.reclaimDiskIfIdle(availableDiskBytes: Self.plentyOfDisk)
        guard case .compaction(.compacted) = outcome else { Issue.record("expected compaction, got \(outcome)"); return }
        let after = SQLiteDiskReclaim.fileSizes(atPath: path)
        #expect(after.database < before.database / 8)
        #expect(after.wal == 0)
        // 还能照常写一份暂存。
        try store.reset(sourceID: "s", stageSessionID: "a", ownerGeneration: 1, replacingStageSessionID: nil,
                        scopeFingerprint: "f", catalogRevision: nil)
        #expect(try store.hasOwnedStage())
    }

    @Test("A stage owned by a running scan keeps the file untouched")
    func ownedStageIsLeftAlone() throws {
        let (directory, path) = try Self.temporaryPath()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try PagedSongCatalogStagingStore(path: path)
        try store.reset(sourceID: "s", stageSessionID: "a", ownerGeneration: 1, replacingStageSessionID: nil,
                        scopeFingerprint: "f", catalogRevision: nil)
        try Self.bloat(store)
        let before = SQLiteDiskReclaim.fileSizes(atPath: path)
        #expect(store.reclaimDiskIfIdle(availableDiskBytes: Self.plentyOfDisk) == .stageInUse)
        #expect(SQLiteDiskReclaim.fileSizes(atPath: path) == before)

        // 上一次启动留下的暂存(无人拥有)不挡整理,但还在的暂存内容保留。
        try store.releaseOwnershipFromEarlierLaunch()
        #expect(try !store.hasOwnedStage())
        let outcome = store.reclaimDiskIfIdle(availableDiskBytes: Self.plentyOfDisk)
        // 暂存还在,门槛是默认的 64 MiB:这点空闲页不压实。
        guard case .compaction(.notNeeded) = outcome else { Issue.record("expected notNeeded, got \(outcome)"); return }
        #expect(try store.database.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM pagedCatalogStages") } == 1)
    }

    @Test("A startup cleanup that runs late deletes only the stages it found dead at launch")
    func lateStartupCleanupKeepsStagesThatAppearedMeanwhile() async throws {
        let (directory, path) = try Self.temporaryPath()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try PagedSongCatalogStagingStore(path: path)
        for (sourceID, session) in [("dead", "d"), ("resumable", "r"), ("replaced", "old")] {
            try store.reset(sourceID: sourceID, stageSessionID: session, ownerGeneration: 1, replacingStageSessionID: nil,
                            scopeFingerprint: "f", catalogRevision: nil)
        }
        try store.releaseOwnershipFromEarlierLaunch()
        let unresumable = try store.unresumableStages(keepingStageSessionIDs: ["resumable": "r"])
        #expect(unresumable == ["dead": "d", "replaced": "old"])

        // 清理还没轮到:这期间开了两份新的,又被当成「上次启动留下的」等着续扫。
        for sourceID in ["new", "replaced"] {
            try store.reset(sourceID: sourceID, stageSessionID: "new", ownerGeneration: 1, replacingStageSessionID: nil,
                            scopeFingerprint: "f", catalogRevision: nil)
        }
        try store.releaseOwnershipFromEarlierLaunch()

        #expect(try await store.discardUnresumableStagesInBatches(unresumable) == ["dead"])
        #expect(try store.snapshot(sourceID: "dead") == nil)
        #expect(try store.snapshot(sourceID: "resumable")?.stageSessionID == "r")
        #expect(try store.snapshot(sourceID: "new")?.stageSessionID == "new")
        #expect(try store.snapshot(sourceID: "replaced")?.stageSessionID == "new")
    }

    @Test("Discarding the last stage and reclaiming leaves a small file")
    func discardThenReclaim() async throws {
        let (directory, path) = try Self.temporaryPath()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try PagedSongCatalogStagingStore(path: path)
        try store.reset(sourceID: "s", stageSessionID: "a", ownerGeneration: 1, replacingStageSessionID: nil,
                        scopeFingerprint: "f", catalogRevision: nil)
        try Self.bloat(store)
        let outcome = try await store.discardInBatchesThenReclaim(
            sourceID: "s", stageSessionID: "a", availableDiskBytes: Self.plentyOfDisk
        )
        guard case .compaction(.compacted) = outcome else { Issue.record("expected compaction, got \(outcome)"); return }
        #expect(SQLiteDiskReclaim.fileSizes(atPath: path).database < 2 << 20)
    }
}
