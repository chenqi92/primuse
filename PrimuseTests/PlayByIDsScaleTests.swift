import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// P1:整库「全部播放」「点一首」「随机」交 id 给 `play(queueIDs:)`,歌曲模型不在内存里时在曲库目录上排要多久、峰值多少
/// (问出不收的 id、要时连权重一起算、打乱、截一窗、把这一窗按 id 取成整首歌),对照装着模型时同一个 planner 在内存表上排。
/// 量法同 C2 / R2 的探针(`ReleaseCategoryBackfillProbe`:耗时、phys_footprint 之前 → 峰值 → 之后):目录用规模夹具旁那份的
/// 副本,副本放在 `PRIMUSE_P1_PROBE_DIR`(外接盘)里,用完删掉。「装着模型」那一组先把每首能不能放读成内存表(相当于模型
/// 常驻,不计入),只量 planner 本身。没有夹具时跳过。
final class PlayByIDsScaleTests: XCTestCase {
    private static func report(_ line: String) {
        plog(line)
        print(line)
    }

    func testPlayByIDsOnTheScaleCatalog() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let scale = environment["PRIMUSE_SCALE_DIR"], let probe = environment["PRIMUSE_P1_PROBE_DIR"] else {
            throw XCTSkip("Set PRIMUSE_SCALE_DIR (its -catalog sibling holds the catalog) and PRIMUSE_P1_PROBE_DIR")
        }
        let fixture = URL(fileURLWithPath: scale, isDirectory: true)
        let source = fixture.deletingLastPathComponent()
            .appendingPathComponent(fixture.lastPathComponent + "-catalog", isDirectory: true)
            .appendingPathComponent("library-catalog.sqlite")
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw XCTSkip("Build the scale catalog fixture first (testBuildScaleCatalogFixture)")
        }
        let directory = URL(fileURLWithPath: probe, isDirectory: true).appendingPathComponent("p1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("library-catalog.sqlite").path
        try FileManager.default.copyItem(atPath: source.path, toPath: path)
        let lines = try await Task.detached(priority: .utility) { () throws -> [String] in
            try Self.measureAll(path: path)
        }.value
        for line in lines { Self.report("📏 P1 play by ids " + line) }
    }

    private static func measureAll(path: String) throws -> [String] {
        typealias Probe = ReleaseCategoryBackfillProbe
        let catalog = try LibraryCatalog(path: path)
        var lines: [String] = []
        func measure(_ label: String, _ work: () throws -> Int) throws {
            lines.append(try Probe.measure(label, catalog: catalog, catalogPath: path, work: work))
        }
        // 歌曲页、资料库「全部播放」交来的那张:可见音乐,库内顺序。
        var ids: [String] = []
        try measure("the request itself: visible music ids in library order (the page already holds them)") {
            try catalog.forEachSongIdentity(.visibleMusic) { _, id, _ in
                ids.append(id)
                return true
            }
            return ids.count
        }
        // 加权随机的输入:每二十首里一首有本机次数,服务器次数来自目录。
        var local: [String: Int] = [:]
        for (index, id) in ids.enumerated() where index.isMultiple(of: 20) { local[id] = index % 37 }
        let served = try catalog.readingOneVersion { try $0.serverCountedShuffleCandidates() }.value
        let counts = ShufflePlayCounts(localCounts: local, countedSongs: served)
        lines.append("songs=\(ids.count) serverCounted=\(served.count) localCounted=\(local.count)")
        try measure("server-counted songs for weighting (one projection stream)") {
            try catalog.readingOneVersion { try $0.serverCountedShuffleCandidates() }.value.count
        }
        let cases: [(String, Int, LargeQueueRequestOrder, ShufflePreference)] = [
            ("play all", 0, .asGiven, .uniform),
            ("tap a song in the middle", ids.count / 2, .rotatedToStart, .uniform),
            ("shuffle all", 0, .shuffled, .uniform),
            ("shuffle all, frequent artists", 0, .shuffled, .frequentArtists),
        ]
        var releasedWindows: [String: [String]] = [:]
        for (name, start, order, preference) in cases {
            let weighting = preference == .uniform ? nil : ShuffleWeighting(preference: preference, counts: counts)
            let request = QueueIDsCatalogPlanner.Request(
                ids: ids, startIndex: start, order: order, playableOnly: true,
                weighting: weighting, linkGraph: .empty, linkNeighborIDs: []
            )
            QueueRequestRandom.seedForTesting = 7
            try measure("released, \(name): membership\(weighting == nil ? "" : " + weights") + plan + window by id") {
                let prepared = try XCTUnwrap(try QueueIDsCatalogPlanner.plan(request, in: catalog))
                releasedWindows[name] = prepared.items.map(\.id)
                return prepared.items.count
            }
        }
        QueueRequestRandom.seedForTesting = nil
        try measure("released, membership only (no weights) for the whole request") {
            try catalog.readingOneVersion {
                try XCTUnwrap(try $0.queueRequestAnswers(ids, playableOnly: true, weighting: nil)).excludedIDs.count
            }.value
        }

        // 装着模型时:同一个 planner 在内存表上排(每首能不能放、它的权重已经在内存里)。
        var playable: [String: Bool] = [:]
        var weights: [String: Double] = [:]
        playable.reserveCapacity(ids.count)
        let frequentArtists = ShuffleWeighting(preference: .frequentArtists, counts: counts)
        try catalog.readingOneVersion { read in
            var resolver = ShuffleArtistKeyResolver()
            try read.forEachSong(.visible) { _, song in
                playable[song.id] = song.isPlayable
                let weight = frequentArtists.weight(of: song, resolver: &resolver)
                if weight != frequentArtists.defaultWeight { weights[song.id] = weight }
                return true
            }
        }
        var notes: [String] = []
        for (name, start, order, preference) in cases {
            QueueRequestRandom.seedForTesting = 7
            try measure("loaded reference, \(name): plan over the in-memory table + window") {
                var random = QueueRequestRandom()
                let planned = try XCTUnwrap(LargeQueueRequestPlanner.plan(
                    ids: ids, startIndex: start, order: order,
                    includes: { playable[$0] == true },
                    resolve: { id -> String? in id },
                    shuffleInPlace: { list in
                        if preference == .uniform {
                            list.shuffle(using: &random)
                        } else {
                            list = frequentArtists.shuffled(ids: list, sparseWeights: weights, using: &random)
                        }
                    }
                ))
                notes.append("\(name): loaded window == released window: \(planned.items == releasedWindows[name] ? "yes" : "NO")")
                return planned.items.count
            }
        }
        QueueRequestRandom.seedForTesting = nil
        return lines + notes
    }
}
