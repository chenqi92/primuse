import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// R2:推荐特征表的键只在表读的东西变了时才动,键不动时上一份表与此刻按整首解码建的逐列相同(每一种写都试);
/// 落盘的表在来源与键对得上时映射回来(重新打开目录也一样),对不上、被截短、写坏、别的文件一律不用。
@Suite("Discovery table key and the persisted table", .serialized)
struct LibraryCatalogDiscoveryRevisionTests {
    private static func reference(_ catalog: LibraryCatalog) throws -> [String] {
        let columns = try #require(DiscoveryFeatureColumns(songs: LibraryCatalogDashboardQueriesTests.visibleMusic(catalog)))
        return LibraryCatalogDiscoveryTests.picture(try columns.makeTable())
    }

    private static func built(_ catalog: LibraryCatalog) throws -> (table: DiscoveryFeatureTable, key: LibraryCatalogDiscoveryKey) {
        let streamed = try #require(try catalog.discoveryFeatureColumns())
        return (try streamed.columns.makeTable(), streamed.key)
    }

    private struct Write {
        let name: String
        let movesTheKey: Bool
        /// 写不写歌曲行(目录修订号动不动)。
        var bumps = true
        let apply: (LibraryCatalog, inout [Song]) throws -> Void
    }

    private struct NoHiddenRow: Error {}

    /// 改第 `index` 首可见音乐(取库里存的那份再改),写回去。
    private static func edit(_ index: Int, _ change: @escaping (inout Song) -> Void) -> (LibraryCatalog, inout [Song]) throws -> Void {
        { catalog, music in
            var song = music[index]
            change(&song)
            try catalog.apply(upserts: [song])
            music = try LibraryCatalogDashboardQueriesTests.visibleMusic(catalog)
        }
    }

    private static var writes: [Write] { [
        Write(name: "lyrics text", movesTheKey: false, apply: edit(3) { $0.lyricsText = "la la la \($0.id)" }),
        Write(name: "lyrics file", movesTheKey: false, apply: edit(4) { $0.lyricsFileName = "\($0.id).lrc" }),
        Write(name: "bit rate, sample rate, file size", movesTheKey: false, apply: edit(5) {
            $0.bitRate = 999; $0.sampleRate = 96_000; $0.fileSize += 1
        }),
        Write(name: "replay gain", movesTheKey: false, apply: edit(6) { $0.replayGainTrackGain = -7.5 }),
        Write(name: "server play count", movesTheKey: false, apply: edit(7) { $0.serverPlayCount = ($0.serverPlayCount ?? 0) + 3 }),
        Write(name: "file inspection", movesTheKey: false, apply: edit(8) {
            $0.contentMetadata = SongContentMetadata(isFileInspectionComplete: true)
        }),
        Write(name: "album artist, track number, artist artwork, pinyin", movesTheKey: false, apply: edit(9) {
            $0.albumArtistName = "Someone"; $0.trackNumber = 42; $0.artistArtworkFileName = "a.jpg"; $0.titlePinyin = "py"
        }),
        Write(name: "another cover file name (still a cover)", movesTheKey: false, apply: edit(10) {
            $0.coverArtFileName = "second.jpg"
        }),
        Write(name: "a hidden row's lyrics", movesTheKey: false, apply: { catalog, music in
            let hidden = try catalog.songs(rowids: Array(catalog.rowList(LibrarySongScope(includesDisabledSources: true)).rowids))
                .first { song in !music.contains { $0.id == song.id } }
            guard var song = hidden else { throw NoHiddenRow() }
            song.lyricsText = "hidden"
            try catalog.apply(upserts: [song])
        }),
        Write(name: "file names from a scan index", movesTheKey: false, apply: { catalog, music in
            try catalog.setFileNameIndex(sourceID: music[0].sourceID, index: nil)
        }),
        Write(name: "folder parents of a cloud drive", movesTheKey: false, apply: { catalog, music in
            try catalog.setFolderParents(sourceID: music[0].sourceID, parents: [music[0].filePath: "Parent"])
        }),
        Write(name: "a source enabled that was already enabled", movesTheKey: false, apply: { catalog, music in
            try catalog.setSourceEnabled(true, sourceID: music[0].sourceID)
        }),
        Write(name: "play counts and downloads (not song rows)", movesTheKey: false, bumps: false, apply: { catalog, music in
            try catalog.setLocalPlayCounts([music[1].id: 9])
            try catalog.setDownloaded(true, songIDs: [music[1].id])
        }),
        Write(name: "first cover", movesTheKey: true, apply: edit(11) { $0.coverArtFileName = "cover.jpg" }),
        Write(name: "cover removed", movesTheKey: true, apply: edit(12) { $0.coverArtFileName = "" }),
        Write(name: "title", movesTheKey: true, apply: edit(13) { $0.title += " (Live)" }),
        Write(name: "artist", movesTheKey: true, apply: edit(14) { $0.artistName = "New Artist" }),
        Write(name: "artist, whitespace only", movesTheKey: true, apply: edit(15) { $0.artistName = " \t" }),
        Write(name: "album title and ids", movesTheKey: true, apply: edit(16) { $0.albumTitle = "Other"; $0.albumID = nil }),
        Write(name: "artist id", movesTheKey: true, apply: edit(17) { $0.artistID = "artist-x" }),
        Write(name: "genre", movesTheKey: true, apply: edit(18) { $0.genre = "Jazz; Rock" }),
        Write(name: "year", movesTheKey: true, apply: edit(19) { $0.year = ($0.year ?? 1990) + 1 }),
        Write(name: "duration", movesTheKey: true, apply: edit(20) { $0.duration += 1 }),
        Write(name: "date added", movesTheKey: true, apply: edit(21) { $0.dateAdded.addTimeInterval(60) }),
        Write(name: "file path", movesTheKey: true, apply: edit(22) { $0.filePath += ".moved" }),
        // 只换成规范等价的另一种写法:写入方按 Swift 的相等比,当成没变、不写(原有的行为);表跟着目录,也不动。
        Write(name: "a canonically equivalent title", movesTheKey: false, bumps: false, apply: edit(23) { $0.title = "Caf\u{E9}" }),
        Write(name: "becomes spoken word", movesTheKey: true, apply: edit(24) { $0.genre = "Audiobook" }),
        Write(name: "insert", movesTheKey: true, apply: { catalog, music in
            var song = music[25]
            song.id += "-copy"
            try catalog.apply(upserts: [song])
        }),
        Write(name: "delete", movesTheKey: true, apply: { catalog, music in
            try catalog.apply(upserts: [], deletingIDs: [music[26].id])
        }),
        Write(name: "rename", movesTheKey: true, apply: { catalog, music in
            try catalog.apply(upserts: [], renaming: [music[27].id: music[27].id + "-renamed"])
        }),
        Write(name: "source disabled", movesTheKey: true, apply: { catalog, music in
            try catalog.setSourceEnabled(false, sourceID: music.last!.sourceID)
        }),
        Write(name: "source enabled again", movesTheKey: true, apply: { catalog, _ in
            for id in ["src-smb", "src-nas", "primuse.appleMusic.system", "src-サーバ", "src-webdav"] {
                try catalog.setSourceEnabled(true, sourceID: id)
            }
        }),
    ] }

    @Test("The key moves only with what the table reads; while it stands the table equals a fresh one", arguments: [UInt64(3), 31])
    func keyFollowsTheTableInputs(seed: UInt64) throws {
        let temporary = try LibraryCatalogDashboardQueriesTests.makeCatalog(seed: seed, disabled: [])
        let catalog = temporary.catalog
        var music = try LibraryCatalogDashboardQueriesTests.visibleMusic(catalog)
        // 先定下几首的样子:第 10、12 首有封面,第 11 首没有;第 23 首的标题是分解的写法。
        music[10].coverArtFileName = "first.jpg"
        music[11].coverArtFileName = nil
        music[12].coverArtFileName = "has.jpg"
        music[23].title = "Cafe\u{301}"
        try catalog.apply(upserts: [music[10], music[11], music[12], music[23]])
        music = try LibraryCatalogDashboardQueriesTests.visibleMusic(catalog)
        var (table, key) = try Self.built(catalog)
        #expect(LibraryCatalogDiscoveryTests.picture(table) == (try Self.reference(catalog)))
        for write in Self.writes {
            let revision = try catalog.revision()
            try write.apply(catalog, &music)
            music = try LibraryCatalogDashboardQueriesTests.visibleMusic(catalog)
            let now = try catalog.discoveryTableKey()
            let expected = try Self.reference(catalog)
            #expect((try catalog.revision() != revision) == write.bumps, "\(write.name): the catalog revision")
            #expect(now.matches(key) == !write.movesTheKey, "seed \(seed) \(write.name): key \(key.revision) → \(now.revision)")
            if now.matches(key) {
                // 键没动:手上的表就是此刻按整首解码建的那张。
                #expect(LibraryCatalogDiscoveryTests.picture(table) == expected, "seed \(seed) \(write.name): the kept table")
                #expect(now.changedAt == key.changedAt)
            } else {
                (table, key) = try Self.built(catalog)
                #expect(LibraryCatalogDiscoveryTests.picture(table) == expected, "seed \(seed) \(write.name): the new table")
                #expect(key == now)
                #expect(key.changedAt.map { abs($0.timeIntervalSinceNow) < 60 } == true)
            }
        }
    }

    @Test("A write that did not keep the books falls back to the catalog revision, and the next write moves the key")
    func untrackedWrite() throws {
        let temporary = try LibraryCatalogDashboardQueriesTests.makeCatalog(seed: 5, disabled: [])
        let catalog = temporary.catalog
        let before = try catalog.discoveryTableKey()
        #expect(before.changedAt != nil)
        // 像旧版本那样只动修订号(不记账)。
        try catalog.pool.write { db in
            try LibraryCatalog.setMeta(LibraryCatalog.MetaKey.revision, String(try LibraryCatalog.revision(in: db) + 1), in: db)
        }
        let untracked = try catalog.discoveryTableKey()
        #expect(untracked.revision == (try catalog.revision()))
        #expect(!untracked.matches(before))
        #expect(untracked.changedAt == nil, "unknown: passive callers take the current table")
        var music = try LibraryCatalogDashboardQueriesTests.visibleMusic(catalog)
        music[0].lyricsText = "not read by the table"
        try catalog.apply(upserts: [music[0]])
        let next = try catalog.discoveryTableKey()
        #expect(!next.matches(untracked), "after an untracked write even a lyrics write moves the key once")
        music[1].lyricsText = "again"
        try catalog.apply(upserts: [music[1]])
        #expect(try catalog.discoveryTableKey().matches(next), "back on the books")
    }

    @Test("A grouping rebuild in progress gives a key that follows its progress and is not kept")
    func rebuildInProgress() throws {
        let temporary = try LibraryCatalogDashboardQueriesTests.makeCatalog(seed: 6, disabled: [])
        let catalog = temporary.catalog
        try catalog.pool.write { db in
            try LibraryCatalog.setMeta(LibraryCatalog.MetaKey.groupingRebuildPhase, "rows\u{1}x", in: db)
            try LibraryCatalog.setMeta(LibraryCatalog.MetaKey.groupingRebuildCursor, "100", in: db)
        }
        let first = try catalog.discoveryTableKey()
        #expect(first.identity == nil && first.rebuildProgress != nil)
        try catalog.pool.write { db in try LibraryCatalog.setMeta(LibraryCatalog.MetaKey.groupingRebuildCursor, "200", in: db) }
        #expect(!(try catalog.discoveryTableKey()).matches(first))
    }

    // MARK: - The persisted table

    @Test("The persisted table maps back when source and key match, also from a reopened catalog")
    func persistedRoundTrip() throws {
        let temporary = try LibraryCatalogDashboardQueriesTests.makeCatalog(seed: 8, disabled: ["src-nas"])
        let catalog = temporary.catalog
        let url = temporary.directory.appendingPathComponent("discovery-features-catalog.bin")
        let streamed = try #require(try catalog.discoveryFeatureColumns())
        let identity = try #require(streamed.key.identity)
        let written = try DiscoveryFeatureTable.writePersisted(streamed.columns, to: url, identity: identity, key: streamed.key.revision)
        let expected = LibraryCatalogDiscoveryTests.picture(written)
        let bytes = try Data(contentsOf: url)
        let mapped = try #require(DiscoveryFeatureTable.openPersisted(at: url, identity: identity, key: streamed.key.revision))
        #expect(mapped.isMapped)
        #expect(LibraryCatalogDiscoveryTests.picture(mapped) == expected)
        #expect(LibraryCatalogDiscoveryTests.picture(mapped) == (try Self.reference(catalog)))
        #expect(try LibraryCatalogDiscoveryTests.bytes(streamed.columns).dropFirst(128) == bytes.dropFirst(128))

        // 重新打开同一个目录文件(重新启动):来源与键都一样,映射回来。
        let reopened = try LibraryCatalog(path: catalog.path)
        let reopenedKey = try reopened.discoveryTableKey()
        #expect(reopenedKey.identity == identity)
        #expect(reopenedKey.matches(streamed.key))
        let again = try #require(DiscoveryFeatureTable.openPersisted(at: url, identity: reopenedKey.identity!, key: reopenedKey.revision))
        #expect(LibraryCatalogDiscoveryTests.picture(again) == expected)

        // 目录变了(表读的东西):键对不上,不用。
        var music = try LibraryCatalogDashboardQueriesTests.visibleMusic(reopened)
        music[0].title += " changed"
        try reopened.apply(upserts: [music[0]])
        let changed = try reopened.discoveryTableKey()
        #expect(!changed.matches(streamed.key))
        #expect(DiscoveryFeatureTable.openPersisted(at: url, identity: changed.identity!, key: changed.revision) == nil)
    }

    @Test("A truncated, damaged, foreign or unrelated file is never used")
    func damagedPersistedFiles() throws {
        let temporary = try LibraryCatalogDashboardQueriesTests.makeCatalog(seed: 9, disabled: [])
        let catalog = temporary.catalog
        let streamed = try #require(try catalog.discoveryFeatureColumns())
        let identity = try #require(streamed.key.identity)
        let key = streamed.key.revision
        let url = temporary.directory.appendingPathComponent("persisted.bin")
        _ = try DiscoveryFeatureTable.writePersisted(streamed.columns, to: url, identity: identity, key: key)
        let good = try Data(contentsOf: url)
        func expectRejected(_ data: Data, _ label: String) throws {
            try data.write(to: url)
            #expect(DiscoveryFeatureTable.openPersisted(at: url, identity: identity, key: key) == nil, "\(label)")
        }
        #expect(DiscoveryFeatureTable.openPersisted(at: url, identity: identity, key: key) != nil)
        #expect(DiscoveryFeatureTable.openPersisted(at: url, identity: identity + "x", key: key) == nil, "another source")
        #expect(DiscoveryFeatureTable.openPersisted(at: url, identity: identity, key: key + 1) == nil, "another key")
        try expectRejected(good.prefix(good.count - 8), "truncated by a word")
        try expectRejected(good.prefix(good.count / 2), "truncated by half")
        try expectRejected(good.prefix(100), "only part of the header")
        try expectRejected(Data(), "empty")
        var flipped = good
        flipped[good.count - 13] ^= 0x40
        try expectRejected(flipped, "a flipped bit in the body")
        var middle = good
        middle[good.count / 2] ^= 0x01
        try expectRejected(middle, "a flipped bit in the middle")
        var header = good
        header[40] ^= 0x01
        try expectRejected(header, "a damaged header count")
        try expectRejected(Data((0..<good.count).map { UInt8(truncatingIfNeeded: $0 &* 31) }), "garbage of the same length")
        // 装着模型时那份(进程标记,没有落盘标记)与另一份目录的落盘表都不认。
        _ = try DiscoveryFeatureTable.writeMapped(streamed.columns, to: url, revision: UInt64(bitPattern: key))
        #expect(DiscoveryFeatureTable.openPersisted(at: url, identity: identity, key: key) == nil, "the loaded path's file")
        let other = try LibraryCatalogDashboardQueriesTests.makeCatalog(seed: 9, disabled: [])
        let otherKey = try other.catalog.discoveryTableKey()
        #expect(otherKey.identity != identity, "another catalog file is another source")
        _ = try DiscoveryFeatureTable.writePersisted(streamed.columns, to: url, identity: otherKey.identity!, key: key)
        #expect(DiscoveryFeatureTable.openPersisted(at: url, identity: identity, key: key) == nil, "another catalog's table")
    }

    @Test("A replaced catalog file or another import is another source")
    func identityFollowsTheCatalogFile() throws {
        let temporary = try LibraryCatalogDashboardQueriesTests.makeCatalog(seed: 10, disabled: [])
        let catalog = temporary.catalog
        let identity = try #require(try catalog.discoveryTableKey().identity)
        // 同一个位置换成一份拷贝(文件号、建立时间都变)。
        let copy = temporary.directory.appendingPathComponent("copy.sqlite")
        try FileManager.default.copyItem(atPath: catalog.path, toPath: copy.path)
        let copied = try LibraryCatalog(path: copy.path)
        #expect(try copied.discoveryTableKey().identity != identity)
        // 另一次导入(导入状态与条数记在 meta 里)。
        try catalog.pool.write { db in
            try LibraryCatalog.setMeta(LibraryCatalog.MetaKey.importState, "complete", in: db)
            try LibraryCatalog.setMeta(LibraryCatalog.MetaKey.importedCount, "123", in: db)
        }
        #expect(try catalog.discoveryTableKey().identity != identity)
        try catalog.pool.write { db in try LibraryCatalog.setMeta(LibraryCatalog.MetaKey.importState, "running", in: db) }
        #expect(try catalog.discoveryTableKey().identity == nil, "an import in progress is not kept")
    }
}
