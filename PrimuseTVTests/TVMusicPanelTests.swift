#if os(tvOS)
import AVFoundation
import SwiftUI
import XCTest
import PrimuseKit
@testable import PrimuseTV

@MainActor
final class TVMusicPanelTests: XCTestCase {
    private func qualitySong(_ format: AudioFormat, rate: Int, depth: Int?, kbps: Int) -> Song {
        let id = "audio-" + format.rawValue
        return Song(id: id, title: "云层以南", albumTitle: "远岸来信 · 录音室特别版", artistName: "潮汐乐团",
                    duration: 231, fileFormat: format, filePath: "/music/\(id).\(format.rawValue)",
                    sourceID: "collection", fileSize: 40_745_600, bitRate: kbps, sampleRate: rate, bitDepth: depth)
    }

    private func playing(_ song: Song) -> TVNowPlaying {
        var np = TVNowPlaying.none
        np.songID = song.id
        np.title = song.title
        np.artist = song.artistName ?? ""
        np.album = song.albumTitle ?? ""
        np.format = song.codecFormat.displayName
        np.sampleRate = Double(song.sampleRate ?? 0) / 1_000
        np.bitrate = song.bitRate ?? 0
        np.duration = song.duration
        return np
    }

    func testAudioBadgesRequireRealLosslessDepthAndKeepAllDetails() {
        func info(_ song: Song) -> TVPlaybackAudioInfo { TVPlaybackAudioInfo(playing: playing(song), song: song) }
        let cd = info(qualitySong(.wav, rate: 44_100, depth: 16, kbps: 1411))
        XCTAssertEqual(cd.tier, .cd)
        XCTAssertEqual(cd.specs(), "WAV · 16 bit / 44.1 kHz · 1411 kbps")
        XCTAssertEqual(cd.specs(outputRate: 48_000), "WAV · 16 bit / 44.1 → 48 kHz · 1411 kbps")
        XCTAssertEqual(cd.stageText(showSpecs: false), cd.tier.title)
        XCTAssertTrue(cd.stageText(showSpecs: true).contains("44.1 kHz"))
        var master = qualitySong(.flac, rate: 96_000, depth: 24, kbps: 2713)
        XCTAssertEqual(info(master).tier, .highResolution)
        XCTAssertEqual(info(master).stageText(showSpecs: false), "HI-RES")
        XCTAssertEqual(info(master).specs(), "FLAC · 24 bit / 96 kHz · 2713 kbps")
        master.effectiveBitDepth = 16
        XCTAssertEqual(info(master).tier, .lossless)
        XCTAssertTrue(info(master).depthDetail?.contains("16 bit") == true)
        XCTAssertTrue(info(master).depthDetail?.contains("24 bit") == true)
        XCTAssertEqual(info(qualitySong(.wav, rate: 48_000, depth: 16, kbps: 1411)).tier, .lossless)
        XCTAssertEqual(info(qualitySong(.aiff, rate: 48_000, depth: 32, kbps: 3072)).tier, .highResolution)
        for format: AudioFormat in [.mp3, .aac] {
            XCTAssertEqual(info(qualitySong(format, rate: 96_000, depth: 24, kbps: 320)).tier, .standard)
        }
        var container = qualitySong(.m4a, rate: 44_100, depth: 24, kbps: 1120)
        container.audioCodec = .alac
        XCTAssertEqual(info(container).tier, .highResolution)
        XCTAssertEqual(info(container).format, "ALAC (M4A)")
        container.audioCodec = .aac
        XCTAssertEqual(info(container).tier, .standard)
        XCTAssertEqual(info(qualitySong(.dsf, rate: 2_822_400, depth: 1, kbps: 5645)).tier, .dsd)
    }

    func testAudioBadgeDoesNotInventDetailsForMissingTagsOrAnotherTrack() {
        let previous = qualitySong(.flac, rate: 96_000, depth: 24, kbps: 2713)
        var np = TVNowPlaying.none
        np.songID = "unindexed"
        np.format = "WAV"
        np.bitrate = 1411
        let partial = TVPlaybackAudioInfo(playing: np, song: previous)
        XCTAssertEqual(partial.tier, .cd)
        XCTAssertNil(partial.depthDetail)
        XCTAssertEqual(partial.specs(), "WAV · 1411 kbps")
        np.sampleRate = 48
        XCTAssertEqual(TVPlaybackAudioInfo(playing: np, song: nil).tier, .lossless)
        np.format = "AAC"
        np.songID = TVStore.appleMusicCatalogSongID("sample")
        let managed = TVPlaybackAudioInfo(playing: np, song: nil)
        XCTAssertEqual(managed.tier, .appleMusic)
        XCTAssertTrue(managed.specs().isEmpty)
        let unknown = TVPlaybackAudioInfo(playing: .none, song: nil)
        XCTAssertEqual(unknown.tier, .unknown)
        XCTAssertTrue(unknown.specs().isEmpty)
    }

    private struct AudioDetailsPresentation: View {
        @Environment(TVStore.self) private var store
        @State private var showingDetails = false

        var body: some View {
            Color.black
                .tvCardFullScreenCover(isPresented: $showingDetails) {
                    TVAudioDetailsView().environment(store)
                }
                .onAppear { showingDetails = true }
        }
    }

    func testAudioBadgePlayerDetailsAndFullSpecsHaveFocus() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let sources = SourcesStore(storageDirectoryURL: directory)
        try sources.addDurably(MusicSource(id: "collection", name: "Collection", type: .local))
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        addTeardownBlock { @MainActor in
            store.engine.stop()
            let catalog = store.caughtUpCatalog?.live
            await library.stopCatalogMirror()
            catalog?.close()
        }
        let songs = [qualitySong(.wav, rate: 44_100, depth: 16, kbps: 1411),
                     qualitySong(.flac, rate: 96_000, depth: 24, kbps: 2713),
                     qualitySong(.mp3, rate: 44_100, depth: nil, kbps: 320)]
        library.addSongs(songs)
        await library.waitForPendingIndex()
        store.queue = songs.map(\.id)
        store.hasNowPlaying = true
        defaults.set(FullscreenPlayerEffect.coverGallery.rawValue, forKey: FullscreenPlayerEffect.storageKey)
        for (index, song) in songs.enumerated() {
            store.queueIndex = index
            store.nowPlaying = playing(song)
            let key = song.fileFormat.rawValue
            try await checkPage(TVNowPlayingView(), named: "Badge-" + key, store: store, defaults: defaults)
            if index < 2 {
                try await checkPage(AudioDetailsPresentation(), named: "AudioDetails-" + key, store: store, defaults: defaults)
            }
            if index == 1 {
                try await checkPage(TVImmersivePlayerView(), named: "ImmersiveBadge", store: store, defaults: defaults)
            }
        }
        defaults.set(true, forKey: TVPlaybackAudioInfo.showsFullSpecsKey)
        defaults.set(true, forKey: TVTuningView.pinKey)
        store.queueIndex = 1
        store.nowPlaying = playing(songs[1])
        for content in [AudioQualityBadgeContent.words, .symbolOnly] {
            defaults.set(content.rawValue, forKey: AudioQualityBadgeContent.televisionStorageKey)
            try await checkPage(TVNowPlayingView(), named: "Badge-" + content.rawValue, store: store, defaults: defaults)
        }
        defaults.removeObject(forKey: AudioQualityBadgeContent.televisionStorageKey)
        store.nowPlaying.title = "从暮色苍茫的河岸出发，去看冰川尽头第一次升起的太阳"
        store.nowPlaying.album = "远岸来信 · 录音室特别版 · 附加现场录音与未收录曲目（全长混音版）"
        try await checkPage(TVNowPlayingView(), named: "FullSpecs", store: store, defaults: defaults)
        try await checkPage(AudioDetailsPresentation(), named: "PinnedDetails", store: store, defaults: defaults)
        let sound = TVSoundSettings(defaults: defaults, control: TVDSPControl())
        sound.selectSpeaker(try XCTUnwrap(TVSpeakerCatalog.search("天龙 AVR X3800H").first))
        sound.profile.select(.jazz)
        try await checkPage(TVTuningView(sound: sound), named: "PlayingTuning", store: store, defaults: defaults)
        try await checkPage(TVSettingsPlayerPane(pageState: TVSettingsPageState()).frame(width: 900)
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(TVColor.bg),
                            named: "SpecsSettings", store: store, defaults: defaults)
        let carrier = directory.appendingPathComponent("surround.wav")
        try dtsWaveCarrier().write(to: carrier)
        store.queueIndex = 0
        store.nowPlaying = playing(songs[0])
        try store.engine.loadDecoded(fileURL: carrier, decoder: .ffmpeg, title: songs[0].title,
                                     artist: "", album: "", duration: 0.12)
        store.engine.pause()
        XCTAssertTrue(try XCTUnwrap(store.engine.decodedAudioInfo?.channels).contains("5.1"))
        XCTAssertEqual(TVPlaybackAudioInfo(playing: store.nowPlaying, store: store).tier, .dts)
        try await checkPage(AudioDetailsPresentation(), named: "DTSDetails", store: store, defaults: defaults)
        store.engine.stop()
        XCTAssertNil(store.engine.decodedAudioInfo)
        XCTAssertEqual(TVPlaybackAudioInfo(playing: store.nowPlaying, store: store).tier, .cd)
    }

    func testSpeakerLookupHandlesBrandAliasesAndReceiverVariants() throws {
        let catalog = TVSpeakerCatalog.models
        XCTAssertEqual(Set(catalog.map(\.id)).count, catalog.count)
        XCTAssertEqual(Set(TVSpeakerCatalog.search("").prefix(6).map(\.brand)).count, 6)
        XCTAssertEqual(TVSpeakerCatalog.brandTitle("Denon", language: "zh-Hant"), "天龍  Denon")
        XCTAssertEqual(TVSpeakerCatalog.brandTitle("Sony", language: "en"), "Sony")
        XCTAssertEqual(TVSpeakerCatalog.search("索尼回音壁").first?.model, "HT-A7000")
        XCTAssertEqual(TVSpeakerCatalog.search("天龙 3800").map(\.model), ["AVR-X3800H", "AVC-X3800H"])
        XCTAssertEqual(TVSpeakerCatalog.search("Ｄｅｎｏｎ ＡＶＣ－Ｘ３８００Ｈ").first?.model, "AVC-X3800H")
        XCTAssertEqual(TVSpeakerCatalog.search("天龍X3800H").count, 2)
        XCTAssertEqual(TVSpeakerCatalog.search("索尼A7000").first?.model, "HT-A7000")
        XCTAssertEqual(TVSpeakerCatalog.search("sony ht a9").first?.model, "HT-A9")
        XCTAssertEqual(TVSpeakerCatalog.search("BRAVIA theatre bar 9").first?.model, "HT-A9000")
        XCTAssertEqual(TVSpeakerCatalog.search("sscs5").first?.kind, .bookshelf)
        XCTAssertEqual(TVSpeakerCatalog.search("安桥 RZ50").first?.model, "TX-RZ50")
        XCTAssertEqual(TVSpeakerCatalog.search("漫步者 1700BT").first?.model, "R1700BT")
        XCTAssertTrue(TVSpeakerCatalog.search("索尼", brand: "Denon").isEmpty)
        XCTAssertTrue(TVSpeakerCatalog.search("not_a_speaker_000").isEmpty)
        for speaker in catalog {
            XCTAssertFalse(speaker.model.isEmpty)
            XCTAssertFalse(speaker.kind.title.hasPrefix("ext.tv."))
        }
        for kind in TVSpeakerKind.allCases {
            XCTAssertNotNil(UIImage(systemName: kind.icon), kind.icon)
            if kind != .custom {
                let curve = try XCTUnwrap(kind.listeningPreset)
                let config = try XCTUnwrap(EQRenderConfiguration.make(preset: curve, sampleRate: 48_000, enabled: true))
                XCTAssertFalse(config.filters.isEmpty)
                XCTAssertLessThanOrEqual(config.preampDB, 0)
            }
        }
    }

    func testHDMISpeakerProfilesSurviveReconnectionAndRestart() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let denon = try XCTUnwrap(TVSpeakerCatalog.search("天龙 avr-x3800h").first)
        let sony = try XCTUnwrap(TVSpeakerCatalog.search("索尼 HT-A7000").first)
        var base = TVSoundProfile()
        base.select(.jazz)
        defaults.set(try JSONEncoder().encode(["hdmi": base]), forKey: "primuse.tv.dsp.profiles.v1")
        let sound = TVSoundSettings(defaults: defaults, control: TVDSPControl())
        sound.setOutput(id: "hdmi", name: "TV")
        sound.selectSpeaker(denon)
        XCTAssertEqual(sound.profile, base)
        sound.profile.usesPEQ = true
        sound.profile.filters[0].gain = -3
        sound.profile.trimDB = -5.5
        sound.profile.compressor = true
        let denonProfile = sound.profile
        sound.selectSpeaker(sony)
        XCTAssertEqual(sound.profile, base)
        sound.profile.select(try XCTUnwrap(sony.kind.listeningPreset))
        let sonyProfile = sound.profile
        sound.setOutput(id: "air", name: "TV")
        XCTAssertNil(sound.speaker)
        sound.selectSpeaker(sony)
        XCTAssertFalse(sound.profile.enabled)
        sound.profile.select(.vocal)
        sound.setOutput(id: "hdmi", name: "TV")
        XCTAssertEqual(sound.speaker, sony)
        XCTAssertEqual(sound.profile, sonyProfile)
        sound.selectSpeaker(denon)
        sound.followsOutput = false
        XCTAssertNil(sound.speaker)
        XCTAssertFalse(sound.profile.enabled)
        let restored = TVSoundSettings(defaults: defaults, control: TVDSPControl())
        restored.setOutput(id: "hdmi", name: "Renamed")
        XCTAssertFalse(restored.followsOutput)
        restored.followsOutput = true
        XCTAssertEqual(restored.speaker, denon)
        XCTAssertEqual(restored.profile, denonProfile)
        restored.selectSpeaker(nil)
        XCTAssertEqual(restored.profile, base)
        restored.selectSpeaker(sony)
        XCTAssertEqual(restored.profile, sonyProfile)
        restored.setOutput(id: "air", name: "TV")
        XCTAssertEqual(restored.profile.graphic, .vocal)
    }

    func testManualSpeakerWorksWithoutDeviceIDAndDoesNotOverwriteBase() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sound = TVSoundSettings(defaults: defaults, control: TVDSPControl())
        sound.setOutput(id: "", name: "")
        XCTAssertNil(TVSpeakerModel.personal("  "))
        XCTAssertNil(TVSpeakerModel.personal(String(repeating: "x", count: 65)))
        let personal = try XCTUnwrap(TVSpeakerModel.personal("  Loft   01 "))
        sound.selectSpeaker(personal)
        sound.profile.select(.rock)
        sound.selectSpeaker(nil)
        XCTAssertFalse(sound.profile.enabled)
        XCTAssertFalse(sound.followsOutput)
        let restored = TVSoundSettings(defaults: defaults, control: TVDSPControl())
        restored.setOutput(id: "", name: "")
        let match = try XCTUnwrap(TVSpeakerCatalog.search("LOFT", saved: restored.savedSpeakers).first)
        XCTAssertEqual(match.name, "Loft 01")
        restored.selectSpeaker(match)
        XCTAssertEqual(restored.profile.graphic, .rock)
    }

    func testSpeakerScreensHaveReachableFocus() async throws {
        let suite = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let store = TVStore(sourcesStore: SourcesStore(storageDirectoryURL: directory), library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        let sound = TVSoundSettings(defaults: defaults, control: TVDSPControl())
        sound.selectSpeaker(try XCTUnwrap(TVSpeakerCatalog.search("天龙 AVR X3800H").first))
        try await checkPage(TVSpeakerPicker(sound: sound, query: "天龙 3800"), named: "Denon", store: store, defaults: defaults)
        try await checkPage(TVSpeakerPicker(sound: sound, query: "索尼"), named: "Sony", store: store, defaults: defaults)
        XCTAssertEqual(sound.speaker?.model, "AVR-X3800H")
        XCTAssertFalse(sound.profile.enabled)
        sound.profile.select(try XCTUnwrap(sound.speaker?.kind.listeningPreset))
        try await checkPage(TVSoundView(sound: sound), named: "SpeakerEQ", store: store, defaults: defaults)
        defaults.set(true, forKey: TVTuningView.pinKey)
        try await checkPage(TVSoundView(sound: sound), named: "PinnedTuning", store: store, defaults: defaults)
        sound.profile.startOverlay()
        sound.profile.filters[0].gain = -2.5
        for panel in TVTuningView.Panel.allCases {
            try await checkPage(TVTuningView(sound: sound, panel: panel), named: "Tuning-\(panel.rawValue)",
                                store: store, defaults: defaults)
        }
        store.engine.stop()
        await library.stopCatalogMirror()
    }

    func testTVHomeKeepsHiddenBlocksInPlaceAndRestoresScheme() throws {
        let block = TVHomeLayout.block(title: "1990s", icon: "clock",
                                       source: .tagValue(field: .decade, value: "1990", granularity: .songs))
        var hidden = TVHomeLayout.block(title: "Private", icon: "list.bullet", source: .dynamicFeed(.allPlaylists))
        hidden.isVisible = false
        var genre = TVHomeLayout.block(title: "Folk", icon: "guitars",
                                       source: .genre(genreID: "folk", genreName: "Folk", granularity: .songs))
        TVHomeLayout.setGranularity(.albums, on: &genre)
        var workspace = HomeFreeformWorkspace()
        let scheme = workspace.createScheme(name: "Night", blocks: [block, hidden, genre], wideArrangement: .twoColumns)
        workspace.updateActiveScheme { TVHomeLayout.moveVisible(genre.id, by: -1, in: &$0) }
        workspace.selectClassic()
        var restored = HomeFreeformWorkspace.decode(workspace.encoded())
        XCTAssertNil(restored.activeFreeformScheme)
        restored.selectScheme(id: scheme.id)
        let active = try XCTUnwrap(restored.activeFreeformScheme)
        XCTAssertEqual(active.blocks, [genre, hidden, block])
        XCTAssertEqual(TVHomeLayout.rows(active).map(\.blocks), [[genre, block]])
        XCTAssertEqual(genre.displayStyle, .coverCarousel)
        XCTAssertNotEqual(TVHomeLayout.storageKey, HomeFreeformWorkspace.storageKey)
    }

    /// 首页顶上这颗菜单跟着版面一起换掉：点下去当场不动，等菜单收好（大约 0.35 秒）再换，只换一次。
    func testChoosingAHomeLayoutWaitsForTheMenuToClose() async throws {
        @MainActor final class Stored {
            var writes: [ContinuousClock.Instant] = []
            var raw: String { didSet { writes.append(.now) } }
            init(_ raw: String) { self.raw = raw }
        }
        var workspace = HomeFreeformWorkspace()
        workspace.createScheme(name: "Night")
        let stored = Stored(workspace.encoded())
        let picker = TVHomeSchemePicker(rawValue: Binding(get: { stored.raw }, set: { stored.raw = $0 }))
        let chosen = ContinuousClock.now
        picker.change { $0.selectClassic() }
        XCTAssertTrue(stored.writes.isEmpty, "nothing changes while the menu is still closing")
        while stored.writes.isEmpty, chosen.duration(to: .now) < .seconds(10) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let changed = try XCTUnwrap(stored.writes.first)
        XCTAssertGreaterThanOrEqual(chosen.duration(to: changed), .milliseconds(350))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(stored.writes.count, 1)
        XCTAssertEqual(HomeFreeformWorkspace.decode(stored.raw).activeMode, .classic)
        XCTAssertEqual(HomeFreeformWorkspace.decode(stored.raw).schemes, workspace.schemes)
    }

    func testTVHomeGenresSchemesAndBlockEditorHaveFocus() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let sources = SourcesStore(storageDirectoryURL: directory)
        try sources.addDurably(MusicSource(id: "collection", name: "Collection", type: .local))
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        addTeardownBlock { @MainActor in
            let catalog = store.caughtUpCatalog?.live
            await library.stopCatalogMirror()
            catalog?.close()
        }
        let names = ["落日", "山海", "竹径", "远帆", "北岸", "晴空"]
        let artDirectory = MetadataAssetStore.shared.artworkDirectoryURL
        try FileManager.default.createDirectory(at: artDirectory, withIntermediateDirectories: true)
        let songs = try names.enumerated().map { i, title -> Song in
            let file = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + ".jpg"
            let url = artDirectory.appendingPathComponent(file)
            let sample = TVHomeIllustration(tile: i % 4, sample: i < 4).frame(width: 600, height: 600)
            let art = try XCTUnwrap(ImageRenderer(content: sample).uiImage?.jpegData(compressionQuality: 0.88))
            try art.write(to: url, options: .withoutOverwriting)
            addTeardownBlock { try? FileManager.default.removeItem(at: url) }
            var song = Song(id: "home-\(i)", title: title, albumTitle: title, artistName: "海湾乐团", duration: 180,
                            fileFormat: .flac, filePath: "/home/\(i).flac", sourceID: "collection",
                            genre: i == 0 ? "Jazz" : "Folk; Rock", year: 1991 + i)
            song.coverArtFileName = file
            return song
        }
        library.addSongs(songs)
        await library.waitForPendingIndex()
        _ = library.createPlaylist(name: "黄昏", songIDs: ["home-2", "home-0", "home-4"])
        let reader = try XCTUnwrap(store.readableCatalogReader)
        let dimensions = try await TVHomeDimensions.read(reader)
        let folk = try XCTUnwrap(dimensions.genres.first { $0.name == "Folk" })
        var block = TVHomeLayout.genre(folk).makeBlock(style: .horizontalList)
        block.itemLimit = 4
        let preview = try await store.homeItems(block, reader: reader)
        XCTAssertEqual(preview.count, 4)
        XCTAssertFalse(preview.contains { $0.song?.id == "home-0" })
        var albumBlock = block
        TVHomeLayout.setGranularity(.albums, on: &albumBlock)
        let albums = try await store.homeItems(albumBlock, reader: reader)
        XCTAssertEqual(Set(albums.map(\.title)), Set(names.dropFirst()))
        TVHomeLayout.setGranularity(.summaryCard, on: &albumBlock)
        let card = try await store.homeItems(albumBlock, reader: reader)
        if case .category(_, _, _, let covers) = card.first { XCTAssertEqual(covers.count, 4) }
        else { XCTFail("Expected one genre collage") }
        let list = try XCTUnwrap(store.playlists.first { $0.name == "黄昏" })
        let playlist = TVHomeLayout.block(title: list.name, icon: "music.note.list",
                                          source: .playlist(playlistID: list.id, playlistName: list.name))
        let listItems = try await store.homeItems(playlist, reader: reader)
        XCTAssertEqual(listItems.compactMap { $0.song?.id }, ["home-2", "home-0", "home-4"])
        try await checkPage(TVHomeView(), named: "DefaultHome", store: store, defaults: defaults)
        try await checkPage(TVHomeStylePicker(launch: true, defaults: defaults),
                            named: "HomeStylePicker", store: store, defaults: defaults)
        let ledger = try ListeningLedger(path: "")
        let artists = ["海湾乐团", "蓝色公路", "晴岛"]
        let plays = (0..<24).map { i in
            let index = i < 11 ? 0 : (i < 19 ? 1 : 2)
            return ListeningLedger.Play(songID: songs[index].id, title: names[index], artist: artists[index],
                                        album: names[index], playedAt: Date.now.addingTimeInterval(Double(i - 25)),
                                        listenedSec: 90, sourceID: "collection")
        }
        _ = try ledger.insert(plays)
        for style in [TVHomeStyle.charts, .recommendations] {
            defaults.set(style.rawValue, forKey: TVHomeStyle.storageKey)
            try await checkPage(TVHomeView().environment(\.tvListeningHistory, TVListeningHistory(ledger: ledger)),
                                named: "Home-" + style.rawValue, store: store, defaults: defaults)
        }
        defaults.removeObject(forKey: TVHomeStyle.storageKey)
        let picks = songs.compactMap { store.song($0.id) }.map { TVHomeMixItem.song($0, "") }
        XCTAssertEqual(picks.count, songs.count)
        try await checkPage(RecommendationPage(items: picks), named: "HomePicks", store: store, defaults: defaults)
        try await checkPage(TVHomeRankingPage(period: .week, category: .artists, openPlayer: {})
            .environment(\.tvListeningHistory, TVListeningHistory(ledger: ledger)), named: "HomeArtistChart", store: store, defaults: defaults)
        let classic = TVHomeSectionConfiguration(order: TVHomeSectionConfiguration.defaultOrder,
                                                 hidden: Set(TVHomeSection.allCases.filter { $0 != .genres }))
        defaults.set(classic.encoded(), forKey: TVHomeSectionConfiguration.storageKey)
        let memory = TVHomeBrowseMemory()
        try await checkPage(TVHomeView(browseMemory: memory), named: "GenreShelf", store: store, defaults: defaults)
        XCTAssertEqual(memory.topGenres.map(\.name), ["Folk", "Rock", "Jazz"])
        try await checkPage(TVHomeCategoryDetail(source: block.source, title: "Folk", sort: .title,
                                                 play: false, openPlayer: {}),
                            named: "FolkDetail", store: store, defaults: defaults)
        var workspace = HomeFreeformWorkspace()
        workspace.createScheme(name: "我的音乐", blocks: dimensions.starter + [playlist])
        defaults.set(workspace.encoded(), forKey: TVHomeLayout.storageKey)
        try await checkPage(TVHomeView(), named: "CustomHome", store: store, defaults: defaults)
        try await checkPage(TVHomeSectionsSettingsView(), named: "HomeLayout", store: store, defaults: defaults)
        try await checkPage(TVHomeSourcePicker(dimensions: dimensions, add: { _ in }),
                            named: "HomeCategories", store: store, defaults: defaults)
        try await checkPage(TVHomeBlockEditor(block: block, save: { _ in }),
                            named: "HomeBlock", store: store, defaults: defaults)
    }

    func testIndexGroupsPlaylistsAndKeepsRatingsIndependentOfLikes() {
        func playlist(_ id: String, _ kind: TVPlaylistKind, count: Int) -> TVPlaylist {
            TVPlaylist(id: id, name: id, kind: kind, count: count, artworkSignature: id, artworkCandidates: [])
        }
        let liked = playlist("like", .liked, count: 7)
        let rated = playlist("rating:4", .rated, count: 4)
        var all = [liked, playlist("hidden", .disliked, count: 1), playlist("smart", .smart, count: 5)]
        all += (0..<30).map { playlist(String($0), .normal, count: $0) }
        let index = TVPlaylistIndex(ordered: all, rated: [rated], ratingsEnabled: true)
        XCTAssertEqual(index.liked.count, 7)
        XCTAssertEqual(index.ratings.map(\.id), ["rating:5", "rating:4", "rating:3"])
        XCTAssertEqual(index.ratings[1].count, 4)
        XCTAssertEqual(index.mine.map(\.id), (0..<30).map(String.init), "自己的歌单整排都在，「不喜欢的歌」不在")
        XCTAssertEqual(index.smart.map(\.id), ["smart"])
        XCTAssertEqual(index.stageCandidates.first?.id, "like")
        let empty = TVPlaylistIndex(ordered: [], rated: [], ratingsEnabled: false)
        XCTAssertEqual(empty.liked.count, 0)
        XCTAssertTrue(empty.ratings.isEmpty)
        XCTAssertTrue(empty.mine.isEmpty)
    }

    func testBrowsingCollectionsKeepsTheQueueAndUsesLiveRatingThresholds() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = directory.lastPathComponent
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let sources = SourcesStore(storageDirectoryURL: directory)
        try sources.addDurably(MusicSource(id: "collection", name: "Collection", type: .local))
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        let albums = ["潮汐手记", "回到山谷的那列夜车 · 录音室特别版", "离岸灯火", "河畔旅馆", "松针与雪", "无人海峡"]
        let songs = albums.enumerated().map { i, title in
            Song(id: "panel-\(i)", title: title, albumTitle: title, artistName: "远湾乐团", duration: 240,
                 fileFormat: .flac, filePath: "/Music/Track\(i).flac", sourceID: "collection")
        }
        library.addSongs(songs)
        await library.waitForPendingIndex()
        for (i, name) in ["黄昏电台", "晚风", "归途", "假日", "黑胶现场", "午后爵士"].enumerated() {
            _ = library.createPlaylist(name: name, songIDs: songs.dropFirst(i).map(\.id))
        }
        library.toggleLiked(songID: songs[5].id)
        for i in 0..<3 {
            library.updateLibraryReview(for: .song(songs[i].id), rating: 5 - i, comment: "")
        }
        store.queue = ["panel-2", "panel-3"]
        let before = store.queueSongIDs
        let index = TVPlaylistIndex(ordered: store.normalPlaylists, rated: store.ratingPlaylists, ratingsEnabled: true)
        XCTAssertEqual(index.ratings.map(\.count), [1, 2, 3])
        XCTAssertEqual(store.playlistTrackIDs(index.liked), ["panel-5"])
        XCTAssertEqual(store.playlistTrackIDs(index.ratings[1]), ["panel-0", "panel-1"])
        XCTAssertEqual(index.mine.count, 6)
        let playlist = try XCTUnwrap(index.mine.last)
        let tracks = await store.playlistDetailIDs(playlist)
        XCTAssertEqual(tracks, Array(songs.suffix(playlist.count)).map(\.id))
        defaults.set(false, forKey: LibraryReviewPreferences.enabledKey)
        try await checkPage(TVPlaylistsView(focusRequest: 1), named: "OptIn", store: store, defaults: defaults)
        defaults.set(true, forKey: LibraryReviewPreferences.enabledKey)
        try await checkPage(TVPlaylistsView(focusRequest: 1), named: "Index", store: store, defaults: defaults)
        let empty = TVPlaylist(id: "empty", name: "林间小径", kind: .normal, count: 0,
                               artworkSignature: "empty", artworkCandidates: [])
        try await checkPage(TVPlaylistDetailView(playlist: empty, openPlayer: { XCTFail("Empty playlist played") }),
                            named: "Empty", store: store, defaults: defaults)
        try await checkPage(TVPlaylistDetailView(playlist: playlist, openPlayer: { XCTFail("Unexpected playback") }),
                            named: "Details", store: store, defaults: defaults)
        // 上次听到最长那张歌单第 4 首的 1:35：一级页主舞台换成它，详情页问一句继续还是从头。
        let longest = try XCTUnwrap(index.mine.max { $0.count < $1.count })
        let fetchedIDs = await store.playlistDetailIDs(longest)
        let longestIDs = try XCTUnwrap(fetchedIDs)
        PlaylistResumeLedger.shared.save(PlaylistResumePoint(playlistID: longest.id, songID: longestIDs[3],
                                                             position: 95, duration: 240))
        defer { PlaylistResumeLedger.shared.remove(playlistID: longest.id) }
        XCTAssertEqual(store.playlistResumeOffer(longest.id, songIDs: longestIDs)?.index, 3)
        try await checkPage(TVPlaylistsView(focusRequest: 1), named: "IndexResume", store: store, defaults: defaults)
        try await checkPage(TVPlaylistDetailView(playlist: longest, openPlayer: { XCTFail("Unexpected playback") }),
                            named: "DetailsResume", store: store, defaults: defaults)
        let audio = TVSoundSettings(defaults: defaults, control: TVDSPControl())
        audio.profile.select(.jazz)
        try await checkPage(TVSoundView(sound: audio), named: "Sound", store: store, defaults: defaults)
        audio.profile.usesPEQ = true
        try await checkPage(TVSoundView(sound: audio), named: "Parametric", store: store, defaults: defaults)
        try await checkPage(TVTransportStyleChooser(), named: "Styles", store: store, defaults: defaults)
        XCTAssertFalse(store.albums.isEmpty)
        if !store.albums.isEmpty {
            try await checkPage(HStack(spacing: 24) {
                ForEach(Array(store.albums.prefix(6))) { row in
                    TVAlbumCard(album: row, width: 250, captionStyle: .singleLine)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(TVColor.bg),
                                named: "Albums", store: store, defaults: defaults)
        }
        XCTAssertEqual(store.queueSongIDs, before)
        #if DEBUG
        if await store.loadDemoNowPlaying() {
            try await checkPage(TVNowPlayingView(), named: "Player", store: store, defaults: defaults)
        }
        #endif
        library.updateLibraryReview(for: .song(songs[1].id), rating: 2, comment: "")
        XCTAssertEqual(store.playlistTrackIDs(index.ratings[1]), ["panel-0"])
        XCTAssertEqual(store.queueSongIDs, before)
        store.engine.stop()
        await library.stopCatalogMirror()
    }

    private struct RecommendationPage: View {
        let items: [TVHomeMixItem]
        @FocusState private var focus: String?

        var body: some View {
            TVHomeDiscoveryMix(
                expanded: true,
                links: TVHomeLinks(focus: $focus, open: { _, _ in }, album: { _, _ in }, player: {}),
                items: items, scene: .focus, chooseScene: { _ in }, summary: nil
            )
        }
    }

    private func checkPage<Page: View>(_ page: Page, named name: String, store: TVStore,
                                       defaults: UserDefaults) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: page
            .defaultAppStorage(defaults)
            .environment(store).environment(TVThemeState.shared)
            .environment(TVAppearanceState()).environment(MusicIntelligenceService())
            .preferredColorScheme(.dark))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            host.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        try await Task.sleep(for: .milliseconds(550))
        let rendered = page is AudioDetailsPresentation ? try XCTUnwrap(host.presentedViewController, name) : host
        let view = try XCTUnwrap(rendered.viewIfLoaded, name)
        view.layoutIfNeeded()
        for _ in 0..<20 {
            if UIFocusSystem.focusSystem(for: view)?.focusedItem != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNotNil(UIFocusSystem.focusSystem(for: view)?.focusedItem, name)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 0.65
        let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testTransportIncludesAllOptionalKeysWithoutCoveringLyrics() {
        for count in 7...12 {
            let metrics = TVTransportMetrics(count: count, wide: false)
            let main = metrics.size(76) + 2 * metrics.size(64)
            let buttons = main + CGFloat(count - 3) * metrics.size(56)
            XCTAssertLessThanOrEqual(buttons + CGFloat(count - 1) * metrics.gap + 2 * metrics.inset, 720)
            XCTAssertGreaterThanOrEqual(metrics.size(56), 44)
        }
    }

    func testCustomCurveSurvivesPresetChangeAndDeviceSwitch() throws {
        let suite = "TVSoundTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TVSoundSettings(defaults: defaults, control: TVDSPControl())
        settings.setOutput(id: "tv", name: "TV")
        XCTAssertFalse(settings.profile.enabled)
        settings.profile.select(.jazz)
        settings.setOutput(id: "air", name: "Air")
        settings.followsOutput = true
        settings.profile.setBand(2, gain: -5)
        settings.profile.select(.vocal)
        settings.setOutput(id: "tv", name: "TV")
        XCTAssertEqual(settings.profile.graphic.id, EQPreset.jazz.id)
        let restored = TVSoundSettings(defaults: defaults, control: TVDSPControl())
        restored.setOutput(id: "air", name: "Air")
        XCTAssertEqual(restored.profile.graphic.id, EQPreset.vocal.id)
        XCTAssertEqual(restored.profile.custom.bands[2], -5)
        restored.followsOutput = false
        XCTAssertEqual(restored.profile.graphic.id, EQPreset.jazz.id)
    }

    func testPeakProtectionAndCompressorPreserveStereoBalance() throws {
        let control = TVDSPControl()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let block = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 9600))
        block.frameLength = 9600
        let process = try XCTUnwrap(TVDSPProcessor(format: format.streamDescription.pointee, control: control))
        let data = try XCTUnwrap(block.floatChannelData)
        for i in 0..<9600 { data[0][i] = 2; data[1][i] = -1 }
        XCTAssertFalse(process.process(block.mutableAudioBufferList, frames: 9600))
        XCTAssertEqual(data[0][0], 2)
        var profile = TVSoundProfile()
        profile.enabled = true
        profile.compressor = true
        control.publish(profile)
        XCTAssertTrue(process.process(block.mutableAudioBufferList, frames: 9600))
        XCTAssertEqual(data[0][0], 0.98, accuracy: 0.001)
        XCTAssertLessThan(data[0][9599], 0.6)
        XCTAssertEqual(data[0][9599], -2 * data[1][9599], accuracy: 0.001)
    }

    func testPEQAttenuatesOnlyTargetFrequencyAndBypassesUnsupportedRates() throws {
        var profile = TVSoundProfile()
        profile.enabled = true
        profile.usesPEQ = true
        profile.filters[0].gain = -6
        let control = TVDSPControl()
        control.publish(profile)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: true))
        let block = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        block.frameLength = 4800
        let samples = try XCTUnwrap(block.floatChannelData)[0]
        for i in 0..<4800 {
            samples[i * 2] = Float(0.5 * sin(Double(i) * .pi / 24))
            samples[i * 2 + 1] = Float(0.5 * sin(Double(i) * .pi / 240))
        }
        let process = try XCTUnwrap(TVDSPProcessor(format: format.streamDescription.pointee, control: control))
        XCTAssertTrue(process.process(block.mutableAudioBufferList, frames: 4800))
        XCTAssertEqual(samples[(4320 + 12) * 2], 0.25, accuracy: 0.01)
        XCTAssertGreaterThan(samples[(4320 + 120) * 2 + 1], 0.48)
        profile.filters[0].frequency = 18_000
        XCTAssertNil(profile.renderConfiguration(sampleRate: 32_000))
        profile.usesPEQ = false
        profile.setBand(2, gain: 8)
        XCTAssertLessThan(try XCTUnwrap(profile.renderConfiguration(sampleRate: 48000)).preampDB, -7)
    }

    private final class Output: TVDecodedAudioOutput {
        var maximumOutputNumberOfChannels: Int
        var outputNumberOfChannels = 2
        var preferredOutputNumberOfChannels = 0
        var requests: [Int] = []
        var accepted: [Int]
        var rejected: [Int] = []

        init(maximum: Int, accepted: [Int] = [2, 6, 8]) {
            maximumOutputNumberOfChannels = maximum
            self.accepted = accepted
        }

        func setPreferredOutputNumberOfChannels(_ count: Int) throws {
            requests.append(count)
            if rejected.contains(count) { throw CocoaError(.featureUnsupported) }
            preferredOutputNumberOfChannels = count
            if accepted.contains(count) { outputNumberOfChannels = count }
        }
    }

    private func wave(layout tag: AudioChannelLayoutTag, signal: Int) throws -> URL {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: tag))
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
        buffer.frameLength = buffer.frameCapacity
        let planes = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<Int(format.channelCount) {
            planes[channel].update(repeating: channel == signal ? 0.25 : 0, count: Int(buffer.frameLength))
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let file = try AVAudioFile(forWriting: url, settings: settings)
        try file.write(from: buffer)
        return url
    }

    private func renderedChannels(_ decoder: TVFFmpegPCMDecoder, output: Int) throws -> [Float] {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let timePitch = PlaybackTimePitchProcessor()
        let gain = AVAudioUnitEQ(numberOfBands: 1)
        gain.bands[0].bypass = true
        let dsp = TVDSPAudioUnit.makeNode()
        try XCTUnwrap(dsp.auAudioUnit as? TVDSPAudioUnit).control = TVDSPControl()
        let format = decoder.processingFormat
        let source = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        try decoder.decode(into: source, length: source.frameCapacity)
        let tag = try XCTUnwrap([2: kAudioChannelLayoutTag_Stereo, 6: kAudioChannelLayoutTag_MPEG_5_1_A,
                                 8: kAudioChannelLayoutTag_MPEG_7_1_C][output])
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: tag))
        let hardware = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channelLayout: layout)
        let rendered = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: hardware, frameCapacity: 512))
        engine.attach(player)
        if let timeDomain = timePitch.timeDomainNode { engine.attach(timeDomain) }
        engine.attach(timePitch.spectralNode)
        engine.attach(gain)
        engine.attach(dsp)
        // crash-pattern: allow avaudioengine-connect 离线夹具沿用解码器的 PCM 格式。
        engine.connect(player, to: timePitch.inputNode, format: format)
        TVSFBEngine.connectEffects(in: engine, format: format, timePitch: timePitch, gainUnit: gain, dsp: dsp)
        try engine.enableManualRenderingMode(.offline, format: hardware, maximumFrameCount: rendered.frameCapacity)
        // crash-pattern: allow avaudioengine-connect 离线输出与刚设置的渲染格式一致。
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: hardware)
        player.scheduleBuffer(source)
        try engine.start()
        defer { engine.stop() }
        // crash-pattern: allow audio-player-node-play 离线引擎已连接、启动并预排 PCM。
        player.play()
        XCTAssertEqual(try engine.renderOffline(rendered.frameCapacity, to: rendered), .success)
        let planes = try XCTUnwrap(rendered.floatChannelData)
        return (0..<output).map { planes[$0][400] }
    }

    private func dtsWaveCarrier() throws -> Data {
        // FFmpeg dca 编码的 44.1 kHz 5.1 静音帧重复十次，套上双声道 PCM 的 RIFF 头后用 DEFLATE 压缩。
        let compressed = try XCTUnwrap(NSData(base64Encoded: """
            7dUxSwJhHMfx3x2GSstTo4Meclt7NDiopHCbCBW4qdEQ3OYQNJyRi9BkBL4IGxx09lW4HETvIGotfJQoaHAUc/j+
            lweeO3g+wx++9aBa9WvSRem8chV2PCPJkavTkWTGrhIyumx2mlr9Ey26zlch+mjN9k6Ufrt9sdZ2peM4nCYXUu4z
            nMaRjcPV3c84WjP77cx88tCYT56v64PH4X2qbHpHG77z1j3c62cLN+/5kptIGa945/7nt98panfm4M8cBv4g8J/O
            dsmHFClSpEi3K83Z1++T/tN/pEiRIkVK/+k//UeKFClSpPSf/tN/pEiRIkVK/+k//UeKFClSpPSf/tN/pEiRIkVK
            /+k//UeKFClSpPSf/rOvSJEiRYqU/tN/9hUpUqRIkdJ/+s++IkWKFCnS7fd/CQ==
            """, options: .ignoreUnknownCharacters))
        return try compressed.decompressed(using: .zlib) as Data
    }

    func testFFmpegDTSAndStereoWaveCarrierDecodeToFivePointOneOnlyOnTVPath() throws {
        let carrier = try dtsWaveCarrier()
        for ext in ["wav", "dts"] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).\(ext)")
            defer { try? FileManager.default.removeItem(at: url) }
            try carrier.dropFirst(ext == "dts" ? 44 : 0).write(to: url)
            let decoder = try TVFFmpegPCMDecoder(url: url)
            XCTAssertEqual(decoder.processingFormat.channelLayout?.layoutTag, kAudioChannelLayoutTag_MPEG_5_1_A)
            XCTAssertEqual(decoder.processingFormat.sampleRate, 44_100)
            let decoded = TVDecodedAudioInfo(decoder: decoder)
            XCTAssertTrue(decoded.isDTS)
            XCTAssertTrue(try XCTUnwrap(decoded.channels).contains("5.1"))
            let track = qualitySong(ext == "wav" ? .wav : .dts, rate: 44_100, depth: 16, kbps: 1411)
            let info = TVPlaybackAudioInfo(playing: playing(track), song: track, decoded: decoded)
            XCTAssertEqual(info.format, ext == "wav" ? "DTS (WAV)" : "DTS")
            XCTAssertEqual(info.tier, .dts)
            XCTAssertEqual(info.stageText(showSpecs: false), "DTS")
            XCTAssertFalse(info.stageText(showSpecs: true).hasPrefix("DTS · DTS"))
            XCTAssertNil(info.bitDepth)
            XCTAssertNil(info.depthDetail)
            let stereo = try FFmpegDecoderBridge(url: url)
            XCTAssertEqual(try stereo.readNextBuffer().buffer?.format.channelCount, 2)
        }
    }

    /// 播放中文件被系统清掉:跳转重新打开失败后,播放线程照样来取下一段,只能报错,不能闪退。
    func testReadingAfterASeekThatCouldNotReopenTheFileFails() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).dts")
        defer { try? FileManager.default.removeItem(at: url) }
        try dtsWaveCarrier().dropFirst(44).write(to: url)
        let decoder = try TVFFmpegPCMDecoder(url: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: decoder.processingFormat, frameCapacity: 256))
        try decoder.decode(into: buffer, length: buffer.frameCapacity)
        XCTAssertEqual(buffer.frameLength, buffer.frameCapacity)
        try FileManager.default.removeItem(at: url)
        XCTAssertThrowsError(try decoder.seek(to: 1_024))
        XCTAssertThrowsError(try decoder.decode(into: buffer, length: buffer.frameCapacity))
    }

    func testOutputChannelDetailUsesNegotiatedChannelsAndVerifiedLFE() throws {
        let output = Output(maximum: 8, accepted: [2])
        try output.setPreferredOutputNumberOfChannels(6)
        let labels = [kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center,
                      kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround]
        XCTAssertEqual(TVAudioChannels.output(output, labels: labels), String(format: String(localized: "tv_audio_channel_count"), 2))
        output.outputNumberOfChannels = 6
        XCTAssertFalse(try XCTUnwrap(TVAudioChannels.output(output, labels: [])).contains("5.1"))
        XCTAssertTrue(try XCTUnwrap(TVAudioChannels.output(output, labels: labels)).contains("5.1"))
        output.outputNumberOfChannels = 0
        XCTAssertNil(TVAudioChannels.output(output, labels: labels))
    }

    func testFFmpegSurroundPreservesCenterAcrossSeekAndRestoresRoute() throws {
        let url = try wave(layout: kAudioChannelLayoutTag_MPEG_5_1_A, signal: 2)
        defer { try? FileManager.default.removeItem(at: url) }
        let decoder = try TVFFmpegPCMDecoder(url: url)
        let output = Output(maximum: 2)
        var route = try XCTUnwrap(TVDecodedAudioRoute(output: output, format: decoder.processingFormat))
        route.refresh()
        XCTAssertTrue(output.requests.isEmpty)
        output.maximumOutputNumberOfChannels = 8
        route.refresh()
        XCTAssertEqual(output.requests, [6])
        XCTAssertEqual(decoder.processingFormat.channelLayout?.layoutTag, kAudioChannelLayoutTag_MPEG_5_1_A)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: decoder.processingFormat, frameCapacity: 256))
        for offset in [0, 1024, 512] {
            if offset > 0 { try decoder.seek(to: AVAudioFramePosition(offset)) }
            try decoder.decode(into: buffer, length: buffer.frameCapacity)
            XCTAssertEqual(buffer.frameLength, buffer.frameCapacity)
            let planes = try XCTUnwrap(buffer.floatChannelData)
            for channel in 0..<Int(buffer.format.channelCount) {
                XCTAssertEqual(planes[channel][0], channel == 2 ? 0.25 : 0, accuracy: 0.001)
            }
        }
        let values = try renderedChannels(decoder, output: output.outputNumberOfChannels)
        XCTAssertEqual(values.indices.filter { values[$0] > 0.01 }, [2])
        route.restore()
        XCTAssertEqual(output.outputNumberOfChannels, 2)
    }

    func testFFmpegStereoFallbackKeepsCenterWhenRouteIgnoresSurroundRequest() throws {
        let url = try wave(layout: kAudioChannelLayoutTag_MPEG_5_1_A, signal: 2)
        defer { try? FileManager.default.removeItem(at: url) }
        for maximum in [2, 6] {
            let output = Output(maximum: maximum, accepted: [2])
            let decoder = try TVFFmpegPCMDecoder(url: url)
            var route = try XCTUnwrap(TVDecodedAudioRoute(output: output, format: decoder.processingFormat))
            route.refresh()
            XCTAssertEqual(output.requests, maximum == 2 ? [] : [6])
            let values = try renderedChannels(decoder, output: output.outputNumberOfChannels)
            XCTAssertGreaterThan(values[0], 0.05)
            XCTAssertEqual(values[0], values[1], accuracy: 0.001)
        }
    }

    func testSurroundOutputReappliesAfterReconnectAndRespectsAnotherPlayersPreference() throws {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A))
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
        let output = Output(maximum: 8)
        output.rejected = [6]
        var route = try XCTUnwrap(TVDecodedAudioRoute(output: output, format: format))
        route.refresh()
        XCTAssertEqual(output.requests, [6, 8])
        output.outputNumberOfChannels = 2
        route.refresh(reapply: true)
        XCTAssertEqual(output.outputNumberOfChannels, 8)
        output.preferredOutputNumberOfChannels = 6
        route.restore()
        XCTAssertEqual(output.preferredOutputNumberOfChannels, 6)
    }

    func testFFmpegSevenPointOneKeepsRearAndSideDistinctAndFoldsToFivePointOne() throws {
        for signal in [4, 6] {
            let url = try wave(layout: kAudioChannelLayoutTag_WAVE_7_1, signal: signal)
            defer { try? FileManager.default.removeItem(at: url) }
            for maximum in [6, 8] {
                let output = Output(maximum: maximum)
                let decoder = try TVFFmpegPCMDecoder(url: url)
                var route = try XCTUnwrap(TVDecodedAudioRoute(output: output, format: decoder.processingFormat))
                route.refresh()
                XCTAssertEqual(output.requests, [maximum])
                let values = try renderedChannels(decoder, output: output.outputNumberOfChannels)
                // WAVE 7.1 后环绕在侧环绕前，功放的 MPEG 7.1 C 顺序相反。
                let active = values.indices.filter { abs(values[$0]) > 0.01 }
                XCTAssertEqual(active, [maximum == 8 && signal == 4 ? 6 : 4])
            }
        }
    }

    func testFFmpegStereoFileDoesNotRequestSurround() throws {
        let url = try wave(layout: kAudioChannelLayoutTag_Stereo, signal: 0)
        defer { try? FileManager.default.removeItem(at: url) }
        let output = Output(maximum: 8)
        let decoder = try TVFFmpegPCMDecoder(url: url)
        XCTAssertEqual(decoder.processingFormat.channelCount, 2)
        XCTAssertNil(TVDecodedAudioRoute(output: output, format: decoder.processingFormat))
    }

    func testSFBEffectSwitchesLiveAndReturnsToDryPCM() throws {
        let node = TVDSPAudioUnit.makeNode()
        let unit = try XCTUnwrap(node.auAudioUnit as? TVDSPAudioUnit)
        let control = TVDSPControl()
        unit.control = control
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        try unit.inputBusses[0].setFormat(format)
        try unit.outputBusses[0].setFormat(format)
        try unit.allocateRenderResources()
        defer { unit.deallocateRenderResources() }
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
        buffer.frameLength = 512
        var flags = AudioUnitRenderActionFlags()
        var timestamp = AudioTimeStamp()
        let render = unit.internalRenderBlock
        func renderBlock() {
            let result = render(&flags, &timestamp, 512, 0, buffer.mutableAudioBufferList, nil) {
                _, _, frames, _, output in
                for item in UnsafeMutableAudioBufferListPointer(output) {
                    item.mData?.assumingMemoryBound(to: Float.self).update(repeating: 0.125, count: Int(frames))
                }
                return noErr
            }
            XCTAssertEqual(result, noErr)
            timestamp.mSampleTime += 512
        }
        let data = try XCTUnwrap(buffer.floatChannelData)[0]
        renderBlock()
        XCTAssertEqual(data[511], 0.125)
        var profile = TVSoundProfile()
        profile.enabled = true
        profile.trimDB = -6
        control.publish(profile)
        renderBlock()
        XCTAssertEqual(data[511], 0.06265, accuracy: 0.0001)
        profile.enabled = false
        control.publish(profile)
        renderBlock()
        XCTAssertEqual(data[0], 0.06265, accuracy: 0.0001)
        for _ in 0..<13 { renderBlock() }
        XCTAssertEqual(data[0], 0.125)
        XCTAssertEqual(data[511], 0.125)
    }
}
#endif
