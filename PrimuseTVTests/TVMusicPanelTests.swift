#if os(tvOS)
import AVFoundation
import SwiftUI
import XCTest
import PrimuseKit
@testable import PrimuseTV

@MainActor
final class TVMusicPanelTests: XCTestCase {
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
        store.engine.stop()
        await library.stopCatalogMirror()
    }

    func testIndexLimitsPrivateCardsAndKeepsRatingsIndependentOfLikes() {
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
        XCTAssertEqual(index.preview.map(\.id), ["smart", "0", "1", "2", "3"])
        let empty = TVPlaylistIndex(ordered: [], rated: [], ratingsEnabled: false)
        XCTAssertEqual(empty.liked.count, 0)
        XCTAssertTrue(empty.ratings.isEmpty)
        XCTAssertTrue(empty.preview.isEmpty)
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
        XCTAssertEqual(index.preview.count, 5)
        let playlist = try XCTUnwrap(index.preview.last)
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
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        try await Task.sleep(for: .milliseconds(550))
        host.view.layoutIfNeeded()
        XCTAssertNotNil(UIFocusSystem.focusSystem(for: host.view)?.focusedItem, name)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 0.65
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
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
