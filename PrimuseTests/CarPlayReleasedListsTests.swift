import Foundation
#if os(iOS) && targetEnvironment(simulator)
import MediaPlayer
#endif
import PrimuseKit
import XCTest
@testable import Primuse

#if os(iOS)
@MainActor
struct CarPlayTestHistory {
    private let originalLibrary = PlayHistoryStore.shared.library

    func finishReading(_ library: MusicLibrary) async {
        await library.waitForCatalogMirror()
        let history = PlayHistoryStore.shared
        guard history.library === library else { return }
        await history.waitForClassificationRecovery()
        if history.library === library { history.library = originalLibrary }
    }
}
#endif

/// C2:歌曲模型不在内存里时车机的列表(专辑、歌曲 A–Z、喜欢的专辑、环境音、有声书架与本机播客的歌)、首页各块、
/// 文件夹里的歌与搜索从曲库目录答 —— 成员、先后、每一项与模型在内存里时相同,不装模型、不读整库数组;答不出时是 nil
/// (车机摆「正在准备」),不是空列表,目录能读之后收到重建的信号、答案与内存里的相同;一次都没装过模型的启动也一样。
@MainActor
final class CarPlayReleasedListsTests: LibraryReadyCatalogFixture {
    #if os(iOS)
    /// MV 那份夹具,再加:标题只差大小写、数字大小的歌与专辑(两种比较的排法不同)、两首没有专辑的歌(加入时间相同,
    /// 一首带服务端时间)、带服务端专辑加入时间的专辑、启用源里的一档本机播客、第二段环境音、第二本书。
    static func carPlayFixture(prefix: String) -> [Song] {
        var songs = catalogFixture(prefix: prefix)
        func add(_ id: String, _ title: String, album: String?, artist: String, path: String, genre: String = "Pop",
                 format: AudioFormat = .flac, track: Int = 1, added: TimeInterval) -> Int {
            var song = Song(
                id: "\(prefix)-\(id)", title: title, albumTitle: album, artistName: artist, albumArtistName: nil,
                trackNumber: track, discNumber: 1, duration: 150 + Double(songs.count), fileFormat: format,
                filePath: path, sourceID: sourceA, genre: genre, year: 2019, coverArtFileName: nil
            )
            song.dateAdded = Date(timeIntervalSince1970: 1_700_300_000 + added)
            songs.append(song)
            return songs.count - 1
        }
        _ = add("num-2", "Track 2", album: "Album 2", artist: "Nina", path: "/Music/Nina/Album 2/1.flac", added: 10)
        let ten = add("num-10", "Track 10", album: "Album 10", artist: "Nina", path: "/Music/Nina/Album 10/1.flac", added: 10)
        songs[ten].serverAlbumDateAdded = Date(timeIntervalSince1970: 1_700_400_000)
        _ = add("num-2b", "track 2", album: "album 2", artist: "Omar", path: "/Music/Omar/album 2/1.flac", added: 20)
        let zulu = add("single-z", "Zulu Single", album: nil, artist: "Pia", path: "/Music/Singles/zulu.flac", added: 30)
        songs[zulu].serverDateAdded = Date(timeIntervalSince1970: 1_700_350_000)
        _ = add("single-e", "Echo Single", album: nil, artist: "Pia", path: "/Music/Singles/echo.flac", added: 30)
        for episode in 1...2 {
            _ = add("lpod-\(episode)", "Talk \(episode)", album: "Daily Talk", artist: "Quinn",
                    path: "/Podcasts/Daily/\(episode).mp3", genre: "Podcast", format: .mp3, track: episode, added: 40)
        }
        _ = add("waves", "Waves", album: "Sleep", artist: "Nature", path: "/Ambient/waves.flac", genre: "White Noise", added: 50)
        for chapter in 1...2 {
            _ = add("story2-\(chapter)", "Part \(chapter)", album: "Second Story", artist: "Teller",
                    path: "/Books/Second Story/\(chapter).m4b", genre: "Audiobook", format: .m4a, track: chapter, added: 60)
        }
        return songs
    }

    private func likes(_ name: String, _ library: MusicLibrary) -> LibraryFavoritesStore {
        let likes = LibraryFavoritesStore(fileURL: directory.appendingPathComponent("\(name)-likes.json"))
        for title in ["Hits Collection", "Blue Room", "Album 2"] {
            guard let album = library.visibleAlbums.first(where: { $0.title == title }) else {
                XCTFail("no album \(title)")
                continue
            }
            likes.setLiked(true, album: album)
        }
        return likes
    }

    private func albumPicture(_ albums: [Album]?) -> [String]? {
        albums?.map { "\($0.id)|\($0.title)|\($0.artistName ?? "-")" }
    }

    private func songPicture(_ songs: [Song]?) -> [String]? {
        songs?.map { "\($0.id)|\($0.title)" }
    }

    /// 书架上各本书(或各档节目)的全部章节 id,排好序。
    private func chapterPicture(_ shelf: CarPlaySpokenWordShelf?) -> [String]? {
        shelf?.books.flatMap { $0.items.map(\.id) }.sorted()
    }

    /// 书架上的书与各自的章节,按先后。
    private func bookPicture(_ shelf: CarPlaySpokenWordShelf?) -> [String]? {
        shelf?.books.flatMap { book in book.items.map { "\(book.id)|\($0.id)" } }
    }

    /// 六份列表此刻的答案(ids 与标题,按先后);nil 是此刻答不出。
    private func pictures(_ lists: CarPlayCatalogLists, _ library: MusicLibrary, likes: LibraryFavoritesStore) -> [String: [String]?] {
        [
            "albums": albumPicture(lists.albumsByTitle(in: library)),
            "songs": songPicture(lists.songsByTitle(in: library)),
            "liked": albumPicture(lists.likedAlbums(in: library, favorites: likes)),
            "ambient": songPicture(lists.ambient(limit: 500, in: library)),
            "books": chapterPicture(lists.spokenWordShelf(.books, in: library)),
            "podcasts": chapterPicture(lists.spokenWordShelf(.localPodcasts, in: library)),
        ]
    }

    /// 基准答案并核对 `CarPlayCatalogLists` 从目录给出的列表与之完全一致。
    private func loadedPictures(
        _ lists: CarPlayCatalogLists, _ library: MusicLibrary, likes: LibraryFavoritesStore
    ) async throws -> [String: [String]?] {
        let byTitle: (String, String) -> Bool = { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let expected: [String: [String]?] = [
            "albums": albumPicture(CarPlayListSelection.firstSorted(library.visibleAlbums, limit: 500) {
                byTitle($0.title, $1.title)
            }),
            "songs": songPicture(CarPlayListSelection.firstSorted(library.musicSongs, limit: 500) {
                byTitle($0.title, $1.title)
            }),
            "liked": albumPicture(Array(likes.likedAlbums(in: library.visibleAlbums).prefix(500))),
            "ambient": songPicture(Array(library.ambientSongs.prefix(500))),
            "books": library.spokenWordSongs.map(\.id).sorted(),
            "podcasts": library.localPodcastSongs.map(\.id).sorted(),
        ]
        try await assertAnswers(lists, library, likes: likes, expected: expected, "loaded")
        for (name, value) in expected { XCTAssertFalse(value?.isEmpty ?? true, "the fixture fills \(name)") }
        XCTAssertGreaterThan(expected["liked"]??.count ?? 0, 2, "the cross-source album and the album-only artist's album are liked")
        return expected
    }

    private func assertAnswers(
        _ lists: CarPlayCatalogLists, _ library: MusicLibrary, likes: LibraryFavoritesStore,
        expected: [String: [String]?], _ step: String
    ) async throws {
        try await waitUntil("\(step): every list answers", timeout: .seconds(20)) {
            !self.pictures(lists, library, likes: likes).values.contains { $0 == nil }
        }
        let answers = pictures(lists, library, likes: likes)
        for name in expected.keys.sorted() { XCTAssertEqual(answers[name], expected[name], "\(step): \(name)") }
    }

    // MARK: Home

    /// 每一种块都有的布局:捷径(钉住的歌单)、歌单、专辑(3 张,与「查看全部」)、最近添加(歌与专辑两种)、排行、
    /// 最近播放、为你推荐、电台,和一块自定义内容(歌、专辑、歌单、一首不在库里的歌)。
    private static func homeConfiguration(prefix: String, playlistID: String, albumID: String) -> CarPlayLayoutConfiguration {
        func block(_ kind: CarPlayLayoutBlockKind, limit: Int, _ change: (inout CarPlayLayoutBlock) -> Void = { _ in }) -> CarPlayLayoutBlock {
            var block = CarPlayLayoutBlock(id: "c2." + kind.rawValue + ".\(limit)", kind: kind)
            block.itemLimit = limit
            change(&block)
            return block
        }
        var configuration = CarPlayLayoutConfiguration()
        configuration.pinnedPlaylistIDs = [playlistID]
        configuration.blocks = [
            block(.shortcuts, limit: 6),
            block(.playlists, limit: 6),
            block(.albums, limit: 3),
            block(.recentlyAdded, limit: 8) { $0.recentlyAddedGrouping = .songs },
            block(.recentlyAdded, limit: 7) { $0.recentlyAddedGrouping = .albums },
            block(.ranking, limit: 6),
            block(.recentlyPlayed, limit: 6),
            block(.forYou, limit: 6),
            block(.radio, limit: 6),
            block(.custom, limit: 10) {
                $0.usesCustomContent = true
                $0.items = [
                    CarPlayLayoutItem(id: "i1", kind: .song, targetID: "\(prefix)-comp-2", title: "Comp 2"),
                    CarPlayLayoutItem(id: "i2", kind: .album, targetID: albumID, title: "Blue Room"),
                    CarPlayLayoutItem(id: "i3", kind: .playlist, targetID: playlistID, title: "Kept"),
                    CarPlayLayoutItem(id: "i4", kind: .song, targetID: "\(prefix)-gone", title: "Gone"),
                    CarPlayLayoutItem(id: "i5", kind: .song, targetID: "\(prefix)-blueb-1", title: "Hidden source"),
                ]
            },
        ]
        return configuration
    }

    /// 首页各块(和专辑、最近添加两块的「查看全部」)里每一项:id、字、图标、封面、能不能点、点了去哪。
    private func homePicture(_ snapshot: CarPlayEditorCatalog.Snapshot, _ configuration: CarPlayLayoutConfiguration) -> [String] {
        func describe(_ blocks: [CarPlayHomeBlock]) -> [String] {
            blocks.flatMap { block in
                ["block \(block.id)"] + block.items.map { item in
                    "\(item.id)|\(item.title)|\(item.subtitle ?? "-")|\(item.symbol)|\(item.artwork?.cacheIdentity ?? "-")"
                        + "|\(item.enabled)|\(item.target)"
                }
            }
        }
        let seeAll = configuration.blocks.filter { [.albums, .recentlyAdded].contains($0.kind) }.map { block in
            var block = block
            block.itemLimit = max(block.itemLimit, CarPlayHomeCatalog.listLimit)
            return block
        }
        return describe(snapshot.blocks(for: configuration)) + describe(snapshot.blocks(seeAll, in: configuration))
    }

    /// 模型在内存里时首页那份投影(`refresh` 的输入、`project`),播放历史换成给定的几次。
    private func loadedHome(_ library: MusicLibrary, history: [HomeListeningEvent]) -> CarPlayEditorCatalog.Snapshot {
        var input = CarPlayEditorCatalog.memoryInput(
            library, wanted: [.forYou, .recentlyPlayed], now: Date(), intelligentOrder: [],
            recentIDs: library.recentlyPlayedSongs(limit: 60).map(\.id), intents: []
        )
        input.history = history
        input.historyCandidates = [:]
        return CarPlayEditorCatalog.project(input)
    }

    private func catalogHome(
        _ library: MusicLibrary, _ configuration: CarPlayLayoutConfiguration, history: [HomeListeningEvent],
        forYou: [CarPlayHomeItem], home: CarPlayHomeCatalog = CarPlayHomeCatalog()
    ) async -> CarPlayEditorCatalog.Snapshot? {
        var request = CarPlayEditorCatalog.catalogRequest(
            library, configuration: configuration, recentSongs: library.recentlyPlayedSongs(limit: 60), intents: [], forYou: forYou
        )
        request.history = history
        request.historyCandidates = [:]
        return await home.snapshot(request, library: library)
    }

    /// 排行要的几次播放:两首各播几次(一首在停用的源里,排不上),一首只播一次。
    private func history(_ prefix: String) -> [HomeListeningEvent] {
        let now = Date()
        return [("blue-2", 3), ("comp-1", 2), ("num-10", 1), ("blueb-2", 4), ("rain", 2)].flatMap { id, plays in
            (0..<plays).map { offset in
                HomeListeningEvent(songID: "\(prefix)-\(id)", playedAt: now.addingTimeInterval(-Double(offset + 1) * 600),
                                   listenedSeconds: 120)
            }
        }
    }

    private func smallState(_ library: MusicLibrary, prefix: String) -> Playlist {
        let kept = library.createPlaylist(name: "Kept", songIDs: ["\(prefix)-blue-1", "\(prefix)-blueb-1", "\(prefix)-num-2"])
        library.setLiked(songID: "\(prefix)-comp-3", isLiked: true, propagatesServerMutation: false)
        for id in ["comp-2", "blue-3", "book-1", "num-2b"] { library.recordPlayback(of: "\(prefix)-\(id)") }
        return kept
    }

    // MARK: Tests

    #if targetEnvironment(simulator)
    func testCarPlayResumesPlayingAudioInBothDirections() async throws {
        let prefix = UUID().uuidString
        let folder = try XCTUnwrap(directory)
        let audio = try OfflineAudioFixture.writeWAV(to: folder.appendingPathComponent("excerpt.wav"),
                                                     seconds: 75, sampleRate: 22_050, channels: 1)
        let source = MusicSource(id: Self.sourceA, name: "Local", type: .local)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in
            LocalFileSource(sourceID: source.id, basePath: folder)
        })
        let tracks = try (0..<4).map { index in
            let name = "track-\(index).wav"
            try FileManager.default.copyItem(at: audio, to: folder.appendingPathComponent(name))
            return Song(id: "\(prefix)-\(index)", title: "Part \(index % 2 + 1)",
                        albumTitle: index < 2 ? "Journey" : "Story", artistName: "River",
                        trackNumber: index % 2 + 1, duration: 75, fileFormat: .wav,
                        filePath: name, sourceID: source.id, genre: index < 2 ? "Pop" : "Audiobook")
        }
        let testHistory = CarPlayTestHistory()
        let (library, _) = try makeLaunchedTwin(prefix, songs: tracks)
        await library.waitForCatalogMirror()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: prefix))
        let settings = PlaybackSettingsStore(defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil))
        settings.prewarmQueueCount = 0
        settings.skipLeadingSilenceEnabled = false
        settings.skipTrailingSilenceEnabled = false
        settings.audioCacheEnabled = false
        let store = MusicSessionMemoryStore(defaults: defaults, url: folder.appendingPathComponent("music.json"))
        let remote = TestMediaRemoteClient()
        let player = AudioPlayerService(sourceManager: manager, library: library, playbackSettings: settings,
                                        playbackSessionStore: PlaybackSessionStore(url: folder.appendingPathComponent("session.json")),
                                        musicSessionMemoryStore: store, mediaRemote: remote)
        player.audioEngine.setVolume(0, persist: false)
        addTeardownBlock { @MainActor in
            await store.waitForPendingPersistence()
            await testHistory.finishReading(library)
        }
        let history = PlayHistoryStore.shared.isRecordingSuspended
        let scrobbling = ScrobbleService.shared.isSuspended
        let modes = ListeningPlayModeStore.shared.ledger
        let car = CarPlaySettingsStore.shared
        let oldLayout = car.configuration
        car.configuration.musicTransport.forward = .skip(15)
        car.configuration.audiobookTransport.backward = .skip(30)
        PlayHistoryStore.shared.isRecordingSuspended = true
        ScrobbleService.shared.isSuspended = true
        defer {
            player.stop()
            XCTAssertNil(player.playbackSessionPersistence.drain().failureDescription)
            car.configuration = oldLayout
            NotificationCenter.default.post(name: .primuseCarPlaySceneDidDisconnect, object: nil)
            for song in tracks.suffix(2) { SpokenWordStore.shared.clearPosition(forSongID: song.id) }
            ListeningPlayModeStore.shared.update { $0 = modes }
            PlayHistoryStore.shared.isRecordingSuspended = history
            ScrobbleService.shared.isSuspended = scrobbling
            defaults.removePersistentDomain(forName: prefix)
        }

        func expectPlaying(_ index: Int, from time: Double) async throws {
            try await waitUntil(tracks[index].id, timeout: .seconds(12)) {
                player.currentSong?.id == tracks[index].id && player.audioEngine.isActuallyPlaying &&
                    player.currentTime > time + 0.1 && (player.audioEngine.currentTime ?? 0) > time
            }
            XCTAssertEqual(player.currentTime, time, accuracy: 2)
            XCTAssertEqual(try XCTUnwrap(player.audioEngine.currentTime), time, accuracy: 2)
        }
        let lists = CarPlayCatalogLists()
        NotificationCenter.default.post(name: .primuseCarPlaySceneDidConnect, object: nil)
        try await waitUntil("Vehicle connected") { player.isCarPlayConnected && remote.skipBackwardHandler != nil }
        try await waitUntil("Book available") { lists.spokenWordShelf(.books, in: library) != nil }
        try player.playbackSessionStore.save(.init(
            queueSongIDs: tracks.prefix(2).map(\.id), currentSongID: tracks[1].id, currentIndex: 1,
            currentTime: 9, duration: 75, wasPlaying: true, shuffleEnabled: false,
            shuffledIndices: [], shufflePosition: 0, repeatMode: .off, isAtTrackEnd: false
        ))
        await player.restorePlaybackSessionIfAvailable(startupSourceIDs: [source.id])
        let resumedAt = PlaybackSessionRestorationPolicy.remembersMusicPositionOnLaunch() ? 9.0 : 0
        XCTAssertEqual(remote.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, resumedAt)
        XCTAssertEqual(remote.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        XCTAssertEqual(remote.availability?.skipForward, true)
        player.resume()
        try await expectPlaying(1, from: resumedAt)
        try await waitUntil("CarPlay clock is running at the restored position") {
            (remote.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double ?? 0) > resumedAt
                && (remote.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double ?? 0) > 0
        }
        XCTAssertEqual(remote.availability?.nextTrack, false)
        XCTAssertEqual(remote.skipForwardInterval, 15)
        player.seek(to: 15, startPlaying: true)
        try await expectPlaying(1, from: 15)
        await player.play(queue: Array(tracks.suffix(2)), startingAt: 1, startsAtChosenSong: true)
        try await expectPlaying(3, from: 0)
        player.seek(to: 31, startPlaying: true)
        try await expectPlaying(3, from: 31)

        let restored = await player.resumeCarPlayMusic()
        XCTAssertTrue(restored)
        try await expectPlaying(1, from: 15)
        XCTAssertEqual(player.queue.map(\.id), tracks.prefix(2).map(\.id))
        let entry = CarPlayListeningShortcuts.entry(.spokenWord, library: library, player: player, lists: lists)
        guard case .shelf(let id, false) = entry?.destination else { return XCTFail("Missing saved book") }
        let resolved = await SpokenWordCatalogShelf.resolveBookSongs(id: id, preferred: .books, in: library)
        let book = try XCTUnwrap(resolved)
        let index = try XCTUnwrap(SpokenWordBookSupport.prepareStart(of: book.book, songs: book.songs, from: nil))
        XCTAssertEqual(try XCTUnwrap(book.book.resumeItem?.position), 31, accuracy: 2)
        await player.play(queue: book.songs, startingAt: index, startsAtChosenSong: true)
        try await expectPlaying(3, from: 31)
        XCTAssertEqual(remote.skipBackwardInterval, 30)
        XCTAssertEqual(remote.skipBackwardHandler?(nil), .success)
        await player.seekTask?.value
        try await expectPlaying(3, from: 1)
        car.configuration.audiobookTransport.backward = .track
        try await waitUntil("Previous file enabled") { remote.availability?.previousTrack == true }
        XCTAssertEqual(player.handleRemotePreviousTrackCommand(), .success)
        try await expectPlaying(2, from: 0)
    }
    #endif

    func testQuickPlayLocalPodcastUsesTheEpisodeWithProgress() async throws {
        let prefix = UUID().uuidString
        let all = Self.carPlayFixture(prefix: prefix)
        let history = CarPlayTestHistory()
        let (library, _) = try makeLaunchedTwin(prefix, songs: all)
        addTeardownBlock { @MainActor in await history.finishReading(library) }
        await library.waitForCatalogMirror()
        let lists = CarPlayCatalogLists()
        let player = AudioPlayerService(library: library)
        try await waitUntil("Podcasts ready") { lists.spokenWordShelf(.localPodcasts, in: library) != nil }
        let episodes = all.filter { $0.id.hasPrefix(prefix + "-lpod-") }
        defer { for episode in episodes { SpokenWordStore.shared.clearPosition(forSongID: episode.id) } }
        XCTAssertEqual(episodes.count, 2)
        for episode in episodes {
            SpokenWordStore.shared.rememberPosition(37, duration: episode.duration, forSongID: episode.id)
            let entry = CarPlayListeningShortcuts.entry(.podcast, library: library, player: player, lists: lists)
            guard case .shelf(_, true) = entry?.destination else { return XCTFail("Missing local episode") }
            let item = try XCTUnwrap(entry?.item)
            XCTAssertTrue(item.subtitle?.contains(episode.title) == true)
            XCTAssertEqual(CarPlayHomeContent.artworkSongIDs(try XCTUnwrap(item.artwork), library: library), [episode.id])
        }
    }

    func testCarPlayMusicAndBookResumeBothWaysWithoutReplacingTheSavedPlaylistWithASingle() async throws {
        let prefix = UUID().uuidString
        let all = Self.carPlayFixture(prefix: prefix)
        let testHistory = CarPlayTestHistory()
        let (library, _) = try makeLaunchedTwin(prefix, songs: all)
        addTeardownBlock { @MainActor in await testHistory.finishReading(library) }
        await library.waitForCatalogMirror()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: prefix))
        let store = MusicSessionMemoryStore(defaults: defaults, url: directory.appendingPathComponent("songs.json"))
        let player = AudioPlayerService(
            library: library, playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("resume.json")),
            musicSessionMemoryStore: store, activateAudioSession: { _ in XCTFail("Expected a paused restore") }
        )
        let chapters = all.filter { $0.id.hasPrefix(prefix + "-story2-") }
        let songs = try ["num-2", "num-10", "num-2b"].map { suffix in
            try XCTUnwrap(all.first { $0.id == prefix + "-" + suffix })
        }
        let chapter = try XCTUnwrap(chapters.last)
        let lists = CarPlayCatalogLists()
        func entry(_ space: ListeningSpace) -> CarPlayListeningShortcuts.Entry? {
            CarPlayListeningShortcuts.entry(space, library: library, player: player, lists: lists)
        }
        defer {
            player.stop()
            XCTAssertNil(player.playbackSessionPersistence.drain().failureDescription)
            for song in chapters { SpokenWordStore.shared.clearPosition(forSongID: song.id) }
            defaults.removePersistentDomain(forName: prefix)
        }
        try await waitUntil("Shelf ready") { lists.spokenWordShelf(.books, in: library) != nil }
        player.setQueue(songs, startAt: 1)
        player.currentSong = songs[1]
        XCTAssertEqual(entry(.music)?.item.artwork?.cacheIdentity, CarPlayContentArtwork.song(songs[1]).cacheIdentity)
        player.currentTime = 47
        player.setQueue(chapters, startAt: 1)
        player.currentSong = chapter
        player.currentItemIsSpokenWord = true
        player.duration = chapter.duration
        player.currentTime = 91
        guard case .music = entry(.music)?.destination else { return XCTFail("Music queue not available") }
        XCTAssertEqual(entry(.music)?.item.artwork?.cacheIdentity, CarPlayContentArtwork.song(songs[1]).cacheIdentity)
        let bookCover = try XCTUnwrap(entry(.spokenWord)?.item.artwork)
        XCTAssertEqual(CarPlayHomeContent.artworkSongIDs(bookCover, library: library), [chapters[0].id])
        let resumed = await player.resumeCarPlayMusic(startPlayback: false)
        XCTAssertTrue(resumed)
        XCTAssertEqual(player.queue.map(\.id), songs.map(\.id))
        XCTAssertEqual(player.currentIndex, 1)
        XCTAssertEqual(player.currentTime, 47, accuracy: 0.1)
        guard case .shelf(let id, false) = entry(.spokenWord)?.destination else { return XCTFail("Missing book progress") }
        XCTAssertEqual(entry(.spokenWord)?.item.artwork?.cacheIdentity, bookCover.cacheIdentity)
        let match = await SpokenWordCatalogShelf.resolveBookSongs(id: id, preferred: .books, in: library)
        let found = try XCTUnwrap(match)
        XCTAssertEqual(found.book.resumeItemID, chapter.id)
        XCTAssertEqual(try XCTUnwrap(found.book.resumeItem?.position), 91, accuracy: 0.1)

        player.setQueue([songs[0]], startAt: 0)
        player.currentSong = songs[0]
        player.currentTime = 28
        player.setQueue(chapters, startAt: 0)
        player.currentSong = chapters[0]
        XCTAssertEqual(entry(.music)?.item.artwork?.cacheIdentity, CarPlayContentArtwork.song(songs[0]).cacheIdentity)
        let single = await player.resumeCarPlayMusic(startPlayback: false)
        XCTAssertTrue(single)
        XCTAssertEqual(player.currentSong?.id, songs[0].id)
        XCTAssertEqual(player.currentTime, 28, accuracy: 0.1)
        XCTAssertEqual(store.memory?.snapshot.queueSongIDs, songs.map(\.id))
        XCTAssertEqual(store.memory?.snapshot.currentTime, 47)
        await store.waitForPendingPersistence()
        let reopened = MusicSessionMemoryStore(defaults: defaults, url: directory.appendingPathComponent("songs.json"))
        await reopened.waitForStartupResumeTarget()
        XCTAssertEqual(reopened.carPlaySingle?.snapshot.currentTime, 28)
        reopened.removeSongs(withIDs: [songs[0].id])
        XCTAssertNil(reopened.carPlaySingle)
        XCTAssertEqual(reopened.memory?.snapshot.currentSongID, songs[1].id)
        await reopened.waitForPendingPersistence()
    }

    func testCarPlayListsHomeFoldersAndSearchFromTheCatalogEqualTheModel() async throws {
        let prefix = "c2-lists"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.carPlayFixture(prefix: prefix))
        let kept = smallState(library, prefix: prefix)
        await assertShadowMatches(library, "fixture")
        let likes = likes(prefix, library)
        let lists = CarPlayCatalogLists()
        let expected = try await loadedPictures(lists, library, likes: likes)
        let loadedSongs = (lists.songsByTitle(in: library), bookPicture(lists.spokenWordShelf(.books, in: library)),
                           bookPicture(lists.spokenWordShelf(.localPodcasts, in: library)), lists.ambient(limit: 500, in: library))

        // 首页:内存里那份投影,「为你推荐」记下的那一批按它重排与投影里的相同。
        let blueRoom = try XCTUnwrap(library.visibleAlbums.first { $0.title == "Blue Room" })
        let configuration = Self.homeConfiguration(prefix: prefix, playlistID: kept.id, albumID: blueRoom.id)
        XCTAssertEqual(configuration.blocks.last?.items.count, 5, "every custom item is kept")
        let history = history(prefix)
        let loadedHome = loadedHome(library, history: history)
        XCTAssertFalse(loadedHome.recent.isEmpty || loadedHome.recentAlbums.isEmpty || loadedHome.ranking.isEmpty
                       || loadedHome.recentlyPlayed.isEmpty || loadedHome.forYou.isEmpty, "every live block has items")
        let carry = CarPlayEditorCatalog.ForYouCarry(day: 1, snapshot: loadedHome)
        XCTAssertEqual(carry.items(intelligentOrder: []).map { "\($0.id)|\($0.target)" },
                       loadedHome.forYou.map { "\($0.id)|\($0.target)" }, "the carried pick re-sorts like the projection")
        let reversed = Array(carry.localIDs.reversed().prefix(2))
        let projected = CarPlayEditorCatalog.project(CarPlayEditorCatalog.memoryInput(
            library, wanted: [.forYou], now: Date(), intelligentOrder: reversed, recentIDs: [], intents: []
        ))
        XCTAssertEqual(carry.items(intelligentOrder: reversed).map { "\($0.id)|\($0.target)" },
                       projected.forYou.map { "\($0.id)|\($0.target)" }, "a new intelligent order")
        let picked = MusicDiscoveryEngine.dailyRecommendations(
            from: MusicDiscoveryEngine.RecommendationSnapshot(
                songs: library.musicSongs, recentSongs: library.recentlyPlayedSongs(limit: 12),
                historyEntries: PlayHistoryStore.shared.musicEntries, now: Date(),
                libraryRevision: library.musicSongsRevision, excludedSongIDs: library.dislikedSongIDs
            ).makeInput(), limit: 12
        ).map(\.song)
        let held = CarPlayEditorCatalog.ForYouCarry(day: 1, songs: picked, names: library.artistNameConfiguration)
        XCTAssertEqual(homePicture(CarPlayEditorCatalog.Snapshot(forYou: held.items(intelligentOrder: [])), configuration),
                       homePicture(CarPlayEditorCatalog.Snapshot(forYou: loadedHome.forYou), configuration),
                       "the pick under a hold equals the projection's")
        let expectedHome = homePicture(loadedHome, configuration)
        // 播放历史换了(只剩前三次)时内存里的排行。
        var lessHistory = loadedHome
        do {
            var input = CarPlayEditorCatalog.memoryInput(library, wanted: [], now: Date(), intelligentOrder: [], recentIDs: [], intents: [])
            input.history = Array(history.prefix(3))
            lessHistory.ranking = CarPlayEditorCatalog.project(input).ranking
        }
        XCTAssertNotEqual(lessHistory.ranking.map(\.id), loadedHome.ranking.map(\.id), "the shorter history ranks differently")

        // 文件夹:内存里的索引与歌。
        let memoryIndex = LibraryHubPinsReleasedTests.memoryFolderIndex(library)
        let leaf = try XCTUnwrap(memoryIndex.nodeID(containingSongID: "\(prefix)-blue-1"))
        let root = try XCTUnwrap(memoryIndex.sourceNodes.first?.id)
        var expectedFolders: [String: [String]] = [:]
        for (name, node) in [("leaf", leaf), ("root", root)] {
            for scope in [LibraryFolderSongScope.direct, .descendants] {
                expectedFolders["\(name) \(scope)"] = memoryIndex.songIDs(in: node, scope: scope)
                    .compactMap { library.unobservedVisibleSong(id: $0) }.sorted(by: CarPlayFolderLibrary.playOrder).map(\.id)
            }
        }
        XCTAssertFalse(expectedFolders["root descendants"]?.isEmpty ?? true)

        // 搜索:同一个索引,内存里的快照。
        let searchIndex = LibrarySearchIndex(storageDirectory: directory.appendingPathComponent("\(prefix)-search", isDirectory: true))
        await searchIndex.applyChanges(upserts: library.songs, deletingIDs: [], generation: LibrarySearchIndex.persistLibraryChangePending())
        let queries = ["blue", "track", "Rain", "chapter", "co", "nina", "single", "zz-none"]
        var expectedSearch: [String: [String]] = [:]
        for query in queries {
            expectedSearch[query] = await CarPlaySearchMatches.songs(matching: query, in: library, index: searchIndex).map(\.id)
        }
        XCTAssertFalse(expectedSearch["blue"]?.isEmpty ?? true)
        XCTAssertFalse(expectedSearch["chapter"]?.isEmpty ?? true, "CarPlay search includes books")

        let before = try await releaseForReal(library)
        let fresh = CarPlayCatalogLists()
        XCTAssertNil(fresh.albumsByTitle(in: library), "released, first ask: pending, not an empty list")
        try await assertAnswers(fresh, library, likes: likes, expected: expected, "released")
        XCTAssertEqual(fresh.songsByTitle(in: library), loadedSongs.0, "the songs themselves (queue entries)")
        XCTAssertEqual(bookPicture(fresh.spokenWordShelf(.books, in: library)), loadedSongs.1, "the books and their chapters")
        XCTAssertEqual(bookPicture(fresh.spokenWordShelf(.localPodcasts, in: library)), loadedSongs.2)
        XCTAssertEqual(fresh.ambient(limit: 500, in: library), loadedSongs.3)
        XCTAssertNil(fresh.ambient(limit: 1, in: library), "another limit is another list (pending)")
        try await waitUntil("released: one ambient sound") { fresh.ambient(limit: 1, in: library)?.count == 1 }

        let home = CarPlayHomeCatalog()
        let releasedHome = await catalogHome(library, configuration, history: history,
                                             forYou: carry.items(intelligentOrder: []), home: home)
        XCTAssertEqual(homePicture(try XCTUnwrap(releasedHome, "released: the home answers"), configuration), expectedHome,
                       "released: every home block and its see-all list")
        let again = await catalogHome(library, configuration, history: Array(history.prefix(3)),
                                      forYou: carry.items(intelligentOrder: []), home: home)
        XCTAssertEqual(again.map { homePicture($0, configuration) }, homePicture(lessHistory, configuration),
                       "a new play history re-ranks with the remembered album and recently added parts")

        let catalogIndex = try await LibraryHubPinsReleasedTests.catalogFolderIndex(library)
        let reader = try XCTUnwrap(library.readableCatalogReader)
        for (name, node) in [("leaf", leaf), ("root", root)] {
            for scope in [LibraryFolderSongScope.direct, .descendants] {
                let songs = try await CarPlayFolderLibrary.catalogSongs(in: node, scope: scope, index: catalogIndex, reader: reader)
                XCTAssertEqual(songs.map(\.id), expectedFolders["\(name) \(scope)"], "released: folder \(name) \(scope)")
            }
        }
        for query in queries {
            let songs = await CarPlaySearchMatches.songs(matching: query, in: library, index: searchIndex)
            XCTAssertEqual(songs.map(\.id), expectedSearch[query], "released: search \(query)")
        }
        assertNoLoadAndNoArrayRead(library, since: before, "released")
    }

    func testDetailListsReadTracksOutsideTheMainThread() async throws {
        let prefix = "carplay-detail"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.catalogFixture(prefix: prefix))
        await assertShadowMatches(library, prefix)
        let album = try XCTUnwrap(library.visibleAlbums.first { $0.title == "Hits Collection" })
        let artist = try XCTUnwrap(library.visibleAlbumArtists.first { $0.name == "Various Artists" })
        let expected = library.artistSongs(artist.id).filter { !library.nonMusicSongIDs.contains($0.id) }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }.map(\.id)
        let tracks = library.albumSongs(album.id).map(\.id)
        XCTAssertFalse(expected.isEmpty)
        XCTAssertFalse(tracks.isEmpty)
        let lists = CarPlayCatalogLists()
        XCTAssertNil(lists.artistSongs(artist.id, in: library))
        XCTAssertNil(lists.albumSongs(album.id, in: library))
        try await waitUntil("album and album-only artist") {
            lists.artistSongs(artist.id, in: library)?.map(\.id) == expected
                && lists.albumSongs(album.id, in: library)?.map(\.id) == tracks
        }
        await library.updateDisabledSourceIDsInBackground([Self.sourceA, Self.sourceB])
        await library.waitForCatalogMirror()
        try await waitUntil("disabled sources disappear from mounted templates") {
            lists.artistSongs(artist.id, in: library)?.isEmpty == true && lists.albumSongs(album.id, in: library)?.isEmpty == true
        }
    }

    /// 车机的「我喜欢」照手机歌单页选的排序列:没选过时最近喜欢的在前,置顶的在最前;改成歌单顺序、按标题时跟着换,
    /// 与歌单页对同一份歌排出的先后相同。模型放掉之后从目录答,先后不变。
    func testCarPlayLikedSongsFollowThePhonePlaylistOrder() async throws {
        let prefix = "c2-liked-order"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.carPlayFixture(prefix: prefix))
        let liked = ["num-2", "comp-1", "blue-1", "single-z"].map { "\(prefix)-\($0)" }
        for id in liked { library.setLiked(songID: id, isLiked: true, propagatesServerMutation: false) }
        await assertShadowMatches(library, "fixture")
        let likedID = MusicLibrary.likedSongsPlaylistID
        XCTAssertEqual(library.playlistMemberIDs(likedID), liked, "a new like goes to the end")
        let suite = "carplay-liked-order-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = PlaylistSongSortOrderPreference.storageKey(for: likedID, isLikedSongs: true)
        let lists = CarPlayCatalogLists()
        func phoneOrder() -> [String] {
            library.playlistDisplayOrder(likedID, defaults: defaults)
                .arranged(library.playlistSongs(likedID), pinned: library.pinnedSongIDs(forPlaylist: likedID)).map(\.id)
        }
        func assertCarPlay(_ lists: CarPlayCatalogLists, _ expected: [String], _ step: String) async throws {
            try await waitUntil("\(step): CarPlay lists the phone's order") {
                lists.playlistSongs(likedID, in: library, defaults: defaults)?.map(\.id) == expected
            }
        }

        let newestFirst = Array(liked.reversed())
        XCTAssertEqual(phoneOrder(), newestFirst, "unset: the newest likes first")
        try await assertCarPlay(lists, newestFirst, "unset")
        XCTAssertTrue(library.pinSongs([liked[1]], inPlaylist: likedID))
        let pinned = [liked[1], liked[3], liked[2], liked[0]]
        XCTAssertEqual(phoneOrder(), pinned, "the pinned song on top, the rest newest first")
        try await assertCarPlay(lists, pinned, "pinned")
        defaults.set("", forKey: key)
        XCTAssertEqual(phoneOrder(), [liked[1], liked[0], liked[2], liked[3]], "playlist order")
        try await assertCarPlay(lists, phoneOrder(), "playlist order")
        defaults.set(LibrarySongSortOrder.title.rawValue, forKey: key)
        XCTAssertEqual(phoneOrder(), [liked[1], liked[2], liked[0], liked[3]], "by title, the pinned song still on top")
        try await assertCarPlay(lists, phoneOrder(), "by title")

        defaults.removeObject(forKey: key)
        let before = try await releaseForReal(library)
        let fresh = CarPlayCatalogLists()
        XCTAssertNil(fresh.playlistSongs(likedID, in: library, defaults: defaults), "released, first ask: pending, not empty")
        try await assertCarPlay(fresh, pinned, "released")
        assertNoLoadAndNoArrayRead(library, since: before, "released")
    }

    /// 这次启动没装模型:各份列表、首页、文件夹从目录答,与装过模型的那个库的答案相同,一直没装。
    func testANeverLoadedLaunchAnswersCarPlayFromTheCatalog() async throws {
        let prefix = "c2-unloaded"
        let songs = Self.carPlayFixture(prefix: prefix)
        let (source, storage) = try makeLaunchedTwin(prefix, songs: songs)
        _ = source.createPlaylist(name: "Kept", songIDs: [songs[0].id, songs[4].id, songs[7].id])
        source.setLiked(songID: songs[1].id, isLiked: true, propagatesServerMutation: false)
        source.recordPlayback(of: songs[2].id)
        await assertShadowMatches(source, "\(prefix) fixture")
        let likes = likes(prefix, source)
        let expected = try await loadedPictures(CarPlayCatalogLists(), source, likes: likes)
        let playlistID = try XCTUnwrap(source.playlists.first { $0.name == "Kept" }?.id)
        let configuration = Self.homeConfiguration(
            prefix: prefix, playlistID: playlistID,
            albumID: try XCTUnwrap(source.visibleAlbums.first { $0.title == "Blue Room" }).id
        )
        let history = history(prefix)
        let loadedHome = loadedHome(source, history: history)
        let carry = CarPlayEditorCatalog.ForYouCarry(day: 1, snapshot: loadedHome)
        let memoryIndex = LibraryHubPinsReleasedTests.memoryFolderIndex(source)
        let root = try XCTUnwrap(memoryIndex.sourceNodes.first?.id)
        let expectedRoot = memoryIndex.songIDs(in: root, scope: .descendants)
            .compactMap { source.unobservedVisibleSong(id: $0) }.sorted(by: CarPlayFolderLibrary.playOrder).map(\.id)
        source.markPortableSnapshotDirtyForTesting()
        guard case .success = await source.persistNowAndWait(materializePortableSnapshot: true) else {
            throw XCTSkip("the fixture did not persist")
        }
        await source.waitForCatalogMirror()
        await source.stopCatalogMirror()

        let library = await launch(try copyOfDirectory(storage, "\(prefix)-launch"), unloaded: true)
        try await waitUntilUsable(library)
        try await waitUntil("catalog readable") { library.readableCatalogReader != nil }
        XCTAssertTrue(library.isUsable, "CarPlay builds its root once usable")
        let stats = TwinBaseline()
        try await assertAnswers(CarPlayCatalogLists(), library, likes: likes, expected: expected, "never loaded")
        let releasedHome = await catalogHome(library, configuration, history: history, forYou: carry.items(intelligentOrder: []))
        XCTAssertEqual(homePicture(try XCTUnwrap(releasedHome), configuration), homePicture(loadedHome, configuration),
                       "never loaded: every home block")
        let catalogIndex = try await LibraryHubPinsReleasedTests.catalogFolderIndex(library)
        let rootSongs = try await CarPlayFolderLibrary.catalogSongs(
            in: root, scope: .descendants, index: catalogIndex, reader: try XCTUnwrap(library.readableCatalogReader)
        )
        XCTAssertEqual(rootSongs.map(\.id), expectedRoot, "never loaded: the whole source folder")
        assertNoLoadAndNoArrayRead(library, since: stats, "a launch that never loaded the model")
    }

    /// 目录读不了:每份列表、首页、文件夹里的歌都答不出(nil),不是空的;目录能读之后车机收到重建的信号,答案与内存里的相同。
    func testWhileTheCatalogCannotAnswerNothingIsShownAsEmptyAndTheAnswersFollow() async throws {
        let prefix = "c2-stuck"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.carPlayFixture(prefix: prefix))
        let kept = smallState(library, prefix: prefix)
        await assertShadowMatches(library, "fixture")
        let likes = likes(prefix, library)
        let expected = try await loadedPictures(CarPlayCatalogLists(), library, likes: likes)
        let configuration = Self.homeConfiguration(prefix: prefix, playlistID: kept.id, albumID: "")
        let index = LibraryHubPinsReleasedTests.memoryFolderIndex(library)
        let leaf = try XCTUnwrap(index.nodeID(containingSongID: "\(prefix)-blue-1"))

        let revisions = try XCTUnwrap(library.catalogHost?.revisions)
        revisions.setReadable(false)
        defer { revisions.setReadable(true) }
        let lists = CarPlayCatalogLists()
        for (name, value) in pictures(lists, library, likes: likes) { XCTAssertNil(value, "cannot answer: \(name) is nil, not empty") }
        let home = await catalogHome(library, configuration, history: [], forYou: [])
        XCTAssertNil(home, "cannot answer: no home snapshot (the last one stays)")
        let unavailable = LibraryCatalogReader(catalog: { nil })
        do {
            _ = try await CarPlayFolderLibrary.catalogSongs(in: leaf, scope: .descendants, index: index, reader: unavailable)
            XCTFail("cannot answer: a folder is not played as empty")
        } catch {}
        let search = await CarPlaySearchMatches.songs(matching: "blue", in: library)
        XCTAssertTrue(search.isEmpty, "no catalog: no results, and no whole-library read")

        let signal = lists.revision
        revisions.setReadable(true)
        try await waitUntil("CarPlay is told to rebuild") { lists.revision != signal }
        try await assertAnswers(lists, library, likes: likes, expected: expected, "readable again")
        // 车机断开(或内存吃紧)时记着的答案放掉:再问时先是「答不出」,读完与内存里的相同。
        lists.forgetAnswers()
        XCTAssertNil(lists.albumsByTitle(in: library), "forgotten: pending again, not empty")
        try await assertAnswers(lists, library, likes: likes, expected: expected, "after forgetting")
    }

    /// 有声书章节合计超过 5,000 时,排在后面的书照样在车机书架上、在听的照样进「继续收听」,与手机书架是同一份书;
    /// 进度变了下一次问就跟上,不必等目录重读。
    func testCarPlayBookShelfMatchesThePhoneShelfPastFiveThousandChapters() async throws {
        let prefix = "c2-long-shelf"
        var songs = Self.carPlayFixture(prefix: prefix)
        let insertAt = try XCTUnwrap(songs.firstIndex { $0.id == "\(prefix)-story2-1" })
        let chapterCount = LibraryScale.maxMaterializedRows + 1
        songs.insert(contentsOf: (1...chapterCount).map { chapter -> Song in
            var song = Song(
                id: "\(prefix)-long-\(chapter)", title: "Chapter \(chapter)", albumTitle: "Long Saga", artistName: "Teller",
                albumArtistName: nil, trackNumber: chapter, discNumber: 1, duration: 600, fileFormat: .m4a,
                filePath: "/Books/Long Saga/\(chapter).m4b", sourceID: Self.sourceA, genre: "Audiobook", year: 2019,
                coverArtFileName: nil
            )
            song.dateAdded = Date(timeIntervalSince1970: 1_700_300_055)
            return song
        }, at: insertAt)
        let (library, _) = try makeLaunchedTwin(prefix, songs: songs)
        await library.waitForCatalogMirror()
        let store = SpokenWordStore(storeURL: directory.appendingPathComponent("\(prefix)-progress.json"))
        store.rememberPosition(300, duration: 900, forSongID: "\(prefix)-story2-2")

        let lists = CarPlayCatalogLists()
        try await waitUntil("the car's shelf answers", timeout: .seconds(30)) {
            lists.spokenWordShelf(.books, in: library, store: store) != nil
        }
        let shelf = try XCTUnwrap(lists.spokenWordShelf(.books, in: library, store: store))
        let phoneBooks = await SpokenWordCatalogShelf.books(.books, in: library, store: store)
        XCTAssertEqual(shelf.books.map(\.id).sorted(), try XCTUnwrap(phoneBooks).map(\.id).sorted(), "the phone's books")
        let story = try XCTUnwrap(shelf.books.first { $0.items.contains { $0.id == "\(prefix)-story2-2" } },
                                  "the book after the long one is on the shelf")
        let saga = try XCTUnwrap(shelf.books.first { $0.items.contains { $0.id == "\(prefix)-long-1" } })
        XCTAssertEqual(saga.items.count, chapterCount, "every chapter of the long book")
        let sections = SpokenWordCarPlayShelfPolicy.sections(from: shelf.books, limit: 24)
        XCTAssertEqual(sections.first?.section, .continueListening)
        XCTAssertEqual(sections.first?.books.map(\.id), [story.id], "the book in progress leads")

        store.rememberPosition(300, duration: 600, forSongID: "\(prefix)-long-\(chapterCount)")
        let updated = try XCTUnwrap(lists.spokenWordShelf(.books, in: library, store: store))
        XCTAssertEqual(SpokenWordCarPlayShelfPolicy.sections(from: updated.books, limit: 24).first?.books.map(\.id).sorted(),
                       [story.id, saga.id].sorted(), "new progress shows on the next ask")
    }
    #endif
}
