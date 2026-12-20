import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// S7e:服务端镜像刷新那一轮的专辑 / 艺人收藏、按书收藏(Ting Reader)与评分同步在歌曲模型不在内存里时从小状态与曲库
/// 目录做,与模型一直在内存里的库做的逐项相同。方法同 S7a:三个库从同一份落了盘的目录启动(装着的、装好后真放掉的、
/// 从没装过的),各配一个一样的假服务端;同样的几轮交给三个库,每一轮之后比小状态(喜欢的账本、收藏、评价与它们绑的
/// 服务端条目、基线)和发给服务端的请求(哪一种、对着哪一条、先后);没装模型的两个不排队、不占用、不装、不读整库数组。
/// 目录答不了的那一轮:不占用以外的路都不走,什么都不删、不取消,欠着的下一轮照样做。
@MainActor
final class ServerRefreshersWithoutTheModelTests: IncomingRowsTwinTestCase {
    static let sourceC = "dual-write-c"
    static let sourceT = "dual-write-t"

    override func tearDown() async throws {
        MusicLibrary.serverSyncReadsCannotAnswerForTesting = false
        try await super.tearDown()
    }

    private static func serverSong(
        _ id: String, album: String, artist: String, track: Int, source: String = sourceA, genre: String = "Rock"
    ) -> Song {
        var song = Song(
            id: id, title: "\(album) \(track)", albumTitle: album, artistName: artist, albumArtistName: artist,
            trackNumber: track, discNumber: 1, duration: 200, fileFormat: .mp3, filePath: "/songs/\(id).mp3",
            sourceID: source, genre: genre, year: 2012
        )
        song.dateAdded = Date(timeIntervalSince1970: 1_700_600_000 + Double(track))
        return song
    }

    /// 镜像刷新那一轮在启动 6 秒之后才开始:等启动窗口里的收尾做完、小状态落得了盘(同 DL3 的评分测试)。
    private func waitUntilSmallStateIsWritable(_ trio: Trio) async throws {
        for library in trio.outside {
            for _ in 0..<250 where !library.appliesSmallStateWithoutTheModel { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(library.appliesSmallStateWithoutTheModel, "small state is writable without the model")
        }
    }

    private func suite(_ name: String) throws -> (defaults: UserDefaults, name: String) {
        let name = "s7e-\(name)-\(UUID().uuidString)"
        return (try XCTUnwrap(UserDefaults(suiteName: name)), name)
    }

    // MARK: - Album and artist favourites

    /// 专辑 / 艺人收藏的几轮:第一轮把服务端的收藏记进本机;没变的一轮什么都不发;服务端多了一张、少了一位;本机多喜欢了
    /// 两张专辑(一张对上曲库里两张同名的专辑 —— 第一张在这个源上没有歌,第二张有;一张在两个源上都有歌)、一位艺人、一张
    /// 曲库里没有的专辑,取消了一张;推完之后没变的一轮;目录答不了的那一轮(要推的不推、不当成「这个源上没有」,下一轮推)。
    func testCollectionFavoritesRoundsWithoutTheModelLikeTheLoadedLibrary() async throws {
        let extra = [
            Self.serverSong("twin-c-1", album: "Twin", artist: "Zoe", track: 1, source: Self.sourceC),
            Self.serverSong("twin-a-1", album: "Twin", artist: "Zoë", track: 1),
            Self.serverSong("twin-a-2", album: "Twin", artist: "Zoë", track: 2),
            Self.serverSong("both-c-1", album: "Both", artist: "Ben", track: 1, source: Self.sourceC),
            Self.serverSong("both-a-2", album: "Both", artist: "Ben", track: 2),
            Self.serverSong("lanterns-1", album: "Lanterns", artist: "Kieran", track: 1),
            Self.serverSong("lanterns-2", album: "Lanterns", artist: "Kieran", track: 2),
            Self.serverSong("gone-1", album: "Gone", artist: "Ghost", track: 1),
        ]
        let storage = try await fixtureDirectory("clf", songs: Self.fixture(prefix: "clf") + extra)
        let trio = try await launchTrio(storage, "clf")
        XCTAssertEqual(trio.loaded.visibleAlbums.filter { $0.title == "Twin" }.count, 2,
                       "two library albums share one favourite key (the key folds diacritics, the album identity does not)")
        let source = MusicSource(id: Self.sourceA, name: "Navidrome", type: .navidrome)
        let names = Dictionary(uniqueKeysWithValues: extra.map { ($0.id, ($0.albumTitle ?? "", $0.artistName ?? "")) })
        var rigs: [CollectionRig] = []
        for (index, library) in trio.all.enumerated() {
            rigs.append(try CollectionRig(library: library, source: source, names: names, directory: directory, index: index))
        }
        defer { rigs.forEach { $0.defaults.removePersistentDomain(forName: $0.suite) } }

        func round(_ step: String, outsideTheModel: Bool = true, _ prepare: (CollectionRig) async -> Void = { _ in }) async -> [[String]] {
            var requests: [[String]] = []
            for rig in rigs {
                await prepare(rig)
                let before = await rig.connector.requests.count
                await rig.service.refresh(source: source, applyFence: { true }) { rig.acquired.append($0) }
                requests.append(Array(await rig.connector.requests.dropFirst(before)))
            }
            if outsideTheModel { assertOutsideTheModel(trio, step) }
            return requests
        }
        func assertSame(_ requests: [[String]], _ step: String, file: StaticString = #filePath, line: UInt = #line) {
            for (index, rig) in rigs.enumerated().dropFirst() {
                XCTAssertEqual(requests[index], requests[0], "\(step) [\(index)]: the same requests in the same order", file: file, line: line)
                XCTAssertEqual(rig.ledger, rigs[0].ledger, "\(step) [\(index)]: the same likes", file: file, line: line)
                XCTAssertEqual(rig.baseline, rigs[0].baseline, "\(step) [\(index)]: the same baseline", file: file, line: line)
                XCTAssertEqual(rig.acquired, [], "\(step) [\(index)]: no hold", file: file, line: line)
            }
        }

        // 1. 第一轮:服务端收藏着「Gone」与艺人 Kieran —— 记进本机,不发写请求。
        for rig in rigs {
            await rig.connector.seed([
                ServerCollectionFavorite(kind: .album, itemID: "server-album-of-gone-1", albumTitle: "Gone", artistName: "Ghost"),
                ServerCollectionFavorite(kind: .artist, itemID: "server-artist-kieran", albumTitle: "", artistName: "Kieran"),
            ])
        }
        var requests = await round("first round")
        assertSame(requests, "first round")
        XCTAssertEqual(requests[0], ["fetch"])
        XCTAssertEqual(rigs[0].ledger.filter { $0.hasSuffix(" liked") }.count, 2, "both server favourites are liked locally")

        // 2. 没变:只取一次。
        requests = await round("unchanged")
        assertSame(requests, "unchanged")
        XCTAssertEqual(requests[0], ["fetch"])

        // 3. 服务端多收藏了「Lanterns」,取消了 Kieran。
        for rig in rigs {
            await rig.connector.seed([
                ServerCollectionFavorite(kind: .album, itemID: "server-album-of-gone-1", albumTitle: "Gone", artistName: "Ghost"),
                ServerCollectionFavorite(kind: .album, itemID: "server-album-of-lanterns-1", albumTitle: "Lanterns", artistName: "Kieran"),
            ])
        }
        requests = await round("server added and removed")
        assertSame(requests, "server added and removed")
        XCTAssertEqual(requests[0], ["fetch"])

        // 4. 本机:喜欢「Twin」(两张同名专辑)、「Both」(两个源上都有歌)、艺人 Ghost、曲库里没有的一张,取消「Gone」。
        requests = await round("local likes and an unlike") { rig in
            try? await Task.sleep(for: .milliseconds(5))
            rig.favorites.setLiked(true, album: Album(id: "x-twin", title: "Twin", artistName: "Zoe"))
            rig.favorites.setLiked(true, album: Album(id: "x-both", title: "Both", artistName: "Ben"))
            rig.favorites.setLiked(true, album: Album(id: "x-none", title: "Not Here", artistName: "Nobody"))
            rig.favorites.setLiked(true, artistNamed: "Ghost")
            rig.favorites.setLiked(false, album: Album(id: "x-gone", title: "Gone", artistName: "Ghost"))
        }
        assertSame(requests, "local likes and an unlike")
        XCTAssert(requests[0].contains("set album server-album-of-gone-1 false"), "the unlike is sent: \(requests[0])")
        XCTAssert(requests[0].contains("set album server-album-of-twin-a-1 true"),
                  "the second same-named album has the song on this source: \(requests[0])")
        XCTAssert(requests[0].contains("set album server-album-of-both-a-2 true"),
                  "the album's song on this source, not the first track on the other source: \(requests[0])")
        XCTAssert(requests[0].contains("set artist server-artist-ghost true"), "\(requests[0])")

        // 5. 推完之后没变:只取一次(曲库里没有的那张记成 notOnSource,不再每一轮都查)。
        requests = await round("unchanged after the push")
        assertSame(requests, "unchanged after the push")
        XCTAssertEqual(requests[0], ["fetch"])

        // 6. 目录答不了:本机又喜欢「Gone」—— 三个库都走目录,不推、不当成「这个源上没有」,只要占用;下一轮推上去。
        let baselineBeforeUnanswerable = rigs.map(\.baseline)
        MusicLibrary.serverSyncReadsCannotAnswerForTesting = true
        requests = await round("the catalog cannot answer", outsideTheModel: false) { rig in
            try? await Task.sleep(for: .milliseconds(5))
            rig.favorites.setLiked(true, album: Album(id: "x-gone", title: "Gone", artistName: "Ghost"))
        }
        MusicLibrary.serverSyncReadsCannotAnswerForTesting = false
        for index in 0...2 {
            XCTAssertEqual(requests[index], ["fetch"], "[\(index)]: nothing sent while the catalog cannot answer")
            XCTAssertEqual(rigs[index].acquired, ["local likes to push and the catalog cannot answer n=1"], "[\(index)]")
            XCTAssertEqual(rigs[index].baseline, baselineBeforeUnanswerable[index], "[\(index)]: the like is still owed")
            rigs[index].acquired = []
        }
        requests = await round("the next round pushes what was owed")
        for index in 0...2 {
            XCTAssertEqual(requests[index], ["fetch", "membership gone-1", "set album server-album-of-gone-1 true"], "[\(index)]")
        }
        assertSame(requests, "after the owed push")
        let serverState = await rigs[0].connector.favoriteIDs
        for rig in rigs.dropFirst() {
            let state = await rig.connector.favoriteIDs
            XCTAssertEqual(state, serverState, "the same server state")
        }
    }

    // MARK: - Ting Reader book favourites

    /// 按书收藏的几轮:第一轮把服务端的书收进本机(排到收藏最前要读收藏的专辑、艺人 —— 模型不在时从目录对全再排,
    /// 不占用);没变;服务端多了一本、取消了一本;本机收藏一本、取消一本(推上去);目录答不了的那一轮什么都不动。
    func testBookFavoritesRoundsWithoutTheModelLikeTheLoadedLibrary() async throws {
        var extra: [Song] = []
        for (book, chapters) in [("tr-101", 3), ("tr-202", 2), ("tr-303", 2)] {
            for chapter in 1...chapters {
                var song = Song(
                    id: "bks-\(book)-\(chapter)", title: "\(book) chapter \(chapter)", albumTitle: "Book \(book)",
                    artistName: "Reader", trackNumber: chapter, duration: 600, fileFormat: .mp3,
                    filePath: TingReaderAPIProtocol.trackPath(bookID: book, chapterID: "\(book)-c\(chapter)", fileExtension: "mp3"),
                    sourceID: Self.sourceT, genre: "Audiobook"
                )
                song.dateAdded = Date(timeIntervalSince1970: 1_700_700_000 + Double(extra.count))
                extra.append(song)
            }
        }
        let storage = try await fixtureDirectory("bks", songs: Self.fixture(prefix: "bks") + extra)
        let trio = try await launchTrio(storage, "bks")
        let source = MusicSource(id: Self.sourceT, name: "Ting", type: .tingReader)
        var rigs: [BookRig] = []
        for (index, library) in trio.all.enumerated() {
            rigs.append(try BookRig(library: library, source: source, directory: directory, index: index))
        }
        defer { rigs.forEach { $0.defaults.removePersistentDomain(forName: $0.suite) } }
        let loadedBooks = try XCTUnwrap(ServerBookFavoriteSyncService.localBooks(sourceID: Self.sourceT, library: trio.loaded))
        XCTAssertEqual(Set(loadedBooks.keys), ["tr-101", "tr-202", "tr-303"])
        for rig in rigs {
            // 收藏里还有喜欢的专辑与艺人:收进来的书排在它们前面,排的时候要读它们(模型不在时从目录对)。
            rig.favorites.setLiked(true, album: Album(id: "x-blue", title: "Blue Room", artistName: "Ada"))
            rig.favorites.setLiked(true, artistNamed: "Ada")
        }

        func round(_ step: String, outsideTheModel: Bool = true, _ prepare: (BookRig) async -> Void = { _ in }) async -> [[String]] {
            var requests: [[String]] = []
            for rig in rigs {
                await prepare(rig)
                let before = await rig.connector.requests.count
                await rig.service.refresh(source: source, applyFence: { true }) { rig.acquired.append($0) }
                requests.append(Array(await rig.connector.requests.dropFirst(before)))
            }
            if outsideTheModel { assertOutsideTheModel(trio, step) }
            return requests
        }
        func assertSame(_ requests: [[String]], _ step: String, file: StaticString = #filePath, line: UInt = #line) async {
            let expected = await rigs[0].picture()
            for (index, rig) in rigs.enumerated().dropFirst() {
                XCTAssertEqual(requests[index], requests[0], "\(step) [\(index)]: the same requests", file: file, line: line)
                let picture = await rig.picture()
                XCTAssertEqual(picture, expected, "\(step) [\(index)]: the same collection and order", file: file, line: line)
                XCTAssertEqual(rig.acquired, [], "\(step) [\(index)]: no hold", file: file, line: line)
            }
        }

        for rig in rigs { await rig.connector.setFavorites(["tr-101"]) }
        var requests = await round("first round")
        await assertSame(requests, "first round")
        XCTAssertEqual(rigs[0].collection.collectedBookIDs, [try XCTUnwrap(loadedBooks["tr-101"])], "collected")

        requests = await round("unchanged")
        await assertSame(requests, "unchanged")
        XCTAssertEqual(requests[0], ["fetch"])

        for rig in rigs { await rig.connector.setFavorites(["tr-202"]) }
        requests = await round("server added and removed")
        await assertSame(requests, "server added and removed")
        XCTAssertEqual(rigs[0].collection.collectedBookIDs, [try XCTUnwrap(loadedBooks["tr-202"])])

        requests = await round("local collect and uncollect") { rig in
            rig.collection.setCollected(true, QuickAccessPinReference(kind: .book, itemID: loadedBooks["tr-303"] ?? ""), library: rig.library)
            rig.collection.setCollected(false, QuickAccessPinReference(kind: .book, itemID: loadedBooks["tr-202"] ?? ""), library: rig.library)
        }
        await assertSame(requests, "local collect and uncollect")
        XCTAssertEqual(requests[0], ["fetch", "set tr-202 false", "set tr-303 true"])

        requests = await round("unchanged after the push")
        await assertSame(requests, "unchanged after the push")
        XCTAssertEqual(requests[0], ["fetch"])

        // 目录答不了:书架列不出来就占用(假的占用不装模型):这一轮什么都不动、不发,基线不变。
        MusicLibrary.serverSyncReadsCannotAnswerForTesting = true
        let baselineBefore = rigs.map { $0.defaults.data(forKey: ServerBookFavoriteSyncService.baselinesDefaultsKey) }
        for rig in rigs { await rig.connector.setFavorites([]) }
        requests = await round("the catalog cannot answer", outsideTheModel: false)
        MusicLibrary.serverSyncReadsCannotAnswerForTesting = false
        for index in 0...2 {
            XCTAssertEqual(requests[index], [], "[\(index)]: nothing fetched or sent")
            XCTAssertEqual(rigs[index].acquired, ["the catalog cannot list the shelf"], "[\(index)]")
            XCTAssertEqual(rigs[index].defaults.data(forKey: ServerBookFavoriteSyncService.baselinesDefaultsKey), baselineBefore[index])
            XCTAssertEqual(rigs[index].collection.collectedBookIDs, [try XCTUnwrap(loadedBooks["tr-303"])], "[\(index)]: nothing uncollected")
        }
    }

    /// 书架收藏变了照样排一轮对账，但通知中心的观察者不替服务续命：服务放掉之后 deinit 摘掉观察者，再来的通知什么都不排。
    func testBookFavoriteSyncFollowsShelfChangesWithoutKeepingItselfAlive() async throws {
        let (defaults, name) = try suite("bks-lifetime")
        defer { defaults.removePersistentDomain(forName: name) }
        let collection = FavoriteCollectionStore(
            defaults: defaults,
            favorites: LibraryFavoritesStore(fileURL: directory.appendingPathComponent("bks-lifetime-favorites.json"))
        )
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("bks-lifetime"))
        let rounds = CloudTestCounter()
        var service: ServerBookFavoriteSyncService? = ServerBookFavoriteSyncService(
            sourcesProvider: { rounds.increment(); return [] }, connectorProvider: { _ in nil }, library: library,
            collection: collection, defaults: defaults, localChangeDelay: .milliseconds(10)
        )
        weak var released: ServerBookFavoriteSyncService? = service
        XCTAssertNotNil(released)

        NotificationCenter.default.post(name: FavoriteCollectionStore.collectedBooksDidChange, object: nil)
        for _ in 0..<300 where rounds.value == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThanOrEqual(rounds.value, 1, "a shelf change still schedules a round while the service is alive")

        service = nil
        for _ in 0..<100 where released != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(released, "the collection observer must not keep the service alive")
        let roundsAfterRelease = rounds.value
        NotificationCenter.default.post(name: FavoriteCollectionStore.collectedBooksDidChange, object: nil)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(rounds.value, roundsAfterRelease, "a released service schedules nothing")
    }

    // MARK: - Ratings

    /// 评分同步的几步:一次性的迁移(本机原有的正评分绑上服务端条目、上传);本机改了一首;本机给一张专辑打分(反查服务端专辑、
    /// 绑上、上传);上传失败之后别的客户端也改了(冲突:留着本机的,不覆盖);源停用时留着、重新启用后上传;一首本机移除了的
    /// 歌的评分不上传;没变的一轮什么都不发;目录答不了时不上传、不了结,答得了之后照常上传。每一步比评价(含绑的条目)与
    /// 每个条目收到的请求(先后);条目之间的先后跟着评分服务那张表的顺序走,三个库各自一张,不比。
    func testRatingSyncWithoutTheModelLikeTheLoadedLibrary() async throws {
        let rated = ["rt-1", "rt-2", "rt-3", "rt-gone"]
        let extra = rated.enumerated().map { index, id in
            Self.serverSong(id, album: "Ratings", artist: "Rater", track: index + 1)
        }
        let reviewDate = Date(timeIntervalSince1970: 1_710_000_000)
        let storage = try await fixtureDirectory("rts", songs: Self.fixture(prefix: "rts") + extra) { library in
            for (index, id) in rated.enumerated() {
                library.updateLibraryReview(for: .song(id), rating: index + 2, comment: "", updatedAt: reviewDate)
            }
            // 本机移除了的歌:评价还在、留着的那一份照样认得出条目,但曲库里已经没有它。
            try library.removeSongsFromThisDevice([try XCTUnwrap(library.storedSong(id: "rt-gone"))])
        }
        let trio = try await launchTrio(storage, "rts")
        try await waitUntilSmallStateIsWritable(trio)
        let source = MusicSource(id: Self.sourceA, name: "Navidrome", type: .navidrome, host: "ratings.invalid", username: "user")
        var rigs: [RatingTrioRig] = []
        for library in trio.all { rigs.append(try RatingTrioRig(library: library, source: source)) }
        defer { rigs.forEach { $0.defaults.removePersistentDomain(forName: $0.suite) } }
        let albumID = try XCTUnwrap(trio.loaded.visibleAlbums.first { $0.title == "Ratings" }?.id)
        for rig in rigs { rig.server.albumIDsBySongItemID = Dictionary(uniqueKeysWithValues: rated.map { ($0, "server-album-ratings") }) }

        func step(_ name: String, outsideTheModel: Bool = true, _ work: (RatingTrioRig) async -> Void) async {
            for rig in rigs {
                await work(rig)
                await rig.settle()
            }
            if outsideTheModel { assertOutsideTheModel(trio, name) }
        }
        func assertSame(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
            for (index, rig) in rigs.enumerated().dropFirst() {
                XCTAssertEqual(rig.library.allLibraryReviews, rigs[0].library.allLibraryReviews,
                               "\(name) [\(index)]: the same reviews and targets", file: file, line: line)
                XCTAssertEqual(rig.server.requestsByTarget, rigs[0].server.requestsByTarget,
                               "\(name) [\(index)]: the same requests per item", file: file, line: line)
                XCTAssertEqual(rig.server.requests.count, rigs[0].server.requests.count, "\(name) [\(index)]", file: file, line: line)
                XCTAssertEqual(rig.acquired, [], "\(name) [\(index)]: no hold", file: file, line: line)
                XCTAssertEqual(rig.service.hasWorkToResume(sourceID: Self.sourceA),
                               rigs[0].service.hasWorkToResume(sourceID: Self.sourceA), "\(name) [\(index)]", file: file, line: line)
            }
        }

        // 1. 迁移:三首在曲库里的正评分绑上、上传;本机移除了的那首也绑上(同步认得出它),但它的条目不上传、直接了结。
        await step("migration") { rig in
            await rig.service.resumeInMirrorRound(sourceID: Self.sourceA) { rig.acquired.append($0) }
        }
        assertSame("migration")
        XCTAssertEqual(Set(rigs[0].server.requests.filter { $0.hasPrefix("set") }),
                       ["set rt-1 2", "set rt-2 3", "set rt-3 4"], "the three songs still in the library are uploaded")
        XCTAssertNotNil(rigs[0].library.allLibraryReviews.first { $0.subject == .song("rt-gone") }?.serverRatingTarget,
                        "the removed song's rating is bound like the others")

        // 2. 本机改了一首。
        await step("a local edit") { rig in
            rig.library.updateLibraryReview(for: .song("rt-1"), rating: 5, comment: "", updatedAt: reviewDate.addingTimeInterval(10))
        }
        assertSame("a local edit")
        XCTAssertEqual(rigs[0].server.requestsByTarget["rt-1"]?.suffix(2), ["fetch rt-1", "set rt-1 5"])

        // 3. 本机给专辑打分:按这张专辑在这个源上的歌反查服务端专辑,绑上再上传。
        await step("an album rating") { rig in
            rig.library.updateLibraryReview(for: .album(albumID), rating: 4, comment: "", updatedAt: reviewDate.addingTimeInterval(20))
            await rig.service.waitForAlbumTargetResolutions()
        }
        assertSame("an album rating")
        XCTAssertEqual(rigs[0].server.requestsByTarget["album:server-album-ratings"], ["fetch album:server-album-ratings",
                                                                                         "set album:server-album-ratings 4"])

        // 4. 两边都改:本机改的那次上传失败(条目留着),之后别的客户端在服务端改了 —— 冲突,留着本机的,不覆盖。
        await step("a failed upload") { rig in
            rig.server.failsWrites = true
            rig.library.updateLibraryReview(for: .song("rt-2"), rating: 1, comment: "", updatedAt: reviewDate.addingTimeInterval(30))
        }
        await step("changed on the server too") { rig in
            rig.server.failsWrites = false
            rig.server.values[rig.target("rt-2")] = 5
            rig.service.resume(sourceID: Self.sourceA)
            await rig.service.waitForResumeWithoutTheSongModel()
        }
        assertSame("changed on both sides")
        XCTAssertEqual(rigs[0].server.requestsByTarget["rt-2"]?.suffix(3), ["fetch rt-2", "set rt-2 1", "fetch rt-2"],
                       "the retry reads the other client's value and does not overwrite it")
        XCTAssertTrue(rigs.allSatisfy { $0.library.serverRatingErrorMessage != nil }, "the conflict is shown")

        // 5. 源停用时本机改的评分留着,重新启用后上传。
        await step("a disabled source keeps the edit") { rig in
            rig.setEnabled(false)
            rig.library.updateLibraryReview(for: .song("rt-3"), rating: 1, comment: "", updatedAt: reviewDate.addingTimeInterval(40))
        }
        assertSame("a disabled source keeps the edit")
        XCTAssertEqual(rigs[0].server.requestsByTarget["rt-3"]?.last, "set rt-3 4", "nothing sent while disabled")
        await step("enabled again") { rig in
            rig.setEnabled(true)
            await rig.service.resumeInMirrorRound(sourceID: Self.sourceA) { rig.acquired.append($0) }
        }
        assertSame("enabled again")
        XCTAssertEqual(rigs[0].server.requestsByTarget["rt-3"]?.suffix(2), ["fetch rt-3", "set rt-3 1"])

        // 6. 没变的一轮:什么都不发。
        let quiet = rigs.map(\.server.requests.count)
        await step("unchanged") { rig in
            await rig.service.resumeInMirrorRound(sourceID: Self.sourceA) { rig.acquired.append($0) }
        }
        assertSame("unchanged")
        XCTAssertEqual(rigs.map(\.server.requests.count), quiet, "no request")

        // 7. 目录答不了:三个库都走目录,本机改的评分不上传、不了结;答得了之后照常上传。
        MusicLibrary.serverSyncReadsCannotAnswerForTesting = true
        await step("the catalog cannot answer", outsideTheModel: false) { rig in
            rig.library.updateLibraryReview(for: .song("rt-1"), rating: 3, comment: "", updatedAt: reviewDate.addingTimeInterval(50))
            await rig.service.resumeInMirrorRound(sourceID: Self.sourceA) { rig.acquired.append($0) }
        }
        for index in 0...2 {
            XCTAssertEqual(rigs[index].server.requestsByTarget["rt-1"]?.last, "set rt-1 5", "[\(index)]: not uploaded while unanswerable")
            XCTAssertTrue(rigs[index].service.hasWorkToResume(sourceID: Self.sourceA), "[\(index)]: still owed")
        }
        MusicLibrary.serverSyncReadsCannotAnswerForTesting = false
        for rig in rigs {
            rig.service.resume(sourceID: Self.sourceA)
            await rig.service.waitForResumeWithoutTheSongModel()
            await rig.settle()
        }
        XCTAssertEqual(rigs[0].server.requestsByTarget["rt-1"]?.last, "set rt-1 3", "uploaded once the catalog answers")
        assertOutsideTheModel(trio, "answered again")
        assertSame("answered again")
    }

    /// S7c:扫描末尾读回的服务端评分(歌曲与专辑)在歌曲模型不在内存里时从目录的一个完整、一致的版本里认「这个源上有哪几首」,
    /// 不再要扫描末尾的 `.scan` 占用:三个库采纳的、记下基线的、绑上的都相同(本机移除了的那首两边都不认);目录答不了时没装模型的
    /// 两个这一次不采纳(不当成「没有」,什么都不改),下一次走查照样采纳。
    func testScanEndRatingDownloadWithoutTheModelLikeTheLoadedLibrary() async throws {
        let rated = ["sd-1", "sd-2", "sd-3", "sd-gone"]
        let extra = rated.enumerated().map { index, id in
            Self.serverSong(id, album: "Downloads", artist: "Rater", track: index + 1)
        }
        let reviewDate = Date(timeIntervalSince1970: 1_710_000_000)
        let storage = try await fixtureDirectory("sdl", songs: Self.fixture(prefix: "sdl") + extra) { library in
            library.updateLibraryReview(for: .song("sd-1"), rating: 2, comment: "", updatedAt: reviewDate)
            try library.removeSongsFromThisDevice([try XCTUnwrap(library.storedSong(id: "sd-gone"))])
        }
        let trio = try await launchTrio(storage, "sdl")
        try await waitUntilSmallStateIsWritable(trio)
        let source = MusicSource(id: Self.sourceA, name: "Navidrome", type: .navidrome, host: "downloads.invalid", username: "user")
        var rigs: [RatingTrioRig] = []
        for library in trio.all { rigs.append(try RatingTrioRig(library: library, source: source)) }
        defer { rigs.forEach { $0.defaults.removePersistentDomain(forName: $0.suite) } }
        let albumID = try XCTUnwrap(trio.loaded.visibleAlbums.first { $0.title == "Downloads" }?.id)
        let songAlbums = Dictionary(uniqueKeysWithValues: rated.map { ($0, "server-album-downloads") })

        // 采纳时的时钟取当下,三个库各不相同:比评分、评论、删没删、绑的条目、是不是从服务端来的。
        func reviews(_ library: MusicLibrary) -> [String] {
            library.allLibraryReviews.sorted { $0.subject.storageKey < $1.subject.storageKey }.map {
                "\($0.subject.storageKey) rating=\($0.rating.map(String.init) ?? "-") comment=\($0.comment) deleted=\($0.isDeleted) "
                    + "target=\($0.serverRatingTarget.map { "\($0.sourceID)/\($0.itemID)/\($0.isAlbum)" } ?? "-") server=\($0.ratingFromServer.map(String.init) ?? "-")"
            }
        }
        func assertSame(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
            for (index, rig) in rigs.enumerated().dropFirst() {
                XCTAssertEqual(reviews(rig.library), reviews(rigs[0].library),
                               "\(name) [\(index)]: the same reviews and targets", file: file, line: line)
                XCTAssertEqual(rig.server.requests, rigs[0].server.requests, "\(name) [\(index)]: no request", file: file, line: line)
                XCTAssertEqual(rig.service.hasWorkToResume(sourceID: Self.sourceA),
                               rigs[0].service.hasWorkToResume(sourceID: Self.sourceA), "\(name) [\(index)]", file: file, line: line)
            }
            assertOutsideTheModel(trio, name, file: file, line: line)
        }

        // 1. 别的客户端打了分:一首本机有评分(服务端不同)、一首没有、一首清掉,本机移除了的那首也有。
        for rig in rigs {
            await rig.service.serverRatingsObserved(source: source, ratings: ["sd-1": 5, "sd-2": 4, "sd-3": 0, "sd-gone": 3])
            await rig.settle()
        }
        assertSame("song ratings observed")
        XCTAssertNil(rigs[0].library.allLibraryReviews.first { $0.subject == .song("sd-gone") }, "the removed song is not adopted")

        // 2. 专辑评分:这个源上的歌落在同一张服务端专辑里,本机专辑采纳它。
        for rig in rigs {
            await rig.service.serverAlbumRatingsObserved(source: source, ratedAlbums: ["server-album-downloads": 4], songAlbumIDs: songAlbums)
            await rig.settle()
        }
        assertSame("album ratings observed")
        XCTAssertEqual(rigs[0].library.libraryReview(for: .album(albumID))?.rating, 4, "the album rating is adopted")

        // 3. 目录答不了:三个库都走目录,这一次什么都不改;之后答得了,三个一样采纳。
        MusicLibrary.serverSyncReadsCannotAnswerForTesting = true
        let before = rigs.map { reviews($0.library) }
        for rig in rigs {
            await rig.service.serverRatingsObserved(source: source, ratings: ["sd-2": 1])
            await rig.service.serverAlbumRatingsObserved(source: source, ratedAlbums: [:], songAlbumIDs: songAlbums)
        }
        XCTAssertEqual(rigs.map { reviews($0.library) }, before, "nothing adopted while the catalog cannot answer")
        MusicLibrary.serverSyncReadsCannotAnswerForTesting = false
        for rig in rigs {
            await rig.service.serverRatingsObserved(source: source, ratings: ["sd-2": 1])
            await rig.service.serverAlbumRatingsObserved(source: source, ratedAlbums: [:], songAlbumIDs: songAlbums)
            await rig.settle()
        }
        assertSame("observed again once the catalog answers")
        XCTAssertEqual(rigs[0].library.libraryReview(for: .song("sd-2"))?.rating, 1)
        XCTAssertNil(rigs[0].library.libraryReview(for: .album(albumID))?.rating)
    }

    // MARK: - Leftovers

    /// 「曲库以外的新歌」:口味、风格候选与「库里已有的不推」从目录读的那一份与装着时读整份音乐数组的逐项相同
    /// (口味、风格、拿来避开的已有歌、筛掉的建议);没装模型的两个不占用、不装、不读整库数组。
    func testSongDiscoveryRowsFromTheCatalogGiveTheSameSuggestions() async throws {
        let storage = try await fixtureDirectory("sdv", songs: Self.fixture(prefix: "sdv") + [
            Self.serverSong("sdv-x1", album: "Night", artist: "Moon", track: 1, genre: "Jazz"),
            Self.serverSong("sdv-x2", album: "Night", artist: "Moon", track: 2, genre: "Jazz"),
        ]) { library in
            library.setLiked(songID: "sdv-x1", isLiked: true, propagatesServerMutation: false)
        }
        let trio = try await launchTrio(storage, "sdv")
        let suggestions = [
            SongDiscoverySuggestion(title: "Night 1", artist: "Moon", reason: "owned"),
            SongDiscoverySuggestion(title: "Brand New", artist: "Someone", reason: "new"),
        ]
        struct Outcome: Equatable {
            let taste: SongDiscoveryTaste
            let samples: [SongDiscoveryPair]
            let genres: [String]
            let filtered: [String]
        }
        var outcomes: [Outcome] = []
        for library in trio.all {
            let answered = await SongDiscoveryLibraryRows.current(library, holdingWhenTheCatalogCannotAnswer: false)
            let rows = try XCTUnwrap(answered)
            if library !== trio.loaded, case .memory = rows { XCTFail("the catalog answers while the model is out") }
            let liked = Set(library.songIDs(forPlaylist: MusicLibrary.likedSongsPlaylistID))
            var taste = SongDiscoveryTasteAccumulator(focusGenre: nil, ignoredArtistNames: ["Various Artists"])
            var genres = SongDiscoveryTasteAccumulator()
            var matcher = SongDiscoveryLibraryMatcher(suggestions: suggestions)
            let complete = rows.forEach { id, title, artist, genre, year in
                taste.add(title: title, artist: artist, genre: genre, year: year, isLiked: liked.contains(id))
                genres.add(title: "", artist: nil, genre: genre, year: nil, isLiked: false)
                matcher.consider(title: title, artist: artist)
            }
            XCTAssertTrue(complete)
            outcomes.append(Outcome(
                taste: taste.taste(), samples: taste.ownedSamples(limit: 50),
                genres: genres.taste(maxGenres: 10).genres.map(\.name), filtered: matcher.filtered(suggestions).map(\.title)
            ))
        }
        XCTAssertFalse(outcomes[0].taste.isEmpty)
        XCTAssertEqual(outcomes[0].filtered, ["Brand New"], "the owned song is filtered")
        XCTAssertEqual(outcomes[1], outcomes[0], "released")
        XCTAssertEqual(outcomes[2], outcomes[0], "never loaded")
        assertOutsideTheModel(trio, "song discovery rows")
    }

    /// Apple Music 目录歌的「不喜欢」在歌曲模型不在内存里时按 id 对上曲库里的那一行:在的标上不喜欢(喜欢着的只销账),
    /// 不在的留着等它进库 —— 与装着时同样的结果;不排队、不装。
    func testPendingCatalogDislikesReconcileByIDWhileTheModelIsOut() async throws {
        let am = Self.appleMusic
        let ids = ["9001", "9002", "9003"]
        let rows = ids.prefix(2).map { itemID -> Song in
            var song = Song(
                id: AppleMusicLibraryService.primuseSongID(forItemID: itemID), title: "AM \(itemID)", duration: 180,
                fileFormat: .mp3, filePath: itemID, sourceID: am
            )
            song.dateAdded = Date(timeIntervalSince1970: 1_700_800_000)
            return song
        }
        let storage = try await fixtureDirectory("dis", songs: Self.fixture(prefix: "dis") + rows) { library in
            library.setLiked(songID: rows[1].id, isLiked: true, propagatesServerMutation: false)
        }
        let trio = try await launchTrio(storage, "dis")
        try await waitUntilSmallStateIsWritable(trio)
        var pictures: [[String]] = []
        for library in trio.all {
            let (defaults, suite) = try suite("dis")
            defer { defaults.removePersistentDomain(forName: suite) }
            let appleMusic = AppleMusicService(playbackSettings: PlaybackSettingsStore(), library: library)
            let service = AppleMusicLibraryService(library: library, appleMusic: appleMusic, defaults: defaults)
            for id in ids { service.setCatalogDisliked(true, itemID: id) }
            service.reconcileCatalogDislikes()
            pictures.append(
                [service.dislikedCatalogIDs.sorted().joined(separator: ",")]
                    + rows.map { "\($0.id) disliked=\(library.isDisliked(songID: $0.id)) liked=\(library.isLiked(songID: $0.id))" }
            )
        }
        XCTAssertEqual(pictures[0], ["9003", "\(rows[0].id) disliked=true liked=false", "\(rows[1].id) disliked=false liked=true"])
        XCTAssertEqual(pictures[1], pictures[0], "released")
        XCTAssertEqual(pictures[2], pictures[0], "never loaded")
        assertOutsideTheModel(trio, "catalog dislikes")
    }
}

// MARK: - Rigs and fakes

@MainActor
private final class CollectionRig {
    let favorites: LibraryFavoritesStore
    let defaults: UserDefaults
    let suite: String
    let connector: RecordingCollectionConnector
    let service: ServerCollectionFavoriteSyncService
    var acquired: [String] = []

    init(library: MusicLibrary, source: MusicSource, names: [String: (String, String)], directory: URL, index: Int) throws {
        let favorites = LibraryFavoritesStore(fileURL: directory.appendingPathComponent("s7e-clf-\(index)-favorites.json"))
        self.favorites = favorites
        suite = "s7e-clf-\(index)-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        connector = RecordingCollectionConnector(names: names)
        let connector = self.connector
        service = ServerCollectionFavoriteSyncService(
            sourcesProvider: { [source] }, connectorProvider: { _ in connector },
            songProvider: { entry, sourceID in
                ServerCollectionFavoriteSyncService.librarySong(for: entry, sourceID: sourceID, library: library, favorites: favorites)
            },
            libraryCanAnswer: { false },
            catalogSongProvider: ServerCollectionFavoriteSyncService.catalogSongProvider(library: library),
            favorites: favorites, defaults: defaults, localChangeDelay: .seconds(3600)
        )
    }

    /// 账本:每条喜欢的 id、类别、名字、生效与否(时刻各库不同,不比)。
    var ledger: [String] {
        favorites.ledger.entries.values.map {
            "\($0.id) \($0.kind) \($0.albumTitle)/\($0.artistName) \($0.deletedAt == nil ? "liked" : "unliked")"
        }.sorted()
    }

    var baseline: [String] { service.baseline(for: ServerRefreshersWithoutTheModelTests.sourceA)?.keys ?? [] }
}

private actor RecordingCollectionConnector: ServerCollectionFavoriteConnector {
    let sourceID = "dual-write-a"
    private let names: [String: (String, String)]
    private var favorites: [ServerCollectionFavorite] = []
    private(set) var requests: [String] = []

    init(names: [String: (String, String)]) { self.names = names }

    func seed(_ favorites: [ServerCollectionFavorite]) { self.favorites = favorites }
    var favoriteIDs: [String] { favorites.map(\.itemID).sorted() }

    func fetchServerCollectionFavorites() async throws -> [ServerCollectionFavorite] {
        requests.append("fetch")
        return favorites
    }

    func serverCollectionMembership(songItemID: String) async throws -> ServerCollectionMembership {
        requests.append("membership \(songItemID)")
        let artist = names[songItemID]?.1 ?? ""
        return ServerCollectionMembership(
            albumID: "server-album-of-\(songItemID)",
            artists: [ServerArtistReference(id: "server-artist-\(artist.lowercased())", name: artist)]
        )
    }

    func setServerCollectionFavorite(kind: LibraryFavoriteKind, itemID: String, isFavorite: Bool) async throws {
        requests.append("set \(kind) \(itemID) \(isFavorite)")
        favorites.removeAll { $0.itemID == itemID }
        guard isFavorite else { return }
        // 下一轮读回来的要是同一个名字,否则会被当成服务端换了一条。
        let songItemID = itemID.replacingOccurrences(of: "server-album-of-", with: "")
        switch kind {
        case .album:
            let (album, artist) = names[songItemID] ?? ("", "")
            favorites.append(ServerCollectionFavorite(kind: kind, itemID: itemID, albumTitle: album, artistName: artist))
        case .artist:
            let artist = names.values.first { "server-artist-\($0.1.lowercased())" == itemID }?.1 ?? ""
            favorites.append(ServerCollectionFavorite(kind: kind, itemID: itemID, albumTitle: "", artistName: artist))
        }
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}

@MainActor
private final class BookRig {
    let library: MusicLibrary
    let favorites: LibraryFavoritesStore
    let collection: FavoriteCollectionStore
    let defaults: UserDefaults
    let suite: String
    let connector = RecordingBookConnector()
    let service: ServerBookFavoriteSyncService
    var acquired: [String] = []

    init(library: MusicLibrary, source: MusicSource, directory: URL, index: Int) throws {
        self.library = library
        suite = "s7e-bks-\(index)-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        favorites = LibraryFavoritesStore(fileURL: directory.appendingPathComponent("s7e-bks-\(index)-favorites.json"))
        collection = FavoriteCollectionStore(defaults: defaults, favorites: favorites)
        let connector = self.connector
        service = ServerBookFavoriteSyncService(
            sourcesProvider: { [source] }, connectorProvider: { _ in connector }, library: library,
            collection: collection, defaults: defaults, localChangeDelay: .seconds(3600)
        )
    }

    /// 收藏着的书与收藏区的显示顺序(专辑、艺人从目录对全之后)。
    func picture() async -> [String] {
        _ = await collection.answersMembershipForReordering(library: library)
        return collection.collectedBookIDs.sorted() + ["|"] + collection.references(library: library).map(\.id)
    }
}

private actor RecordingBookConnector: ServerBookFavoriteConnector {
    let sourceID = "dual-write-t"
    private var favorites: Set<String> = []
    private(set) var requests: [String] = []

    func setFavorites(_ favorites: Set<String>) { self.favorites = favorites }

    func fetchServerBookFavorites() async throws -> Set<String> {
        requests.append("fetch")
        return favorites
    }

    func setServerBookFavorite(bookID: String, isFavorite: Bool) async throws {
        requests.append("set \(bookID) \(isFavorite)")
        if isFavorite { favorites.insert(bookID) } else { favorites.remove(bookID) }
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}

@MainActor
private final class RatingTrioRig {
    let library: MusicLibrary
    let sources = TrioRatingSources()
    let server = RecordingRatingServer()
    let service: ServerRatingSyncService
    let defaults: UserDefaults
    let suite: String
    private var source: MusicSource
    var acquired: [String] = []

    init(library: MusicLibrary, source: MusicSource) throws {
        self.library = library
        self.source = source
        suite = "s7e-rts-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        sources.items[source.id] = source
        service = ServerRatingSyncService(sourceManager: server, sourcesStore: sources, library: library, defaults: defaults)
        library.serverRatingTargetProvider = { [weak service] in service?.target(for: $0) }
        library.ratingStateMutationHandler = { [weak service] in service?.localRatingDidChange($0) }
    }

    func target(_ itemID: String) -> ServerSongRatingTarget {
        ServerSongRatingTarget(
            sourceID: source.id, itemID: itemID,
            accountFingerprint: MusicSourceScopeFingerprint.make(for: source, includeSourceID: true)
        )
    }

    func setEnabled(_ enabled: Bool) {
        source.isEnabled = enabled
        sources.items[source.id] = source
    }

    func settle() async {
        await service.waitForResumeWithoutTheSongModel()
        await service.waitForAlbumTargetResolutions()
        await service.waitForPendingMutations(sourceID: source.id)
    }
}

@MainActor
private final class TrioRatingSources: ServerFavoriteSourcesProviding {
    var items: [String: MusicSource] = [:]
    func source(id: String) -> MusicSource? { items[id] }
}

@MainActor
private final class RecordingRatingServer: ServerRatingManaging {
    var values: [ServerSongRatingTarget: Int] = [:]
    var albumIDsBySongItemID: [String: String] = [:]
    var failsWrites = false
    private(set) var requests: [String] = []
    private(set) var requestsByTarget: [String: [String]] = [:]

    private func record(_ verb: String, _ target: ServerSongRatingTarget, _ suffix: String = "") {
        let name = target.isAlbum ? "album:\(target.itemID)" : target.itemID
        let line = "\(verb) \(name)\(suffix)"
        requests.append(line)
        requestsByTarget[name, default: []].append(line)
    }

    func fetchServerRating(target: ServerSongRatingTarget, source: MusicSource) async throws -> Int? {
        record("fetch", target)
        return values[target].flatMap { $0 == 0 ? nil : $0 }
    }

    func serverAlbumID(forSongItemID songItemID: String, source: MusicSource) async throws -> String? {
        albumIDsBySongItemID[songItemID]
    }

    func setServerRating(target: ServerSongRatingTarget, source: MusicSource, rating: Int?) async throws -> Int? {
        record("set", target, " \(rating ?? 0)")
        if failsWrites { throw URLError(.notConnectedToInternet) }
        values[target] = rating ?? 0
        return rating
    }
}
