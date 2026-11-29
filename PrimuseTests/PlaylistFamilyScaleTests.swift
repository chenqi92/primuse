import Darwin
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// S7c 在规模夹具上(10 万 / 50 万首,带目录的那一份的拷贝),装着模型与真放掉之后各量一遍:
/// - iCloud 冲突时合并一张 2,000 个成员身份的歌单(1,000 首按 id、500 首按标题与时长、500 首本机没有),放掉时先在主线程外
///   从目录读候选(CK-b + S7e 的读法记号),主线程上落地;装着时整库一遍在主线程上建身份索引;
/// - 一次导入 200 份歌单、共 50,000 个成员(新建 180 份,合并进已有的 20 份);
/// - 500 个占位的自动匹配(一半按歌名、艺人、时长对得上),放掉时从目录一个版本里读候选。
/// 每一项:主线程上的时间、主线程外的时间、phys_footprint(之前 → 峰值 → 之后,主线程外每 5 ms 量一次)。没有夹具时跳过。
final class PlaylistFamilyScaleTests: XCTestCase {
    private static func report(_ line: String) {
        plog(line)
        print(line)
    }

    private final class PeakSampler: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64
        init(_ value: UInt64) { self.value = value }
        func note(_ bytes: UInt64) { lock.withLock { value = max(value, bytes) } }
        var peak: UInt64 { lock.withLock { value } }
    }

    private static func megabytes(_ bytes: UInt64) -> String { String(format: "%.1f", Double(bytes) / 1_048_576) }

    private static func footprint() -> UInt64 { MusicLibrary.residencyFootprintBytes() ?? 0 }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        Int((ContinuousClock.now - start) / .milliseconds(1))
    }

    private static func catalogFixture() throws -> URL {
        guard let scale = ProcessInfo.processInfo.environment["PRIMUSE_SCALE_DIR"] else {
            throw XCTSkip("Set PRIMUSE_SCALE_DIR to the scale fixture (its -catalog sibling holds the catalog)")
        }
        let fixture = URL(fileURLWithPath: scale, isDirectory: true)
        let catalogFixture = fixture.deletingLastPathComponent()
            .appendingPathComponent(fixture.lastPathComponent + "-catalog", isDirectory: true)
        guard FileManager.default.fileExists(atPath: catalogFixture.appendingPathComponent("library-catalog.sqlite").path) else {
            throw XCTSkip("Build the scale catalog fixture first (testBuildScaleCatalogFixture)")
        }
        return catalogFixture
    }

    /// 两条腿各是一个测试方法,脚本各起一次进程跑,前一条腿留下的内存不算进后一条。
    @MainActor
    func testPlaylistFamilyOnTheScaleFixtureWithTheModelLoaded() async throws {
        try await measure(try Self.catalogFixture(), released: false)
    }

    @MainActor
    func testPlaylistFamilyOnTheScaleFixtureWithoutTheModel() async throws {
        try await measure(try Self.catalogFixture(), released: true)
    }

    /// 量一段:之前、峰值、之后的 footprint。
    @MainActor
    private func sampled<T>(_ body: () async throws -> T) async rethrows -> (value: T, footprint: String) {
        let before = Self.footprint()
        let sampler = PeakSampler(before)
        let sampling = Task.detached(priority: .high) {
            while !Task.isCancelled {
                sampler.note(MusicLibrary.residencyFootprintBytes() ?? 0)
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        let value = try await body()
        sampling.cancel()
        sampler.note(Self.footprint())
        await MusicLibrary.returnFreedMemoryToSystem()
        try? await Task.sleep(for: .milliseconds(500))
        return (value, "\(Self.megabytes(before))→\(Self.megabytes(sampler.peak))→\(Self.megabytes(Self.footprint()))MB")
    }

    @MainActor
    private func measure(_ fixture: URL, released: Bool) async throws {
        // 拷贝放在夹具旁边(构建机的外置盘),不放进模拟器的临时目录;失败也删掉。
        let directory = fixture.deletingLastPathComponent().appendingPathComponent("s7c-scale-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.copyItem(at: fixture, to: directory)
        let leg = released ? "released" : "loaded"
        let library = MusicLibrary.makePreparing(storageDirectory: directory, catalogMirroring: .enabled(startDelay: .zero))
        do {
            let prepared = await MusicLibrary.prepareStartup(storageDirectory: directory)
            library.publish(prepared)
        }
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        let host = try XCTUnwrap(library.catalogHost)
        for _ in 0..<3_000 where !host.mirror.releaseCategoriesComplete { try await Task.sleep(for: .milliseconds(20)) }

        // 要用的歌在装着的时候挑好(两条腿相同):隔一段取一首。整份数组与挑出的歌只在这一段里活着,放掉之后量到的不算它们。
        let librarySize: Int
        let memberIDs: [String]
        let mergeBase: [String]
        var identities: [SongIdentity] = []
        let pendingMatched: [PlaylistPendingEntry]
        do {
            let all = library.songs
            librarySize = all.count
            let step = max(1, librarySize / 52_000)
            let picked = stride(from: 0, to: librarySize, by: step).prefix(52_000).map { all[$0] }
            XCTAssertGreaterThanOrEqual(picked.count, 52_000, "enough songs in the fixture")
            memberIDs = picked.prefix(50_000).map(\.id)
            mergeBase = Array(picked.prefix(1_500).map(\.id))
            identities = picked[50_000..<51_000].map {
                SongIdentity(songID: $0.id, title: $0.title, artistName: $0.artistName, duration: $0.duration, cloudAccountID: nil, filePath: $0.filePath)
            }
            identities += picked[51_000..<51_500].enumerated().map { index, song in
                SongIdentity(songID: "s7c-remote-\(index)", title: song.title, artistName: song.artistName,
                             duration: song.duration + 0.3, cloudAccountID: nil, filePath: "/Elsewhere/\(index).flac")
            }
            pendingMatched = picked[51_500..<51_750].map {
                PlaylistPendingEntry(title: $0.title, artists: $0.artistName.map { [$0] } ?? [], album: $0.albumTitle, duration: $0.duration, origin: "import")
            }
        }
        identities += (0..<500).map {
            SongIdentity(songID: "s7c-none-\($0)", title: "S7c Nowhere \($0)", artistName: nil, duration: 1, cloudAccountID: nil, filePath: "/x/\($0).flac")
        }
        let pendingUnmatched = (0..<250).map { PlaylistPendingEntry(title: "S7c Unheard \($0)", artists: ["Nobody"], duration: 99, origin: "import") }
        let shared = library.createPlaylist(name: "S7c shared", songIDs: mergeBase)
        library.markPlaylistSynced(id: shared.id, songIDs: mergeBase)
        let mergeTargets = (0..<20).map { library.createPlaylist(name: "S7c target \($0)", songIDs: Array(memberIDs[($0 * 50)..<($0 * 50 + 50)])).id }
        await library.waitForPendingIndex()

        if released {
            library.applySongModelResidencySettings(.init(isEnabled: true, foregroundHold: false, playbackBlocksRelease: true))
            var outcome = await library.releaseSongModelIfIdle(trigger: "s7c scale")
            for _ in 0..<120 where outcome == .skipped("catalog shadow verification in flight") {
                try await Task.sleep(for: .seconds(1))
                outcome = await library.releaseSongModelIfIdle(trigger: "s7c scale")
            }
            guard case .released = outcome else { return XCTFail("not released: \(outcome)") }
            await library.songModelReleaseDidReclaimMemory()
            await MusicLibrary.drainDisplacedArraysForMeasurement()
            for _ in 0..<250 where !library.appliesSmallStateWithoutTheModel { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(library.appliesSmallStateWithoutTheModel)
        }
        await MusicLibrary.returnFreedMemoryToSystem()
        try await Task.sleep(for: .seconds(1))
        let statisticsBefore = library.songModelResidencyStatistics

        // 1. iCloud 冲突时的合并。
        var remote = try XCTUnwrap(library.allPlaylists.first { $0.id == shared.id })
        remote.syncRevision += 5
        remote.syncWriterID = "s7c-other"
        var offMainMs = 0
        var mainMs = 0
        let merge = try await sampled { () -> Int in
            if released {
                let started = ContinuousClock.now
                let resolution = await library.prepareCatalogIdentityResolution(for: identities)
                offMainMs = Self.milliseconds(since: started)
                let resolved = try XCTUnwrap(resolution, "the candidates were read from the catalog")
                let apply = ContinuousClock.now
                XCTAssertTrue(library.readyToResolveRemoteIdentities(resolved))
                library.resolvingRemoteIdentities(resolved) {
                    _ = library.mergeRemotePlaylist(remote, baseSongIDs: mergeBase, additionalIdentities: identities)
                }
                mainMs = Self.milliseconds(since: apply)
                return resolved.candidateCount
            }
            let apply = ContinuousClock.now
            _ = library.mergeRemotePlaylist(remote, baseSongIDs: mergeBase, additionalIdentities: identities)
            mainMs = Self.milliseconds(since: apply)
            return 0
        }
        let mergedCount = library.rawSongIDs(forPlaylist: shared.id).count
        Self.report("📏 S7c scale merge leg=\(leg) library=\(librarySize) identities=\(identities.count) candidates=\(merge.value) "
                    + "offMain=\(offMainMs)ms mainActor=\(mainMs)ms members=\(mergedCount) "
                    + "waiting=\(library.pendingSongIdentities(forPlaylist: shared.id).count) footprint=\(merge.footprint)")

        // 2. 一次导入 200 份歌单、共 50,000 个成员。
        var writes: [MusicLibrary.PlaylistImportWrite] = (0..<180).map { index in
            .newPlaylist(name: "S7c import \(index)", members: memberIDs[(index * 250 + 5_000)..<(index * 250 + 5_250)].map { .song($0) })
        }
        for (index, target) in mergeTargets.enumerated() {
            writes.append(.merge(members: memberIDs[(index * 250)..<(index * 250 + 250)].map { .song($0) }, playlistID: target))
        }
        let total = writes.reduce(0) { count, write in
            switch write {
            case .newPlaylist(_, let members), .merge(let members, _): return count + members.count
            case .likedSongs(let ids): return count + ids.count
            }
        }
        let importRun = await sampled { () -> Int in
            let started = ContinuousClock.now
            library.importPlaylists(writes)
            return Self.milliseconds(since: started)
        }
        let importedMembers = library.allPlaylists.filter { $0.name.hasPrefix("S7c import") }
            .reduce(0) { $0 + library.rawSongIDs(forPlaylist: $1.id).count }
        Self.report("📏 S7c scale import leg=\(leg) library=\(librarySize) playlists=\(writes.count) members=\(total) "
                    + "mainActor=\(importRun.value)ms imported=\(importedMembers) footprint=\(importRun.footprint)")

        // 3. 500 个占位的自动匹配。
        _ = library.createPlaylist(name: "S7c pending", members: (pendingMatched + pendingUnmatched).map { .pending($0) })
        MusicLibrary.placeholderCandidateReadsForTesting = []
        defer { MusicLibrary.placeholderCandidateReadsForTesting = nil }
        let matchRun = await sampled { () -> Int in
            let started = ContinuousClock.now
            library.schedulePlaylistPendingResolution(after: .milliseconds(1))
            await library.waitForPendingPlaylistResolution()
            return Self.milliseconds(since: started)
        }
        let stillPending = library.pendingEntryCount(forPlaylist: library.allPlaylists.first { $0.name == "S7c pending" }?.id ?? "")
        Self.report("📏 S7c scale placeholders leg=\(leg) library=\(librarySize) entries=\(pendingMatched.count + pendingUnmatched.count) "
                    + "wall=\(matchRun.value)ms candidates=\(MusicLibrary.placeholderCandidateReadsForTesting ?? []) "
                    + "stillPending=\(stillPending) footprint=\(matchRun.footprint)")

        if released {
            XCTAssertFalse(library.isReady, "released: still out")
            XCTAssertEqual(library.deferredMutationCountForTesting, 0, "released: nothing queued")
            XCTAssertEqual(library.songModelResidencyStatistics.loads, statisticsBefore.loads, "released: no load")
            XCTAssertEqual(library.songModelResidencyStatistics.arrayReadsWhileUnloaded, statisticsBefore.arrayReadsWhileUnloaded,
                           "released: no array read")
        }
        await library.stopCatalogMirror()
    }
}
