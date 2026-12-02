import Foundation
import GRDB
import Testing
import os
@testable import PrimuseKit

@Suite("Library catalog authoritative state", .serialized)
struct LibraryCatalogAuthoritativeStateTests {
    private static func makeSong(
        id: String,
        title: String = "Track",
        artistName: String = "Artist",
        albumTitle: String = "Album",
        sourceID: String = "src-a",
        filePath: String? = nil,
        duration: Double = 180
    ) -> Song {
        Song(
            id: id,
            title: title,
            albumTitle: albumTitle,
            artistName: artistName,
            duration: duration,
            fileFormat: .flac,
            filePath: filePath ?? "Music/\(albumTitle)/\(id).flac",
            sourceID: sourceID,
            dateAdded: Date(timeIntervalSinceReferenceDate: 700_000_000)
        )
    }

    private static func allSongs(in catalog: LibraryCatalog, scope: LibrarySongScope = .everything) throws -> [Song] {
        var result: [Song] = []
        try catalog.forEachSong(scope) { _, song in
            result.append(song)
            return true
        }
        return result
    }

    private static func allAlbums(in catalog: LibraryCatalog, visibleOnly: Bool = false) throws -> [Album] {
        let keys = try catalog.albumKeys(visibleOnly: visibleOnly).keys
        return try catalog.albums(keys: keys, visibleCounts: visibleOnly)
    }

    private static func allArtists(in catalog: LibraryCatalog, visibleOnly: Bool = false) throws -> [Artist] {
        let keys = try catalog.artistKeys(visibleOnly: visibleOnly).keys
        return try catalog.artists(keys: keys, visibleCounts: visibleOnly)
    }

    @Test("songsContentRevision tracks real song-row mutations and authoritativeSongsContentRevision gates on authority")
    func songsContentRevisionAndReadonlyProbe() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalog-auth-rev-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let missingPath = directory.appendingPathComponent("missing.sqlite").path
        #expect(LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: missingPath) == nil)
        #expect(!FileManager.default.fileExists(atPath: missingPath))

        let catalogPath = directory.appendingPathComponent("library-catalog.sqlite").path
        let catalog = try LibraryCatalog(path: catalogPath)
        #expect(try catalog.songsContentRevision() == 0)
        #expect(try !catalog.isAuthoritative())
        #expect(LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: catalogPath) == nil)
        #expect(LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: catalogPath, includeZeroRevision: true) == nil)

        // 空目录标成权威但修订号仍为 0 时,默认返回 nil,允许零修订号时返回 0。
        let emptyAuthPath = directory.appendingPathComponent("empty-auth.sqlite").path
        let emptyAuth = try LibraryCatalog(path: emptyAuthPath)
        try emptyAuth.markAuthoritative()
        #expect(try emptyAuth.isAuthoritative())
        #expect(try emptyAuth.songsContentRevision() == 0)
        #expect(LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: emptyAuthPath) == nil)
        #expect(LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: emptyAuthPath, includeZeroRevision: true) == 0)

        let s1 = Self.makeSong(id: "s1", title: "One")
        let s2 = Self.makeSong(id: "s2", title: "Two")
        try catalog.apply(upserts: [s1, s2])
        #expect(try catalog.songsContentRevision() == 1)
        #expect(LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: catalogPath) == nil)

        try catalog.markAuthoritative()
        #expect(try catalog.isAuthoritative())
        #expect(LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: catalogPath) == 1)

        // 完全相同的行、空写入、不存在的删/改名都不推进 songsContentRevision。
        let noopSummary = try catalog.apply(upserts: [s1, s2], deletingIDs: ["ghost"], renaming: ["ghost": "ghost-2"])
        #expect(noopSummary.isEmpty)
        #expect(try catalog.songsContentRevision() == 1)
        #expect(try catalog.apply(upserts: []).isEmpty)
        #expect(try catalog.songsContentRevision() == 1)

        // 真正修改歌曲行时递增。
        var s1Edited = s1
        s1Edited.title = "One Remastered"
        try catalog.apply(upserts: [s1Edited])
        #expect(try catalog.songsContentRevision() == 2)

        // 仅改名(无 upserts / deletingIDs)递增。
        try catalog.apply(upserts: [], renaming: ["s2": "s2-renamed"])
        #expect(try catalog.songsContentRevision() == 3)
        #expect(try catalog.song(id: "s2-renamed")?.title == "Two")

        // 删除歌曲行递增。
        try catalog.apply(upserts: [], deletingIDs: ["s2-renamed"])
        #expect(try catalog.songsContentRevision() == 4)

        // 源启停、本机播放次数、离线状态、源显示名、扫描文件名覆盖都不推进 songsContentRevision。
        try catalog.setSourceEnabled(false, sourceID: "src-a")
        try catalog.setSourceEnabled(true, sourceID: "src-a")
        try catalog.setLocalPlayCounts(["s1": 9])
        try catalog.setDownloaded(true, songIDs: ["s1"])
        try catalog.setDownloaded(false, songIDs: ["s1"])
        try catalog.setSourceNames(["src-a": "NAS"])
        try catalog.setFileNameIndex(sourceID: "src-a", index: nil)
        #expect(try catalog.songsContentRevision() == 4)
        #expect(LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: catalogPath) == 4)

        // seedSongsContentRevision 只升不降。
        try catalog.seedSongsContentRevision(20)
        #expect(try catalog.songsContentRevision() == 20)
        try catalog.seedSongsContentRevision(7)
        #expect(try catalog.songsContentRevision() == 20)
        #expect(LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: catalogPath) == 20)

        // 重新打开后只读探测结果一致。
        let reopened = try LibraryCatalog(path: catalogPath)
        #expect(try reopened.isAuthoritative())
        #expect(try reopened.songsContentRevision() == 20)
        #expect(LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: catalogPath) == 20)
    }

    @Test("importIncrementalSongStore seeds songsContentRevision from store revision and runs repairSong per batch")
    func importIncrementalSongStoreSeedsRevisionAndRepairs() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalog-import-rev-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var rng = CatalogTestRandom(seed: 2026)
        let songs = (0..<135).map {
            CatalogSongFactory.randomSong(&rng, index: $0, exotic: false).withoutAppliedPlaybackRange
        }
        let storePath = directory.appendingPathComponent("library-songs.sqlite").path
        let store = try IncrementalSongStore(path: storePath)
        _ = try store.replaceAll(with: songs)
        // replaceAll 为修订号 1;再做 41 次真实改动推进到 42。
        var probe = songs[0]
        for step in 2...42 {
            probe.title = "Step-\(step)"
            _ = try store.apply(upserts: [probe])
        }
        #expect(try store.startupState().contentRevision == 42)

        let repairedCount = OSAllocatedUnfairLock(initialState: 0)
        let catalogPath = directory.appendingPathComponent("catalog.sqlite").path
        let catalog = try LibraryCatalog(path: catalogPath)
        let progress = try LibraryCatalogImporter.importIncrementalSongStore(
            at: storePath,
            into: catalog,
            batchSize: 40,
            repairSong: { song in
                repairedCount.withLock { $0 += 1 }
                song.revision = "repaired-\(song.id)"
            }
        )
        #expect(progress.isComplete)
        #expect(progress.imported == songs.count)
        #expect(repairedCount.withLock { $0 } == songs.count)
        #expect(try catalog.songsContentRevision() == 42)

        try catalog.rebuildGrouping()
        #expect(try catalog.songsContentRevision() == 42)

        let imported = try Self.allSongs(in: catalog)
        #expect(imported.count == songs.count)
        #expect(imported.first?.title == "Step-42")
        #expect(imported.allSatisfy { $0.revision == "repaired-\($0.id)" })

        // 后续 apply 从 42 递增到 43。
        try catalog.apply(upserts: [Self.makeSong(id: "after-import", title: "Fresh")])
        #expect(try catalog.songsContentRevision() == 43)
    }

    @Test("importInlineJSONSongs streams multi-batch JSON, honors exclusion, repair, cancellation, and matches bulkInsert")
    func importInlineJSONSongsStreamingParityAndCancellation() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalog-inline-json-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var rng = CatalogTestRandom(seed: 909)
        let rawSongs = (0..<175).map { index -> Song in
            var song = CatalogSongFactory.randomSong(&rng, index: index, exotic: false).withoutAppliedPlaybackRange
            if index.isMultiple(of: 7) {
                song.sourceID = "excluded-source"
            }
            return song
        }

        struct SnapshotEnvelope: Encodable {
            let version: Int
            let playlists: [String]
            let songs: [Song]
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshotData = try encoder.encode(SnapshotEnvelope(version: 3, playlists: [], songs: rawSongs))
        let snapshotURL = directory.appendingPathComponent("library-cache.json")
        try snapshotData.write(to: snapshotURL)
        let jsonRoundTrippedSongs = try decoder.decode([Song].self, from: encoder.encode(rawSongs))

        // 中途取消:抛 cancelled,不标为导入完成。
        let cancelledCatalog = try LibraryCatalog(path: directory.appendingPathComponent("cancelled.sqlite").path)
        var batchReportsBeforeCancel = 0
        #expect(throws: LibraryCatalogError.cancelled) {
            try LibraryCatalogImporter.importInlineJSONSongs(
                from: snapshotURL,
                into: cancelledCatalog,
                batchSize: 30,
                progress: { _ in batchReportsBeforeCancel += 1 },
                isCancelled: { batchReportsBeforeCancel >= 2 }
            )
        }
        #expect(batchReportsBeforeCancel == 2)
        #expect(try !cancelledCatalog.hasCompletedImport)

        // 完整流式导入,带过滤与修补。
        let streamedCatalog = try LibraryCatalog(path: directory.appendingPathComponent("streamed.sqlite").path)
        var progressEvents: [LibraryCatalogImportProgress] = []
        let finished = try LibraryCatalogImporter.importInlineJSONSongs(
            from: snapshotURL,
            into: streamedCatalog,
            batchSize: 35,
            excludingSong: { $0.sourceID == "excluded-source" },
            repairSong: { song in
                song.lyricsFileName = "fixed-\(song.id).lrc"
            },
            progress: { progressEvents.append($0) }
        )
        try streamedCatalog.rebuildGrouping()

        let expectedSongs: [Song] = jsonRoundTrippedSongs.compactMap { original in
            guard original.sourceID != "excluded-source" else { return nil }
            var copy = original
            copy.lyricsFileName = "fixed-\(copy.id).lrc"
            return copy.withoutAppliedPlaybackRange
        }

        #expect(finished == LibraryCatalogImportProgress(imported: expectedSongs.count, total: expectedSongs.count, isComplete: true))
        #expect(progressEvents.count >= 5)
        #expect(progressEvents.last == finished)
        #expect(try streamedCatalog.hasCompletedImport)
        #expect(try streamedCatalog.songsContentRevision() >= 1)

        // 与 bulkInsert + rebuildGrouping 逐行及分组派生完全一致。
        let referenceCatalog = try LibraryCatalog(path: directory.appendingPathComponent("reference.sqlite").path)
        try referenceCatalog.beginBulkLoad()
        try referenceCatalog.bulkInsert(expectedSongs)
        try referenceCatalog.finishBulkLoad()
        try referenceCatalog.rebuildGrouping()

        #expect(try Self.allSongs(in: streamedCatalog) == Self.allSongs(in: referenceCatalog))
        #expect(try Self.allAlbums(in: streamedCatalog) == Self.allAlbums(in: referenceCatalog))
        #expect(try Self.allArtists(in: streamedCatalog) == Self.allArtists(in: referenceCatalog))
        #expect(try streamedCatalog.songCountsBySource(.everything) == referenceCatalog.songCountsBySource(.everything))
    }

    @Test("shouldCleanRetiredLegacyFiles gates cleanup until a subsequent session after upgrade migration")
    func retiredLegacyFilesCleanupLifecycle() throws {
        let freshInstall = try TemporaryCatalog()
        #expect(try !freshInstall.catalog.shouldCleanRetiredLegacyFiles(currentSessionID: "session-1"))
        try freshInstall.catalog.markAuthoritative(minimumSongsContentRevision: 1)
        #expect(try !freshInstall.catalog.shouldCleanRetiredLegacyFiles(currentSessionID: "session-1"))
        #expect(try !freshInstall.catalog.shouldCleanRetiredLegacyFiles(currentSessionID: "session-2"))

        let migratedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let retention = LibraryCatalog.retiredLegacyFilesRetention
        let afterRetention = migratedAt.addingTimeInterval(retention)
        let upgraded = try TemporaryCatalog()
        #expect(try !upgraded.catalog.shouldCleanRetiredLegacyFiles(currentSessionID: "upgrade-session", now: afterRetention))
        try upgraded.catalog.markAuthoritative(
            migratedInSession: "upgrade-session",
            minimumSongsContentRevision: 15,
            migratedAt: migratedAt
        )
        #expect(try upgraded.catalog.songsContentRevision() == 15)
        #expect(try !upgraded.catalog.shouldCleanRetiredLegacyFiles(currentSessionID: "upgrade-session", now: afterRetention))
        // 下一次启动还在保留期里:旧文件留着。
        #expect(try !upgraded.catalog.shouldCleanRetiredLegacyFiles(
            currentSessionID: "next-launch-session", now: migratedAt.addingTimeInterval(retention - 1)
        ))
        #expect(try upgraded.catalog.shouldCleanRetiredLegacyFiles(currentSessionID: "next-launch-session", now: afterRetention))

        let reopened = try LibraryCatalog(path: upgraded.path)
        #expect(try reopened.shouldCleanRetiredLegacyFiles(currentSessionID: "next-launch-session", now: afterRetention))
        try reopened.markRetiredLegacyFilesCleaned()
        #expect(try !reopened.shouldCleanRetiredLegacyFiles(currentSessionID: "next-launch-session", now: afterRetention))
        #expect(try !reopened.shouldCleanRetiredLegacyFiles(currentSessionID: "third-launch-session", now: afterRetention))
    }

    @Test("Retired legacy files are kept when the upgrade recorded a discrepancy or the catalog was rebuilt after corruption")
    func retiredLegacyFilesAreKeptWhenTheUpgradeCannotBeTrusted() throws {
        let migratedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let muchLater = migratedAt.addingTimeInterval(LibraryCatalog.retiredLegacyFilesRetention * 10)

        let mismatched = try TemporaryCatalog()
        try mismatched.catalog.markAuthoritative(
            migratedInSession: "upgrade-session", minimumSongsContentRevision: 1,
            migratedAt: migratedAt, upgradeDiscrepancy: "store=10 catalog=9"
        )
        #expect(try mismatched.catalog.upgradeDiscrepancy() == "store=10 catalog=9")
        #expect(try !mismatched.catalog.shouldCleanRetiredLegacyFiles(currentSessionID: "later-session", now: muchLater))

        let rebuilt = try TemporaryCatalog()
        try rebuilt.catalog.markAuthoritative(
            migratedInSession: "upgrade-session", minimumSongsContentRevision: 1, migratedAt: migratedAt
        )
        #expect(try rebuilt.catalog.upgradeDiscrepancy() == nil)
        #expect(try rebuilt.catalog.rebuiltAfterCorruptionAt() == nil)
        try rebuilt.catalog.markRebuiltAfterCorruption(at: migratedAt)
        try rebuilt.catalog.markRebuiltAfterCorruption(at: muchLater)
        #expect(try rebuilt.catalog.rebuiltAfterCorruptionAt() == migratedAt)
        #expect(try !rebuilt.catalog.shouldCleanRetiredLegacyFiles(currentSessionID: "later-session", now: muchLater))
        #expect(LibraryCatalog.startedEmptyAndNotYetRefilled(atCatalogPath: rebuilt.path))
        try rebuilt.catalog.clearRebuiltAfterCorruption()
        #expect(try rebuilt.catalog.rebuiltAfterCorruptionAt() == nil)
        #expect(!LibraryCatalog.startedEmptyAndNotYetRefilled(atCatalogPath: rebuilt.path))
        #expect(!LibraryCatalog.startedEmptyAndNotYetRefilled(atCatalogPath: rebuilt.path + ".missing"))
        #expect(try rebuilt.catalog.shouldCleanRetiredLegacyFiles(currentSessionID: "later-session", now: muchLater))
    }

    @Test("The started-empty mark clears once every required source was rescanned")
    func theStartedEmptyMarkClearsWhenEverySourceWasRescanned() throws {
        let rebuilt = try TemporaryCatalog()
        // 没有记号:什么都不记,也谈不上清。
        #expect(try !rebuilt.catalog.noteSourceRefilled("src-a", required: ["src-a"]))

        try rebuilt.catalog.markRebuiltAfterCorruption(at: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(try !rebuilt.catalog.noteSourceRefilled("src-a", required: ["src-a", "src-b"]))
        #expect(try rebuilt.catalog.rebuiltAfterCorruptionAt() != nil)
        // 同一个源再扫一遍不算数;另一个源补齐、期间又多了一个要求的源,还得等它。
        #expect(try !rebuilt.catalog.noteSourceRefilled("src-a", required: ["src-a", "src-b"]))
        #expect(try !rebuilt.catalog.noteSourceRefilled("src-b", required: ["src-a", "src-b", "src-c"]))
        #expect(try rebuilt.catalog.noteSourceRefilled("src-c", required: ["src-a", "src-b", "src-c"]))
        #expect(try rebuilt.catalog.rebuiltAfterCorruptionAt() == nil)

        // 重新打开也记得已经补齐过的源。
        let again = try TemporaryCatalog()
        try again.catalog.markRebuiltAfterCorruption()
        #expect(try !again.catalog.noteSourceRefilled("src-a", required: ["src-a", "src-b"]))
        let reopened = try LibraryCatalog(path: again.path)
        #expect(try reopened.noteSourceRefilled("src-b", required: ["src-a", "src-b"]))
        #expect(!LibraryCatalog.startedEmptyAndNotYetRefilled(atCatalogPath: again.path))
    }

    @Test("An upgrade that came up short of the legacy store marks the catalog as possibly missing songs until every source is rescanned")
    func anUpgradeDiscrepancyMarksTheCatalogAsPossiblyMissingSongs() throws {
        let migratedAt = Date(timeIntervalSince1970: 1_800_000_000)

        // 对得上(含空说明):不记。
        let matched = try TemporaryCatalog()
        try matched.catalog.markAuthoritative(
            migratedInSession: "upgrade-session", minimumSongsContentRevision: 1, migratedAt: migratedAt
        )
        #expect(try matched.catalog.rebuiltAfterCorruptionAt() == nil)
        #expect(!LibraryCatalog.startedEmptyAndNotYetRefilled(atCatalogPath: matched.path))
        let blank = try TemporaryCatalog()
        try blank.catalog.markAuthoritative(migratedInSession: "upgrade-session", migratedAt: migratedAt, upgradeDiscrepancy: "")
        #expect(try blank.catalog.rebuiltAfterCorruptionAt() == nil)

        // 对不上:与标成真相同一个事务记下,从迁移那一刻算;每个要求的源都重新完整扫描过才去掉。
        let shortfall = try TemporaryCatalog()
        try shortfall.catalog.markAuthoritative(
            migratedInSession: "upgrade-session", minimumSongsContentRevision: 1,
            migratedAt: migratedAt, upgradeDiscrepancy: "store=3 catalog=2"
        )
        #expect(try shortfall.catalog.isAuthoritative())
        #expect(try shortfall.catalog.rebuiltAfterCorruptionAt() == migratedAt)
        #expect(LibraryCatalog.startedEmptyAndNotYetRefilled(atCatalogPath: shortfall.path))
        #expect(try !shortfall.catalog.noteSourceRefilled("src-a", required: ["src-a", "src-b"]))
        #expect(try shortfall.catalog.noteSourceRefilled("src-b", required: ["src-a", "src-b"]))
        #expect(try shortfall.catalog.rebuiltAfterCorruptionAt() == nil)
        #expect(!LibraryCatalog.startedEmptyAndNotYetRefilled(atCatalogPath: shortfall.path))
        // 对不上的说明一直留着:旧文件照旧不清。
        #expect(try shortfall.catalog.upgradeDiscrepancy() == "store=3 catalog=2")

        // 目录先前已经记着(损坏后从空重建):不改,留最早那一刻。
        let earlier = migratedAt.addingTimeInterval(-3_600)
        let rebuilt = try TemporaryCatalog()
        try rebuilt.catalog.markRebuiltAfterCorruption(at: earlier)
        try rebuilt.catalog.markAuthoritative(
            migratedInSession: "upgrade-session", minimumSongsContentRevision: 1,
            migratedAt: migratedAt, upgradeDiscrepancy: "store=3 catalog=2"
        )
        #expect(try rebuilt.catalog.rebuiltAfterCorruptionAt() == earlier)
    }

    @Test("A catalog promoted without a migration time starts its retention period when first asked")
    func migrationTimeIsStampedWhenMissing() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let retention = LibraryCatalog.retiredLegacyFilesRetention

        let fresh = try TemporaryCatalog()
        try fresh.catalog.markAuthoritative(minimumSongsContentRevision: 0)
        #expect(try !fresh.catalog.stampMigrationTimeIfMissing(now))

        let earlierBuild = try TemporaryCatalog()
        try earlierBuild.catalog.markAuthoritative(migratedInSession: "upgrade-session", minimumSongsContentRevision: 1)
        try earlierBuild.catalog.pool.write { try LibraryCatalog.removeMeta(LibraryCatalog.MetaKey.migratedAt, in: $0) }
        #expect(try !earlierBuild.catalog.shouldCleanRetiredLegacyFiles(
            currentSessionID: "later-session", now: now.addingTimeInterval(retention * 10)
        ))
        #expect(try earlierBuild.catalog.stampMigrationTimeIfMissing(now))
        #expect(try !earlierBuild.catalog.stampMigrationTimeIfMissing(now.addingTimeInterval(60)))
        #expect(try !earlierBuild.catalog.shouldCleanRetiredLegacyFiles(
            currentSessionID: "later-session", now: now.addingTimeInterval(retention - 1)
        ))
        #expect(try earlierBuild.catalog.shouldCleanRetiredLegacyFiles(
            currentSessionID: "later-session", now: now.addingTimeInterval(retention)
        ))
    }

    @Test("removeSongs(inSourceIDs:referencingIDs:) matches apply(deletingIDs:) across rows, grouping, revisions, and chunked references")
    func removeSongsInSourceIDsMatchesApplyAndStreamsSourceBatches() throws {
        var rng = CatalogTestRandom(seed: 5150)
        let sourcePool = ["src-keep-1", "src-remove-1", "src-keep-2", "src-remove-2"]
        let songs = (0..<720).map { index -> Song in
            var song = CatalogSongFactory.randomSong(&rng, index: index, exotic: false).withoutAppliedPlaybackRange
            song.sourceID = sourcePool[index % sourcePool.count]
            // 跨源共用部分专辑标题与艺人名,验证删源后剩余分组重算与 apply 一致。
            if index % 9 == 0 {
                song.albumTitle = "Shared Compilation"
                song.artistName = "Shared Artist"
            }
            return song
        }

        let catalogBySource = try TemporaryCatalog()
        let catalogByApply = try TemporaryCatalog()
        try catalogBySource.catalog.markAuthoritative()
        try catalogByApply.catalog.markAuthoritative()
        try catalogBySource.catalog.apply(upserts: songs)
        try catalogByApply.catalog.apply(upserts: songs)

        // 先验证 forEachSongBatchInSource 的库内顺序、分批上限、停用源可见性与提前停止。
        try catalogBySource.catalog.setSourceEnabled(false, sourceID: "src-keep-2")
        try catalogByApply.catalog.setSourceEnabled(false, sourceID: "src-keep-2")
        var streamedKeep2: [Song] = []
        var batchSizes: [Int] = []
        try catalogBySource.catalog.forEachSongBatchInSource("src-keep-2", batchSize: 40) { batch in
            batchSizes.append(batch.count)
            streamedKeep2.append(contentsOf: batch)
            return true
        }
        #expect(streamedKeep2 == songs.filter { $0.sourceID == "src-keep-2" })
        #expect(batchSizes.dropLast().allSatisfy { $0 == 40 })

        var stoppedCount = 0
        try catalogBySource.catalog.forEachSongBatchInSource("src-keep-1", batchSize: 25) { batch in
            stoppedCount += batch.count
            return false
        }
        #expect(stoppedCount == 25)
        try catalogBySource.catalog.setSourceEnabled(true, sourceID: "src-keep-2")
        try catalogByApply.catalog.setSourceEnabled(true, sourceID: "src-keep-2")

        let cursorSource = try #require(try catalogBySource.catalog.changeCursor())
        let cursorApply = try #require(try catalogByApply.catalog.changeCursor())

        let removeSources: Set<String> = ["src-remove-1", "src-remove-2"]
        let expectedRemovedOrdered = songs.filter { removeSources.contains($0.sourceID) }
        // 构造超过 500 个 ID 的 referencingIDs(覆盖被删源、保留源与不存在的 ID),验证 500 条分片解码。
        var referencedIDs = Set(songs.enumerated().compactMap { index, song in
            index % 2 == 0 ? song.id : nil
        })
        for extra in 0..<300 {
            referencedIDs.insert("non-existent-ref-\(extra)")
        }
        #expect(referencedIDs.count > 600)

        let removalResult = try catalogBySource.catalog.removeSongs(
            inSourceIDs: removeSources,
            referencingIDs: referencedIDs
        )
        let applySummary = try catalogByApply.catalog.apply(
            upserts: [],
            deletingIDs: expectedRemovedOrdered.map(\.id)
        )

        #expect(removalResult.removedSongIDs == Set(expectedRemovedOrdered.map(\.id)))
        #expect(removalResult.referencedSongs == expectedRemovedOrdered.filter { referencedIDs.contains($0.id) })
        #expect(removalResult.summary == applySummary)

        #expect(try Self.allSongs(in: catalogBySource.catalog) == Self.allSongs(in: catalogByApply.catalog))
        #expect(try Self.allAlbums(in: catalogBySource.catalog) == Self.allAlbums(in: catalogByApply.catalog))
        #expect(try Self.allAlbums(in: catalogBySource.catalog, visibleOnly: true) == Self.allAlbums(in: catalogByApply.catalog, visibleOnly: true))
        #expect(try Self.allArtists(in: catalogBySource.catalog) == Self.allArtists(in: catalogByApply.catalog))
        #expect(try Self.allArtists(in: catalogBySource.catalog, visibleOnly: true) == Self.allArtists(in: catalogByApply.catalog, visibleOnly: true))
        #expect(try catalogBySource.catalog.songCountsBySource(.everything) == catalogByApply.catalog.songCountsBySource(.everything))
        #expect(try catalogBySource.catalog.songCount(.everything) == catalogByApply.catalog.songCount(.everything))
        #expect(try catalogBySource.catalog.songsContentRevision() == catalogByApply.catalog.songsContentRevision())
        let discoverySource = try catalogBySource.catalog.discoveryTableKey(includingIdentity: false)
        let discoveryApply = try catalogByApply.catalog.discoveryTableKey(includingIdentity: false)
        #expect(discoverySource.matches(discoveryApply))

        let changesSource = try #require(try catalogBySource.catalog.changedSongIDs(since: cursorSource, limit: 10_000))
        let changesApply = try #require(try catalogByApply.catalog.changedSongIDs(since: cursorApply, limit: 10_000))
        #expect(changesSource.songIDs == changesApply.songIDs)

        // 空删不再推进修订号。
        let revBeforeNoop = try catalogBySource.catalog.songsContentRevision()
        let noopRemoval = try catalogBySource.catalog.removeSongs(inSourceIDs: removeSources, referencingIDs: referencedIDs)
        #expect(noopRemoval.removedSongIDs.isEmpty)
        #expect(noopRemoval.referencedSongs.isEmpty)
        #expect(noopRemoval.summary.isEmpty)
        #expect(try catalogBySource.catalog.songsContentRevision() == revBeforeNoop)
    }

    @Test("LibraryPendingSongWrites.acknowledge(throughSequence:) drops acknowledged entries, wakes waiters, and resumes after suspend")
    func directSequenceAcknowledgementAndResume() async throws {
        let writes = LibraryPendingSongWrites()
        let first = try #require(writes.record(upserts: [
            Self.makeSong(id: "a", title: "One"),
            Self.makeSong(id: "b", title: "Two"),
        ]))
        let second = try #require(writes.record(
            upserts: [Self.makeSong(id: "a", title: "One-v2")],
            deletingIDs: ["c"]
        ))
        #expect(writes.pendingCount == 3)

        async let firstWaiter = writes.waitUntilAcknowledged(through: first, timeout: .seconds(5))
        async let secondWaiter = writes.waitUntilAcknowledged(through: second, timeout: .seconds(5))
        try await Task.sleep(for: .milliseconds(20))

        writes.acknowledge(throughSequence: first)
        #expect(await firstWaiter)
        #expect(writes.lookup("b") == .unknown)
        #expect(writes.lookup("a") == .present(Self.makeSong(id: "a", title: "One-v2")))
        #expect(writes.lookup("c") == .deleted)

        writes.acknowledge(throughSequence: second)
        #expect(await secondWaiter)
        #expect(writes.pendingCount == 0)
        #expect(writes.lookups(["a", "b", "c"]) == nil)

        // 整份替换标记在全部 marks 被 acknowledge 清空后解除屏障。
        let third = try #require(writes.record(upserts: [Self.makeSong(id: "d")]))
        writes.bindReplacement(throughSequence: third, storeRevision: 99)
        #expect(!writes.answersLikeMemory)
        async let replacementWaiter = writes.waitUntilAcknowledged(through: third, timeout: .seconds(5))
        try await Task.sleep(for: .milliseconds(20))
        writes.acknowledge(throughSequence: third)
        #expect(await replacementWaiter)
        #expect(writes.answersLikeMemory)
        #expect(writes.pendingCount == 0)

        // 未暂停时调 resumeFollowing 不丢在路上的改动;suspend 后调 resumeFollowing 恢复登记与作答。
        let fourth = try #require(writes.record(upserts: [Self.makeSong(id: "keep")]))
        writes.resumeFollowing()
        #expect(writes.pendingCount == 1)
        writes.acknowledge(throughSequence: fourth)

        writes.suspend()
        #expect(!writes.answersLikeMemory)
        #expect(writes.record(upserts: [Self.makeSong(id: "dropped")]) == nil)

        writes.resumeFollowing()
        #expect(writes.answersLikeMemory)
        let resumedSeq = try #require(writes.record(upserts: [Self.makeSong(id: "resumed", title: "Back")]))
        #expect(writes.lookup("resumed") == .present(Self.makeSong(id: "resumed", title: "Back")))
        writes.acknowledge(throughSequence: resumedSeq)
        #expect(writes.pendingCount == 0)
    }
}
