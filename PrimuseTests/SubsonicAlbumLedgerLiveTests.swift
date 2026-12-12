import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 对着一台真的 Subsonic 系服务器(只读)核对按专辑增量:设了
/// `PRIMUSE_LIVE_SUBSONIC_URL`、`PRIMUSE_LIVE_SUBSONIC_USER`、`PRIMUSE_LIVE_SUBSONIC_PASSWORD` 才跑
/// (`xcodebuild test` 时写成 `TEST_RUNNER_` 前缀),否则跳过。不改服务器上的任何东西。
@MainActor
final class SubsonicAlbumLedgerLiveTests: XCTestCase {
    func testLiveServerIncrementalPassesMatchTheCompleteWalk() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let raw = environment["PRIMUSE_LIVE_SUBSONIC_URL"], let url = URL(string: raw), let host = url.host,
              let user = environment["PRIMUSE_LIVE_SUBSONIC_USER"],
              let password = environment["PRIMUSE_LIVE_SUBSONIC_PASSWORD"] else {
            throw XCTSkip("set PRIMUSE_LIVE_SUBSONIC_URL / _USER / _PASSWORD to run against a real server")
        }
        let ledger = try SubsonicAlbumLedgerStore(path: ":memory:")
        let sourceID = "live-\(UUID().uuidString.prefix(6))"
        let source = SubsonicSource(
            sourceID: sourceID, sourceType: .navidrome, host: host, port: url.port,
            useSsl: url.scheme == "https", basePath: url.path.isEmpty ? nil : url.path, username: user,
            password: password, albumCatalogStore: nil, albumLedgerStore: ledger
        )

        // 完整走查:开始前读专辑指纹,逐页读歌、套专辑补全,记进账本。
        var clock = ContinuousClock.now
        let listedSignatures = try await source.albumLedgerSignatures()
        let signatures = try XCTUnwrap(listedSignatures)
        let currentRevision = try await source.stableSongCatalogRevision()
        let revision = try XCTUnwrap(currentRevision)
        try ledger.beginWalk(
            sourceID: sourceID, generation: "live-walk", committedGeneration: nil,
            serverItemCount: SubsonicAlbumLedgerPlanner.itemCount(fromRevision: revision), signatures: signatures
        )
        let scanID = UUID()
        try await source.beginCatalogEnrichment(scanID: scanID, revision: revision)
        var scanned: [ConnectorScannedSong] = []
        var offset: Int? = 0
        while let current = offset {
            let page = try await source.songCatalogPage(from: "/", offset: current)
            scanned += page.songs
            offset = page.nextOffset
        }
        let enrichment = try await source.finishCatalogEnrichment(scanID: scanID, progress: nil)
        await source.endCatalogEnrichment(scanID: scanID)
        let rows = scanned.map { enrichment?.applying(to: $0.song) ?? $0.song }
        try ledger.recordWalk(sourceID: sourceID, generation: "live-walk", members: scanned.map {
            (songID: SubsonicSongIdentityCarryPolicy.serverSongID(fromPath: $0.song.filePath) ?? "",
             albumID: $0.song.serverCatalogAlbum?.id)
        })
        let walkTime = ContinuousClock.now - clock
        let committed = try XCTUnwrap(try ledger.committed(sourceID: sourceID, generation: "live-walk"))
        XCTAssertEqual(committed.songCount, rows.count)
        XCTAssertTrue(committed.countComparable, "ledger \(committed.songCount) songs, server revision \(revision)")

        // 服务端没扫过:不列专辑、不读变化源。
        let marker = ServerCatalogSyncMarker(
            catalogRevision: revision, modifiedSince: Date().addingTimeInterval(-30 * 24 * 60 * 60),
            itemCount: rows.count, albumLedgerGeneration: "live-walk"
        )
        let known = rows.map { (id: $0.id, filePath: $0.filePath) }
        clock = ContinuousClock.now
        let quiet = try await source.songCatalogChanges(since: marker, knownEntries: known, progress: nil)
        let quietTime = ContinuousClock.now - clock
        XCTAssertTrue(quiet.upserts.isEmpty)
        XCTAssertEqual(quiet.verifiedDeletedSongIDs, [])

        // 当作服务端扫过,并把 25 张专辑的指纹改掉逼它重拉:曲库没动,所以重拉的行要和完整走查的一模一样,
        // 不能删任何歌,账本的歌数仍等于服务端报的歌数。
        let tampered = Dictionary(uniqueKeysWithValues: signatures.keys.sorted().prefix(25).map { ($0, Optional("tampered")) })
        try ledger.stageDelta(sourceID: sourceID, baseGeneration: "live-walk", generation: "live-tampered",
                              albumUpdates: tampered, memberUpdates: [:], songCount: committed.songCount)
        var stale = marker
        stale.catalogRevision = "stale|\(rows.count)"
        stale.albumLedgerGeneration = "live-tampered"
        clock = ContinuousClock.now
        let checked = try await source.songCatalogChanges(since: stale, knownEntries: known, progress: nil)
        let checkedTime = ContinuousClock.now - clock
        let walked = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        XCTAssertGreaterThanOrEqual(checked.upserts.count, tampered.count, "every tampered album was refetched")
        for scannedSong in checked.upserts {
            XCTAssertEqual(scannedSong.song, walked[scannedSong.song.id], "row differs: \(scannedSong.song.title)")
        }
        XCTAssertEqual(checked.verifiedDeletedSongIDs, [], "nothing was deleted on the server")
        XCTAssertEqual(checked.marker.itemCount, rows.count)

        // 服务端标成丢失的一首歌(Navidrome 才有):假装本机和账本里还有它,水位放在标记之前,变化源要认出它没了。
        var deletionCheck = "no missing file on this server"
        if let missing = try await newestMissingSong(url: url, user: user, password: password) {
            let (missingID, markedAt) = missing
            try ledger.stageDelta(sourceID: sourceID, baseGeneration: "live-tampered", generation: "live-injected",
                                  albumUpdates: [:], memberUpdates: [missingID: "injected-album"],
                                  songCount: committed.songCount + 1)
            var injected = stale
            injected.albumLedgerGeneration = "live-injected"
            injected.modifiedSince = markedAt.addingTimeInterval(-1)
            let withMissing = known + [(id: "injected-library-row", filePath: "/songs/\(missingID).mp3")]
            let found = try await source.songCatalogChanges(since: injected, knownEntries: withMissing, progress: nil)
            XCTAssertEqual(found.verifiedDeletedSongIDs, ["injected-library-row"])
            XCTAssertEqual(found.marker.itemCount, rows.count)
            deletionCheck = "missing \(missingID.prefix(6)) removed"
        }
        print("🧪 live Subsonic ledger: \(signatures.count) albums, walk \(rows.count) songs in \(walkTime); "
              + "quiet pass \(quietTime); checked pass refetched \(checked.upserts.count) songs in \(checkedTime); "
              + deletionCheck)
    }

    /// Navidrome 网页端接口里最近标成丢失的一首歌与标记的时间;不是 Navidrome 或没有丢失的文件时为 nil。
    private func newestMissingSong(url: URL, user: String, password: String) async throws -> (String, Date)? {
        let load: NavidromeAdmin.RequestDataLoader = { request in try await URLSession.shared.data(for: request) }
        guard let session = try? await NavidromeAdmin.login(baseURL: url, username: user, password: password, load: load),
              var components = URLComponents(url: url.appendingPathComponent("api/song"), resolvingAgainstBaseURL: false)
        else { return nil }
        components.queryItems = ["missing": "true", "_sort": "updated_at", "_order": "DESC", "_start": "0", "_end": "1"]
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let endpoint = components.url else { return nil }
        var request = URLRequest(url: endpoint)
        request.setValue("Bearer \(session.token)", forHTTPHeaderField: "X-ND-Authorization")
        let (data, _) = try await URLSession.shared.data(for: request)
        guard let row = (try JSONSerialization.jsonObject(with: data) as? [[String: Any]])?.first,
              let id = row["id"] as? String, let stamp = row["updatedAt"] as? String,
              let markedAt = SubsonicCatalogDateParser.shared.date(from: stamp) else { return nil }
        return (id, markedAt)
    }
}
