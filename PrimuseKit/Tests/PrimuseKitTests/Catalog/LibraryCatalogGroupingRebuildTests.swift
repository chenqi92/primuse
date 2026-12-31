import Foundation
import GRDB
import os
import Testing
@testable import PrimuseKit

/// 整库分组重建的取消:每个检查点(含按标题多核分片里那几次)问到「取消」就停,之后不再回调,
/// 接着重建得到的结果与参照实现逐项一致。
@Suite("Library grouping rebuild cancellation")
struct LibraryCatalogGroupingRebuildTests {
    typealias Differential = LibraryGroupingDifferentialTests

    @Test("Adding and removing music servers preserves grouping across reopen and simultaneous shelf changes")
    func serverPathsWithoutBooks() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        var config = LibraryGroupingConfiguration()
        try catalog.apply(upserts: [
            Differential.song("other", path: "/a/1.flac", album: "Album", artist: "Artist"),
            Differential.song("book", source: "abs", path: "/books/1", album: "Book", artist: "Author")
        ])
        let generation = try catalog.groupingGeneration()
        config.classification.catalogPathSourceIDs = ["emby"]
        #expect(try catalog.adoptGroupingConfigurationIfCurrent(config))
        try catalog.apply(upserts: [
            Differential.song("track", source: "emby", path: "/audio/1", album: "Album", artist: "Artist")
        ])
        config.classification.catalogPathSourceIDs.insert("plex")
        config.classification.folderRules = SpokenWordFolderRules(
            folders: [:], sources: [], declaredSpokenWordSourceIDs: ["abs"]
        )
        #expect(try catalog.differsOnlyInFolderTags(from: config))
        try catalog.setGroupingConfiguration(config)
        #expect(try catalog.bookPlacement(songID: "book")?.kind == .spokenWord)
        let reopened = try LibraryCatalog(path: temporary.path)
        config.classification.catalogPathSourceIDs.remove("emby")
        #expect(try reopened.adoptGroupingConfigurationIfCurrent(config))
        #expect(try reopened.groupingGeneration() == generation)
        #expect(try !reopened.groupingNeedsRebuild)
        let before = try Differential.catalogSnapshot(reopened)
        try reopened.rebuildGrouping()
        #expect(try Differential.catalogSnapshot(reopened) == before)
    }

    @Test("Existing books and unrelated grouping changes still require regrouping")
    func serverPathsWithBooks() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        var config = LibraryGroupingConfiguration()
        config.classification.overrides["book"] = .spokenWord
        try catalog.setGroupingConfiguration(config)
        try catalog.apply(upserts: [Differential.song("book", source: "emby", path: "/a/1", album: "Book", artist: "Author")])
        try catalog.setSourcesEnabled(enabling: [], disabling: ["emby"])
        let generation = try catalog.groupingGeneration()
        config.classification.catalogPathSourceIDs.insert("emby")
        #expect(try !catalog.adoptGroupingConfigurationIfCurrent(config))
        #expect(try !catalog.differsOnlyInFolderTags(from: config))
        try catalog.setGroupingConfiguration(config)
        #expect(try catalog.groupingGeneration() > generation)
        config.classification.catalogPathSourceIDs.insert("plex")
        config.unknownArtist = "Uncredited"
        #expect(try !catalog.adoptGroupingConfigurationIfCurrent(config))
        #expect(try !catalog.differsOnlyInFolderTags(from: config))
    }

    @Test("Upgrading the previous grouping splits old singles without rebuilding unaffected albums")
    func upgradeSameNamedSingles() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        var merged = LibraryGroupingConfiguration()
        merged.artistNames.mergesSameNamedAlbums = true
        try catalog.setGroupingConfiguration(merged)
        let mergedID = LibraryGroupingReference.hashID("Various Artists:晚潮")
        var songs = ["青杉", "白舟"].enumerated().map { i, artist in
            Song(id: "s\(i)", title: "晚潮", albumID: mergedID, albumTitle: "晚潮", artistName: artist,
                 albumArtistName: artist, fileFormat: .flac, filePath: "/mix/\(i).flac", sourceID: "nas")
        }
        songs += [
            Differential.song("1", path: "/ost/1.flac", album: "远岸", artist: "青杉", track: 1),
            Differential.song("2", path: "/ost/2.flac", album: "远岸", artist: "白舟", track: 2),
        ]
        try catalog.apply(upserts: songs)
        let oldGeneration = try catalog.groupingGeneration()
        let oldOST = try catalog.visibleAlbumIDs(forSongIDs: ["1", "2"])
        #expect(Set(oldOST.values).count == 1)
        #expect(try catalog.visibleAlbum(id: mergedID)?.songCount == 2)
        try catalog.pool.write { db in
            try LibraryCatalog.setMeta(LibraryCatalog.MetaKey.groupingFingerprint,
                                       LibraryCatalogAmbientRulesTests.goldenDefault, in: db)
        }
        let config = LibraryGroupingConfiguration()
        let opened = try LibraryCatalog(path: temporary.path)
        #expect(try !opened.adoptGroupingConfigurationIfCurrent(config))
        #expect(throws: LibraryCatalogError.cancelled) {
            try opened.setGroupingConfiguration(config, isCancelled: { true })
        }
        #expect(try opened.groupingNeedsRebuild)
        #expect(try opened.visibleAlbum(id: mergedID)?.songCount == 2)
        try opened.setGroupingConfiguration(config)
        #expect(try !opened.groupingNeedsRebuild)
        #expect(try opened.groupingGeneration() == oldGeneration)
        #expect(try opened.visibleAlbum(id: mergedID) == nil)
        #expect(try opened.visibleAlbumIDs(forSongIDs: ["1", "2"]) == oldOST)
        let split = try opened.visibleAlbumIDs(forSongIDs: ["s0", "s1"])
        #expect(Set(split.values).count == 2)
        for (songID, albumID) in split {
            #expect(try opened.song(id: songID)?.albumID == albumID)
            #expect(try opened.albumSongRowList(albumID: albumID).count == 1)
        }
        #expect(try opened.adoptGroupingConfigurationIfCurrent(config))
        let incremental = try Differential.catalogSnapshot(opened)
        try opened.rebuildGrouping()
        #expect(try Differential.catalogSnapshot(opened) == incremental)
    }

    @Test("Cancelling at any checkpoint stops the rebuild, latches, and resumes to the reference result")
    func cancellationAtEveryCheckpointResumes() throws {
        var rng = CatalogTestRandom(seed: 7_331)
        var model = Differential.Model()
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(model.configuration)
        var serial = 0
        for _ in 0..<60 { _ = try Differential.randomStep(&rng, model: &model, catalog: catalog, serial: &serial) }
        let expected = Differential.referenceSnapshot(model)

        let questions = OSAllocatedUnfairLock(initialState: 0)
        try catalog.rebuildGrouping(isCancelled: {
            questions.withLock { $0 += 1 }
            return false
        })
        let checkpoints = questions.withLock { $0 }
        #expect(checkpoints >= 3, "rows, titles and the later phases each ask")
        let uninterrupted = try Differential.catalogSnapshot(catalog)
        #expect(uninterrupted == expected, "\(Differential.describeDifference(uninterrupted, expected))")

        for stop in 1...checkpoints {
            let asked = OSAllocatedUnfairLock(initialState: 0)
            #expect(throws: LibraryCatalogError.cancelled) {
                try catalog.rebuildGrouping(isCancelled: {
                    asked.withLock { count in
                        count += 1
                        return count >= stop
                    }
                })
            }
            #expect(asked.withLock { $0 } == stop, "after the first cancel nothing asks again (checkpoint \(stop))")
            try catalog.rebuildGrouping()
            let resumed = try Differential.catalogSnapshot(catalog)
            #expect(resumed == expected, "checkpoint \(stop):\n\(Differential.describeDifference(resumed, expected))")
        }
    }

    @Test("Rests fall between batches with no write transaction open, and do not change the result")
    func restsHoldNoWriteLock() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: (0..<40).map {
            Differential.song("\($0)", path: "/a/\($0).flac", album: "集\($0 % 7)", artist: "歌手\($0 % 5)", track: $0)
        })
        try catalog.rebuildGrouping()
        let expected = try Differential.catalogSnapshot(catalog)

        // 另一条连接不等锁:歇着的时候要是有写事务开着,它马上报忙。
        var configuration = Configuration()
        configuration.busyMode = .immediateError
        let other = try DatabaseQueue(path: temporary.path, configuration: configuration)
        let rests = OSAllocatedUnfairLock(initialState: 0)
        let blocked = OSAllocatedUnfairLock(initialState: 0)
        try catalog.rebuildGrouping(restBetweenBatches: {
            rests.withLock { $0 += 1 }
            do {
                try other.writeWithoutTransaction { db in try db.execute(sql: "BEGIN IMMEDIATE; ROLLBACK") }
            } catch {
                blocked.withLock { $0 += 1 }
            }
        })
        #expect(rests.withLock { $0 } >= 6, "every phase is followed by a rest")
        #expect(blocked.withLock { $0 } == 0)
        #expect(try Differential.catalogSnapshot(catalog) == expected)

        // 歇着的时候叫停:不再做下一批,之后接着做得到同样的结果。
        let stopped = OSAllocatedUnfairLock(initialState: false)
        rests.withLock { $0 = 0 }
        #expect(throws: LibraryCatalogError.cancelled) {
            try catalog.rebuildGrouping(isCancelled: { stopped.withLock { $0 } }, restBetweenBatches: {
                let count = rests.withLock { count -> Int in
                    count += 1
                    return count
                }
                if count == 3 { stopped.withLock { $0 = true } }
            })
        }
        #expect(rests.withLock { $0 } == 3)
        try catalog.rebuildGrouping()
        #expect(try Differential.catalogSnapshot(catalog) == expected)
    }
}
