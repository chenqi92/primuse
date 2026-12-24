import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 统计页和首页排行的「全部」：本机历史加上服务端的播放，每次收听只算一次。
/// 合并不能碰本机的存储：合成出来的服务端记录只活在一次统计计算里。
@MainActor
final class MergedListeningStatsTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private func local(_ songID: String, at offset: TimeInterval, listened: TimeInterval = 200) -> PlayHistoryStore.Entry {
        PlayHistoryStore.Entry(
            songID: songID, songTitle: "T-\(songID)", artistName: "A", albumTitle: "B",
            playedAt: base.addingTimeInterval(offset), listenedSec: listened, sourceID: "local-source",
            content: PlayHistoryStore.Content(kind: .music, sourceID: "local-source", duration: 200)
        )
    }

    private func event(_ id: String, track: String, songID: String?, at offset: TimeInterval,
                       listened: TimeInterval? = nil) -> ServerListeningEvent {
        ServerListeningEvent(
            id: id, remoteTrackID: track, title: "T-\(track)", artist: "A", album: "B",
            playedAt: base.addingTimeInterval(offset), listenedSeconds: listened,
            content: songID.map { ServerListeningContent(songID: $0, filePath: "/\(track).flac") }
        )
    }

    private func input(events: [ServerListeningEvent] = [], tracks: [ServerListeningTrackAggregate] = [],
                       cumulative: [ServerListeningTrackAggregate]? = nil,
                       detail: ServerListeningStatsTemporalDetail = .events,
                       duration: ServerListeningStatsDurationAvailability = .unavailable) throws -> MergedListeningServerInput {
        let payload = ServerListeningStatsPayload(
            accountFingerprint: "account", temporalDetail: detail, durationAvailability: duration,
            tracks: tracks, events: events, cumulativeTracks: cumulative
        )
        return MergedListeningServerInput(sourceID: "server", payload: payload, prepared: try prepare(payload))
    }

    /// 测试里歌曲键就是服务端给的歌曲 ID；没有就用「来源:远端 ID」。
    private func prepare(_ payload: ServerListeningStatsPayload) throws -> MergedListeningPreparedServer {
        func key(_ remote: String, _ content: ServerListeningContent?) -> String { content?.songID ?? "server:\(remote)" }
        let aggregates = payload.temporalDetail == .events ? (payload.cumulativeTracks ?? []) : payload.tracks
        return MergedListeningPreparedServer(
            plays: try ServerListeningPlayIndex(events: payload.events, songKey: { key($0.remoteTrackID, $0.content) }),
            aggregateKeys: aggregates.map { key($0.remoteTrackID, $0.content) }
        )
    }

    func testRollingRangesCoverCalendarDaysAndMatchReports() throws {
        var zone = calendar
        zone.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let now = try XCTUnwrap(zone.date(from: .init(year: 2026, month: 3, day: 10, hour: 14)))
        for (range, days) in [(PlayHistoryStore.Range.last7Days, 7), (.last30Days, 30), (.last90Days, 90)] {
            let interval = range.statisticsInterval(now: now, calendar: zone)
            XCTAssertEqual(zone.component(.hour, from: interval.start), 0)
            XCTAssertEqual(zone.dateComponents([.day], from: interval.start, to: zone.startOfDay(for: now)).day, days - 1)
            var scope = ListeningReportScope(range: .year, selectedYear: 2025)
            scope.chartRange = range
            XCTAssertEqual(scope, ListeningReportScope(range: range))
            XCTAssertEqual(scope.interval(now: now, calendar: zone), interval)
            let previous = try XCTUnwrap(ListeningStatsChartsView.statsPreviousRangeInterval(
                range: range, now: now, currentStart: interval.start, calendar: zone))
            XCTAssertEqual(zone.date(byAdding: .day, value: days, to: previous.start), interval.start)
            XCTAssertEqual(zone.date(byAdding: .day, value: days, to: previous.end), interval.end)
        }
    }

    func testLedgerFeedsBreakdownAndComparisonIntoChartSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        // 「清空听歌记录」的时刻存在偏好里,早于它的记录不入账:用自己的一份,不看机器上留着的。
        let suite = "MergedListeningStats-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PlayHistoryStore(storeURL: directory.appendingPathComponent("history.json"), temporaryLedger: true,
                                     defaults: defaults)
        let ledger = try await store.historyDatabase()
        let today = calendar.startOfDay(for: base)
        let entries = [0, 1, 6, 7].map { offset in
            ListeningLedger.Play(
                songID: "track\(offset)", title: "Title \(offset)", artist: "Artist \(offset)", album: "Album",
                playedAt: today.addingTimeInterval(Double(-offset * 86_400)), listenedSec: 120, sourceID: "nas",
                genre: offset == 6 ? "Pop" : "Folk; Indie")
        }
        try ledger.insert(entries, calendar: calendar)
        let input = try await store.statisticsInput(
            range: .last7Days, calendar: calendar, now: base, displayYear: nil, library: nil,
            gathered: .init(), configuration: .defaultValue, limit: 1
        )
        let charts = input.snapshot
        XCTAssertEqual(charts.summary.totalPlays, 3)
        XCTAssertEqual(charts.previousPlayCount, 1)
        XCTAssertEqual(charts.breakdown.uniqueArtists, 3)
        XCTAssertEqual(charts.breakdown.genres.map(\.name), ["Folk", "Pop"])
        XCTAssertEqual(charts.breakdown.genres.map(\.plays), [2, 1])
        XCTAssertEqual(charts.breakdown.streak, .init(current: 2, longest: 2))
    }

    func testAPlayOnBothSidesCountsOnceAndAnotherClientsPlayIsKept() throws {
        let server = try input(events: [
            event("e1", track: "t1", songID: "song-1", at: 100),
            event("e2", track: "t1", songID: "song-1", at: 90_000),
        ])
        let assembly = try MergedListeningAssembler.assemble(
            localMusic: [local("song-1", at: 0)], servers: [server], windowStart: nil, unknownDurationFrom: nil
        )
        XCTAssertEqual(assembly.serverEntries.count, 1)
        XCTAssertEqual(assembly.serverEntries.first?.playedAt, base.addingTimeInterval(90_000))
        XCTAssertEqual(assembly.serverEntries.first?.songID, "song-1")
        XCTAssertEqual(assembly.serverEntries.first?.listenedSec, 0, "No duration is invented for a server play")
        XCTAssertEqual(assembly.serverEntries.first?.content?.kind, .music)
        XCTAssertEqual(assembly.unknownDurationPlays, 1)
        XCTAssertFalse(assembly.includesCountOnlyServer)
    }

    func testExactRepeatOnTheServerIsDroppedAndTheMatchedPlayNotCountedTwice() throws {
        let server = try input(events: [
            event("e1", track: "t1", songID: "song-1", at: 100),
            event("e2", track: "t1", songID: "song-1", at: 100),
        ])
        let assembly = try MergedListeningAssembler.assemble(
            localMusic: [local("song-1", at: 0)], servers: [server], windowStart: nil, unknownDurationFrom: nil
        )
        XCTAssertTrue(assembly.serverEntries.isEmpty)
    }

    func testDurationReportedByTheServerIsKeptAndNotCountedAsUnknown() throws {
        let server = try input(
            events: [event("e1", track: "t1", songID: "song-1", at: 90_000, listened: 180)], duration: .actual
        )
        let assembly = try MergedListeningAssembler.assemble(
            localMusic: [], servers: [server], windowStart: nil, unknownDurationFrom: nil
        )
        XCTAssertEqual(assembly.serverEntries.first?.listenedSec, 180)
        XCTAssertEqual(assembly.unknownDurationPlays, 0)
    }

    func testCountOnlyServerGivesTheLargerOfTheTwoNeverTheSum() throws {
        let aggregate = ServerListeningTrackAggregate(
            remoteTrackID: "t1", title: "T-t1", artist: "A", album: "B", playCount: 5,
            lastPlayedAt: base.addingTimeInterval(500),
            content: ServerListeningContent(songID: "song-1", filePath: "/t1.flac")
        )
        let server = try input(tracks: [aggregate], detail: .aggregate)

        let fewerLocal = try MergedListeningAssembler.assemble(
            localMusic: [local("song-1", at: 0), local("song-1", at: 1000), local("song-1", at: 2000)],
            servers: [server], windowStart: nil, unknownDurationFrom: nil
        )
        XCTAssertEqual(fewerLocal.undated.map(\.count), [2], "max(3 local, 5 server) = 5, so only 2 are added")
        XCTAssertTrue(fewerLocal.includesCountOnlyServer)

        let moreLocal = try MergedListeningAssembler.assemble(
            localMusic: (0..<6).map { local("song-1", at: Double($0) * 1000) },
            servers: [server], windowStart: nil, unknownDurationFrom: nil
        )
        XCTAssertTrue(moreLocal.undated.isEmpty, "max(6 local, 5 server) = 6: the server adds nothing")

        let ranged = try MergedListeningAssembler.assemble(
            localMusic: [local("song-1", at: 0)], servers: [server],
            windowStart: base.addingTimeInterval(-86_400), unknownDurationFrom: nil
        )
        XCTAssertTrue(ranged.undated.isEmpty, "Time ranges show only what has timestamps")
        XCTAssertTrue(ranged.includesCountOnlyServer, "but the page says that a count-only server is not in them")
    }

    func testEventServerWithOlderCumulativeCountsAddsOnlyTheMissingPlays() throws {
        let cumulative = ServerListeningTrackAggregate(
            remoteTrackID: "t1", title: "T-t1", artist: "A", album: "B", playCount: 10,
            lastPlayedAt: base.addingTimeInterval(90_000),
            content: ServerListeningContent(songID: "song-1", filePath: "/t1.flac")
        )
        let server = try input(
            events: [event("e1", track: "t1", songID: "song-1", at: 90_000), event("e2", track: "t1", songID: "song-1", at: 95_000)],
            cumulative: [cumulative]
        )
        let assembly = try MergedListeningAssembler.assemble(
            localMusic: [local("song-1", at: 0), local("song-1", at: 5000), local("song-1", at: 6000)],
            servers: [server], windowStart: nil, unknownDurationFrom: nil
        )
        XCTAssertEqual(assembly.serverEntries.count, 2)
        XCTAssertEqual(assembly.undated.map(\.count), [5], "10 on the server vs 3 local + 2 other plays")
    }

    func testOnlyServerPlaysInsideTheWindowAreConverted() throws {
        let server = try input(events: [
            event("old", track: "t1", songID: "song-1", at: -1_000_000),
            event("new", track: "t1", songID: "song-1", at: 90_000),
        ])
        let assembly = try MergedListeningAssembler.assemble(
            localMusic: [], servers: [server], windowStart: base.addingTimeInterval(-86_400), unknownDurationFrom: nil
        )
        XCTAssertEqual(assembly.serverEntries.map(\.playedAt), [base.addingTimeInterval(90_000)])
    }

    func testAnUnreachableServerLeavesTheLocalNumbersAndIsMarked() throws {
        let localEntries = [local("song-1", at: 0), local("song-2", at: 5000)]
        let assembly = try MergedListeningAssembler.assemble(
            localMusic: localEntries, servers: [], windowStart: nil, unknownDurationFrom: nil
        )
        XCTAssertFalse(assembly.hasPlays)
        let withServers = ListeningStatsChartsView.makeStatsSnapshot(
            entries: localEntries, range: .all, displayYear: nil, now: base.addingTimeInterval(100_000),
            calendar: calendar, mergedPlays: assembly
        )
        let localOnly = ListeningStatsChartsView.makeStatsSnapshot(
            entries: localEntries, range: .all, displayYear: nil, now: base.addingTimeInterval(100_000), calendar: calendar
        )
        XCTAssertEqual(withServers.summary.totalPlays, 2)
        XCTAssertEqual(withServers.summary.totalPlays, localOnly.summary.totalPlays)
        XCTAssertEqual(withServers.summary.totalSec, localOnly.summary.totalSec)
        XCTAssertEqual(withServers.topSongs.map(\.title), localOnly.topSongs.map(\.title))

        XCTAssertEqual(
            MergedListeningSourceStatus.classify(hasSnapshot: false, isRefreshing: false, hasError: true, staleReasons: []),
            .unavailable
        )
        XCTAssertEqual(
            MergedListeningSourceStatus.classify(hasSnapshot: false, isRefreshing: true, hasError: false, staleReasons: []),
            .loading
        )
        XCTAssertEqual(
            MergedListeningSourceStatus.classify(hasSnapshot: true, isRefreshing: false, hasError: true, staleReasons: [.refreshFailed]),
            .stale([.refreshFailed])
        )
        XCTAssertEqual(
            MergedListeningSourceStatus.classify(hasSnapshot: true, isRefreshing: false, hasError: false, staleReasons: []),
            .ready
        )
        var notes = MergedListeningNotes()
        XCTAssertTrue(notes.isEmpty)
        notes.statuses = [MergedListeningSourceStatus(id: "s", name: "Server", kind: .unavailable)]
        XCTAssertFalse(notes.isEmpty, "A server that did not answer is shown as such, not as zero plays")
        XCTAssertTrue(notes.scopeSuffix().hasPrefix("Server: "))
    }

    func testMergedSnapshotCountsPlaysOnceAndKeepsUndatedCountsOutOfTheTimeline() throws {
        let now = base.addingTimeInterval(200_000)
        let assembly = MergedListeningAssembly(
            serverEntries: [local("song-1", at: 90_000, listened: 0)],
            undated: [MergedListeningCountedEntry(entry: local("song-2", at: 100, listened: 0), count: 2)]
        )
        let entries = [local("song-1", at: 0, listened: 200)]
        let all = ListeningStatsChartsView.makeStatsSnapshot(
            entries: entries, range: .all, displayYear: nil, now: now, calendar: calendar, mergedPlays: assembly
        )
        XCTAssertEqual(all.summary.totalPlays, 4)
        XCTAssertEqual(all.summary.totalSec, 200, "Plays without a duration add no time")
        XCTAssertEqual(all.timeline.dailyStats.reduce(0) { $0 + $1.count }, 2, "Only dated plays are in the charts by day")
        XCTAssertEqual(all.timeline.hourlyCounts.reduce(0, +), 2)
        XCTAssertEqual(all.topSongs.first?.playCount, 2)
        let month = ListeningStatsChartsView.makeStatsSnapshot(
            entries: entries, range: .month, displayYear: nil, now: now, calendar: calendar, mergedPlays: assembly
        )
        XCTAssertEqual(month.summary.totalPlays, 2, "Undated counts never leak into a time range")
    }

    func testMergedComputationLeavesTheHistoryStoreAndItsCloudPayloadUntouched() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("merged-stats-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PlayHistoryStore(
            storeURL: directory.appendingPathComponent("history.json"),
            temporaryLedger: true,
            defaults: try XCTUnwrap(UserDefaults(suiteName: "primuse.test.\(UUID().uuidString)")),
            localListenRule: { (ListenCountRule(percent: 50, countsAfterFourMinutes: false), false) }
        )
        let song = Song(id: "song-1", title: "T-song-1", duration: 200, fileFormat: .flac, filePath: "/t1.flac", sourceID: "local-source")
        store.record(song: song, startedAt: base, listenedSec: 200)
        store.flush()
        let storeFileBefore = try Data(contentsOf: directory.appendingPathComponent("history.json"))
        let entriesBefore = store.entries
        let syncBefore = store.entriesForSync
        let revisionBefore = store.revision
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let syncJSONBefore = try encoder.encode(syncBefore)

        let server = try input(events: [
            event("e1", track: "t1", songID: "song-1", at: 100),
            event("e2", track: "t1", songID: "song-1", at: 90_000),
            event("e3", track: "t9", songID: nil, at: 91_000),
        ])
        let key = MergedListeningStatsKey(
            range: .all, displayYear: nil, calendar: calendar, artistNameConfiguration: .defaultValue, rankLimit: 20
        )
        let result = try MergedListeningStatsModel.compute(
            entries: store.entries, classification: store.classification, servers: [server],
            key: key, calendar: calendar, now: base.addingTimeInterval(200_000)
        )
        XCTAssertEqual(result.0.summary.totalPlays, 3, "One local play plus two server plays from elsewhere")
        XCTAssertEqual(result.1.serverEntries.count, 2)

        store.flush()
        XCTAssertEqual(store.entries, entriesBefore)
        XCTAssertEqual(store.entriesForSync, syncBefore)
        XCTAssertEqual(try encoder.encode(store.entriesForSync), syncJSONBefore)
        XCTAssertEqual(store.revision, revisionBefore)
        // 文件里的键顺序每次编码都可能不同，比解出来的内容。
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        XCTAssertEqual(
            try decoder.decode([PlayHistoryStore.Entry].self, from: Data(contentsOf: directory.appendingPathComponent("history.json"))),
            try decoder.decode([PlayHistoryStore.Entry].self, from: storeFileBefore)
        )
        XCTAssertFalse(store.entriesForSync.contains { $0.sourceID == "server" })
    }

    func testTwoHundredThousandServerPlaysAgainstFiveThousandLocalEntries() throws {
        var locals: [PlayHistoryStore.Entry] = []
        var events: [ServerListeningEvent] = []
        for index in 0..<5_000 {
            locals.append(local("song-\(index)", at: Double(index) * 1_000))
            events.append(event("m\(index)", track: "t\(index)", songID: "song-\(index)", at: Double(index) * 1_000 + 100))
        }
        for index in 0..<195_000 {
            let song = index % 5_000
            events.append(event("o\(index)", track: "t\(song)", songID: "song-\(song)", at: 10_000_000 + Double(index) * 7))
        }
        let server = try input(events: events)
        let assembly = try MergedListeningAssembler.assemble(
            localMusic: locals, servers: [server], windowStart: nil, unknownDurationFrom: nil
        )
        XCTAssertEqual(assembly.serverEntries.count, 195_000)
        let snapshot = ListeningStatsChartsView.makeStatsSnapshot(
            entries: locals, range: .all, displayYear: nil, now: base.addingTimeInterval(100_000_000),
            calendar: calendar, mergedPlays: assembly
        )
        XCTAssertEqual(snapshot.summary.totalPlays, 200_000)
    }

    func testFailedRefreshOfOneSourceNeverFilesAnotherSourcesSnapshotUnderIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("merged-states-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = MusicSource(id: "a", name: "A", type: .navidrome, host: "a.example.com", username: "u")
        let b = MusicSource(id: "b", name: "B", type: .navidrome, host: "b.example.com", username: "u")
        let payload = ServerListeningStatsPayload(
            accountFingerprint: "account", temporalDetail: .aggregate,
            tracks: [ServerListeningTrackAggregate(remoteTrackID: "t", title: "T", playCount: 3)]
        )
        let service = ServerListeningStatsService(
            snapshotStore: ServerListeningStatsSnapshotStore(directoryURL: directory),
            fetchPayload: { source in
                if source.id == "a" { return payload }
                throw ServerListeningStatsServiceError.invalidPayload
            }
        )
        await service.activate(source: a)
        XCTAssertEqual(service.state(for: a).snapshot?.sourceID, "a")
        await service.activate(source: b)
        XCTAssertNil(service.state(for: b).snapshot, "B failed: A's snapshot must not appear under B")
        XCTAssertNotNil(service.state(for: b).errorMessage)
        let failedPayload = await service.musicPayload(for: b)
        XCTAssertNil(failedPayload)
        XCTAssertEqual(service.state(for: a).snapshot?.sourceID, "a")
        await service.refreshSourceSnapshot(b)
        XCTAssertNil(service.state(for: b).snapshot)
    }

    // MARK: - 目录和缓存

    private final class CountingResolver: ServerListeningRemoteIDResolving, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        let map: [String: String]
        init(map: [String: String] = [:]) { self.map = map }
        var calls: Int { lock.withLock { count } }
        func songIDs(forRemoteTrackIDs remoteIDs: Set<String>, sourceID: String) async -> [String: String]? {
            lock.withLock { count += 1 }
            return map.filter { remoteIDs.contains($0.key) }
        }
    }

    private func gathered(_ payload: ServerListeningStatsPayload, identity: String = "snapshot-1")
        -> [(source: MusicSource, payload: ServerListeningStatsPayload, identity: String)] {
        [(MusicSource(id: "server", name: "Server", type: .navidrome, host: "h.example.com", username: "u"), payload, identity)]
    }

    func testPlaysThatCarrySongIDsNeverTouchTheCatalogAndTheCacheIsReusedAfterAnotherLocalPlay() async throws {
        let payload = ServerListeningStatsPayload(
            accountFingerprint: "a", temporalDetail: .events,
            events: [event("e1", track: "t1", songID: "song-1", at: 100), event("e2", track: "t1", songID: "song-1", at: 90_000)]
        )
        let resolver = CountingResolver()
        let cache = MergedListeningPreparedCache()
        let firstInputs = await MergedListeningServers.inputs(
            for: gathered(payload), resolver: resolver, membership: 1, cache: cache)
        let first = try XCTUnwrap(firstInputs)
        let before = try MergedListeningAssembler.assemble(
            localMusic: [local("song-1", at: 0)], servers: first, windowStart: nil, unknownDurationFrom: nil)
        XCTAssertEqual(before.serverEntries.count, 1)
        // 又听了一首：快照没变、目录没变，重算只取缓存。
        let secondInputs = await MergedListeningServers.inputs(
            for: gathered(payload), resolver: resolver, membership: 1, cache: cache)
        let second = try XCTUnwrap(secondInputs)
        let after = try MergedListeningAssembler.assemble(
            localMusic: [local("song-1", at: 0), local("song-1", at: 90_000)], servers: second, windowStart: nil, unknownDurationFrom: nil)
        XCTAssertTrue(after.serverEntries.isEmpty)
        XCTAssertEqual(resolver.calls, 0, "No catalog iteration when every play has a song id")
        let builds = await cache.buildCount
        XCTAssertEqual(builds, 1)
    }

    func testFallbackMappingIsBuiltOncePerSnapshotAndCatalogMembership() async throws {
        let payload = ServerListeningStatsPayload(
            accountFingerprint: "a", temporalDetail: .events,
            events: [event("e1", track: "t1", songID: nil, at: 100)]
        )
        let resolver = CountingResolver(map: ["t1": "song-1"])
        let cache = MergedListeningPreparedCache()
        for _ in 0..<3 {
            let inputsInputs = await MergedListeningServers.inputs(
                for: gathered(payload), resolver: resolver, membership: 7, cache: cache)
            let inputs = try XCTUnwrap(inputsInputs)
            XCTAssertEqual(inputs.first?.prepared.plays.songKey(at: 0), "song-1")
        }
        XCTAssertEqual(resolver.calls, 1)
        _ = await MergedListeningServers.inputs(for: gathered(payload), resolver: resolver, membership: 8, cache: cache)
        XCTAssertEqual(resolver.calls, 2, "A changed library rebuilds the mapping")
        _ = await MergedListeningServers.inputs(for: gathered(payload, identity: "snapshot-2"), resolver: resolver, membership: 8, cache: cache)
        XCTAssertEqual(resolver.calls, 3, "A new snapshot replaces the old generation")
        let builds = await cache.buildCount
        XCTAssertEqual(builds, 3)
        let unreadable = await MergedListeningServers.inputs(
            for: gathered(payload, identity: "snapshot-3"), resolver: nil, membership: 8, cache: cache)
        XCTAssertNil(unreadable, "Without a readable catalog the plays cannot be identified, so nothing is merged")
    }

    func testMissingCatalogKeepsLocalPlaysAndServersWithIdentifiedSongs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PlayHistoryStore(
            storeURL: directory.appendingPathComponent("history.json"),
            temporaryLedger: true,
            defaults: try XCTUnwrap(UserDefaults(suiteName: "primuse.test.\(UUID().uuidString)"))
        )
        store.mergeRemoteEntries([local("song-1", at: 0)])
        let missing = try input(events: [event("e1", track: "t1", songID: nil, at: 1)])
        let ready = try input(events: [event("e2", track: "t2", songID: "song-2", at: 200)])
        var sources = MergedListeningServers.Gathered()
        sources.servers = gathered(missing.payload, identity: UUID().uuidString)
        let other = MusicSource(id: "other", name: "Other", type: .navidrome, host: "n.example.com", username: "u")
        sources.servers.append((other, ready.payload, UUID().uuidString))
        sources.statuses = sources.servers.map { .init(id: $0.source.id, name: $0.source.name, kind: .ready) }
        let projection = try await store.statistics(gathered: sources, reader: nil, membership: 0, calendar: calendar)
        XCTAssertEqual(projection.statuses.map(\.kind), [.unavailable, .ready])
        XCTAssertEqual(try projection.ledger.summary(period: .all).plays, 2)
        let local = try await store.historyDatabase()
        XCTAssertEqual(try local.summary(period: .all).plays, 1)
    }

    func testAHugeCountOnlyCounterIsOneEntryWithACountNotOneEntryPerPlay() throws {
        let aggregate = ServerListeningTrackAggregate(
            remoteTrackID: "t1", title: "T-t1", artist: "A", album: "B", playCount: 500_000,
            lastPlayedAt: base.addingTimeInterval(500), content: ServerListeningContent(songID: "song-1", filePath: "/t1.flac"))
        let server = try input(tracks: [aggregate], detail: .aggregate)
        let assembly = try MergedListeningAssembler.assemble(
            localMusic: [local("song-1", at: 0)], servers: [server], windowStart: nil, unknownDurationFrom: nil)
        XCTAssertEqual(assembly.undated.count, 1)
        XCTAssertEqual(assembly.undated.first?.count, 499_999)
        let snapshot = ListeningStatsChartsView.makeStatsSnapshot(
            entries: [local("song-1", at: 0)], range: .all, displayYear: nil, now: base.addingTimeInterval(100_000),
            calendar: calendar, mergedPlays: assembly)
        XCTAssertEqual(snapshot.summary.totalPlays, 500_000)
        XCTAssertEqual(snapshot.summary.uniqueSongs, 1)
        XCTAssertEqual(snapshot.heavyRotationCount, 1)
        XCTAssertEqual(snapshot.topSongs.first?.playCount, 500_000)
        XCTAssertEqual(snapshot.topArtists.first?.playCount, 500_000)
        XCTAssertEqual(snapshot.topAlbums.first?.playCount, 500_000)
    }
}
