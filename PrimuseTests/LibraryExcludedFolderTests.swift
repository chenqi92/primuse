import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

/// 音乐源里的文件夹标成「不放进资料库」(#651):里面的歌从列表、计数、歌单、喜欢、搜索里消失,文件与曲库里的行都不动;
/// 改回来时歌单成员、喜欢、收听记录原样都在。只重判那个文件夹里的歌,曲库不冻,也不整库重建。
@MainActor
final class LibraryExcludedFolderTests: IncomingRowsTwinTestCase {
    private static let tapes = "/Music/Mixtape"
    private var taggedPaths: Set<String> = []

    override func setUp() async throws {
        try await super.setUp()
        SpokenWordStore.shared.updateFolderTagSources([
            MusicSource(id: Self.sourceA, name: "A", type: .smb), MusicSource(id: Self.sourceB, name: "B", type: .smb),
        ], pruningStaleTags: false)
    }

    override func tearDown() async throws {
        // 标签表是测试宿主里共用的那一份:用过的都去掉。
        for path in taggedPaths { SpokenWordStore.shared.setSpokenWordFolder(false, sourceID: Self.sourceA, path: path) }
        SpokenWordStore.shared.updateFolderTagSources([], pruningStaleTags: false)
        try await super.tearDown()
    }

    /// 只改标签,不告诉曲库(App 没开着时别的设备改的)。nil:去掉这个文件夹自己的标签。
    private func setTag(_ kind: ListeningContentKind?, _ path: String) {
        taggedPaths.insert(path)
        if let kind {
            SpokenWordStore.shared.setFolderKind(kind, sourceID: Self.sourceA, path: path)
        } else {
            SpokenWordStore.shared.setSpokenWordFolder(false, sourceID: Self.sourceA, path: path)
        }
    }

    private func tag(_ kind: ListeningContentKind?, _ path: String, in library: MusicLibrary, _ step: String) async {
        setTag(kind, path)
        library.refreshContentClassification()
        await assertShadowMatches(library, step)
    }

    /// 样例库:两个源都开着,`/Music/Mixtape` 里是第 5 到第 7 首。
    private func filledLibrary(_ prefix: String) async -> (library: MusicLibrary, songs: [Song]) {
        let songs = Self.fixture(prefix: prefix)
        let library = makeLibrary()
        library.addSongs(songs, affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "fixture")
        return (library, songs)
    }

    // MARK: - Gone from the library, and back

    func testSongsLeaveEveryListAndComeBackWithTheirPlaylistsLikesAndHistory() async throws {
        let (library, songs) = await filledLibrary("xf1")
        let blue = songs[0...3].map(\.id), tapes = songs[4...6].map(\.id)
        XCTAssertTrue(songs[4...6].allSatisfy { $0.filePath.hasPrefix(Self.tapes + "/") }, "fixture")
        let mixed = library.createPlaylist(name: "Mixed", songIDs: [blue[0]] + tapes)
        let onlyTapes = library.createPlaylist(name: "Only tapes", songIDs: tapes)
        let tapesFirst = library.createPlaylist(name: "Tapes first", songIDs: tapes + [blue[0]])
        let empty = library.createPlaylist(name: "Empty", songIDs: [])
        library.likeSongs([blue[1], tapes[0]])
        library.recordPlayback(of: tapes[1])
        await assertShadowMatches(library, "playlists")
        let before = modelPicture(library)
        let playlistsBefore = library.playlists.map(\.id)
        func searchFindsTheTapes() -> Bool { library.search(query: "Comp 1").contains { tapes.contains($0.id) } }
        let inSourceA = songs.filter { $0.sourceID == Self.sourceA }.count
        XCTAssertEqual(library.songCount(forPlaylist: mixed.id), 4)
        XCTAssertEqual(library.recentlyPlayedSongs().map(\.id), [tapes[1]])
        XCTAssertTrue(searchFindsTheTapes())

        await tag(.excluded, Self.tapes, in: library, "excluded")
        XCTAssertEqual(Set(library.visibleSongs.map(\.id)), Set(songs.map(\.id)).subtracting(tapes))
        XCTAssertTrue(Set(library.musicSongs.map(\.id)).isDisjoint(with: tapes))
        XCTAssertFalse(library.visibleAlbums.contains { $0.title == "Mixtape" })
        XCTAssertFalse(library.visibleArtists.contains { $0.name == "Artist 1" })
        XCTAssertFalse(searchFindsTheTapes())
        XCTAssertNil(library.visibleSong(id: tapes[0]))
        XCTAssertEqual(library.song(id: tapes[0])?.title, "Comp 1", "the player and the history still find it by id")
        XCTAssertEqual(library.visibleSongCount(forSourceID: Self.sourceA), inSourceA - tapes.count)
        XCTAssertEqual(library.exactSongCount(forSourceID: Self.sourceA), inSourceA, "scans compare against every row")
        XCTAssertEqual(library.excludedSongCountsBySourceID(), [Self.sourceA: tapes.count])
        // 歌单只列看得见的,成员一首不丢;整张都在文件夹里的歌单跟着藏起来,空歌单不算。
        XCTAssertEqual(library.songCount(forPlaylist: mixed.id), 1)
        XCTAssertEqual(library.songIDs(forPlaylist: mixed.id), [blue[0]] + tapes)
        XCTAssertFalse(library.playlists.contains { $0.id == onlyTapes.id })
        XCTAssertTrue(library.playlists.contains { $0.id == mixed.id })
        XCTAssertTrue(library.playlists.contains { $0.id == tapesFirst.id }, "one song that is still listed keeps the playlist")
        XCTAssertTrue(library.playlists.contains { $0.id == empty.id })
        XCTAssertEqual(library.songCount(forPlaylist: MusicLibrary.likedSongsPlaylistID), 1)
        XCTAssertTrue(library.isLiked(songID: tapes[0]))
        XCTAssertEqual(library.recentlyPlayedSongs(), [])

        await tag(nil, Self.tapes, in: library, "back")
        XCTAssertEqual(modelPicture(library), before)
        XCTAssertEqual(library.playlists.map(\.id), playlistsBefore)
        XCTAssertEqual(library.songCount(forPlaylist: mixed.id), 4)
        XCTAssertEqual(library.songCount(forPlaylist: onlyTapes.id), tapes.count)
        XCTAssertEqual(library.songCount(forPlaylist: MusicLibrary.likedSongsPlaylistID), 2)
        XCTAssertEqual(library.recentlyPlayedSongs().map(\.id), [tapes[1]])
        XCTAssertEqual(library.visibleSongCount(forSourceID: Self.sourceA), inSourceA)
        XCTAssertTrue(searchFindsTheTapes())
    }

    /// 停用的源与「不放进资料库」各管各的:停用再启用,不会把文件夹里的歌带回来。
    func testTurningTheSourceOffAndOnDoesNotBringTheFolderBack() async throws {
        let (library, songs) = await filledLibrary("xf2")
        let tapes = songs[4...6].map(\.id)
        await tag(.excluded, Self.tapes, in: library, "excluded")
        library.updateDisabledSourceIDs([Self.sourceA])
        await assertShadowMatches(library, "source off")
        XCTAssertEqual(library.visibleSongCount(forSourceID: Self.sourceA), 0)
        library.updateDisabledSourceIDs([])
        await assertShadowMatches(library, "source on")
        XCTAssertNil(library.visibleSong(id: tapes[0]))
        XCTAssertNotNil(library.visibleSong(id: songs[0].id))
        XCTAssertTrue(Set(library.visibleSongs.map(\.id)).isDisjoint(with: tapes))
    }

    /// 之后扫描进这个文件夹的歌照样入库、不列出来;里面另外标成音乐的子文件夹照旧在资料库里。
    func testSongsScannedIntoTheFolderStayOutUnlessTheirOwnFolderIsTagged() async throws {
        let (library, songs) = await filledLibrary("xf3")
        let tapes = songs[4...6].map(\.id)
        let inSourceA = songs.filter { $0.sourceID == Self.sourceA }.count
        await tag(.excluded, Self.tapes, in: library, "excluded")
        let added = Self.row("xf3-new", "New Tape", album: "Side B", artist: "Artist 9", path: Self.tapes + "/Side B/4.flac")
        library.addSongs([added], affectedSourceIDs: [Self.sourceA], notifyRemovals: false, pruneMissingSongs: false)
        await assertShadowMatches(library, "scan")
        XCTAssertNotNil(library.storedSong(id: added.id))
        XCTAssertNil(library.visibleSong(id: added.id))
        XCTAssertEqual(library.exactSongCount(forSourceID: Self.sourceA), inSourceA + 1)
        XCTAssertEqual(library.visibleSongCount(forSourceID: Self.sourceA), inSourceA - tapes.count)

        await tag(.music, Self.tapes + "/Side B", in: library, "own tag")
        XCTAssertNotNil(library.visibleSong(id: added.id))
        XCTAssertNil(library.visibleSong(id: tapes[0]))
        XCTAssertEqual(library.visibleSongCount(forSourceID: Self.sourceA), inSourceA - tapes.count + 1)
    }

    // MARK: - What a tag change costs

    func testEveryTagChangeLooksAtTheFolderOnlyAndNeverFreezesReaders() async throws {
        let (library, songs) = await filledLibrary("xf4")
        let mirror = try XCTUnwrap(library.catalogHost?.mirror)
        let catalog = try XCTUnwrap(mirror.readableCatalog)
        let generation = try catalog.groupingGeneration()
        let before = mirror.statistics
        for (index, kind) in [ListeningContentKind.excluded, .podcast, .spokenWord, nil].enumerated() {
            await tag(kind, Self.tapes, in: library, "change \(index)")
            XCTAssertEqual(mirror.statistics.folderTagPasses, before.folderTagPasses + index + 1)
        }
        XCTAssertEqual(mirror.statistics.groupingRebuilds, before.groupingRebuilds)
        XCTAssertEqual(mirror.statistics.frozenReads, before.frozenReads)
        XCTAssertEqual(mirror.statistics.unreadableSpells, before.unreadableSpells)
        XCTAssertFalse(mirror.readsAreFrozen)
        XCTAssertEqual(try catalog.groupingGeneration(), generation)
        XCTAssertNotNil(library.visibleSong(id: songs[4].id))
    }

    /// 扫描、补读标签每提交一批,都在主线程上把新旧两行逐首归类、数各源的歌数:拿路径比标签,一个文件夹只比一次,不是每首比好几遍。
    func testACommitMatchesEachFolderOnceInsteadOfEverySongSeveralTimes() async throws {
        func rows(_ prefix: String, in folder: String) -> [Song] {
            (0..<600).map { index in
                Self.row("\(prefix)-\(index)", "Track \(index)", album: "Set \(index / 12)", artist: "Ada",
                         path: "\(folder)/Set \(index / 12)/\(index % 12 + 1).flac")
            }
        }
        let library = makeLibrary()
        let known = rows("xf9", in: Self.tapes)
        library.addSongs(known, affectedSourceIDs: [Self.sourceA])
        await assertShadowMatches(library, "fixture")
        await tag(.excluded, Self.tapes, in: library, "excluded")

        // 补读完标签的原有行,加上新扫到的:一半也在那个文件夹里。
        let read = known.map { song -> Song in
            var song = song
            song.genre = "Jazz"
            return song
        }
        let added = rows("xf9-in", in: Self.tapes + "/New") + rows("xf9-out", in: "/Music/Ada")
        let (delta, matches) = SpokenWordFolderMatches.during {
            library.capturePrePersistSongChangeDelta(upserts: read + added, deletingIDs: [], renaming: [:])
        }
        XCTAssertLessThanOrEqual(matches, 150, "1,800 songs lie in 150 folders")
        XCTAssertGreaterThanOrEqual(matches, 100, "100 of them are new")
        XCTAssertEqual(delta.sourceCounts.totals[Self.sourceA], 1_200)
        XCTAssertEqual(delta.sourceCounts.excluded[Self.sourceA], 600)
        XCTAssertEqual(delta.sourceCounts.playable[Self.sourceA], 600)
        XCTAssertTrue(delta.structuralMembership)
    }

    /// 主线程外读歌的途中停用了一个源、又把一个文件夹标出去:读完回来再筛一遍。什么都没换过就不再逐首问。
    func testRowsReadInTheBackgroundAreFilteredAgainOnlyWhenSomethingWasHiddenMeanwhile() async throws {
        let (library, songs) = await filledLibrary("xf10")
        let ids = songs.map(\.id)
        let read = Task { await library.visibleSongsOffTheMain(ids: ids) }
        await Task.yield()
        library.updateDisabledSourceIDs([Self.sourceB])
        let readMeanwhile = await read.value
        XCTAssertEqual(readMeanwhile?.map(\.id), songs.filter { $0.sourceID == Self.sourceA }.map(\.id))
        library.updateDisabledSourceIDs([])

        let before = library.songVisibility
        XCTAssertEqual(library.stillVisible(songs, asked: before).map(\.id), ids)
        await tag(.excluded, Self.tapes, in: library, "excluded")
        let shown = library.stillVisible(songs, asked: before)
        XCTAssertEqual(Set(ids).subtracting(shown.map(\.id)), Set(songs[4...6].map(\.id)))
        let current = library.songVisibility
        let unchanged = SpokenWordFolderMatches.during { library.stillVisible(songs, asked: current) }
        XCTAssertEqual(unchanged.value.map(\.id), ids, "already filtered while reading")
        XCTAssertEqual(unchanged.matches, 0)
    }

    /// 重开 App:文件夹还在外面,不用再判一遍;App 没开着时改的标签,打开后只看那个文件夹。
    func testARelaunchKeepsTheFolderOutAndAppliesATagChangedMeanwhile() async throws {
        let songs = Self.fixture(prefix: "xf5")
        let tapes = songs[4...6].map(\.id)
        let storage = try await fixtureDirectory("xf5", songs: songs) { library in
            setTag(.excluded, Self.tapes)
            library.refreshContentClassification()
        }

        let relaunched = await launch(try copyOfDirectory(storage, "xf5-same"))
        await relaunched.waitForCatalogMirror()
        let unchanged = try XCTUnwrap(relaunched.catalogHost?.mirror.statistics)
        XCTAssertEqual(unchanged.groupingRebuilds, 0)
        XCTAssertEqual(unchanged.folderTagPasses, 0)
        XCTAssertNil(relaunched.visibleSong(id: tapes[0]))
        XCTAssertNotNil(relaunched.visibleSong(id: songs[0].id))

        setTag(nil, Self.tapes)
        let later = await launch(try copyOfDirectory(storage, "xf5-later"))
        await later.waitForCatalogMirror()
        let caughtUp = try XCTUnwrap(later.catalogHost?.mirror.statistics)
        XCTAssertEqual(caughtUp.groupingRebuilds, 0)
        XCTAssertEqual(caughtUp.folderTagPasses, 1)
        XCTAssertNotNil(later.visibleSong(id: tapes[0]))
    }

    /// 补读标签跳过这个文件夹:选批不选它、剩余数不数它;放回资料库之后照常轮到。
    func testTagReadingPassesTheFolderByUntilItIsBack() async throws {
        let bare = (0..<30).map { index in
            Song(id: "xf7-bare-\(index)", title: "bare \(index)", duration: 0, fileFormat: .mp3,
                 filePath: "\(index < 10 ? Self.tapes : "/Bare")/bare \(index).mp3", sourceID: Self.sourceA)
        }
        let hidden = Set(bare.prefix(10).map(\.id)), others = Set(bare.dropFirst(10).map(\.id))
        let library = makeLibrary()
        library.addSongs(Self.fixture(prefix: "xf7") + bare, affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "fixture")
        await tag(.excluded, Self.tapes, in: library, "excluded")

        let state = directory.appendingPathComponent("backfill", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let service = stoppingAtTeardown(MetadataBackfillService(
            library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { [Self.sourceA] }, storageDirectory: state
        ))
        defer { service.stop() }
        let deadline = ContinuousClock.now + .seconds(10)
        while !service.maintenance.isReady, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let picked = Set(await service.pickNextBatchOffMain(limit: 200, allowedSourceIDs: nil).map(\.id))
        XCTAssertTrue(picked.isSuperset(of: others))
        XCTAssertTrue(picked.isDisjoint(with: hidden))
        await service.refreshStatusSnapshotOffMain()
        let remaining = service.remainingCount(forSource: Self.sourceA)

        await tag(nil, Self.tapes, in: library, "back")
        let later = Set(await service.pickNextBatchOffMain(limit: 200, allowedSourceIDs: nil).map(\.id))
        XCTAssertTrue(later.isSuperset(of: hidden))
        await service.refreshStatusSnapshotOffMain()
        XCTAssertGreaterThanOrEqual(service.remainingCount(forSource: Self.sourceA), remaining + hidden.count)
    }

    /// 查重不看这个文件夹:看不见的那一份不列进重复里,更不会被当成多余的一份删掉。
    func testTheDuplicateCheckLeavesTheFolderAlone() async throws {
        let library = makeLibrary()
        let copies = ["/Music/One/kite.flac", "/Music/Two/kite.flac", Self.tapes + "/kite.flac"].enumerated().map { index, path in
            Self.row("xf8-\(index)", "Paper Kite", album: "Kites", artist: "Ada", path: path)
        }
        library.addSongs(copies, affectedSourceIDs: [Self.sourceA])
        await assertShadowMatches(library, "fixture")
        let reader = try XCTUnwrap(library.catalogHost?.reader)
        func groupedIDs() async throws -> [Set<String>] {
            let scope = try await reader.read { try $0.everythingListed() }
            return try await DuplicateCatalogScan.detect(reader: reader, scope: scope).map { Set($0.songs.map(\.id)) }
        }
        let before = try await groupedIDs()
        XCTAssertEqual(before, [Set(copies.map(\.id))])
        await tag(.excluded, Self.tapes, in: library, "excluded")
        let after = try await groupedIDs()
        XCTAssertEqual(after, [Set(copies.prefix(2).map(\.id))])
    }

    // MARK: - The files page

    func testTheFilesPageStillListsTheFilesAndPlaysTheFolder() async throws {
        let (library, songs) = await filledLibrary("xf6")
        let tapes = songs[4...6].map(\.id)
        await tag(.excluded, Self.tapes, in: library, "excluded")
        let model = SourceFilesModel(sourceID: Self.sourceA)
        model.refresh(library: library, countsFolders: true)
        let listing = SourceFileBrowserPolicy.listing(of: (1...3).map {
            SourceFileBrowserPolicy.Entry(
                name: "\($0).flac", path: "\(Self.tapes)/\($0).flac", isDirectory: false, size: 1, modifiedDate: nil
            )
        })
        _ = model.listed(listing, at: Self.tapes, library: library)
        let deadline = ContinuousClock.now + .seconds(10)
        while !(model.isLoaded && model.countsAnswered) || model.songs(atPath: Self.tapes + "/1.flac").isEmpty,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.folderCount(Self.tapes) ?? 0, 0)
        XCTAssertEqual(model.folderCount("/Music/Ada"), 4)
        XCTAssertEqual(model.songs(atPath: Self.tapes + "/1.flac").map(\.id), [tapes[0]], "the file keeps its song")
        let own = await model.queue(underFolder: Self.tapes, isExcluded: true, library: library)
        XCTAssertEqual(own?.map(\.id), tapes)
        let above = await model.queue(underFolder: "/Music", library: library)
        XCTAssertTrue(Set(try XCTUnwrap(above).map(\.id)).isDisjoint(with: tapes), "playing the folder above leaves it out")
    }

    // MARK: - Smaller pieces

    private static let samples = SpokenWordFolderRules(
        folderTags: [sourceA: ["/Samples": .excluded]],
        sources: [LibraryFolderSourceDescriptor(source: MusicSource(id: sourceA, name: "A", type: .smb))]
    )

    /// 原来那首没了时歌单换成哪一首:资料库里看得见的优先;它自己就在这种文件夹里的,跟住文件夹里的同一首。
    func testAPlaylistFollowsACopyInTheLibraryFirstAndAnExcludedSongInsideItsFolder() {
        func kite(_ id: String, _ path: String) -> Song {
            Song(id: id, title: "Paper Kite", albumTitle: "Kites", artistName: "Ada", trackNumber: 1, duration: 200,
                 fileFormat: .flac, filePath: path, sourceID: Self.sourceA)
        }
        let visibility = LibrarySongVisibility(exclusions: Self.samples)
        let hidden = kite("hidden", "/Samples/old/kite.flac"), shown = kite("shown", "/Music/old/kite.flac")
        let hiddenCopy = kite("hidden-copy", "/Samples/new/kite.flac"), shownCopy = kite("shown-copy", "/Music/new/kite.flac")
        func replacement(for song: Song, among copies: [Song]) -> String? {
            MusicLibrary.siblingReplacements(for: [song], among: copies, visibility: visibility)[song.id]
        }
        XCTAssertEqual(replacement(for: shown, among: [hiddenCopy, shownCopy]), "shown-copy")
        XCTAssertNil(replacement(for: shown, among: [hiddenCopy]), "a playlist never moves to a song nobody can see")
        XCTAssertEqual(replacement(for: hidden, among: [hiddenCopy, shownCopy]), "shown-copy")
        XCTAssertEqual(replacement(for: hidden, among: [hiddenCopy]), "hidden-copy")
    }

    /// 入库的一批按增量记每源的歌数时,「不放进资料库」的另记一份,进出文件夹两边都对得上。
    func testSourceCountsFollowSongsIntoAndOutOfTheFolder() {
        let inside = Self.row("in", "In", album: nil, artist: nil, path: "/Samples/in.flac")
        let outside = Self.row("out", "Out", album: nil, artist: nil, path: "/Music/out.flac")
        let added = SourceCountDelta.make(
            upserts: [inside, outside], previousRows: [nil, nil], removedRows: [], hasRenames: false, hasExclusions: false,
            disabled: [], exclusions: Self.samples
        )
        XCTAssertTrue(added.isKnown)
        XCTAssertEqual(added.totals, [Self.sourceA: 2])
        XCTAssertEqual(added.playable, [Self.sourceA: 1])
        XCTAssertEqual(added.excluded, [Self.sourceA: 1])

        var movedOut = inside
        movedOut.filePath = "/Music/in.flac"
        let moved = SourceCountDelta.make(
            upserts: [movedOut], previousRows: [inside], removedRows: [], hasRenames: false, hasExclusions: false,
            disabled: [], exclusions: Self.samples
        )
        XCTAssertEqual(moved.totals[Self.sourceA, default: 0], 0)
        XCTAssertEqual(moved.playable[Self.sourceA], 1)
        XCTAssertEqual(moved.excluded[Self.sourceA], -1)

        let onlyInside = SourceCountDelta.unknown(upserts: [inside], disabled: [], exclusions: Self.samples)
        XCTAssertEqual(onlyInside.gainedPlayable, [], "a source with nothing to show is not offered for playing")
    }

    /// 搜索:藏着的歌照旧在索引里,命中里去掉它们再截条数,不会把看得见的挤掉;没有这种歌时只取一次。
    func testHiddenSearchHitsDoNotCrowdOutTheRest() {
        let ranked = (0..<900).map { "s\($0)" }
        let windows = OSAllocatedUnfairLock(initialState: [Int]())
        func hits(limit: Int, hiding hidden: (@Sendable ([String]) -> Set<String>)?) -> [String] {
            LibrarySearchIndex.shownHits(limit: limit, hiding: hidden) { count in
                windows.withLock { $0.append(count) }
                return Array(ranked.prefix(count))
            }
        }
        let firstHidden = Set(ranked.prefix(300))
        XCTAssertEqual(hits(limit: 10, hiding: { firstHidden.intersection($0) }), Array(ranked[300..<310]))
        XCTAssertEqual(windows.withLock { $0 }, [10, 80, 640], "wider windows, never the whole index at once")
        windows.withLock { $0 = [] }
        XCTAssertEqual(hits(limit: 10, hiding: nil), Array(ranked.prefix(10)))
        XCTAssertEqual(windows.withLock { $0 }, [10])
        XCTAssertEqual(hits(limit: 10, hiding: { Set($0) }), [], "nothing left to show")
    }

    /// 上报与统计看的是它本来是什么:从文件页放的歌照旧上报,书照旧不上报。
    func testScrobblingTreatsAnExcludedSongAsWhatItIs() {
        let inputs = SpokenWordClassificationInputs(folderRules: Self.samples)
        func reports(_ path: String, inLibrary: Bool) -> Bool? {
            let song = Self.row("s", "S", album: nil, artist: "Ada", path: path, genre: nil)
            let content = ScrobbleEntry.Content(sourceID: song.sourceID, filePath: path, genre: nil, serverLibraryID: nil)
            let entry = ScrobbleEntry(songID: "s", title: "S", artist: "Ada", startedAt: 1, content: content)
            return ScrobbleService.reportability(of: entry, song: inLibrary ? song : nil, inputs: inputs)
        }
        for inLibrary in [true, false] {
            XCTAssertEqual(reports("/Samples/loop.flac", inLibrary: inLibrary), true)
            XCTAssertEqual(reports("/Samples/chapter.m4b", inLibrary: inLibrary), false)
        }
    }
}
