import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 扫描后的服务端评分采纳:整库那一遍在主线程外做,只把可能有动作的几首/几张交回主线程。
/// 这里证明两件事:筛选不改结果(与旧算法逐首全走一遍的结果比),以及大库时主线程不被占住。
@MainActor
final class ServerRatingImportOffMainTests: XCTestCase {
    private typealias Service = ServerRatingSyncService
    private typealias State = ServerRatingSyncService.RatingImportState

    // MARK: Randomized equality with the old algorithm

    private struct Outcome: Equatable {
        var entries: [ServerSongRatingTarget: State] = [:]
        var adopted: [String] = []
        var bound: [String] = []
    }

    private struct Random {
        var state: UInt64
        mutating func next(_ upper: Int) -> Int {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Int((z ^ (z >> 31)) % UInt64(upper))
        }
        mutating func chance(_ percent: Int) -> Bool { next(100) < percent }
    }

    private func review(
        _ subject: LibraryReviewSubject, rating: Int?, deleted: Bool, version: Double, target: ServerSongRatingTarget?
    ) -> LibraryReview {
        let date = Date(timeIntervalSince1970: version)
        var review = LibraryReview(
            subject: subject, rating: rating, comment: "", updatedAt: date, deletedAt: deleted ? date : nil
        )
        review.ratingModifiedAt = version
        review.serverRatingTarget = target
        return review
    }

    /// 旧算法:每一首、每一张都走一遍,表只在开头建一次(采纳后不更新),条目按当时的状态查。
    private func oldSongOutcome(
        found: [(songID: String, itemID: String, albumID: String?)], ratings: [String: Int],
        sourceID: String, fingerprint: String, reviews: [LibraryReview], states: [ServerSongRatingTarget: State]
    ) -> Outcome {
        var boundReviews: [ServerSongRatingTarget: LibraryReview] = [:]
        var unboundReviews: [String: LibraryReview] = [:]
        for review in reviews {
            if let target = review.serverRatingTarget {
                boundReviews[target] = boundReviews[target].map {
                    LibraryReviewReconciliationPolicy.winner(local: $0, remote: review)
                } ?? review
            } else {
                unboundReviews[review.subject.storageKey] = review
            }
        }
        var outcome = Outcome(entries: states)
        for song in found {
            guard let observed = ratings[song.itemID] else { continue }
            let target = ServerSongRatingTarget(sourceID: sourceID, itemID: song.itemID, accountFingerprint: fingerprint)
            let subject = LibraryReviewSubject.song(song.songID)
            var local = [boundReviews[target], unboundReviews[subject.storageKey]]
                .compactMap { $0 }
                .reduce(nil as LibraryReview?) { result, next in
                    result.map { LibraryReviewReconciliationPolicy.winner(local: $0, remote: next) } ?? next
                }
            let decision = ServerRatingImportPolicy.decision(
                observed: observed, baseline: outcome.entries[target]?.baseline,
                local: local?.isDeleted == false ? (local?.rating ?? 0) : 0,
                hasPendingLocalEdit: outcome.entries[target]?.pending == true
            )
            switch decision {
            case .keep: continue
            case .adopt:
                local = review(subject, rating: observed == 0 ? nil : observed, deleted: false, version: 1e9, target: target)
                outcome.adopted.append(song.songID)
            case .recordBaseline: break
            }
            if let entry = outcome.entries[target] {
                outcome.entries[target] = State(baseline: observed, pending: entry.pending)
            } else if local != nil {
                outcome.entries[target] = State(baseline: observed, pending: false)
            }
        }
        return outcome
    }

    /// 新算法:先筛,再把筛出来的几首按同一套规则(主线程上的那一段)走一遍。
    private func newSongOutcome(
        found: [(songID: String, itemID: String, albumID: String?)], ratings: [String: Int],
        sourceID: String, fingerprint: String, reviews: [LibraryReview], states: [ServerSongRatingTarget: State]
    ) -> (Outcome, Int) {
        // 目录那一遍里先按 `SongRatingWalkFilter` 丢掉用不上的行,再筛。
        let walkFilter = Service.SongRatingWalkFilter(ratings: ratings, reviews: reviews, states: states)
        let found = found.filter { walkFilter.keeps(songID: $0.songID, itemID: $0.itemID) }
        let rows = Service.songRatingRowsToApply(
            found: found, ratings: ratings, sourceID: sourceID, accountFingerprint: fingerprint,
            reviews: reviews, states: states
        )
        let kept = rows.map { (songID: $0.songID, itemID: $0.itemID, albumID: nil as String?) }
        return (oldSongOutcome(found: kept, ratings: ratings, sourceID: sourceID, fingerprint: fingerprint,
                               reviews: reviews, states: states), rows.count)
    }

    func testSongFilterGivesTheOldOutcomeOnRandomInputs() {
        var adoptedTotal = 0
        var baselineTotal = 0
        var droppedTotal = 0
        for seed in 1...60 {
            var random = Random(state: UInt64(seed) &* 7_919)
            let sourceID = "src", fingerprint = "fp"
            let count = 40 + random.next(200)
            var found: [(songID: String, itemID: String, albumID: String?)] = []
            var ratings: [String: Int] = [:]
            var reviews: [LibraryReview] = []
            var states: [ServerSongRatingTarget: State] = [:]
            for index in 0..<count {
                // 个别歌共用一个服务端条目(同一条目对到两首本机歌)。
                let itemID = random.chance(5) && index > 0 ? "item-\(index - 1)" : "item-\(index)"
                let songID = "song-\(index)"
                found.append((songID, itemID, nil))
                if random.chance(90) { ratings[itemID] = random.chance(70) ? 0 : 1 + random.next(5) }
                let target = ServerSongRatingTarget(sourceID: sourceID, itemID: itemID, accountFingerprint: fingerprint)
                if random.chance(35) {
                    let rating: Int? = random.chance(25) ? nil : 1 + random.next(5)
                    let bound = random.chance(40)
                    reviews.append(review(
                        .song(songID), rating: rating, deleted: random.chance(20), version: Double(100 + random.next(50)),
                        target: bound ? target : nil
                    ))
                }
                if random.chance(15) {
                    reviews.append(review(
                        .song("other-\(index)"), rating: 3, deleted: false, version: 120, target: target
                    ))
                }
                if random.chance(30) {
                    states[target] = State(baseline: random.chance(25) ? nil : random.next(6), pending: random.chance(25))
                }
            }
            let old = oldSongOutcome(found: found, ratings: ratings, sourceID: sourceID, fingerprint: fingerprint,
                                     reviews: reviews, states: states)
            let (new, kept) = newSongOutcome(found: found, ratings: ratings, sourceID: sourceID, fingerprint: fingerprint,
                                             reviews: reviews, states: states)
            XCTAssertEqual(new, old, "seed \(seed): same entries and adoptions")
            adoptedTotal += old.adopted.count
            baselineTotal += old.entries.count - states.count
            droppedTotal += ratings.count - kept
        }
        // 随机输入要真的碰到采纳、新建条目,也要真的筛掉大多数,这个比对才有意义。
        XCTAssertGreaterThan(adoptedTotal, 100)
        XCTAssertGreaterThan(baselineTotal, 5)
        XCTAssertGreaterThan(droppedTotal, 1_000)
    }

    private func oldAlbumOutcome(
        found: [(songID: String, itemID: String, albumID: String?)], songAlbumIDs: [String: String],
        ratedAlbums: [String: Int], sourceID: String, fingerprint: String,
        albumReviews: [String: LibraryReview], states: [ServerSongRatingTarget: State], resolving: Set<String>
    ) -> Outcome {
        var serverAlbumsByLocalAlbum: [String: Set<String>] = [:]
        for song in found {
            guard let localAlbumID = song.albumID, !localAlbumID.isEmpty,
                  let serverAlbumID = songAlbumIDs[song.itemID] else { continue }
            serverAlbumsByLocalAlbum[localAlbumID, default: []].insert(serverAlbumID)
        }
        var outcome = Outcome(entries: states)
        for (localAlbumID, serverAlbumIDs) in serverAlbumsByLocalAlbum.sorted(by: { $0.key < $1.key }) {
            guard serverAlbumIDs.count == 1, let serverAlbumID = serverAlbumIDs.first, !serverAlbumID.isEmpty else { continue }
            let target = ServerSongRatingTarget(
                sourceID: sourceID, itemID: serverAlbumID, accountFingerprint: fingerprint, itemKind: .album
            )
            let subject = LibraryReviewSubject.album(localAlbumID)
            var local = albumReviews[localAlbumID]
            if let bound = local?.serverRatingTarget, bound != target { continue }
            let observed = ratedAlbums[serverAlbumID] ?? 0
            let decision = ServerRatingImportPolicy.decision(
                observed: observed, baseline: outcome.entries[target]?.baseline,
                local: local?.isDeleted == false ? (local?.rating ?? 0) : 0,
                hasPendingLocalEdit: outcome.entries[target]?.pending == true || resolving.contains(subject.storageKey)
            )
            switch decision {
            case .keep: continue
            case .adopt:
                local = review(subject, rating: observed == 0 ? nil : observed, deleted: false, version: 1e9, target: target)
                outcome.adopted.append(localAlbumID)
            case .recordBaseline:
                if local?.serverRatingTarget == nil, let current = local, current.rating != nil, !current.isDeleted {
                    outcome.bound.append(localAlbumID)
                }
            }
            if let entry = outcome.entries[target] {
                outcome.entries[target] = State(baseline: observed, pending: entry.pending)
            } else if local != nil {
                outcome.entries[target] = State(baseline: observed, pending: false)
            }
        }
        return outcome
    }

    func testAlbumFilterGivesTheOldOutcomeOnRandomInputs() {
        var adoptedTotal = 0
        var boundTotal = 0
        var ambiguousTotal = 0
        for seed in 1...60 {
            var random = Random(state: UInt64(seed) &* 104_729)
            let sourceID = "src", fingerprint = "fp"
            let albumCount = 10 + random.next(60)
            let serverCount = 8 + random.next(50)
            var found: [(songID: String, itemID: String, albumID: String?)] = []
            var songAlbumIDs: [String: String] = [:]
            for index in 0..<(albumCount * 4) {
                let local = random.chance(5) ? "" : "album-\(random.next(albumCount))"
                let itemID = "item-\(index)"
                found.append(("song-\(index)", itemID, random.chance(5) ? nil : local))
                // 个别本机专辑会落在好几张服务端专辑里:服务端专辑按本机专辑算,偶尔错开一个。
                let base = local.isEmpty ? 0 : (Int(local.dropFirst(6)) ?? 0) % serverCount
                if random.chance(92) { songAlbumIDs[itemID] = "srv-\(random.chance(8) ? (base + 1) % serverCount : base)" }
            }
            var ratedAlbums: [String: Int] = [:]
            for index in 0..<serverCount where random.chance(30) { ratedAlbums["srv-\(index)"] = 1 + random.next(5) }
            var albumReviews: [String: LibraryReview] = [:]
            var states: [ServerSongRatingTarget: State] = [:]
            var resolving = Set<String>()
            for index in 0..<albumCount {
                let id = "album-\(index)"
                let serverID = "srv-\(index % serverCount)"
                let target = ServerSongRatingTarget(
                    sourceID: sourceID, itemID: serverID, accountFingerprint: fingerprint, itemKind: .album
                )
                if random.chance(40) {
                    let kind = random.next(10)
                    let bound: ServerSongRatingTarget? = kind < 4 ? target
                        : kind < 5 ? ServerSongRatingTarget(sourceID: sourceID, itemID: "elsewhere", accountFingerprint: fingerprint, itemKind: .album)
                        : nil
                    albumReviews[id] = review(
                        .album(id), rating: random.chance(20) ? nil : 1 + random.next(5), deleted: random.chance(15),
                        version: Double(100 + random.next(50)), target: bound
                    )
                }
                if random.chance(25) {
                    states[target] = State(baseline: random.chance(25) ? nil : random.next(6), pending: random.chance(20))
                }
                if random.chance(8) { resolving.insert(LibraryReviewSubject.album(id).storageKey) }
            }
            let old = oldAlbumOutcome(
                found: found, songAlbumIDs: songAlbumIDs, ratedAlbums: ratedAlbums, sourceID: sourceID, fingerprint: fingerprint,
                albumReviews: albumReviews, states: states, resolving: resolving
            )
            let pairs = Service.albumRatingPairsToApply(
                found: found, songAlbumIDs: songAlbumIDs, ratedAlbums: ratedAlbums, sourceID: sourceID,
                accountFingerprint: fingerprint, albumReviews: albumReviews, states: states, resolving: resolving
            )
            // 筛出来的一张张再走一遍旧规则(只喂这几张的歌),结果必须一样。
            let keptLocal = Set(pairs.map(\.localAlbumID))
            let new = oldAlbumOutcome(
                found: found.filter { $0.albumID.map(keptLocal.contains) ?? false }, songAlbumIDs: songAlbumIDs,
                ratedAlbums: ratedAlbums, sourceID: sourceID, fingerprint: fingerprint,
                albumReviews: albumReviews, states: states, resolving: resolving
            )
            XCTAssertEqual(new, old, "seed \(seed): same entries, adoptions and bindings")
            XCTAssertEqual(pairs.map(\.localAlbumID), pairs.map(\.localAlbumID).sorted(), "pairs come back in a stable order")
            adoptedTotal += old.adopted.count
            boundTotal += old.bound.count
            ambiguousTotal += Set(found.compactMap { $0.albumID }).count - pairs.count
        }
        XCTAssertGreaterThan(adoptedTotal, 10)
        XCTAssertGreaterThan(boundTotal, 0)
        XCTAssertGreaterThan(ambiguousTotal, 100)
    }

    func testAlbumSplitAcrossServerAlbumsIsDroppedInTheFilter() {
        let found: [(songID: String, itemID: String, albumID: String?)] = [("s1", "i1", "a"), ("s2", "i2", "a"), ("s3", "i3", "b")]
        let pairs = Service.albumRatingPairsToApply(
            found: found, songAlbumIDs: ["i1": "x", "i2": "y", "i3": "z"], ratedAlbums: ["x": 4, "y": 4, "z": 5],
            sourceID: "src", accountFingerprint: "fp", albumReviews: [:], states: [:], resolving: []
        )
        XCTAssertEqual(pairs, [Service.AlbumRatingPair(localAlbumID: "b", serverAlbumID: "z")])
    }

    // MARK: Main actor stays free on a large walk

    func testLargeWalkKeepsTheMainActorFree() async throws {
        let count = 30_000
        let suite = "ServerRatingOffMain.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = MusicSource(id: UUID().uuidString, name: "Navidrome", type: .navidrome,
                                 host: "ratings.invalid", username: "user")
        let library = MusicLibrary(storageDirectory: directory, searchIndexDefaults: defaults,
                                   lyricsSearchIndexRefresh: { _, _, _ in })
        let sources = OffMainSourcesFake()
        sources.items[source.id] = source
        let manager = OffMainManagerFake()
        let service = ServerRatingSyncService(
            sourceManager: manager, sourcesStore: sources, library: library, defaults: defaults
        )
        library.serverRatingTargetProvider = { [weak service] in service?.target(for: $0) }
        library.ratingStateMutationHandler = { [weak service] in service?.localRatingDidChange($0) }
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        await library.whenReady()
        let sourceID = source.id
        let songs = (0..<count).map { index in
            Song(
                id: "big-\(index)", title: "Track \(index)", albumTitle: "Album \(index / 3)",
                artistName: "Artist", albumArtistName: "Artist", trackNumber: index % 3 + 1, fileFormat: .mp3,
                filePath: "/songs/big-\(index).mp3", sourceID: sourceID
            )
        }
        library.addSongs(songs, affectedSourceIDs: [sourceID])
        var answered = false
        for _ in 0..<1_500 {
            if let rows = await library.serverRatedSongsOutsideTheModel(
                sourceID: sourceID, sourceType: source.type, matching: { _ in true }, withAlbumIDs: false
            ), rows.count == count {
                answered = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(answered, "the catalog answers for the whole fixture")

        // 走查读到的每一首都在,没打分的是 0;只有二十首打过分。服务端专辑三首一张。
        var ratings: [String: Int] = [:]
        var songAlbumIDs: [String: String] = [:]
        for index in 0..<count {
            ratings["big-\(index)"] = index % 1_500 == 0 ? index % 5 + 1 : 0
            songAlbumIDs["big-\(index)"] = "srv-\(index / 3)"
        }
        // 目录那一遍只交出可能有动作的行:二十首打过分的,加上有评分、有条目的那几首,不是整个源的三万首。
        let ratedOnly = Service.SongRatingWalkFilter(ratings: ratings, reviews: [], states: [:])
        let ratedRows = await library.serverRatedSongsOutsideTheModel(
            sourceID: sourceID, sourceType: source.type, matchingRow: { ratedOnly.keeps(songID: $0, itemID: $1) },
            withAlbumIDs: false
        )
        XCTAssertEqual(ratedRows?.count, 20, "only the rated songs leave the walk")
        let reviewedAlso = Service.SongRatingWalkFilter(
            ratings: ratings,
            reviews: [review(.song("big-7"), rating: 3, deleted: false, version: 100, target: nil)],
            states: [ServerSongRatingTarget(sourceID: sourceID, itemID: "big-9", accountFingerprint: "fp"): State(baseline: 2, pending: false)]
        )
        let widerRows = await library.serverRatedSongsOutsideTheModel(
            sourceID: sourceID, sourceType: source.type, matchingRow: { reviewedAlso.keeps(songID: $0, itemID: $1) },
            withAlbumIDs: false
        )
        XCTAssertEqual(widerRows?.count, 22, "rated + reviewed + with an entry")
        let groups = await library.serverAlbumGroupsOutsideTheModel(
            sourceID: sourceID, sourceType: source.type, songAlbumIDs: songAlbumIDs
        )
        XCTAssertEqual(groups?.firstServerAlbum.count, 10_000, "one group per album, not per song")
        XCTAssertEqual(groups?.ambiguous.isEmpty, true)

        let monitor = MainActorGapMonitor()
        monitor.start()
        await service.serverRatingsObserved(source: source, ratings: ratings)
        let songGap = monitor.stop()
        XCTAssertEqual(library.libraryReview(for: .song("big-0"))?.rating, 1, "a rated song is adopted")
        XCTAssertEqual(library.libraryReview(for: .song("big-1500"))?.rating, 1)
        XCTAssertNil(library.libraryReview(for: .song("big-1")), "an unrated song gets no review")

        let albumID = try XCTUnwrap(library.songForSynchronization(id: "big-3")?.albumID)
        monitor.start()
        await service.serverAlbumRatingsObserved(source: source, ratedAlbums: ["srv-1": 4], songAlbumIDs: songAlbumIDs)
        let albumGap = monitor.stop()
        XCTAssertEqual(library.libraryReview(for: .album(albumID))?.rating, 4, "a rated album is adopted")

        // 旧写法在主线程上给全部三万首建键、逐首查表,Debug 下每一步都是几百毫秒;现在主线程只处理那二十首/一张。
        XCTAssertLessThan(songGap, .milliseconds(200), "song ratings: longest main-actor stall")
        XCTAssertLessThan(albumGap, .milliseconds(200), "album ratings: longest main-actor stall")

        // 改最后一首，避免只验证目录开头。第一笔写回期间连续改星，含清空和重新评分。
        let last = LibraryReviewSubject.song("big-\(count - 1)")
        let base = try XCTUnwrap(defaults.data(forKey: library.serverRatingStorageKey))
        #if DEBUG
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)
        let previousTrace = LibraryCatalog.mainThreadPooledStatementsForTesting
        defer { LibraryCatalog.mainThreadPooledStatementsForTesting = previousTrace }
        LibraryCatalog.mainThreadPooledStatementsForTesting = []
        _ = try catalog.songCount(.everything)
        XCTAssertFalse((LibraryCatalog.mainThreadPooledStatementsForTesting ?? []).isEmpty)
        #endif
        manager.duringFirstWrite = {
            #if DEBUG
            LibraryCatalog.mainThreadPooledStatementsForTesting = []
            #endif
            for rating: Int? in [1, 2, 3, 4, 5, nil, 2] {
                library.updateLibraryReview(for: last, rating: rating, comment: "keep")
                XCTAssertEqual(library.libraryReview(for: last)?.rating, rating)
            }
            #if DEBUG
            XCTAssertEqual(LibraryCatalog.mainThreadPooledStatementsForTesting, [])
            #endif
        }
        library.updateLibraryReview(for: last, rating: 5, comment: "keep")
        await service.waitForPendingMutations(sourceID: sourceID)
        XCTAssertEqual(manager.writes, [5, 2])
        XCTAssertEqual(library.libraryReview(for: last)?.rating, 2)
        XCTAssertEqual(library.libraryReview(for: last)?.comment, "keep")
        XCTAssertEqual(library.libraryReview(for: .song("big-0"))?.rating, 1)
        XCTAssertEqual(defaults.data(forKey: library.serverRatingStorageKey), base, "no full outbox rewrite")
        _ = await library.persistNowAndWait()
    }
}

/// 每隔一毫秒回到主线程一次,记下两次之间最长的间隔:主线程被占住多久,间隔就拉长多久。
@MainActor
private final class MainActorGapMonitor {
    private var task: Task<Void, Never>?
    private var longest: Duration = .zero

    func start() {
        longest = .zero
        task = Task { @MainActor [weak self] in
            var last = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1))
                let now = ContinuousClock.now
                if let self, now - last > self.longest { self.longest = now - last }
                last = now
            }
        }
    }

    func stop() -> Duration {
        task?.cancel()
        task = nil
        return longest
    }
}

@MainActor
private final class OffMainSourcesFake: ServerFavoriteSourcesProviding {
    var items: [String: MusicSource] = [:]
    func source(id: String) -> MusicSource? { items[id] }
}

@MainActor
private final class OffMainManagerFake: ServerRatingManaging {
    var duringFirstWrite: (() -> Void)?
    var writes: [Int] = []
    func fetchServerRating(target: ServerSongRatingTarget, source: MusicSource) async throws -> Int? { nil }
    func setServerRating(target: ServerSongRatingTarget, source: MusicSource, rating: Int?) async throws -> Int? {
        writes.append(rating ?? 0)
        let action = duringFirstWrite
        duringFirstWrite = nil
        action?()
        return rating
    }
}
