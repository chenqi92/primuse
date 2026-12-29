#if os(iOS)
@preconcurrency import CarPlay
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// 手机上改 CarPlay 正在播放页最下面那一排:五颗摆满(默认就满)时点一颗直接换成别的,存下来、能撤销,
/// 车机那边下一次刷新按钮就照新的摆;专注播放下照样能改,一键换回标准后出现。
@MainActor
final class CarPlayNowPlayingButtonsEditingTests: XCTestCase {
    func testReplacingAButtonInTheFullRowPersistsUndoesAndReachesTheCar() throws {
        let suite = "CarPlayButtonsEditing.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = CarPlayEditorModel(settings: CarPlaySettingsStore(defaults: defaults))
        XCTAssertEqual(model.configuration.editableNowPlayingButtons(isSpokenWord: false).count,
                       CarPlayLayoutConfiguration.maximumNowPlayingButtonCount, "the default row is already full")

        model.change { $0.replaceNowPlayingButton(.audioBitRate, with: .audioBadge, isSpokenWord: false) }
        model.flush()
        let expected: [CarPlayNowPlayingAction] = [.shuffle, .repeatMode, .like, .audioQuality, .audioBadge]
        XCTAssertEqual(CarPlaySettingsStore(defaults: defaults).configuration.nowPlayingButtons(isSpokenWord: false), expected)
        XCTAssertNil(model.configuration.customSpokenWordButtons, "the spoken word row is saved separately")
        model.undo()
        XCTAssertEqual(model.configuration.nowPlayingButtons(isSpokenWord: false).last, .audioBitRate)
        model.redo()
        model.flush()

        // 车机读的是共用的设置:换上去以后刷新一次,第五颗就是音质标识。
        let settings = CarPlaySettingsStore.shared
        let player = AppServices.shared.playerService
        let original = settings.configuration
        let originalSong = player.currentSong
        let originalPlan = player.activeTranscodePlan
        let delegate = CarPlaySceneDelegate()
        defer {
            player.currentSong = originalSong
            player.activeTranscodePlan = originalPlan
            settings.configuration = original
            delegate.refreshNowPlayingButtons()
        }
        player.currentSong = Song(id: "carplay-buttons-editing", title: "晨间公路", artistName: "纸船乐队",
                                  fileFormat: .flac, filePath: "fixture.flac", sourceID: "fixture",
                                  bitRate: 2_304, sampleRate: 96_000, bitDepth: 24)
        player.activeTranscodePlan = .original
        settings.configuration = CarPlayLayoutConfiguration()
        delegate.refreshNowPlayingButtons()
        func png(_ button: CPNowPlayingButton?) -> Data? { (button as? CPNowPlayingImageButton)?.image?.pngData() }
        let bitRateImage = png(delegate.makeNowPlayingButton(.audioBitRate))
        XCTAssertEqual(png(CPNowPlayingTemplate.shared.nowPlayingButtons.last), bitRateImage)

        settings.configuration = model.configuration
        delegate.refreshNowPlayingButtons()
        XCTAssertEqual(CPNowPlayingTemplate.shared.nowPlayingButtons.count, expected.count)
        XCTAssertEqual(png(CPNowPlayingTemplate.shared.nowPlayingButtons.last), png(delegate.makeNowPlayingButton(.audioBadge)))
        XCTAssertNotEqual(png(CPNowPlayingTemplate.shared.nowPlayingButtons.last), bitRateImage)
    }

    func testQuickPlayKeepsSpaceOrderAndPinsSeparateAndShowsActivePlayback() throws {
        let suite = "CarPlayShortcuts.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = CarPlaySettingsStore(defaults: defaults)
        let model = CarPlayEditorModel(settings: settings)
        model.change {
            $0.shortcutOrder = [.spokenWord, .radio, .music, .podcast]
            $0.hiddenShortcutSpaces = [.radio]
            $0.pinnedPlaylistIDs = ["daily"]
        }
        model.flush()
        let config = CarPlaySettingsStore(defaults: defaults).configuration
        let rows = CarPlayListeningShortcuts.items(config) { space in
            switch space {
            case .music: return .init(space: space, destination: .current, detail: "Northbound", playing: true)
            case .podcast, .ambient: return nil
            case .spokenWord, .radio: return .init(space: space, destination: .browse)
            }
        }
        var snapshot = CarPlayEditorCatalog.Snapshot()
        snapshot.lookup[.playlist] = ["daily": .init(id: "daily", title: "Daily", target: .playlist("daily", directly: true))]
        let shortcut = try XCTUnwrap(snapshot.blocks(for: config, shortcuts: rows).first)
        XCTAssertEqual(shortcut.items.map(\.id), ["resume.spokenWord", "resume.music", "daily"])
        XCTAssertEqual(shortcut.items.first?.title, ListeningSpace.spokenWord.title)
        XCTAssertNil(shortcut.items.first?.artwork)
        XCTAssertEqual(shortcut.items[1].subtitle, "Northbound")
        XCTAssertTrue(shortcut.items[1].playing)
        XCTAssertNil(shortcut.items[1].layoutItem)
        let delegate = CarPlaySceneDelegate()
        let sections = delegate.collectionSections(delegate.homeEntries(shortcut.items), style: .list)
        let template = CPListTemplate(title: shortcut.title, sections: sections)
        let nativeRows = try XCTUnwrap(template.sections.first).items.compactMap { $0 as? CPListItem }
        XCTAssertEqual(nativeRows.compactMap(\.text), [ListeningSpace.spokenWord.title, String(localized: "carplay_resume_music"), "Daily"])
        XCTAssertEqual(nativeRows.map(\.isPlaying), [false, true, false])
        XCTAssertEqual(nativeRows[1].detailText, "Northbound")
        XCTAssertNotNil(nativeRows[1].handler)
        var hidden = config
        hidden.hiddenShortcutSpaces = Set(CarPlayLayoutConfiguration.shortcutSpaces)
        let playing = CarPlayHomeItem(id: "nowPlaying", title: "Northbound", target: .nowPlaying)
        let hiddenRows = CarPlayListeningShortcuts.items(hidden) { _ in XCTFail("Hidden shortcut was queried"); return nil }
        let onlyPins = try XCTUnwrap(snapshot.blocks(for: hidden, nowPlaying: playing, shortcuts: hiddenRows).first)
        XCTAssertEqual(onlyPins.items.map(\.id), ["daily"])
        model.undo()
        XCTAssertEqual(model.configuration.shortcutOrder, [.music, .spokenWord, .podcast, .radio])
        XCTAssertEqual(model.configuration.hiddenShortcutSpaces, [])
    }

    func testQuickPlayPrefersEpisodeArtworkAndFallsBackToItsShow() throws {
        var show = PodcastShow(id: "s", feedURL: try XCTUnwrap(URL(string: "https://example.invalid/feed")),
                               title: "Night Walk", subscribedAt: Date())
        show.artworkURL = URL(string: "https://example.invalid/show.jpg")
        var episode = PodcastEpisode(id: "podcast:\(UUID().uuidString)", showID: show.id, guid: "1", title: "The Lake",
                                     enclosureURL: try XCTUnwrap(URL(string: "https://example.invalid/1.mp3")), firstSeenAt: Date())
        let fallback = CarPlayListeningShortcuts.episodeEntry(episode, show: show).item
        guard case .song(let song) = fallback.artwork else { return XCTFail("Missing show artwork") }
        XCTAssertEqual(song.coverArtFileName, show.artworkURL?.absoluteString)
        episode.artworkURL = URL(string: "https://example.invalid/episode.jpg")
        let item = CarPlayListeningShortcuts.episodeEntry(episode, show: show).item
        guard case .song(let lead) = item.artwork else { return XCTFail("Missing episode artwork") }
        XCTAssertEqual(lead.id, episode.id)
        XCTAssertEqual(lead.coverArtFileName, episode.artworkURL?.absoluteString)
        XCTAssertEqual(item.id, fallback.id)
        XCTAssertNotEqual(item.artwork?.cacheIdentity, fallback.artwork?.cacheIdentity)
    }

    func testQuickPlayKeepsTheHeartForAnEmptyLikedPlaylist() throws {
        let likes = Playlist(id: MusicLibrary.likedSongsPlaylistID, name: "Likes")
        let catalog = CarPlayEditorCatalog.project(.init(songs: [], albums: [], playlists: [likes], memberships: [:],
                                                        stations: [], artistNames: .defaultValue))
        let block = try XCTUnwrap(catalog.blocks(for: .init()).first)
        XCTAssertEqual(block.items.map(\.id), [likes.id])
        let empty = try XCTUnwrap(block.items.last)
        XCTAssertFalse(empty.enabled)
        XCTAssertEqual(empty.symbol, LikeSymbolStyle.current.filled)
        guard case .playlist(let playlist) = empty.artwork else { return XCTFail("Missing playlist artwork source") }
        XCTAssertEqual(playlist.id, likes.id)
    }

    func testQuickPlayLoadsTheStationLogoIntoItsOwnNativeCard() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Row elements require iOS 26") }
        let player = AudioPlayerService()
        let lists = CarPlayCatalogLists()
        var station = RadioStation(name: "Coast", streamURL: "https://example.invalid/live")
        func currentItem() throws -> CarPlayHomeItem {
            player.currentRadioStation = station
            player.currentSong = station.playbackSong
            return try XCTUnwrap(CarPlayListeningShortcuts.entry(.radio, library: AppServices.shared.musicLibrary,
                                                                  player: player, lists: lists)?.item)
        }
        let plain = try currentItem()
        XCTAssertNil(plain.artwork)
        let logo = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        station.logoData = try XCTUnwrap(logo.pngData())
        let item = try currentItem()
        let artwork = try XCTUnwrap(item.artwork)
        let browse = CarPlayListeningShortcuts.Entry(space: .music, destination: .browse).item
        let delegate = CarPlaySceneDelegate()
        let row = delegate.imageRow(delegate.homeEntries([browse, item]), style: .covers)
        guard row.elements.count == 2 else { return XCTFail("Missing quick play cards") }
        let untouched = row.elements[0].image.pngData()
        let initial = row.elements[1].image
        for _ in 0..<150 where row.elements[1].image === initial {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(row.elements[0].image.pngData(), untouched)
        XCTAssertNotEqual(row.elements[1].image.pngData(), initial.pngData())
        XCTAssertEqual((row.elements[1] as? CPListImageRowItemRowElement)?.subtitle, station.name)
        station.logoData = nil
        station.remoteLogoURL = "https://example.invalid/coast.jpg"
        let remote = try XCTUnwrap(currentItem().artwork)
        XCTAssertNotEqual(artwork.cacheIdentity, remote.cacheIdentity)
        XCTAssertEqual(CarPlayHomeContent.artworkSongIDs(remote),
                       [RadioStationArtworkResolutionPolicy.remoteLogoCacheSongID(for: station.id)])
    }

    func testRadioSelectionSkipsCurrentStationAndFavoritesSurviveLayoutChange() throws {
        let suite = "CarPlayStation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = CarPlaySettingsStore(defaults: defaults)
        let stations = (0...2).map { index in
            RadioStation(id: "\(index)", name: "FM \(index)", streamURL: "https://example.invalid/\(index)",
                         lastPlayedAt: index == 0 ? nil : Date(timeIntervalSince1970: Double(index)))
        }
        XCTAssertEqual(CarPlayListeningShortcuts.lastStation(in: stations)?.id, "2")
        XCTAssertEqual(CarPlayListeningShortcuts.lastStation(in: stations, excluding: "2")?.id, "1")
        XCTAssertNil(CarPlayListeningShortcuts.lastStation(in: Array(stations.prefix(1))))
        settings.toggleFavoriteStation("2")
        settings.configuration.apply(.focus)
        let reopened = CarPlaySettingsStore(defaults: defaults)
        XCTAssertEqual(reopened.favoriteStationIDs, ["2"])
        reopened.toggleFavoriteStation("2")
        XCTAssertTrue(CarPlaySettingsStore(defaults: defaults).favoriteStationIDs.isEmpty)
    }

    func testNativePlayerButtonsChangeWithBookPodcastAndLiveStreamAndRunBookActions() throws {
        let player = AppServices.shared.playerService
        let settings = CarPlaySettingsStore.shared
        let delegate = CarPlaySceneDelegate()
        let original = settings.configuration
        let old = (player.currentSong, player.playbackKind, player.currentRadioStation, player.currentItemIsSpokenWord)
        let timing = (player.currentTime, player.duration, player.spokenWordChapters, player.currentChapterIndex)
        let book = Song(id: UUID().uuidString, title: "West Gate", duration: 200,
                        fileFormat: .m4a, filePath: "west.m4a", sourceID: "fixture", genre: "Audiobook")
        let store = SpokenWordStore.shared
        defer {
            player.seekTask?.cancel()
            player.cancelSleep()
            for mark in store.bookmarks(forSongID: book.id) { store.removeBookmark(id: mark.id, songID: book.id) }
            store.clearPosition(forSongID: book.id)
            (player.currentSong, player.playbackKind, player.currentRadioStation, player.currentItemIsSpokenWord) = old
            (player.currentTime, player.duration, player.spokenWordChapters, player.currentChapterIndex) = timing
            settings.configuration = original
            delegate.refreshNowPlayingButtons()
        }
        var layout = CarPlayLayoutConfiguration()
        layout.customSpokenWordButtons = [.bookmark, .chapters, .restartChapter, .sleepAfterChapter, .resumeMusic]
        layout.customPodcastButtons = [.markPlayed, .skipEpisode, .like, .podcastShows]
        layout.customRadioButtons = [.favoriteStation, .stationList, .lastStation]
        settings.configuration = layout
        player.currentSong = book
        player.currentItemIsSpokenWord = true
        player.currentTime = 80
        player.duration = 200
        player.spokenWordChapters = [MediaChapter(startTime: 0, title: "A"), MediaChapter(startTime: 60, title: "B")]
        player.currentChapterIndex = 1
        delegate.refreshNowPlayingButtons()
        let template = CPNowPlayingTemplate.shared
        XCTAssertEqual(template.nowPlayingButtons.count, 5)
        delegate.performNowPlayingAction(.bookmark)
        XCTAssertEqual(store.bookmarks(forSongID: book.id).first?.position, 80)
        delegate.performNowPlayingAction(.sleepAfterChapter)
        XCTAssertEqual(player.sleepStopAfterSongID, book.id)
        delegate.performNowPlayingAction(.sleepAfterChapter)
        XCTAssertNil(player.sleepStopAfterSongID)
        delegate.performNowPlayingAction(.restartChapter)
        XCTAssertEqual(player.currentTime, 60)
        player.seekTask?.cancel()
        player.currentSong = Song(id: UUID().uuidString, title: "North", fileFormat: .mp3,
                                  filePath: "/Podcasts/North/1.mp3", sourceID: "fixture", genre: "Podcast")
        delegate.refreshNowPlayingButtons()
        XCTAssertEqual(template.nowPlayingButtons.count, 4)
        XCTAssertEqual(template.nowPlayingButtons.first?.accessibilityLabel, String(localized: "podcast_mark_played"))
        XCTAssertFalse(try XCTUnwrap(template.nowPlayingButtons.dropFirst().first).isEnabled)
        let station = RadioStation(id: UUID().uuidString, name: "FM", streamURL: "https://example.invalid")
        player.playbackKind = .liveRadio
        player.currentRadioStation = station
        player.currentSong = station.playbackSong
        delegate.refreshNowPlayingButtons()
        XCTAssertEqual(template.nowPlayingButtons.count, 3)
        XCTAssertFalse(template.isUpNextButtonEnabled)
        delegate.performNowPlayingAction(.favoriteStation)
        XCTAssertEqual(template.nowPlayingButtons.first?.isSelected, true)
        delegate.performNowPlayingAction(.favoriteStation)
        XCTAssertEqual(template.nowPlayingButtons.first?.isSelected, false)
    }

    /// 正在放的服务器歌曲还不在曲库里,而服务器说已经喜欢了:心亮着,点一下取消,再点一下又喜欢上(#640)。
    func testHeartRemovesALikeTheServerReportedForASongOutsideTheLibrary() async throws {
        let player = AppServices.shared.playerService
        let library = AppServices.shared.musicLibrary
        let ready = await library.whenReady(timeout: .seconds(30))
        XCTAssertTrue(ready)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CarPlayLike-\(UUID().uuidString)")
        let sources = SourcesStore(storageDirectoryURL: directory)
        let source = MusicSource(name: "Likes", type: .navidrome, host: "likes.invalid", username: "reader")
        sources.add(source)
        let song = Song(id: UUID().uuidString, title: "晨间公路", fileFormat: .flac, filePath: "/songs/lamp.flac", sourceID: source.id)
        let delegate = CarPlaySceneDelegate()
        let original = (player.currentSong, library.searchSources)
        defer {
            player.currentSong = original.0
            // 曲库只弱引用音乐源表,这里留住它到测完。
            withExtendedLifetime(sources) { library.searchSources = original.1 }
            delegate.refreshNowPlayingButtons()
            try? FileManager.default.removeItem(at: directory)
        }
        var sent: [Bool] = []
        delegate.libraryActions = NowPlayingLibraryActions(setSearchFavorite: { _, _, desired in
            sent.append(desired)
            return nil
        })
        library.searchSources = sources
        library.searchFavorites.register([song], sources: sources, likedOnServer: [song.id])
        player.currentSong = song
        for desired in [false, true] {
            let heart = delegate.makeNowPlayingButton(.like)
            XCTAssertEqual(heart.isSelected, !desired)
            XCTAssertEqual(heart.accessibilityLabel, String(localized: desired ? "a11y_like" : "a11y_unlike"))
            delegate.performNowPlayingAction(.like)
            for _ in 0..<200 where sent.last != desired || delegate.libraryActions.isBusy {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(sent.last, desired)
        }
        XCTAssertEqual(sent, [false, true])
        XCTAssertTrue(delegate.makeNowPlayingButton(.like).isSelected)
    }

    func testFocusedStyleKeepsEditsAndOneTapBringsTheRowBack() async throws {
        let suite = "CarPlayButtonsEditingFocus.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = CarPlayEditorModel(settings: CarPlaySettingsStore(defaults: defaults))
        try await render(model, name: "CarPlay-buttons-editor-full-row")

        model.change { $0.apply(.focus) }
        XCTAssertTrue(model.configuration.minimalNowPlaying)
        model.change { $0.replaceNowPlayingButton(.repeatMode, with: .artist, isSpokenWord: false) }
        XCTAssertTrue(model.configuration.visibleNowPlayingButtons(
            isSpokenWord: false, isLiveRadio: false, supportsPlaybackRate: false).isEmpty)
        try await render(model, name: "CarPlay-buttons-editor-focused")
        // 「换回标准样式」那一行做的事。
        model.change { $0.minimalNowPlaying = false }
        XCTAssertEqual(model.configuration.visibleNowPlayingButtons(isSpokenWord: false, isLiveRadio: false, supportsPlaybackRate: false),
                       [.shuffle, .artist, .like, .audioQuality, .audioBitRate])
    }

    /// 设置里搜「车机按钮」「bottom row」都能找到这一页,点进去直接打开播放页设置。
    func testButtonsAreFoundBySettingsSearch() {
        let id = "carplay.buttons"
        XCTAssertEqual(SettingsCatalog.byID[id]?.page, .carplay)
        for query in ["车机按钮", "CarPlay 按钮", "bottom row", "CarPlay 快退", "车机 上一首", "CarPlay skip"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, query)
        }
    }

    /// 右上角选「音频信息」时默认写音质标识加规格:Hi-Res、无损这些字车上直接看得到;设置里搜 Hi-Res、无损能找到这一项。
    func testTopRightAudioInfoShowsTheQualityBadgeByDefault() {
        let settings = CarPlaySettingsStore.shared
        let player = AppServices.shared.playerService
        let original = settings.configuration
        let originalSong = player.currentSong
        let originalPlan = player.activeTranscodePlan
        let delegate = CarPlaySceneDelegate()
        defer {
            player.currentSong = originalSong
            player.activeTranscodePlan = originalPlan
            settings.configuration = original
            delegate.refreshNowPlayingButtons()
        }
        var configuration = CarPlayLayoutConfiguration()
        configuration.topRightAction = .audioInfo
        settings.configuration = configuration
        player.activeTranscodePlan = .original
        var song = Song(id: "carplay-badge-default-hires", title: "晨间公路", fileFormat: .flac, filePath: "hires.flac",
                        sourceID: "fixture", bitRate: 2_304, sampleRate: 96_000, bitDepth: 24)
        player.currentSong = song
        delegate.refreshNowPlayingButtons()
        XCTAssertEqual(CPNowPlayingTemplate.shared.upNextTitle, "Hi-Res · 24/96")
        song.id = "carplay-badge-default-lossless"
        song.sampleRate = 44_100
        song.bitDepth = 16
        song.bitRate = 1_411
        player.currentSong = song
        delegate.refreshNowPlayingButtons()
        XCTAssertEqual(CPNowPlayingTemplate.shared.upNextTitle, "\(AudioQuality.lossless.displayName) · 16/44.1")

        XCTAssertEqual(CarPlayAudioInfoExampleText.labeled("A", "B"),
                       String(format: String(localized: "carplay_option_example"), "A", "B"))
        XCTAssertTrue(CarPlayAudioInfoExampleText.title(.audioBadge).hasSuffix("Hi-Res"))
        XCTAssertEqual(CarPlayAudioInfoExampleText.title(.like), String(localized: "player_controls_action_like"))
        for query in ["Hi-Res", "无损", "quality badge"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == "carplay.audioInfo" }, query)
        }
    }

    private func render(_ model: CarPlayEditorModel, name: String) async throws {
        let size = CGSize(width: 390, height: 640)
        let view = NavigationStack {
            List { CarPlayNowPlayingButtonsEditor(model: model, space: .constant(.music)) }
                .environment(\.editMode, .constant(.active))
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: view.environment(\.locale, Locale(identifier: "zh-Hans")))
        window.rootViewController = host
        window.frame = CGRect(origin: .zero, size: size)
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.frame = CGRect(origin: .zero, size: size)
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        host.view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let image = UIGraphicsImageRenderer(size: size, format: format).image { host.view.layer.render(in: $0.cgContext) }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
