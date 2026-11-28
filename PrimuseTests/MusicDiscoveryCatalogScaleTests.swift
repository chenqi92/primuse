import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// R1:歌曲模型不在内存里时推荐引擎用的特征表在规模夹具上建一次要多久、峰值多少、每首占几个字节;表在手之后相似歌曲、
/// 歌曲电台、每日推荐、首页主卡候选各要多久;Last.fm 结果对回目录那一遍流式扫要多久。
/// R2:同一次运行里对照 —— 只读表要的列(投影)与整首解码各建一次(字节相同)、落盘的表映射回来(含整份校验和)、
/// 读表键、Last.fm 只读几列与整首解码各扫一遍。量法同 C2 的
/// `CarPlayCatalogScaleTests`(RC-b 的 `ReleaseCategoryBackfillProbe`:耗时、phys_footprint 之前 → 峰值 → 之后):
/// 只开规模夹具旁边那份目录的副本,不装曲库。没有夹具时跳过。
final class MusicDiscoveryCatalogScaleTests: XCTestCase {
    private static func report(_ line: String) {
        plog(line)
        print(line)
    }

    func testDiscoveryTableAndAnswersOnTheScaleCatalog() async throws {
        guard let scale = ProcessInfo.processInfo.environment["PRIMUSE_SCALE_DIR"] else {
            throw XCTSkip("Set PRIMUSE_SCALE_DIR to the scale fixture (its -catalog sibling holds the catalog)")
        }
        let fixture = URL(fileURLWithPath: scale, isDirectory: true)
        let source = fixture.deletingLastPathComponent()
            .appendingPathComponent(fixture.lastPathComponent + "-catalog", isDirectory: true)
            .appendingPathComponent("library-catalog.sqlite")
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw XCTSkip("Build the scale catalog fixture first (testBuildScaleCatalogFixture)")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("r1-discovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("library-catalog.sqlite").path
        try FileManager.default.copyItem(atPath: source.path, toPath: path)
        let mapped = directory.appendingPathComponent("discovery-features.bin")
        let reference = directory.appendingPathComponent("discovery-features-reference.bin")
        let lines = try await Task.detached(priority: .utility) { () throws -> [String] in
            try Self.measureAll(path: path, mapped: mapped, reference: reference)
        }.value
        for line in lines { Self.report("📏 R1 discovery " + line) }
    }

    private static func measureAll(path: String, mapped: URL, reference: URL) throws -> [String] {
        typealias Probe = ReleaseCategoryBackfillProbe
        let catalog = try LibraryCatalog(path: path)
        var lines: [String] = []
        func measure(_ label: String, _ work: () throws -> Int) throws {
            lines.append(try Probe.measure(label, catalog: catalog, catalogPath: path, work: work))
        }
        var table: DiscoveryFeatureTable?
        var key: LibraryCatalogDiscoveryKey?
        try measure("R2 table from the catalog (projection of the table's columns, write persisted + map)") {
            let built = try XCTUnwrap(try catalog.discoveryFeatureColumns())
            key = built.key
            table = try DiscoveryFeatureTable.writePersisted(
                built.columns, to: mapped, identity: built.key.identity ?? "probe", key: built.key.revision
            )
            return table?.count ?? 0
        }
        let built = try XCTUnwrap(table)
        var referenceTable: DiscoveryFeatureTable?
        try measure("R1 way for reference (every row decoded as a whole Song, same columns, write + map)") {
            let columns = try catalog.readingOneVersion { read -> DiscoveryFeatureColumns in
                var columns = DiscoveryFeatureColumns()
                try read.forEachSong(.visibleMusic) { _, song in
                    columns.append(song)
                    return true
                }
                columns.finish()
                return columns
            }.value
            referenceTable = try DiscoveryFeatureTable.writeMapped(columns, to: reference, revision: 1)
            return referenceTable?.count ?? 0
        }
        let sameBytes = try Data(contentsOf: mapped).dropFirst(128) == Data(contentsOf: reference).dropFirst(128)
        lines.append("projection table == whole-row table (bytes after the header): \(sameBytes ? "yes" : "NO")")
        referenceTable = nil
        let identity = try XCTUnwrap(key).identity ?? "probe"
        let revision = try XCTUnwrap(key).revision
        try measure("R2 map back the persisted table (header, length, checksum of the whole file)") {
            try XCTUnwrap(DiscoveryFeatureTable.openPersisted(at: mapped, identity: identity, key: revision)).count
        }
        try measure("R2 table key (one meta statement + the catalog file's stamp)") {
            Int(try catalog.discoveryTableKey().revision & 0xFFFF)
        }
        lines.append(String(format: "table: songs=%d bytes=%d (%.1f MB) bytesPerSong=%.1f texts=%d mapped=%@",
                            built.count, built.byteCount, Double(built.byteCount) / 1_048_576,
                            Double(built.byteCount) / Double(max(1, built.count)), built.textKeys.count,
                            built.isMapped ? "yes" : "no"))
        var inProcess: DiscoveryFeatureTable?
        try measure("table from the catalog, kept in the process (no file)") {
            inProcess = try XCTUnwrap(try catalog.discoveryFeatureColumns()).columns.makeTable()
            return inProcess?.count ?? 0
        }
        inProcess = nil

        let pass = MusicDiscoveryCatalogPass(table: built, catalog: catalog)
        let rowids = try catalog.rowList(.visibleMusic).rowids
        let seeds = try catalog.songs(rowids: [rowids[rowids.count / 3], rowids[rowids.count / 2], rowids[rowids.count - 7]])
        let now = Date()
        let recentSongs = try catalog.songs(rowids: rowids.prefix(12))
        let snapshot = MusicDiscoveryEngine.RecommendationSnapshot(
            songs: [], recentSongs: recentSongs, historyEntries: [], now: now
        )
        for seed in seeds {
            try measure("similar songs (30) for \(seed.id.prefix(12))") {
                try pass.similarSongs(to: seed, recentIDs: [], excluding: [], limit: 30).count
            }
            try measure("song radio (48, daily fallback 24) for \(seed.id.prefix(12))") {
                try pass.songRadio(from: seed, snapshot: snapshot, recentMonthIDs: [], excluding: [], limit: 48).count
            }
        }
        try measure("daily recommendations (12) with 12 recent seeds") {
            try pass.dailyRecommendations(from: snapshot, limit: 12).count
        }
        let cold = MusicDiscoveryEngine.RecommendationSnapshot(songs: [], recentSongs: [], historyEntries: [], now: now)
        try measure("daily recommendations (12), cold start") { try pass.dailyRecommendations(from: cold, limit: 12).count }
        for theme in HomeHeroRecommendationTheme.allCases {
            try measure("home hero candidates (\(theme.rawValue))") {
                let ranked = try pass.dailyRecommendations(from: snapshot, limit: HomeHeroRecommendationPolicy.rankedSongLimit)
                return try pass.heroSongCandidates(
                    ranked: ranked.map(\.song), excludedSongIDs: [], theme: theme, minimumCount: 24, day: 20_261_128,
                    round: 0, previous: [], isCancelled: { false }
                ).count
            }
        }
        // 续播(20i)改在这张表上挑:表在手时只剩打分(20i 的目录流式扫每次 3.9 s / 10.3 s)。
        try measure("R2 auto-continuation on the table in hand (3 seeds, batch \(QueueContinuationPolicy.batchSize))") {
            MusicDiscoveryEngine.continuationSongIDs(
                seeds: seeds, index: built, recentIDs: [], excluding: Set(seeds.map(\.id)),
                limit: QueueContinuationPolicy.batchSize
            ).count
        }
        let artists = Set(seeds.compactMap(\.artistName)).sorted()
        var projected: [String] = []
        try measure("R2 Last.fm matching: one stream of id, title, artist, playable (\(artists.count) artists)") {
            var matcher = SimilarTrackLibraryMatcher.Pass(
                tracks: seeds.map { .init(title: $0.title, artist: $0.artistName ?? "") }, artists: artists
            )
            _ = try catalog.readingOneVersion { read in
                try read.forEachSongTitleAndArtist(.visibleMusic) { id, title, artist, isPlayable in
                    if isPlayable { matcher.add(.init(id: id, title: title, artist: artist)) }
                    return true
                }
            }
            let result = matcher.result()
            projected = result.trackSongIDs.map { $0 ?? "-" } + result.artistSongIDs.joined()
            return result.trackSongIDs.compactMap { $0 }.count
        }
        var decoded: [String] = []
        try measure("R1 way for reference: Last.fm matching over whole decoded rows") {
            var matcher = SimilarTrackLibraryMatcher.Pass(
                tracks: seeds.map { .init(title: $0.title, artist: $0.artistName ?? "") }, artists: artists
            )
            _ = try catalog.readingOneVersion { read in
                try read.forEachSong(.visibleMusic) { _, song in
                    if song.isPlayable { matcher.add(.init(id: song.id, title: song.title, artist: song.artistName)) }
                    return true
                }
            }
            let result = matcher.result()
            decoded = result.trackSongIDs.map { $0 ?? "-" } + result.artistSongIDs.joined()
            return result.trackSongIDs.compactMap { $0 }.count
        }
        lines.append("Last.fm matches equal (projection vs whole rows): \(projected == decoded ? "yes" : "NO")")
        return lines
    }
}
