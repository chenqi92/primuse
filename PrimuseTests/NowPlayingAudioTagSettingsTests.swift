import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// 播放页音质标签的设置:默认值、自己关过的不受新默认值影响、随 iCloud / 备份 / 扫码直传走、设置搜索里找得到,
/// 以及标签上用到的系统符号在这台系统上真的有。
@MainActor
final class NowPlayingAudioTagSettingsTests: XCTestCase {
    func testDefaultsShowTheIconAndTierTextWithoutTierColors() {
        XCTAssertTrue(PlayerAppearancePreferences.audioInfoShowsSymbolByDefault)
        XCTAssertTrue(PlayerAppearancePreferences.audioInfoShowsTierByDefault)
        XCTAssertFalse(PlayerAppearancePreferences.audioInfoTierColorsByDefault)
    }

    /// 新默认值只给没动过这一项的人:存过 false 的(自己关过)读出来仍是 false。
    func testStoredChoiceWinsOverTheNewIconDefault() throws {
        let name = "NowPlayingAudioTagSettingsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let key = PlayerAppearancePreferences.audioInfoShowsSymbolKey

        let untouched = AppStorage(
            wrappedValue: PlayerAppearancePreferences.audioInfoShowsSymbolByDefault, key, store: defaults
        )
        XCTAssertTrue(untouched.wrappedValue)

        defaults.set(false, forKey: key)
        let turnedOff = AppStorage(
            wrappedValue: PlayerAppearancePreferences.audioInfoShowsSymbolByDefault, key, store: defaults
        )
        XCTAssertFalse(turnedOff.wrappedValue)
    }

    func testBadgeSettingsTravelWithICloudBackupAndShare() {
        let keys = [
            PlayerAppearancePreferences.audioInfoTagStyleKey,
            PlayerAppearancePreferences.audioInfoShowsSymbolKey,
            PlayerAppearancePreferences.audioInfoShowsTierKey,
            PlayerAppearancePreferences.audioInfoTierColorsKey,
            PlayerAppearancePreferences.audioInfoDetailModeKey,
        ]
        for key in keys {
            XCTAssertTrue(InterfaceLayoutSync.keys.contains(key), key)
            XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key), key)
            XCTAssertTrue(ListeningShareSettingsPolicy.allowedKeys.contains(key), key)
        }
        for style in NowPlayingAudioTagStyle.allCases {
            XCTAssertNoThrow(try ListeningShareSettingsPolicy.validate(
                ListeningShareSettingsPolicy.encode(style.rawValue),
                key: PlayerAppearancePreferences.audioInfoTagStyleKey
            ))
        }
    }

    func testNewBadgeSettingsAreSearchable() throws {
        let expectations: [String: [String]] = [
            "appearance.audioInfoStyle": ["胶囊", "渐变", "capsule", "gradient"],
            "appearance.audioInfoTierColors": ["按档位着色", "tier color"],
            "appearance.audioInfoShowsTier": ["档位文字", "quality label"],
            "appearance.audioInfoShowsSymbol": ["波形", "杜比", "waveform", "Dolby Atmos"],
        ]
        for (id, queries) in expectations {
            let definition = try XCTUnwrap(SettingsCatalog.byID[id], id)
            XCTAssertEqual(definition.iosPage, .player, id)
            XCTAssertNil(definition.macPage, id)
            // 这几行只在音频信息打开时出现,搜索落到总是在的那一行。
            XCTAssertEqual(definition.anchorID, "appearance.audioInfo", id)
            for query in queries {
                XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, "\(id) \(query)")
            }
        }
    }

    /// 标签上用到的系统符号(档位一族和杜比全景声那一枚)在这台系统上都画得出来。
    func testEveryBadgeSymbolExistsOnThisSystem() {
        var names = AudioQuality.allCases.flatMap { quality in
            [false, true].map { NowPlayingAudioTagBadgePolicy.symbolName(for: quality, isTranscoded: $0) }
        }
        names.append(NowPlayingAudioTagBadgePolicy.spatialAudioSymbolName)
        for name in Set(names) {
            #if canImport(UIKit)
            XCTAssertNotNil(UIImage(systemName: name), name)
            #elseif canImport(AppKit)
            XCTAssertNotNil(NSImage(systemSymbolName: name, accessibilityDescription: nil), name)
            #endif
        }
    }

    func testEveryStyleHasALocalizedTitle() {
        for style in NowPlayingAudioTagStyle.allCases {
            let title = Bundle.main.localizedString(forKey: style.titleKey, value: nil, table: nil)
            XCTAssertNotEqual(title, style.titleKey, style.rawValue)
        }
    }

    #if os(iOS)
    private func actions(
        format: AudioFormat = .flac, bitRate: Int = 1_411,
        openAlbum: @escaping (Album) -> Void = { _ in }, openArtist: @escaping (Artist) -> Void = { _ in }
    ) throws -> NowPlayingAudioActions {
        let name = "AudioTagActions." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.wifiStreamQuality = .original
        settings.cellularStreamQuality = .original
        let player = AudioPlayerService(playbackSettings: settings, activateAudioSession: { _ in })
        let sources = SourcesStore(storageDirectoryURL: directory)
        let source = MusicSource(id: name, name: "Navidrome", type: .navidrome,
                                 host: "music.example.com", port: 443, useSsl: true, username: "tester")
        sources.add(source)
        let song = Song(id: name, title: "晨间公路", duration: 240, fileFormat: format,
                        filePath: "/songs/test", sourceID: source.id, bitRate: bitRate)
        player.currentSong = song
        return NowPlayingAudioActions(
            song: song, player: player, sources: sources, manager: AppServices.shared.sourceManager,
            album: Album(id: "record", title: "晨间公路"),
            artists: [Artist(id: "first", name: "纸船"), Artist(id: "second", name: "潮声")],
            openAlbum: openAlbum, openArtist: openArtist
        )
    }

    func testPopoverOnlyOffersBitratesThatCanChangeTheStream() throws {
        let lossless = try actions()
        XCTAssertEqual(lossless.qualities, [.original, .kbps320, .kbps256, .kbps192, .kbps128])
        lossless.player.isSystemAudioPlaybackActive = true
        XCTAssertTrue(lossless.qualities.isEmpty)
        lossless.player.isSystemAudioPlaybackActive = false
        lossless.sources.update(lossless.song.sourceID) { $0.isEnabled = false }
        XCTAssertTrue(lossless.qualities.isEmpty)
        XCTAssertEqual(try actions(format: .mp3, bitRate: 256).qualities, [.original, .kbps192, .kbps128])
        XCTAssertTrue(try actions(format: .mp3, bitRate: 128).qualities.isEmpty)
    }

    func testPopoverChangesOnlyCurrentNetworkAndRejectsStaleSelections() async throws {
        let menu = try actions()
        let cellular = SourceManager.isCellularStreamQualityActive()
        await menu.select(.kbps256, cellular: !cellular)
        XCTAssertEqual(menu.player.activeStreamQualityPreference, .original)
        await menu.select(.kbps192, cellular: cellular)
        XCTAssertEqual(menu.player.playbackSettings.wifiStreamQuality, cellular ? .original : .kbps192)
        XCTAssertEqual(menu.player.playbackSettings.cellularStreamQuality, cellular ? .kbps192 : .original)
        XCTAssertEqual(menu.player.currentSong?.id, menu.song.id)
        menu.player.currentSong = nil
        await menu.select(.original, cellular: cellular)
        XCTAssertEqual(menu.player.activeStreamQualityPreference, .kbps192)
    }

    func testDeferredAlbumAndArtistNavigationBelongsToTheDisplayedTrack() throws {
        var opened: [String] = []
        let menu = try actions(openAlbum: { opened.append($0.id) }, openArtist: { opened.append($0.id) })
        let album = try XCTUnwrap(menu.albumDestination)
        let artist = menu.artistDestination(menu.artists[1])
        XCTAssertTrue(opened.isEmpty)
        artist()
        album()
        XCTAssertEqual(opened, ["second", "record"])
        var next = menu.song
        next.sourceID = "another-library"
        menu.player.currentSong = next
        album()
        artist()
        XCTAssertEqual(opened, ["second", "record"])
    }

    func testBadgeOpensInPlaceAndClosesAfterSelection() async throws {
        var opened: [String] = []
        let menu = try actions(openAlbum: { opened.append($0.id) }, openArtist: { opened.append($0.id) })
        let badge = NowPlayingAudioTagRow(
            song: menu.song, showsAudio: true, isDownloadingFromICloud: false,
            source: nil, outputSampleRate: 48_000, allowsOutputDetail: true, tint: .primary
        ) { menu }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        let host = UIHostingController(rootView: VStack {
            Spacer()
            badge
            Spacer().frame(height: 180)
        })
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            host.dismiss(animated: false)
            AccessibilityTreeForTests.tearDown(window)
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        func activate(_ identifier: String) async throws {
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(100))
                window.layoutIfNeeded()
                if let button = audioButton(identifier, in: window),
                   host.presentedViewController?.transitionCoordinator == nil {
                    if identifier == "nowPlaying.audioInfo.kbps192" {
                        XCTAssertNotNil(host.presentedViewController?.popoverPresentationController)
                        XCTAssertTrue(window.bounds.contains(button.accessibilityFrame))
                    }
                    XCTAssertTrue(button.accessibilityActivate(), identifier)
                    return
                }
            }
            XCTFail("Missing button \(identifier)")
        }
        try await activate("nowPlaying.audioInfo")
        try await activate("nowPlaying.audioInfo.kbps192")
        for _ in 0..<30 where host.presentedViewController != nil || menu.player.activeStreamQualityPreference != .kbps192 {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertNil(host.presentedViewController)
        XCTAssertEqual(menu.player.activeStreamQualityPreference, .kbps192)
        XCTAssertTrue(opened.isEmpty)
        try await activate("nowPlaying.audioInfo")
        try await activate("nowPlaying.audioInfo.album")
        for _ in 0..<30 where opened.isEmpty || host.presentedViewController != nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertNil(host.presentedViewController)
        XCTAssertEqual(opened, ["record"])
    }

    private func audioButton(_ identifier: String, in window: UIWindow) -> NSObject? {
        var seen = Set<ObjectIdentifier>()
        func search(_ node: NSObject) -> NSObject? {
            guard seen.insert(ObjectIdentifier(node)).inserted else { return nil }
            if node.responds(to: NSSelectorFromString("accessibilityIdentifier")),
               node.value(forKey: "accessibilityIdentifier") as? String == identifier { return node }
            let count = node.accessibilityElementCount()
            if (1..<500).contains(count) {
                for index in 0..<count {
                    if let child = node.accessibilityElement(at: index) as? NSObject, let button = search(child) {
                        return button
                    }
                }
            }
            if let view = node as? UIView {
                for child in view.subviews where !child.isHidden {
                    if let button = search(child) { return button }
                }
            }
            return nil
        }
        return search(window)
    }

    func testPopoverButtonsFitTheCardAndReflowAtAccessibilitySizes() throws {
        let menu = try actions()
        func size(_ typeSize: DynamicTypeSize, _ scheme: ColorScheme) -> CGSize {
            let buttons = NowPlayingAudioActionButtons(actions: menu) { _ in }
                .environment(\.dynamicTypeSize, typeSize)
                .environment(\.colorScheme, scheme)
            return UIHostingController(rootView: buttons)
                .sizeThatFits(in: CGSize(width: 264, height: CGFloat.greatestFiniteMagnitude))
        }
        let regular = size(.large, .light)
        let large = size(.accessibility2, .dark)
        XCTAssertLessThanOrEqual(regular.width, 264)
        XCTAssertLessThanOrEqual(large.width, 264)
        XCTAssertGreaterThanOrEqual(regular.height, 4 * 44)
        XCTAssertGreaterThanOrEqual(large.height, regular.height + 3 * 44)
    }
    #endif
}
