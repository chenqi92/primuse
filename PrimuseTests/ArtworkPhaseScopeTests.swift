import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 批量刮削第二阶段(专辑封面、艺人图):目标不止前 `LibraryScale.maxMaterializedRows` 张专辑,不属于这一轮的不带进来,
/// 读不出来、停下、续跑时数目都对得上。
///
/// 全程不联网:只开 lrclib(它不提供封面),断点都停在歌的末尾,歌的那一阶段一首都不走;曲库是现造的。
@MainActor
final class ArtworkPhaseScopeTests: LibraryReleasedTwinTestCase {
    private var previousSettings: Any?
    /// 专辑封面存在全 App 共用的目录里,按专辑 id 找:每次用不同的名字,不和别的测试撞上。
    private let mark = UUID().uuidString.prefix(8).lowercased()

    override func setUp() async throws {
        try await super.setUp()
        previousSettings = UserDefaults.standard.object(forKey: ScraperSettings.defaultsKey)
        var settings = ScraperSettings.load()
        for index in settings.sources.indices { settings.sources[index].isEnabled = settings.sources[index].type == .lrclib }
        settings.onlyFillMissingFields = true
        var rules = ScrapeFieldRules()
        for field in ScrapeField.allCases where field != .cover && field != .lyrics {
            rules[field] = ScrapeFieldPreference(mode: .skip)
        }
        settings.fieldRules = rules
        settings.save()
        XCTAssertFalse(settings.enabledSources.contains { $0.type.supportsCover }, "no enabled source may look for covers online")
    }

    override func tearDown() async throws {
        VisibleSongIDPager.batchSize = LibraryScale.maxMaterializedRows
        VisibleSongIDPager.failsReadAt = nil
        if let previousSettings { UserDefaults.standard.set(previousSettings, forKey: ScraperSettings.defaultsKey) }
        else { UserDefaults.standard.removeObject(forKey: ScraperSettings.defaultsKey) }
        previousSettings = nil
        try await super.tearDown()
    }

    // MARK: 夹具

    private func song(
        _ index: Int, album: String, artist: String = "Harbor Choir", cover: String? = nil, isChapter: Bool = false, id: String? = nil
    ) -> Song {
        Song(
            id: id ?? "\(mark)-\(index)", title: "Harbor \(index)", albumTitle: "\(album) \(mark)", artistName: "\(artist) \(mark)",
            albumArtistName: "\(artist) \(mark)", trackNumber: index % 500 + 1, discNumber: 1, duration: 200,
            fileFormat: isChapter ? .m4a : .flac,
            filePath: "/\(isChapter ? "Books" : "Music")/\(artist)/\(album)/\(index).\(isChapter ? "m4b" : "flac")",
            sourceID: Self.sourceA, genre: isChapter ? "Audiobook" : "Rock", coverArtFileName: cover
        )
    }

    private func makeReadyLibrary(_ name: String, songs: [Song]) async throws -> (library: MusicLibrary, storage: URL) {
        let made = try makeTwin(name, songs: songs)
        await made.library.waitForCatalogMirror()
        return made
    }

    /// 直接从目录读的可见专辑,专辑墙的先后:不经过要测的那条路。
    private func visibleAlbums(of library: MusicLibrary) async throws -> [Album] {
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)
        return try await Task.detached {
            let keys = try catalog.albumKeys(visibleOnly: true).keys
            var albums: [Album] = []
            for start in stride(from: 0, to: keys.count, by: LibraryScale.maxMaterializedRows) {
                albums += try catalog.albums(keys: keys[start..<min(keys.count, start + LibraryScale.maxMaterializedRows)])
            }
            return albums
        }.value
    }

    private func targets(
        _ ids: [String], in library: MusicLibrary, includingCovered: Bool = true
    ) async -> [String]? {
        await MusicScraperService.artworkTargets(
            of: [], orSongIDs: .memory(ids), in: library, includingCovered: includingCovered
        )
    }

    private func album(_ album: Album) -> String { MusicScraperService.albumArtworkTargetID(album.id) }

    // MARK: 范围

    /// 5,001 张专辑:排在 5,000 张之后的也在目标里,每张一次;已经有封面的那张不在。一页超过上限时 DEBUG 会断言。
    func testTargetsReachEveryAlbumPastTheCap() async throws {
        let cap = LibraryScale.maxMaterializedRows
        let songs = (0...cap).map { song($0, album: String(format: "Pier %05d", $0), cover: $0 == cap ? "/Music/pier.jpg" : nil) }
        let (library, _) = try await makeReadyLibrary("art-cap", songs: songs)
        let albums = try await visibleAlbums(of: library)
        XCTAssertEqual(albums.count, cap + 1)
        let ids = songs.map(\.id)

        let read = await targets(ids, in: library, includingCovered: false)
        let missing = try XCTUnwrap(read)
        let bare = albums.filter { !$0.title.hasPrefix(String(format: "Pier %05d", cap)) }
        XCTAssertEqual(bare.count, cap)
        XCTAssertEqual(missing.filter { $0.hasPrefix("album:") }, bare.map { album($0) }, "every bare album once, in wall order")
        XCTAssertEqual(missing.filter { $0.hasPrefix("artist:") }.count, 1)
        XCTAssertEqual(missing.last?.hasPrefix("artist:"), true, "albums first, then artists")

        let all = await targets(ids, in: library)
        XCTAssertEqual(all?.count, cap + 2, "a rescrape takes the covered album too")
    }

    /// 选了比音乐还多的有声书章节:不是整库,别的专辑不带进来。
    func testMoreChaptersThanMusicIsNotTheWholeLibrary() async throws {
        let music = [song(0, album: "Tide"), song(1, album: "Reef", artist: "Pilot")]
        let chapters = (2..<7).map { song($0, album: "Long Voyage", artist: "Narrator", isChapter: true) }
        let (library, _) = try await makeReadyLibrary("art-book", songs: music + chapters)
        let albums = try await visibleAlbums(of: library)
        XCTAssertEqual(albums.count, 2, "fixture: only the two music albums are on the album wall")

        let chaptersOnly = await targets(chapters.map(\.id), in: library)
        XCTAssertEqual(chaptersOnly, [])
        let withOneSong = await targets(chapters.map(\.id) + [music[0].id], in: library)
        let tide = try XCTUnwrap(albums.first { $0.title.hasPrefix("Tide") })
        XCTAssertEqual(withOneSong?.filter { $0.hasPrefix("album:") }, [album(tide)])
        XCTAssertEqual(withOneSong?.filter { $0.hasPrefix("artist:") }.count, 1)
    }

    /// 两位艺人的同名专辑:只选了一位的歌,另一位的专辑和他本人都不算。
    func testAlbumsWithTheSameTitleStaySeparate() async throws {
        let songs = [
            song(0, album: "Same Title", artist: "Quay"), song(1, album: "Same Title", artist: "Quay"),
            song(2, album: "Same Title", artist: "Mole"), song(3, album: "Same Title", artist: "Mole"),
        ]
        let (library, _) = try await makeReadyLibrary("art-same", songs: songs)
        let albums = try await visibleAlbums(of: library)
        XCTAssertEqual(albums.count, 2, "fixture: two albums with one title")
        let quay = try XCTUnwrap(albums.first { $0.artistName?.hasPrefix("Quay") == true })
        let row = try XCTUnwrap(library.catalogScopedSongs(.visibleMusic).first { $0.id == songs[0].id })
        let artistID = try XCTUnwrap(row.artistID)
        let read = await targets([songs[0].id, songs[1].id], in: library)
        XCTAssertEqual(read, [album(quay), MusicScraperService.artistArtworkTargetID(artistID)])
    }

    /// 艺人按 id 或名字认:不分大小写、不管首尾空白,差一个字就不是;空名字谁都不认。
    func testArtistsMatchByIDOrByName() {
        var named = song(0, album: "Tide")
        named.artistID = "by-id"
        named.artistName = "  Ada Quill "
        var blank = song(1, album: "Tide")
        blank.artistID = nil
        blank.artistName = "   "
        var targets = ArtworkScopeTargets()
        targets.absorb([named])
        var other = ArtworkScopeTargets()
        other.absorb([blank])
        targets.merge(other)
        XCTAssertTrue(targets.includes(Artist(id: "by-id", name: "Someone")))
        XCTAssertTrue(targets.includes(Artist(id: "x", name: "ADA QUILL")))
        XCTAssertFalse(targets.includes(Artist(id: "x", name: "Ada Quills")))
        XCTAssertFalse(targets.includes(Artist(id: "x", name: "  ")))
    }

    /// 本机移除过的歌还在这一轮的 id 里:它的专辑不带进来,其余的一张不少。
    func testAnAlbumRemovedFromThisDeviceIsNotATarget() async throws {
        let songs = (0..<3).map { song($0, album: "Dock \($0)", artist: "Crew \($0)") }
        let (library, _) = try await makeReadyLibrary("art-removed", songs: songs)
        let albums = try await visibleAlbums(of: library)
        let removed = try XCTUnwrap(library.catalogScopedSongs(.visibleMusic).first { $0.id == songs[1].id })
        try library.removeSongsFromThisDevice([removed])
        await library.waitForCatalogMirror()
        let read = await targets(songs.map(\.id), in: library)
        let kept = Set(albums.filter { !$0.title.hasPrefix("Dock 1") }.map { album($0) })
        XCTAssertEqual(kept.count, 2)
        XCTAssertEqual(Set((read ?? []).filter { $0.hasPrefix("album:") }), kept)
    }

    // MARK: 有没有封面

    /// 一起核对和逐张问是同一个答案:存过封面的、歌带着封面的算有;什么都没有的、只选了一首没封面的歌的不算。
    func testCheckingAlbumsTogetherMatchesAskingOneByOne() async throws {
        let songs = [
            song(0, album: "Stored"), song(1, album: "Tagged"), song(2, album: "Tagged", cover: "/Music/tagged.jpg"),
            song(3, album: "Bare"), song(4, album: "Chosen"),
        ]
        let (library, _) = try await makeReadyLibrary("art-check", songs: songs)
        let albums = try await visibleAlbums(of: library)
        let stored = try XCTUnwrap(albums.first { $0.title.hasPrefix("Stored") })
        let tagged = try XCTUnwrap(albums.first { $0.title.hasPrefix("Tagged") })
        let chosen = try XCTUnwrap(albums.first { $0.title.hasPrefix("Chosen") })
        defer { MetadataAssetStore.shared.removeAlbumCoverSync(forAlbumID: stored.id) }
        _ = await MetadataAssetStore.shared.storeAlbumCover(Data("fictional cover \(mark)".utf8), forAlbumID: stored.id)
        let row = try XCTUnwrap(library.catalogScopedSongs(.visibleMusic).first { $0.id == songs[4].id })
        XCTAssertTrue(library.setArtwork(for: LibraryArtworkOwner(kind: .album, id: chosen.id), to: row))

        let together = try await MusicScraperService.albumsWithArtwork(albums.map(\.id), in: library)
        XCTAssertEqual(together, [stored.id, tagged.id])
        for album in albums {
            let alone = try await MusicScraperService.albumHasArtwork(album.id, in: library)
            XCTAssertEqual(alone, together.contains(album.id), album.title)
        }
    }

    /// 别的设备同步过来的封面选择(iCloud 落地走的同一个入口);`revision` 比上一次大才算数。
    private func receive(
        _ identity: SongIdentity?, uploaded: String? = nil, for owner: LibraryArtworkOwner, revision: Int64, in library: MusicLibrary
    ) {
        let isLocalKept = library.applyRemoteArtworkOverride(LibraryArtworkOverride(
            owner: owner, mode: uploaded == nil ? .selectedSong : .uploaded, selectedSongIdentity: identity,
            uploadedContentID: uploaded, syncRevision: revision, syncWriterID: "other-device"
        ))
        XCTAssertFalse(isLocalKept, "fixture: the synced choice \(revision) is the one in force")
    }

    /// 同一首歌在另一台设备上的身份:id、路径都不同,时长差不到一秒。
    private func identityElsewhere(of song: Song, id: String? = nil, longerBy seconds: Double = 0.4) -> SongIdentity {
        SongIdentity(
            songID: id ?? "elsewhere-\(mark)", title: song.title, artistName: song.artistName, duration: song.duration + seconds,
            cloudAccountID: nil, filePath: "/volume1/Elsewhere/\(song.title).flac"
        )
    }

    /// 界面上这张专辑此刻有没有用上自选的封面。
    private func showsChosenCover(_ owner: LibraryArtworkOwner, in library: MusicLibrary) -> Bool {
        let shown = library.artworkPresentation(for: owner)
        if case .uploaded = shown.resolution { return true }
        return shown.selectedSong?.coverArtFileName?.isEmpty == false
    }

    /// 别的设备上选的歌在本机换了 id、又排在专辑的 5,000 首之后:照样认得出,不再去搜这张专辑。
    /// 认不出的、选中的那首没封面的、在别的专辑里的、原来那首在停用的源里的都不算;每一种都和界面上的一致。
    func testACoverChosenOnAnotherDeviceCountsPastTheRowCap() async throws {
        let cap = LibraryScale.maxMaterializedRows
        var songs = (0...cap).map { song($0, album: "Grand Pier") }
        songs[cap].discNumber = 99
        songs[cap].coverArtFileName = "/Music/pier.jpg"
        let annex = song(cap + 1, album: "Annex", cover: "/Music/annex.jpg")
        var hidden = song(cap + 2, album: "Shut")
        hidden.sourceID = Self.sourceB
        let (library, _) = try await makeReadyLibrary("art-chosen-cap", songs: songs + [annex, hidden])
        let albums = try await visibleAlbums(of: library)
        let pier = try XCTUnwrap(albums.first { $0.title.hasPrefix("Grand Pier") })
        let owner = LibraryArtworkOwner(kind: .album, id: pier.id)
        let firstRows = await library.albumSongsOffTheMain(pier.id)
        XCTAssertEqual(firstRows?.count, cap)
        XCTAssertEqual(firstRows?.contains { $0.coverArtFileName?.isEmpty == false }, false, "fixture: the only cover is past the cap")
        let read = await library.visibleSongsOffTheMain(ids: [songs[cap].id, songs[0].id, annex.id])
        let rows = try XCTUnwrap(read)
        XCTAssertEqual(rows.map(\.id), [songs[cap].id, songs[0].id, annex.id])
        XCTAssertEqual(rows.first?.albumID, pier.id)
        let unchosen = try await MusicScraperService.albumHasArtwork(pier.id, in: library)
        XCTAssertFalse(unchosen, "a cover past the cap counts only when it was chosen")

        let covered = rows[0]
        let stranger = SongIdentity(
            songID: "stranger-\(mark)", title: "Nowhere \(mark)", artistName: nil, duration: 200, cloudAccountID: nil, filePath: "/nowhere.flac"
        )
        let cases: [(name: String, identity: SongIdentity, counts: Bool)] = [
            ("same id", identityElsewhere(of: covered, id: covered.id), true),
            ("new id", identityElsewhere(of: covered), true),
            ("a second longer", identityElsewhere(of: covered, longerBy: 1), false),
            ("not in this library", stranger, false),
            ("a song without a cover", identityElsewhere(of: rows[1]), false),
            ("a song of another album", identityElsewhere(of: rows[2]), false),
            ("its own row is in a disabled source", identityElsewhere(of: covered, id: hidden.id), false),
        ]
        var revision: Int64 = 0
        for (name, identity, counts) in cases {
            revision += 1
            receive(identity, for: owner, revision: revision, in: library)
            let hasArtwork = try await MusicScraperService.albumHasArtwork(pier.id, in: library)
            XCTAssertEqual(hasArtwork, counts, name)
            XCTAssertEqual(showsChosenCover(owner, in: library), counts, "\(name): the check and the screen agree")
        }

        receive(stranger, for: owner, revision: revision + 1, in: library)
        let open = await targets([songs[0].id], in: library, includingCovered: false)
        XCTAssertEqual(open?.filter { $0.hasPrefix("album:") }, [album(pier)])
        receive(identityElsewhere(of: covered), for: owner, revision: revision + 2, in: library)
        let settled = await targets([songs[0].id], in: library, includingCovered: false)
        XCTAssertEqual(settled?.filter { $0.hasPrefix("album:") }, [], "the chosen cover is not searched for again")
    }

    /// 别的设备上传的封面:图还没下载到本机也算有,内容号不对的不算。
    func testAnUploadedCoverCountsBeforeItsImageArrives() async throws {
        let (library, _) = try await makeReadyLibrary("art-uploaded", songs: [song(0, album: "Tide")])
        let albums = try await visibleAlbums(of: library)
        let owner = LibraryArtworkOwner(kind: .album, id: try XCTUnwrap(albums.first).id)
        for (offset, (contentID, counts)) in [("not-a-content-id", false), (String(repeating: "0a", count: 32), true)].enumerated() {
            receive(nil, uploaded: contentID, for: owner, revision: Int64(offset + 1), in: library)
            let hasArtwork = try await MusicScraperService.albumHasArtwork(owner.id, in: library)
            XCTAssertEqual(hasArtwork, counts, contentID)
            XCTAssertEqual(showsChosenCover(owner, in: library), counts, contentID)
        }
    }

    /// 选的那首刚入库(本机是新的 id)、目录可能还没提交:马上问也算有。
    func testAChosenSongThatWasJustAddedCounts() async throws {
        let (library, _) = try await makeReadyLibrary("art-chosen-new", songs: [song(0, album: "Tide"), song(1, album: "Tide")])
        let albums = try await visibleAlbums(of: library)
        let tide = try XCTUnwrap(albums.first)
        let added = song(2, album: "Tide", cover: "/Music/tide.jpg")
        receive(identityElsewhere(of: added), for: LibraryArtworkOwner(kind: .album, id: tide.id), revision: 1, in: library)
        let before = try await MusicScraperService.albumHasArtwork(tide.id, in: library)
        XCTAssertFalse(before)
        library.addSongs([added], affectedSourceIDs: [Self.sourceA], pruneMissingSongs: false)
        let after = try await MusicScraperService.albumHasArtwork(tide.id, in: library)
        XCTAssertTrue(after)
    }

    /// 分组:每组不超过张数和歌数的上限,很大的一张自己一组,先后不变、一张不漏。
    func testCheckSlicesAreBoundedAndComplete() {
        let counts = Array(repeating: 1, count: 70) + [4_000] + [600, 600] + [1]
        let albums = counts.enumerated().map { Album(id: "\($0.offset)", title: "Dock", songCount: $0.element) }
        let slices = MusicScraperService.artworkCheckSlices(of: albums)
        XCTAssertEqual(slices.map(\.count), [32, 32, 6, 1, 1, 2])
        XCTAssertEqual(slices.flatMap { $0.map(\.id) }, albums.map(\.id))
        XCTAssertTrue(MusicScraperService.artworkCheckSlices(of: []).isEmpty)
    }

    /// 一页目标的三个数加起来就是这一页:不在库里的专辑、认不出的前缀也各算一个。
    func testABatchAccountsForEveryTarget() async throws {
        let (library, _) = try await makeReadyLibrary("art-batch", songs: [song(0, album: "Stored"), song(1, album: "Bare")])
        let albums = try await visibleAlbums(of: library)
        let stored = try XCTUnwrap(albums.first { $0.title.hasPrefix("Stored") })
        let bare = try XCTUnwrap(albums.first { $0.title.hasPrefix("Bare") })
        defer { MetadataAssetStore.shared.removeAlbumCoverSync(forAlbumID: stored.id) }
        _ = await MetadataAssetStore.shared.storeAlbumCover(Data("fictional cover \(mark)".utf8), forAlbumID: stored.id)
        let page = [album(stored), album(bare), "album:gone-\(mark)", "artist:gone-\(mark)", "other:\(mark)"]

        let filled = await MusicScraperService.artworkTargetBatch(page, in: library, overwriteCover: false, skipsCovered: true)
        XCTAssertEqual(filled?.albums.map(\.id), [bare.id])
        XCTAssertEqual(filled?.available, 1)
        XCTAssertEqual(filled?.unavailable, 3)
        let forced = await MusicScraperService.artworkTargetBatch(page, in: library, overwriteCover: true, skipsCovered: false)
        XCTAssertEqual(forced?.albums.map(\.id), [stored.id, bare.id], "a rescrape searches the covered album again")
        XCTAssertEqual(forced?.available, 0)
        XCTAssertEqual(forced?.unavailable, 3)
    }

    /// 目录答不了:范围、核对、取一页都说读不出来,不当成「没有专辑」或「没有封面」。
    func testAnUnreadableCatalogIsNeverAnEmptyScope() async throws {
        let songs = [song(0, album: "Tide"), song(1, album: "Reef")]
        let (library, _) = try await makeReadyLibrary("art-unreadable", songs: songs)
        let albums = try await visibleAlbums(of: library)
        library.catalogHost?.mirror.setReadable(false)
        let scope = await targets(songs.map(\.id), in: library)
        XCTAssertNil(scope)
        let batch = await MusicScraperService.artworkTargetBatch(
            albums.map { album($0) }, in: library, overwriteCover: false, skipsCovered: false
        )
        XCTAssertNil(batch)
        do {
            let answer = try await MusicScraperService.albumsWithArtwork(albums.map(\.id), in: library)
            XCTFail("an unreadable catalog must not answer, got \(answer)")
        } catch {
            XCTAssertEqual(error as? LibraryCatalogReaderError, .unavailable)
        }
    }

    // MARK: 整个阶段

    private struct Run {
        let library: MusicLibrary
        let songIDs: [String]
        let checkpointDirectory: URL
        var checkpointURL: URL { checkpointDirectory.appendingPathComponent("scrape-checkpoint.json") }
        func savedCheckpoint() throws -> MusicScraperService.ScrapeCheckpoint {
            try JSONDecoder().decode(MusicScraperService.ScrapeCheckpoint.self, from: Data(contentsOf: checkpointURL))
        }
    }

    /// 歌都做完、停在封面阶段门口的一份断点。
    private func makeRun(_ name: String, songs: [Song]) async throws -> Run {
        let (library, storage) = try await makeReadyLibrary(name, songs: songs)
        let checkpointDirectory = storage.appendingPathComponent("checkpoint", isDirectory: true)
        try FileManager.default.createDirectory(at: checkpointDirectory, withIntermediateDirectories: true)
        return Run(library: library, songIDs: songs.map(\.id), checkpointDirectory: checkpointDirectory)
    }

    private func writeCheckpoint(_ run: Run, artworkTargetIDs: [String]?) throws {
        let checkpoint = MusicScraperService.ScrapeCheckpoint(
            songIDs: run.songIDs, forceRescrape: false, nextSongIndex: run.songIDs.count, updatedCount: 0,
            skippedCount: run.songIDs.count, failedCount: 0, artworkTargetIDs: artworkTargetIDs, runID: UUID(),
            tally: BatchScrapeTally(), tallyIsPartial: false, embedsLyrics: false
        )
        try JSONEncoder().encode(checkpoint).write(to: run.checkpointURL)
    }

    /// 每建一个就等于重新打开一次 App:断点从盘上读。
    private func launch(_ run: Run) -> MusicScraperService {
        let source = MusicSource(id: Self.sourceA, name: "A", type: .webdav)
        return MusicScraperService(
            sourceManager: SourceManager(sourcesProvider: { [source] }),
            checkpointDirectory: run.checkpointDirectory, scrapeRetrySleep: { _ in }
        )
    }

    private func wait(_ what: String, until reached: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !reached(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(reached(), what)
    }

    /// 旧断点里带着目标:照那一份补,这段时间里有了封面的算有,已经不在库里的算没有,总数一个不差,做完清断点。
    func testAResumedPhaseAccountsForEverySavedTarget() async throws {
        let run = try await makeRun("art-resume", songs: [song(0, album: "Stored"), song(1, album: "Bare"), song(2, album: "Unlisted")])
        let albums = try await visibleAlbums(of: run.library)
        let stored = try XCTUnwrap(albums.first { $0.title.hasPrefix("Stored") })
        let bare = try XCTUnwrap(albums.first { $0.title.hasPrefix("Bare") })
        defer { MetadataAssetStore.shared.removeAlbumCoverSync(forAlbumID: stored.id) }
        _ = await MetadataAssetStore.shared.storeAlbumCover(Data("fictional cover \(mark)".utf8), forAlbumID: stored.id)
        try writeCheckpoint(run, artworkTargetIDs: [album(stored), album(bare), "album:gone-\(mark)", "artist:gone-\(mark)"])

        let service = launch(run)
        defer { service.cancel() }
        service.resumePendingScrape(in: run.library)
        await service.waitUntilScrapeIdle()
        let completion = try XCTUnwrap(service.lastCompletion)
        XCTAssertEqual(completion.processedSongCount, 3)
        XCTAssertEqual(completion.artworkTotalCount, 4, "the saved targets, not a new scope")
        XCTAssertEqual(completion.artworkAvailableCount, 1)
        XCTAssertEqual(completion.artworkUnavailableCount, 3)
        XCTAssertEqual(service.processedCount, service.totalCount)
        XCTAssertTrue(service.artworkTargetIDs.isEmpty, "a finished run does not keep its targets in memory")
        XCTAssertFalse(FileManager.default.fileExists(atPath: run.checkpointURL.path))
    }

    /// 正在挑目标时被系统打断:断点还停在歌的末尾、没有半份目标;回来续跑,从头挑一遍、做完。
    func testAnInterruptionWhilePickingTargetsKeepsTheCheckpoint() async throws {
        let run = try await makeRun("art-pick-interrupted", songs: (0..<7).map { song($0, album: "Dock \($0)") })
        try writeCheckpoint(run, artworkTargetIDs: nil)
        let service = launch(run)
        defer { service.cancel() }
        let interruptions = Tally()
        VisibleSongIDPager.batchSize = 3
        VisibleSongIDPager.failsReadAt = { offset in
            if offset >= 3, interruptions.count == 0 {
                interruptions.count += 1
                service.cancelPreservingCheckpoint(reason: .backgroundTimeExpired)
            }
            return false
        }
        service.resumePendingScrape(in: run.library)
        try await wait("the run is interrupted while it picks targets") { interruptions.count == 1 }
        try await Task.sleep(for: .milliseconds(300))
        await service.waitUntilScrapeIdle()
        XCTAssertNil(service.lastCompletion)
        XCTAssertTrue(service.hasPendingScrape)
        XCTAssertEqual(service.artworkProcessedCount, 0, "fixture: no target was reached")
        let saved = try run.savedCheckpoint()
        XCTAssertEqual(saved.nextSongIndex, 7)
        XCTAssertNil(saved.artworkTargetIDs)

        VisibleSongIDPager.failsReadAt = nil
        VisibleSongIDPager.batchSize = LibraryScale.maxMaterializedRows
        service.resumePendingScrape(in: run.library)
        await service.waitUntilScrapeIdle()
        XCTAssertEqual(service.lastCompletion?.artworkTotalCount, 8, "seven albums and one artist")
        XCTAssertFalse(service.hasPendingScrape)
    }

    /// 续跑到一半目录答不了:不报完成,断点里的目标一个不少;读得出来之后重新打开,照那一份做完。
    func testAResumedPhaseThatLosesTheCatalogKeepsItsTargets() async throws {
        let page = MusicScraperService.artworkTargetPage
        let run = try await makeRun("art-page-fails", songs: (0..<(page + 100)).map { song($0, album: "Dock \($0)") })
        let read = await targets(run.songIDs, in: run.library, includingCovered: false)
        let picked = try XCTUnwrap(read)
        XCTAssertEqual(picked.count, page + 101, "fixture: more than one page of targets")
        try writeCheckpoint(run, artworkTargetIDs: picked)

        let first = launch(run)
        first.resumePendingScrape(in: run.library)
        try await wait("the first page is being filled") { first.artworkProcessedCount >= 5 }
        XCTAssertLessThan(first.artworkProcessedCount, page, "fixture: the second page has not been read")
        run.library.catalogHost?.mirror.setReadable(false)
        await first.waitUntilScrapeIdle()
        XCTAssertNil(first.lastCompletion)
        XCTAssertTrue(first.hasPendingScrape)
        XCTAssertTrue(first.artworkTargetIDs.isEmpty, "the checkpoint carries the targets")
        XCTAssertEqual(try run.savedCheckpoint().artworkTargetIDs, picked)

        run.library.catalogHost?.mirror.setReadable(true)
        try await wait("the catalog answers again") { run.library.isUsable }
        let second = launch(run)
        defer { second.cancel() }
        second.resumePendingScrape(in: run.library)
        await second.waitUntilScrapeIdle()
        XCTAssertEqual(second.lastCompletion?.artworkTotalCount, picked.count)
        XCTAssertEqual(second.lastCompletion?.artworkUnavailableCount, picked.count)
        XCTAssertFalse(FileManager.default.fileExists(atPath: run.checkpointURL.path))
    }

    /// 范围读到一半读不出来:不报完成,断点停在歌的末尾;读得出来之后续跑,把这一阶段做完。
    func testAnUnreadableScopeKeepsTheCheckpointAndResumes() async throws {
        let run = try await makeRun("art-scope-fails", songs: (0..<7).map { song($0, album: "Dock \($0)") })
        try writeCheckpoint(run, artworkTargetIDs: nil)
        VisibleSongIDPager.batchSize = 3
        VisibleSongIDPager.failsReadAt = { $0 >= 3 }
        let service = launch(run)
        defer { service.cancel() }
        service.resumePendingScrape(in: run.library)
        await service.waitUntilScrapeIdle()
        XCTAssertNil(service.lastCompletion)
        XCTAssertTrue(service.hasPendingScrape)
        let saved = try run.savedCheckpoint()
        XCTAssertEqual(saved.nextSongIndex, 7)
        XCTAssertNil(saved.artworkTargetIDs)

        VisibleSongIDPager.failsReadAt = nil
        VisibleSongIDPager.batchSize = LibraryScale.maxMaterializedRows
        service.resumePendingScrape(in: run.library)
        await service.waitUntilScrapeIdle()
        XCTAssertEqual(service.lastCompletion?.artworkTotalCount, 8, "seven albums and one artist")
        XCTAssertEqual(service.lastCompletion?.artworkUnavailableCount, 8)
        XCTAssertFalse(service.hasPendingScrape)
    }

    /// 系统打断:停下之后数目不再变,目标都在断点里;期间没有新的分项计数,断点文件不重写。重新打开接着做,总数不差。
    func testAnInterruptedPhaseStopsAtOnceAndResumesWithTheSameTargets() async throws {
        let run = try await makeRun("art-interrupted", songs: (0..<400).map { song($0, album: "Dock \($0)") })
        try writeCheckpoint(run, artworkTargetIDs: nil)
        let first = launch(run)
        first.resumePendingScrape(in: run.library)
        try await wait("the artwork phase starts") { first.artworkProcessedCount >= 1 }
        let fileAtStart = try fileNumber(run.checkpointURL)
        try await wait("some albums are done") { first.artworkProcessedCount >= 45 }
        XCTAssertEqual(try fileNumber(run.checkpointURL), fileAtStart, "nothing in the checkpoint changed, so it is not rewritten")

        first.cancelPreservingCheckpoint(reason: .backgroundTimeExpired)
        let stoppedAt = first.artworkProcessedCount
        XCTAssertLessThan(stoppedAt, 401, "fixture: stopped in the middle")
        XCTAssertEqual(first.artworkAvailableCount + first.artworkUnavailableCount, stoppedAt)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(first.artworkProcessedCount, stoppedAt, "a stopped phase counts nothing more")
        XCTAssertNil(first.lastCompletion)
        XCTAssertEqual(try run.savedCheckpoint().artworkTargetIDs?.count, 401)

        let second = launch(run)
        defer { second.cancel() }
        second.resumePendingScrape(in: run.library)
        await second.waitUntilScrapeIdle()
        XCTAssertEqual(second.lastCompletion?.artworkTotalCount, 401)
        XCTAssertEqual(second.lastCompletion?.artworkUnavailableCount, 401)
        XCTAssertFalse(FileManager.default.fileExists(atPath: run.checkpointURL.path))
    }

    /// 用户点停止:断点一起清掉,不报完成,数目不再变。
    func testStoppingThePhaseClearsTheCheckpoint() async throws {
        let run = try await makeRun("art-stopped", songs: (0..<400).map { song($0, album: "Dock \($0)") })
        try writeCheckpoint(run, artworkTargetIDs: nil)
        let service = launch(run)
        service.resumePendingScrape(in: run.library)
        try await wait("some albums are done") { service.artworkProcessedCount >= 5 }
        service.cancel()
        let stoppedAt = service.artworkProcessedCount
        XCTAssertLessThan(stoppedAt, 401, "fixture: stopped in the middle")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(service.artworkProcessedCount, stoppedAt)
        XCTAssertNil(service.lastCompletion)
        XCTAssertFalse(service.hasPendingScrape)
        XCTAssertFalse(FileManager.default.fileExists(atPath: run.checkpointURL.path))
    }

    /// 每次原子写都换一个新文件,号码跟着变。
    private func fileNumber(_ url: URL) throws -> NSNumber {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)
    }

    // MARK: 大曲库

    /// 整库挑目标、再一页一页取出来:核对和目录里的一张不差、先后不变。不联网,曲库是现造的;不走逐张搜封面那一段。
    /// 平常 5,001 首;量大曲库时:
    ///   TEST_RUNNER_PRIMUSE_HARNESS_SONGS=200000 xcodebuild test … -only-testing:PrimuseTests/ArtworkPhaseScopeTests/testArtworkTargetsAtScale
    /// 每张专辑几首用 TEST_RUNNER_PRIMUSE_HARNESS_SONGS_PER_ALBUM(平常 10;给 1 就是一首一张的最坏情况)。
    /// 用时、占用、主线程间隔只打印(`ARTWORK_SCOPE` 那一行)、不设线:Debug 与模拟器上的数不能当成用户的。
    func testArtworkTargetsAtScale() async throws {
        let environment = ProcessInfo.processInfo.environment
        let requested = Int(environment["PRIMUSE_HARNESS_SONGS"] ?? "") ?? 0
        let count = min(1_000_000, max(LibraryScale.maxMaterializedRows + 1, requested))
        let perAlbum = max(1, Int(environment["PRIMUSE_HARNESS_SONGS_PER_ALBUM"] ?? "") ?? 10)
        let library = makeLibrary()
        await library.waitForCatalogMirror()
        let host = try XCTUnwrap(library.catalogHost)
        for start in stride(from: 0, to: count, by: 2_000) {
            let rows = (start..<min(count, start + 2_000)).map { index -> Song in
                let number = index / perAlbum
                // 单号的专辑第一首带着封面。
                return song(
                    index, album: String(format: "Pier %07d", number), artist: "Crew \(number / 2)",
                    cover: number % 2 == 1 && index % perAlbum == 0 ? "/Music/pier.jpg" : nil, id: String(format: "%032x", index)
                )
            }
            let prepared = await library.prepareIncomingSongsOffMain(rows)
            library.addSongs(prepared, affectedSourceIDs: [Self.sourceA], mergeServerCatalogRows: false, indexMaintenance: .deferredIncremental)
            _ = await host.catchUpWithQueuedWrites()
        }
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        let expected = try await expectedTargets(of: library)

        let selection = await library.visibleMusicScrapeIDs(beside: directory.appendingPathComponent("scrape-checkpoint.json"))
        let list = try XCTUnwrap(selection)
        XCTAssertEqual(list.count, count)
        let load = ArtworkLoadWatch()
        let started = ContinuousClock.now
        let read = await MusicScraperService.artworkTargets(of: [], orSongIDs: list, in: library, includingCovered: false)
        let pickedAt = ContinuousClock.now
        let picking = load.lap()
        let picked = try XCTUnwrap(read)
        XCTAssertEqual(picked.count, expected.albums + expected.artists)
        var hasher = Hasher()
        for id in picked { hasher.combine(id) }
        XCTAssertEqual(hasher.finalize(), expected.hash, "every album without a cover and every artist once, in library order")

        _ = load.lap()
        let walkingAt = ContinuousClock.now
        var albums = 0, settled = 0
        for start in stride(from: 0, to: picked.count, by: MusicScraperService.artworkTargetPage) {
            let page = Array(picked[start..<min(picked.count, start + MusicScraperService.artworkTargetPage)])
            let batch = await MusicScraperService.artworkTargetBatch(page, in: library, overwriteCover: false, skipsCovered: true)
            let found = try XCTUnwrap(batch)
            albums += found.albums.count
            settled += found.available + found.unavailable
        }
        let walkedAt = ContinuousClock.now
        let walking = load.lap()
        load.stop()
        XCTAssertEqual(albums, expected.albums)
        XCTAssertEqual(settled, expected.artists)

        func ms(_ start: ContinuousClock.Instant, _ end: ContinuousClock.Instant) -> Int { Int((end - start) / .milliseconds(1)) }
        let line = "ARTWORK_SCOPE songs=\(count) perAlbum=\(perAlbum) albumTargets=\(expected.albums) artistTargets=\(expected.artists) "
            + "pick=\(ms(started, pickedAt))ms[\(picking)] walk=\(ms(walkingAt, walkedAt))ms[\(walking)]"
        plog(line)
        print(line)
    }

    /// 直接从目录算的答案:双号的专辑没有封面,艺人都没有图。
    private func expectedTargets(of library: MusicLibrary) async throws -> (albums: Int, artists: Int, hash: Int) {
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)
        return try await Task.detached {
            let page = LibraryScale.maxMaterializedRows
            var hasher = Hasher()
            var albums = 0
            let albumKeys = try catalog.albumKeys(visibleOnly: true).keys
            for start in stride(from: 0, to: albumKeys.count, by: page) {
                for album in try catalog.albums(keys: albumKeys[start..<min(albumKeys.count, start + page)]) {
                    // 「Pier 0000012 <mark>」
                    guard let number = Int(album.title.split(separator: " ")[1]), number % 2 == 0 else { continue }
                    hasher.combine("album:\(album.id)")
                    albums += 1
                }
            }
            let artistKeys = try catalog.artistKeys(visibleOnly: true).keys
            for start in stride(from: 0, to: artistKeys.count, by: page) {
                for artist in try catalog.artists(keys: artistKeys[start..<min(artistKeys.count, start + page)]) {
                    hasher.combine("artist:\(artist.id)")
                }
            }
            return (albums, artistKeys.count, hasher.finalize())
        }.value
    }
}

/// 一段一段地量:主线程上两次应声之间最长隔了多久,进程占用的起点、峰值和终点(同 `WholeLibraryScrapeTests` 里那一份)。
@MainActor
private final class ArtworkLoadWatch {
    private final class Peak: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes: UInt64 = 0
        private var stopped = false
        var isStopped: Bool { lock.withLock { stopped } }
        func note(_ now: UInt64) { lock.withLock { bytes = max(bytes, now) } }
        func take(restartingAt now: UInt64) -> UInt64 {
            lock.withLock {
                defer { bytes = now }
                return max(bytes, now)
            }
        }
        func stop() { lock.withLock { stopped = true } }
    }

    private let peak = Peak()
    private let timer = DispatchSource.makeTimerSource(queue: .main)
    private var lastAnswer = ContinuousClock.now
    private var longestGap = Duration.zero
    private var startBytes = ArtworkLoadWatch.footprint()

    init() {
        timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.answer() } }
        timer.activate()
        let peak = self.peak
        Thread.detachNewThread {
            while !peak.isStopped {
                peak.note(ArtworkLoadWatch.footprint())
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
    }

    private func answer() {
        let now = ContinuousClock.now
        longestGap = max(longestGap, now - lastAnswer)
        lastAnswer = now
    }

    /// 上一次到现在这一段的结果,并从现在起另算一段。
    func lap() -> String {
        answer()
        let now = Self.footprint()
        let top = peak.take(restartingAt: now)
        defer { (startBytes, longestGap) = (now, .zero) }
        func mb(_ bytes: UInt64) -> String { String(format: "%.1f", Double(bytes) / 1_048_576) }
        return "maxMainGap=\(Int(longestGap / .milliseconds(1)))ms footprintMB=\(mb(startBytes))/\(mb(top))/\(mb(now))"
    }

    func stop() {
        timer.cancel()
        peak.stop()
    }

    nonisolated private static func footprint() -> UInt64 { LibraryTestMemoryMeasurement.physFootprintBytes() ?? 0 }
}
