import XCTest
import SwiftUI
import PrimuseKit
@testable import Primuse

@MainActor
final class LyricsSettingsLoadingTests: XCTestCase {
    func testFontPreviewChecksRunOffMainThreadAndReuseResults() async {
        let library = PlayerTextFontLibrary(loadsImportedFonts: false)
        let started = expectation(description: "Font lookup started")
        let release = DispatchSemaphore(value: 0)
        let calls = LyricsSettingsProbeCalls()
        defer { release.signal() }
        let probe: @Sendable (String) -> Bool = { name in
            if calls.record(name) == 1 {
                started.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }
            return name == "PingFangSC-Regular"
        }
        let first = Task { await library.preparePreviews(probe: probe) }
        await fulfillment(of: [started], timeout: 2)
        let second = Task { await library.preparePreviews(probe: probe) }
        await Task.yield()
        XCTAssertEqual(calls.count, 1, "The UI executor remains available while the lookup is blocked")
        XCTAssertFalse(calls.usedMainThread)
        release.signal()
        await first.value
        await second.value
        let expected = PlayerTextFont.Builtin.allCases.compactMap(\.postScriptName).count
        XCTAssertEqual(calls.count, expected)
        await library.preparePreviews(probe: probe)
        XCTAssertEqual(library.state(of: .builtin(.pingFang)), .available)
        XCTAssertEqual(library.state(of: .builtin(.songti)), .needsDownload)
        XCTAssertEqual(calls.count, expected, "Re-entering the page must reuse availability results")
    }

    func testModelAvailabilityRefreshDoesNotBlockUIAndCoalescesCallers() async {
        let started = expectation(description: "Model lookup started")
        let release = DispatchSemaphore(value: 0)
        let calls = LyricsSettingsProbeCalls()
        defer { release.signal() }
        let service = LocalLyricsTranslationService(isSupported: true) { pack in
            if calls.record(pack.rawValue) == 1 {
                started.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }
            return nil
        }
        let first = Task { await service.refreshAvailability() }
        await fulfillment(of: [started], timeout: 2)
        let second = Task { await service.refreshAvailability() }
        await Task.yield()
        XCTAssertEqual(calls.count, 1)
        XCTAssertFalse(calls.usedMainThread)
        first.cancel()
        release.signal()
        await first.value
        await second.value
        XCTAssertEqual(calls.count, LocalLyricsTranslationModel.Pack.allCases.count)
        XCTAssertEqual(service.modelState(for: .persian), .notDownloaded)
        XCTAssertEqual(service.modelState(for: .cjk), .notDownloaded)
        XCTAssertEqual(service.modelRevision, 0)
    }

    func testUnsupportedSystemsDoNotQueryAssetPacks() async {
        let calls = LyricsSettingsProbeCalls()
        let service = LocalLyricsTranslationService(isSupported: false) { pack in
            calls.record(pack.rawValue)
            return nil
        }
        await service.refreshAvailability()
        XCTAssertEqual(calls.count, 0)
        XCTAssertEqual(service.modelState, .unsupportedSystem)
    }
}

private final class LyricsSettingsProbeCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String] = []
    private var onMainThread = false

    @discardableResult
    func record(_ name: String) -> Int {
        lock.withLock {
            names.append(name)
            onMainThread = onMainThread || Thread.isMainThread
            return names.count
        }
    }

    var count: Int { lock.withLock { names.count } }
    var usedMainThread: Bool { lock.withLock { onMainThread } }
}

final class SettingsDiscoveryTests: XCTestCase {
    @MainActor
    func testFloatingPlayerPreviewKeepsPhoneFormAtFullHeight() async throws {
        let name = "PreviewLayout.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let size = CGSize(width: 390, height: 720)
        let services = AppServices.shared
        let editor = NowPlayingControlsEditorView()
            .defaultAppStorage(defaults)
            .environment(services.playerService).environment(services.themeService)
            .environment(services.musicLibrary).environment(services.sourceManager)
            .environment(services.sourcesStore).environment(services.coverTintProvider)
            .frame(width: size.width, height: size.height)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIHostingController(rootView: editor)
        window.rootViewController = controller
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        func scrollViews(in view: UIView) -> [UIScrollView] {
            view.subviews.compactMap { $0 as? UIScrollView } + view.subviews.flatMap(scrollViews)
        }
        for position in ["1,1", "0,0"] {
            defaults.set(position, forKey: FloatingPreviewWindowMetrics.positionKey)
            controller.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            let form = try XCTUnwrap(scrollViews(in: controller.view).max { $0.bounds.height < $1.bounds.height })
            XCTAssertEqual(form.bounds.height, size.height, accuracy: 1, position)
        }
    }

    @MainActor
    func testHelpTextWrapsWhenThePopoverIsNarrowerThanItsPreferredWidth() throws {
        let bubble = SettingsInfoBubble {
            Text(verbatim: String(repeating: "跟着封面颜色流动的色场。", count: 8))
        }
        func renderedSize(width: CGFloat) throws -> CGSize {
            let renderer = ImageRenderer(content: bubble)
            renderer.proposedSize = ProposedViewSize(width: width, height: nil)
            return try XCTUnwrap(renderer.uiImage).size
        }

        let wide = try renderedSize(width: 320)
        let narrow = try renderedSize(width: 240)
        XCTAssertLessThanOrEqual(narrow.width, 240)
        XCTAssertGreaterThan(narrow.height, wide.height)
    }

    @MainActor
    func testStreamTranscodeFormatPersistsAndIsDiscoverable() throws {
        try withService { _, playback, defaults in
            XCTAssertEqual(playback.streamTranscodeFormat, .mp3)
            for format in StreamTranscodeFormat.allCases {
                playback.streamTranscodeFormat = format
                XCTAssertEqual(PlaybackSettings.load(defaults: defaults).streamTranscodeFormat, format)
                XCTAssertEqual(PlaybackSettingsStore(defaults: defaults).streamTranscodeFormat, format)
            }
        }
        for query in ["Navidrome", "Subsonic", "Emby", "Jellyfin", "Plex", "Opus", "AAC"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == "playback.streamTranscodeFormat" })
        }
    }

    func testStreamTranscodeFormatUpgradeAndUnknownValuePreserveExistingSettings() throws {
        var settings = PlaybackSettings()
        settings.cellularStreamQuality = .kbps192
        let data = try JSONEncoder().encode(settings)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "streamTranscodeFormat")
        for unknownValue in [nil, "future-codec"] as [String?] {
            object["streamTranscodeFormat"] = unknownValue
            let decoded = try JSONDecoder().decode(PlaybackSettings.self, from: JSONSerialization.data(withJSONObject: object))
            XCTAssertEqual(decoded.streamTranscodeFormat, .mp3)
            XCTAssertEqual(decoded.cellularStreamQuality, .kbps192)
        }
    }

    @MainActor
    func testOfflineFormatPersistsIndependentlyOfStreamingFormat() throws {
        try withService { _, playback, defaults in
            XCTAssertEqual(playback.offlineDownloadFormat, .aac)
            playback.streamTranscodeFormat = .opus
            for format in StreamTranscodeFormat.allCases {
                playback.offlineDownloadFormat = format
                let restored = PlaybackSettingsStore(defaults: defaults)
                XCTAssertEqual(restored.offlineDownloadFormat, format)
                XCTAssertEqual(restored.streamTranscodeFormat, .opus)
            }
        }
        for payload in [#"{}"#, #"{"offlineDownloadFormat":"future-codec"}"#] {
            let settings = try JSONDecoder().decode(PlaybackSettings.self, from: Data(payload.utf8))
            XCTAssertEqual(settings.offlineDownloadFormat, .aac)
            XCTAssertEqual(settings.offlineDownloadQuality, .original)
        }
        XCTAssertEqual(SettingsCatalog.byID["storage.offlineDownloadFormat"]?.page, .storage)
    }

    func testLegacyNavidromeFormatMigratesToSharedFormat() throws {
        let data = Data(#"{"navidromeTranscodeFormat":"opus","wifiStreamQuality":"kbps128"}"#.utf8)
        let settings = try JSONDecoder().decode(PlaybackSettings.self, from: data)
        XCTAssertEqual(settings.streamTranscodeFormat, .opus)
        XCTAssertEqual(settings.wifiStreamQuality, .kbps128)
        let roundTrip = try JSONDecoder().decode(PlaybackSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(roundTrip.streamTranscodeFormat, .opus)
        let both = Data(#"{"navidromeTranscodeFormat":"opus","streamTranscodeFormat":"aac"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(PlaybackSettings.self, from: both).streamTranscodeFormat, .aac)
    }

    @MainActor
    func testSimulatedWordLyricsDefaultsOnAndPersistsBothStates() throws {
        let id = "lyrics.simulatedWordTiming"
        XCTAssertEqual(SettingsCatalog.byID[id]?.page, .lyrics)
        for query in ["模拟逐字", "simulated"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, query)
        }
        // 高精度对齐模型只有 Mac 提供。
        for query in ["对齐模型", "alignment model"] {
            XCTAssertFalse(SettingsCatalog.search(query).contains { $0.id == id }, query)
        }
        try withService { service, playback, defaults in
            XCTAssertTrue(PlayerAppearancePreferences.simulatesWordLyricsByDefault)
            XCTAssertEqual(service.booleanValue(for: id), true)
            try service.setEnabled(false, for: id)
            let restored = SettingsActionService(playback: playback, defaults: defaults)
            XCTAssertEqual(restored.booleanValue(for: id), false)
            XCTAssertFalse(defaults.bool(forKey: PlayerAppearancePreferences.simulatesWordLyricsKey))
            try restored.setEnabled(true, for: id)
            XCTAssertEqual(service.booleanValue(for: id), true)
            XCTAssertTrue(defaults.bool(forKey: PlayerAppearancePreferences.simulatesWordLyricsKey))
        }
    }

    @MainActor
    func testLyricsSingAlongButtonIsHiddenUntilEnabled() throws {
        let id = "lyrics.singAlongButton"
        let key = PlayerAppearancePreferences.showsLyricsSingAlongButtonKey
        XCTAssertEqual(SettingsCatalog.byID[id]?.page, .lyrics)
        XCTAssertNil(SettingsCatalog.byID[id]?.macPage)
        for query in ["麦克风", "伴唱", "microphone"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, query)
        }
        XCTAssertTrue(InterfaceLayoutSync.keys.contains(key))
        XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key))
        XCTAssertTrue(ListeningShareSettingsPolicy.allowedKeys.contains(key))

        try withService { service, playback, defaults in
            let player = AudioPlayerService(playbackSettings: playback, activateAudioSession: { _ in })
            @MainActor func buttonSize() -> CGSize {
                let controls = NowPlayingLyricsQuickControls(foreground: .white, accent: .blue)
                    .environment(player)
                    .defaultAppStorage(defaults)
                return UIHostingController(rootView: controls).sizeThatFits(in: CGSize(width: 200, height: 200))
            }

            XCTAssertEqual(service.booleanValue(for: id), false)
            XCTAssertEqual(buttonSize(), .zero)
            try service.setEnabled(true, for: id)
            XCTAssertGreaterThan(buttonSize().width, 0)
            let restored = SettingsActionService(playback: playback, defaults: defaults)
            XCTAssertEqual(restored.booleanValue(for: id), true)
            try restored.setEnabled(false, for: id)
            XCTAssertEqual(buttonSize(), .zero)
        }
    }

    @MainActor
    func testMiniPlayerPinningIsDiscoverableAndPersistsBothStates() throws {
        let id = "player.pinMiniPlayer"
        guard PlayerAppearancePreferences.supportsMiniPlayerPinning else {
            XCTAssertNil(SettingsCatalog.byID[id])
            return
        }
        XCTAssertEqual(SettingsCatalog.byID[id]?.page, .player)
        for query in ["胶囊", "小播放器", "mini player"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, query)
        }
        try withService { service, playback, defaults in
            XCTAssertEqual(service.booleanValue(for: id), false)
            try service.setEnabled(true, for: id)
            let restored = SettingsActionService(playback: playback, defaults: defaults)
            XCTAssertEqual(restored.booleanValue(for: id), true)
            XCTAssertTrue(defaults.bool(forKey: PlayerAppearancePreferences.pinsMiniPlayerKey))
            try restored.setEnabled(false, for: id)
            XCTAssertEqual(service.booleanValue(for: id), false)
            XCTAssertFalse(defaults.bool(forKey: PlayerAppearancePreferences.pinsMiniPlayerKey))
        }
    }

    /// 「按钮放在侧边竖栏」：「播放页样式与按钮」里搜得到；随 iCloud、设置备份与扫码直传一起走。
    @MainActor
    func testPlayerBarToolColumnToggleIsDiscoverableAndTravelsWithSettings() {
        let id = "appearance.playerBarToolColumn"
        #if os(iOS)
        XCTAssertEqual(SettingsCatalog.byID[id]?.page, .playerStyle)
        for query in ["竖栏", "侧边", "sidebar"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, query)
        }
        #endif
        for key in NowPlayingBarToolColumnPolicy.preferenceKeys {
            XCTAssertTrue(InterfaceLayoutSync.keys.contains(key), key)
            XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key), key)
            XCTAssertTrue(ListeningShareSettingsPolicy.allowedKeys.contains(key), key)
        }
    }

    /// 歌名居中、大一号、年份和流派（#732）：「播放页样式与按钮」里搜得到；随 iCloud 与设置备份走。
    @MainActor
    func testPlayerTitleAreaOptionsAreDiscoverableAndTravelWithSettings() {
        #if os(iOS)
        for (id, queries) in [
            "appearance.playerYearGenre": ["年份", "流派", "genre"],
            "appearance.playerTitleCentered": ["居中", "center"],
            "appearance.playerTitleEnlarged": ["歌名", "title size"],
        ] {
            XCTAssertEqual(SettingsCatalog.byID[id]?.page, .playerStyle)
            for query in queries {
                XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, query)
            }
        }
        #endif
        for key in PlayerTitleAreaPreferences.keys {
            XCTAssertTrue(InterfaceLayoutSync.keys.contains(key), key)
            XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key), key)
        }
    }

    /// 「侧边竖栏时歌名旁的按钮」：「播放页样式与按钮」里搜得到；和别的播放页按钮一样随 iCloud 与设置备份走。
    @MainActor
    func testToolColumnTitleButtonsAreDiscoverableAndTravelWithSettings() {
        let id = "appearance.playerToolColumnTitleButtons"
        #if os(iOS)
        XCTAssertEqual(SettingsCatalog.byID[id]?.page, .playerStyle)
        for query in ["歌名旁", "竖栏", "收藏", "next to title"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, query)
        }
        #endif
        let key = NowPlayingToolColumnTitleControls.storageKey
        XCTAssertFalse(key.contains("."))
        XCTAssertTrue(InterfaceLayoutSync.keys.contains(key))
        XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key))
    }

    @MainActor
    func testArtworkSwipeIsOptInAndPreservesItsSettingWhileTheCarouselHandlesSwipes() throws {
        let id = "player.swipeArtworkChangesTrack"
        #if os(iOS)
        let setting = try XCTUnwrap(SettingsCatalog.byID[id])
        XCTAssertEqual(setting.page, .player)
        XCTAssertNil(setting.macPage)
        for query in ["滑动切歌", "左右滑动", "swipe cover"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, query)
        }
        try withService { service, playback, defaults in
            let key = PlayerAppearancePreferences.swipeArtworkChangesTrackKey
            XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key))
            XCTAssertEqual(service.booleanValue(for: id), false)
            try service.setEnabled(true, for: id)
            let restored = SettingsActionService(playback: playback, defaults: defaults)
            XCTAssertEqual(restored.booleanValue(for: id), true)
            XCTAssertTrue(defaults.bool(forKey: key))

            defaults.set(true, forKey: NowPlayingCarouselConfiguration.enabledStorageKey)
            XCTAssertNotNil(restored.unavailableReason(for: id))
            XCTAssertThrowsError(try restored.setEnabled(false, for: id))
            defaults.set(false, forKey: NowPlayingCarouselConfiguration.enabledStorageKey)
            XCTAssertNil(restored.unavailableReason(for: id))
            XCTAssertEqual(restored.booleanValue(for: id), true)

            defaults.set(true, forKey: NowPlayingCarouselConfiguration.enabledStorageKey)
            defaults.set("|", forKey: NowPlayingCarouselConfiguration.storageKey)
            try restored.setEnabled(false, for: id)
            XCTAssertEqual(service.booleanValue(for: id), false)
            XCTAssertTrue(defaults.bool(forKey: NowPlayingCarouselConfiguration.enabledStorageKey))
        }
        #else
        XCTAssertNil(SettingsCatalog.byID[id])
        #endif
    }

    /// 「隐藏顶部把手」：「播放器」设置里搜得到，按名字切换两种状态都存得住；默认不隐藏。
    @MainActor
    func testPlayerGrabberHidingIsDiscoverableAndPersistsBothStates() throws {
        let id = "player.hidesGrabber"
        #if os(iOS)
        XCTAssertEqual(SettingsCatalog.byID[id]?.page, .player)
        for query in ["把手", "grabber"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, query)
        }
        #endif
        try withService { service, playback, defaults in
            XCTAssertEqual(service.booleanValue(for: id), false)
            try service.setEnabled(true, for: id)
            let restored = SettingsActionService(playback: playback, defaults: defaults)
            XCTAssertEqual(restored.booleanValue(for: id), true)
            XCTAssertTrue(defaults.bool(forKey: PlayerAppearancePreferences.hidesGrabberKey))
            try restored.setEnabled(false, for: id)
            XCTAssertEqual(service.booleanValue(for: id), false)
            XCTAssertFalse(defaults.bool(forKey: PlayerAppearancePreferences.hidesGrabberKey))
        }
    }

    /// 「播放列表保持」:默认关(旧版本存下的整包里没有这个键也解出关);设置 › 播放里搜得到,按名字切换两种状态
    /// 都存进播放设置整包。它随整包经 iCloud 同步到别的设备,不是本机字段。
    @MainActor
    func testQueueKeepsOrderIsDiscoverableAndPersistsBothStates() throws {
        let id = "playback.queueKeepsOrder"
        XCTAssertEqual(SettingsCatalog.byID[id]?.page, .playback)
        for query in ["播放列表保持", "keep order"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, query)
        }
        XCTAssertFalse(try JSONDecoder().decode(PlaybackSettings.self, from: Data("{}".utf8)).queueKeepsOrder)
        XCTAssertFalse(PlaybackSettings.deviceLocalFields.names.contains("queueKeepsOrder"))
        try withService { service, playback, defaults in
            XCTAssertFalse(playback.queueKeepsOrder)
            XCTAssertEqual(service.booleanValue(for: id), false)
            try service.setEnabled(true, for: id)
            XCTAssertTrue(PlaybackSettings.load(defaults: defaults).queueKeepsOrder)
            let restored = PlaybackSettingsStore(defaults: defaults)
            XCTAssertTrue(restored.queueKeepsOrder)
            XCTAssertEqual(SettingsActionService(playback: restored, defaults: defaults).booleanValue(for: id), true)
            playback.queueKeepsOrder = false
            XCTAssertFalse(PlaybackSettingsStore(defaults: defaults).queueKeepsOrder)
            XCTAssertEqual(service.booleanValue(for: id), false)
        }
    }

    @MainActor
    func testSongRadioSettingsAreSearchableAndIncludedInOfflineBackups() throws {
        let item = try XCTUnwrap(SettingsCatalog.byID["playback.songRadioSource"])
        XCTAssertEqual(item.iosPage, .playback)
        XCTAssertEqual(item.macPage, .playback)
        for query in ["歌曲电台", "server only", "Last.fm", "Navidrome"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == item.id }, query)
        }
        XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(SongRadioSource.defaultsKey))
        XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(SongRadioSource.lastFmEnabledKey))
    }

    func testKaraokeModelAndCacheHaveSeparateStorageDestinations() throws {
        let model = try XCTUnwrap(SettingsCatalog.byID["storage.removeKaraokeModel"])
        XCTAssertEqual(model.iosPage, .storage)
        XCTAssertEqual(model.macPage, .storage)
        XCTAssertEqual(model.anchorID, "storage.removeKaraokeModel")
        for query in ["AI 分离模型", "卸载模型", "karaoke model", "remove model"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == model.id }, query)
        }
        let item = try XCTUnwrap(SettingsCatalog.byID["storage.clearKaraokeCache"])
        XCTAssertEqual(item.iosPage, .storage)
        XCTAssertEqual(item.macPage, .storage)
        XCTAssertEqual(item.anchorID, "storage.clearKaraokeCache")
        for query in ["AI 分离缓存", "人声分离", "伴唱", "karaoke", "vocal separation"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == item.id }, query)
        }
    }

    /// 「保留和声」和 AI 分离模型放在一起；搜「和声」或 harmonies 都找得到，搜 karaoke 时排在分离缓存后面。
    func testKeepHarmoniesSitsWithTheKaraokeModel() throws {
        let item = try XCTUnwrap(SettingsCatalog.byID["storage.karaokeKeepsHarmonies"])
        XCTAssertEqual(item.iosPage, .storage)
        XCTAssertEqual(item.macPage, .storage)
        XCTAssertEqual(item.anchorID, "storage.karaokeKeepsHarmonies")
        for query in ["保留和声", "和声", "harmonies", "backing vocals", "karaoke"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == item.id }, query)
        }
        let karaoke = SettingsCatalog.search("karaoke").map(\.id)
        let cache = try XCTUnwrap(karaoke.firstIndex(of: "storage.clearKaraokeCache"))
        let harmonies = try XCTUnwrap(karaoke.firstIndex(of: item.id))
        XCTAssertLessThan(cache, harmonies)
    }

    func testCatalogHasUniqueStableIDsAndPlatformAppropriateDestinations() {
        let all = SettingsCatalog.definitions
        XCTAssertEqual(Set(all.map(\.id)).count, all.count)
        XCTAssertTrue(SettingsCatalog.available.allSatisfy { $0.page?.available == true })
        let historyCache = "storage.clearListeningHistoryCache"
        XCTAssertEqual(SettingsCatalog.byID[historyCache]?.page, .storage)
        for term in ["听歌记录", "listening history"] {
            XCTAssertTrue(SettingsCatalog.search(term).contains { $0.id == historyCache })
        }
        #if os(iOS)
        XCTAssertNil(SettingsCatalog.byID["keyboard.playPause"])
        XCTAssertEqual(SettingsCatalog.byID["lyrics.lockScreen"]?.page, .playback)
        XCTAssertEqual(SettingsCatalog.byID["lyrics.colorMode"]?.page, .lyrics)
        XCTAssertEqual(SettingsCatalog.byID["storage.wifiOnly"]?.page, .storage)
        // 选歌方向改到资料库「智能推荐」页右上角编辑,设置里不再有这一项。
        XCTAssertNil(SettingsCatalog.byID["library.recommendationDirections"])
        XCTAssertEqual(SettingsCatalog.byID["appearance.immersiveMotionIntensity"]?.page, .fullscreen)
        #endif
        XCTAssertTrue(SettingsCatalog.search("动效强度").contains { $0.id == "appearance.immersiveMotionIntensity" })
    }

    /// 艺人页区块(#549)和资料库分类在同一页,搜「艺人页」或英文都找得到。
    func testArtistPageSectionsAreSearchableNextToLibraryCategories() {
        let id = "library.artistSections"
        #if os(iOS)
        XCTAssertEqual(SettingsCatalog.byID[id]?.page, .libraryDisplay)
        XCTAssertEqual(SettingsCatalog.byID[id]?.page, SettingsCatalog.byID["library.sectionOrder"]?.page)
        #endif
        for query in ["艺人页", "artist page"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, query)
        }
    }

    /// 首页歌单放哪些、叫什么标题(MSG-202):搜得到,落在首页编辑里「我的歌单」那一块;随 iCloud 与设置备份走。
    @MainActor
    func testHomePlaylistChoiceIsSearchableAndTravelsWithSettings() {
        let id = "home.playlists"
        #if os(iOS)
        XCTAssertEqual(SettingsCatalog.byID[id]?.page, .home)
        XCTAssertEqual(SettingsCatalog.byID[id]?.anchorID, "home.edit.section." + HomeSectionKind.playlists.rawValue)
        for query in ["选择歌单", "自定义标题", "choose playlists"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, query)
        }
        #endif
        for key in HomePlaylistSelection.preferenceKeys {
            XCTAssertTrue(InterfaceLayoutSync.keys.contains(key), key)
            XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key), key)
        }
    }

    /// 播放时屏幕常亮只在全屏画面上起作用，从播放设置挪到了全屏效果那一页；id 不变，快捷指令照旧能开关。
    /// 「非全屏时也常亮」跟着一起搜得到、能开关，也随设置备份走。
    @MainActor
    func testKeepScreenAwakeIsFoundWithTheFullscreenSettings() {
        let id = "player.keepScreenAwake"
        let outsideID = "player.keepScreenAwakeOutsideImmersive"
        #if os(iOS)
        XCTAssertEqual(SettingsCatalog.byID[id]?.page, .fullscreen)
        XCTAssertEqual(SettingsCatalog.byID["player.keepScreenAwakeChargingOnly"]?.page, .fullscreen)
        XCTAssertEqual(SettingsCatalog.byID["player.keepScreenAwakeChargingOnly"]?.anchorID, id)
        XCTAssertEqual(SettingsCatalog.byID[outsideID]?.page, .fullscreen)
        #elseif os(macOS)
        XCTAssertEqual(SettingsCatalog.byID[id]?.page, .appearance)
        XCTAssertNil(SettingsCatalog.byID["player.keepScreenAwakeChargingOnly"])
        XCTAssertEqual(SettingsCatalog.byID[outsideID]?.page, .appearance)
        #endif
        // 「非全屏时也常亮」跟在档位那一行下面，搜到后落到同一处。
        XCTAssertEqual(SettingsCatalog.byID[outsideID]?.anchorID, id)
        for query in ["常亮", "屏保", "沉浸", "keep screen on", "screensaver"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, query)
        }
        for query in ["非全屏", "不休眠", "outside full screen"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == outsideID }, query)
        }
        XCTAssertTrue(SettingsActionService.toggleIDs.contains(id))
        XCTAssertTrue(SettingsActionService.toggleIDs.contains(outsideID))
        XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(ScreenIdleHoldMode.outsideImmersiveStorageKey))
    }

    /// 智能歌单里的情绪跟着流派拆分的符号拆，搜「情绪」（各语言的叫法）也能找到流派拆分。
    func testMoodSearchFindsTheGenreSplittingSettings() {
        let id = "artists.genreSeparators"
        XCTAssertTrue(SettingsCatalog.byID[id]?.keywords.contains("tag_editor_mood") == true)
        let localizedMood = Bundle.main.localizedString(forKey: "tag_editor_mood", value: nil, table: nil)
        for query in ["mood", localizedMood] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, query)
        }
    }

    func testSearchIncludesFunctionalAliasesAndHidesUnavailableIntelligence() {
        XCTAssertEqual(SettingsCatalog.search("锁屏没歌词").first?.id, "lyrics.lockScreen")
        let dataSavingResults = Set(SettingsCatalog.search("省流量").map(\.id))
        XCTAssertTrue(dataSavingResults.contains("storage.wifiOnly"))
        XCTAssertTrue(dataSavingResults.contains("playback.wifiStreamQuality"))
        XCTAssertFalse(SettingsCatalog.search("AI", showsIntelligence: false).contains { $0.page == .intelligence })
        XCTAssertFalse(SettingsCatalog.available.contains { $0.title.contains("%d") || $0.title.contains("%@") })
    }

    /// 第一次搜索不在主线程上建索引:进设置页时在后台先建好,建出来的与共用的那份答案相同。
    func testSearchIndexBuildsOffTheMainThreadAndPrewarmLeavesItReady() async {
        let built = await Task.detached(priority: .utility) {
            (pthread_main_np() != 0, SettingsCatalog.makeSearchIndex())
        }.value
        XCTAssertFalse(built.0)
        for query in ["锁屏没歌词", "省流量", "ReplayGain", "dongxiao", "hi@yzs.ai"] {
            XCTAssertEqual(built.1.search(query), SettingsCatalog.index.search(query), query)
        }
        await SettingsCatalog.prewarmSearchIndex().value
        XCTAssertEqual(SettingsCatalog.search("锁屏没歌词").first?.id, "lyrics.lockScreen")
    }

    func testTipSearchFollowsStoreAvailability() {
        let id = SettingsPage.developerTips.id
        XCTAssertEqual(SettingsCatalog.byID[id] != nil, DeveloperTipStore.enabledForBuild)
        for term in [String(localized: "developer_tips_keyword"), "tip jar"] {
            XCTAssertFalse(SettingsCatalog.search(term).contains { $0.iosPage == .developerTips })
            let match = SettingsCatalog.search(term, showsTips: true).first { $0.iosPage == .developerTips }
            XCTAssertEqual(match?.macPage, DeveloperTipStore.enabledForBuild ? .about : nil)
        }
    }

    func testAboutAndDiagnosticSearchFollowMovedEntries() {
        XCTAssertEqual(SettingsCatalog.byID["about.build"]?.anchorID, "about.version")
        XCTAssertNil(SettingsCatalog.byID["about.contact"])
        XCTAssertEqual(SettingsCatalog.byID["page.about"]?.anchorID, "about.version")
        for id in ["about.version", "about.build", "about.update", "page.versionUpdates"] {
            XCTAssertEqual(SettingsCatalog.byID[id]?.iosPage, .versionUpdates, id)
            XCTAssertEqual(SettingsCatalog.byID[id]?.macPage, .about, id)
        }
        for id in ["about.rate", "about.bugReport", "about.featureRequest", "page.feedback"] {
            XCTAssertEqual(SettingsCatalog.byID[id]?.iosPage, .feedback, id)
            XCTAssertEqual(SettingsCatalog.byID[id]?.macPage, .about, id)
        }
        XCTAssertEqual(SettingsCatalog.byID["about.diagnostics"]?.iosPage, .diagnostics)
        XCTAssertEqual(SettingsCatalog.byID["diagnostics.detailedLogging"]?.macPage, .about)
        XCTAssertEqual(SettingsCatalog.byID["about.licenses"]?.iosPage, .licenses)
        XCTAssertTrue(SettingsCatalog.search("更新内容").contains { $0.id == "about.update" })
        XCTAssertTrue(SettingsCatalog.search("GitHub Issues").contains { $0.iosPage == .feedback })
        XCTAssertEqual(SettingsCatalog.byID["notifications.history"]?.page, .notifications)
        XCTAssertNotEqual(SettingsPage.notifications.category, .about)
        #if os(iOS)
        XCTAssertEqual(SettingsCatalog.search("hi@yzs.ai").first?.id, "diagnostics.sendReports")
        XCTAssertEqual(SettingsCatalog.byID["about.repository"]?.page, .licenses)
        XCTAssertEqual(SettingsCatalog.byID["diagnostics.clearLogs"]?.page, .diagnostics)
        XCTAssertEqual(SettingsCatalog.byID["storage.exportLog"]?.page, .diagnostics)
        #endif
    }

    @MainActor
    func testDismissingSettingsSearchRestoresSettingsAndClearsQuery() {
        let search = SettingsSearchState()
        search.isPresented = true
        search.query = "歌词"
        XCTAssertEqual(search.content, .results)

        search.isPresented = false
        XCTAssertEqual(search.content, .settings)
        XCTAssertEqual(search.query, "")

        search.isPresented = true
        XCTAssertEqual(search.content, .recent)
    }

    @MainActor
    func testDismissingEmptySettingsSearchHidesRecentItems() {
        for query in ["", " \n "] {
            let search = SettingsSearchState()
            search.isPresented = true
            search.query = query
            XCTAssertEqual(search.content, .recent)

            search.isPresented = false
            XCTAssertEqual(search.content, .settings)
            XCTAssertEqual(search.query, "")
        }
    }

    @MainActor
    func testClearingSettingsSearchKeepsSearchOpen() {
        let search = SettingsSearchState()
        search.isPresented = true
        search.query = "歌词"
        search.query = ""

        XCTAssertTrue(search.isPresented)
        XCTAssertEqual(search.content, .recent)
    }

    @MainActor
    func testActiveEmptySearchKeepsFullSettingsListVisible() {
        let search = SettingsSearchState()
        search.isPresented = true

        XCTAssertEqual(search.content, .recent)
        XCTAssertTrue(search.showsSettingsRows)

        search.query = "歌词"
        XCTAssertEqual(search.content, .results)
        XCTAssertFalse(search.showsSettingsRows)
    }

    @MainActor
    func testEndingSearchSessionRestoresFullSettingsList() {
        let search = SettingsSearchState()
        search.isPresented = true
        search.query = "歌词"

        search.endSession()

        XCTAssertFalse(search.isPresented)
        XCTAssertEqual(search.query, "")
        XCTAssertEqual(search.content, .settings)
        XCTAssertTrue(search.showsSettingsRows)
    }

    @MainActor
    func testInactiveSettingsSearchNeverShowsStaleResults() {
        let search = SettingsSearchState()
        search.query = "歌词"

        XCTAssertFalse(search.isPresented)
        XCTAssertEqual(search.content, .settings)
    }

    func testSiriQueriesKeepDestructiveAndCredentialActionsOutOfWritableChoices() async throws {
        let writable = try await PrimuseToggleSettingQuery().suggestedEntities()
        XCTAssertTrue(writable.contains { $0.id == "lyrics.lockScreen" })
        for forbidden in ["storage.clearAudioCache", "deleted.empty", "intelligence.apiKey", "unknown"] {
            let resolved = try await PrimuseToggleSettingQuery().entities(for: [forbidden])
            XCTAssertTrue(resolved.isEmpty, forbidden)
        }
        let opened = try await PrimuseSettingQuery().entities(matching: "锁屏没歌词")
        XCTAssertEqual(opened.first?.id, "lyrics.lockScreen")
    }

    @MainActor
    func testHighFidelityCannotBeBypassedAndReportsEffectiveValues() throws {
        try withService { service, playback, _ in
            playback.outputMode = .highFidelity
            playback.playbackRate = 1.75
            playback.matchOutputSampleRate = false
            XCTAssertThrowsError(try service.setEnabled(true, for: "playback.crossfade"))
            XCTAssertThrowsError(try service.setEnabled(false, for: "playback.matchSampleRate"))
            XCTAssertFalse(playback.crossfadeEnabled)
            XCTAssertFalse(playback.matchOutputSampleRate)
            XCTAssertEqual(playback.playbackRate, 1.75)
            XCTAssertEqual(service.effectivePlaybackRate, 1)
            XCTAssertEqual(service.booleanValue(for: "playback.matchSampleRate"), true)
            XCTAssertNil(service.unavailableReason(for: "page.equalizer"))
            XCTAssertNil(service.unavailableReason(for: "playback.replayGain"))
            XCTAssertNotNil(service.unavailableReason(for: "page.effects"))
            try service.setEnabled(true, for: "playback.replayGain")
            XCTAssertTrue(playback.replayGainEnabled)
            try service.setEnabled(false, for: "lyrics.lockScreen")
            XCTAssertFalse(playback.lockScreenLyricsEnabled)
            #if os(macOS)
            // 独占输出只在 Mac 上有。
            playback.outputMode = .effects
            XCTAssertNil(service.unavailableReason(for: "playback.exclusiveOutput"))
            try service.setEnabled(true, for: "playback.exclusiveOutput")
            XCTAssertTrue(playback.exclusiveOutputEnabled)
            #endif
        }
    }

    @MainActor
    func testExplicitChangesPreserveMutualExclusionAndAreIdempotent() throws {
        try withService { service, playback, defaults in
            playback.outputMode = .effects
            playback.gaplessEnabled = true
            let result = try service.setEnabled(true, for: "playback.crossfade")
            XCTAssertTrue(playback.crossfadeEnabled)
            XCTAssertFalse(playback.gaplessEnabled)
            XCTAssertNotNil(result.reason)
            try service.setEnabled(true, for: "playback.crossfade")
            XCTAssertTrue(playback.crossfadeEnabled)
            try service.setEnabled(true, for: "playback.gapless")
            XCTAssertFalse(playback.crossfadeEnabled)
            XCTAssertTrue(PlaybackSettings.load(defaults: defaults).gaplessEnabled)
        }
    }

    @MainActor
    func testCacheActionsUseExistingStoreCallbacksAndRejectUnknownActions() throws {
        try withService { service, playback, _ in
            var changes: [Bool] = []
            playback.audioCacheEnabledDidChange = { changes.append($0) }
            try service.setEnabled(false, for: "storage.audioCacheEnabled")
            try service.setEnabled(false, for: "storage.audioCacheEnabled")
            XCTAssertEqual(changes, [false])
            XCTAssertThrowsError(try service.setEnabled(true, for: "storage.clearAudioCache"))
            XCTAssertThrowsError(try service.setEnabled(true, for: "unknown"))
            XCTAssertFalse(playback.audioCacheEnabled)
        }
    }

    @MainActor
    func testAudioEffectActionsUpdateLiveServiceAndPersist() throws {
        try withService { _, playback, defaults in
            playback.outputMode = .effects
            let effects = AudioEffectsService(audioEngine: AudioEngine(), settingsStore: playback)
            let service = SettingsActionService(playback: playback, defaults: defaults, effects: effects)
            try service.setEnabled(true, for: "effects.reverb")
            try service.setEnabled(true, for: "effects.compressor")
            XCTAssertTrue(effects.reverbEnabled)
            XCTAssertTrue(effects.compressorEnabled)
            let saved = PlaybackSettings.load(defaults: defaults)
            XCTAssertTrue(saved.reverbEnabled)
            XCTAssertTrue(saved.compressorEnabled)
            playback.outputMode = .highFidelity
            XCTAssertThrowsError(try service.setEnabled(false, for: "effects.reverb"))
            XCTAssertTrue(effects.reverbEnabled)
        }
    }

    @MainActor
    func testParentOptionMustBeEnabledBeforeDependentChange() throws {
        try withService { service, playback, _ in
            playback.outputMode = .effects
            playback.spatialAudioEnabled = false
            XCTAssertThrowsError(try service.setEnabled(true, for: "playback.headTracking"))
            XCTAssertFalse(playback.spatialAudioEnabled)
            try service.setEnabled(true, for: "playback.spatialAudio")
            try service.setEnabled(true, for: "playback.headTracking")
            XCTAssertTrue(playback.spatialHeadTrackingEnabled)
        }
    }

    @MainActor
    func testNavigationAcceptsKnownSettingsAndRepeatedRequestsHaveNewTokens() {
        #if os(iOS)
        let navigation = SettingsNavigation()
        navigation.open("lyrics.lockScreen")
        let first = navigation.request
        XCTAssertEqual(first?.settingID, "lyrics.lockScreen")
        navigation.open("missing")
        XCTAssertEqual(navigation.request, first)
        navigation.open("lyrics.lockScreen")
        XCTAssertNotEqual(navigation.request?.token, first?.token)
        #endif
    }

    func testRootTitleDisplayPolicyUsesStandardLargeTitleOnLegacyOSAndLeadingActions() {
        XCTAssertFalse(SettingsRootTitleDisplayPolicy.usesInlineLargeTitle(isModernNavigationBar: false, hasLeadingAction: false))
        XCTAssertFalse(SettingsRootTitleDisplayPolicy.usesInlineLargeTitle(isModernNavigationBar: false, hasLeadingAction: true))
        XCTAssertTrue(SettingsRootTitleDisplayPolicy.usesInlineLargeTitle(isModernNavigationBar: true, hasLeadingAction: false))
        XCTAssertFalse(SettingsRootTitleDisplayPolicy.usesInlineLargeTitle(isModernNavigationBar: true, hasLeadingAction: true))

        let target = SettingsDestination.page(.storage, "storage.artworkAndLyrics")
        XCTAssertEqual(SettingsDestination.updatedPath(from: [], opening: target), [target])
        XCTAssertNil(SettingsDestination.updatedPath(from: [target], opening: target))
        let other = SettingsDestination.page(.lyrics, nil)
        XCTAssertEqual(SettingsDestination.updatedPath(from: [target], opening: other), [other])
    }

    /// iOS 18 搜索框开着时先记下要去哪，等它收完再打开；连点两条留后一条。没在搜索、或系统不需要等时直接打开。
    @MainActor
    func testOpeningASearchResultWaitsOnlyWhereTheSearchFieldGetsInTheWay() {
        let first = SettingsDestination.page(.lyrics, nil), second = SettingsDestination.page(.storage, nil)
        var path: [SettingsDestination] = [], pending: SettingsDestination?
        func open(_ destination: SettingsDestination, searching: Bool, defers: Bool) {
            SettingsSearchNavigationDismissal.route(
                destination, isSearchPresented: searching, path: &path, pendingDestination: &pending, defersWhileSearching: defers
            )
        }
        open(first, searching: true, defers: true)
        open(second, searching: true, defers: true)
        XCTAssertEqual(path, [])
        XCTAssertEqual(pending, second)
        pending = nil
        open(first, searching: false, defers: true)
        XCTAssertEqual(path, [first])
        open(second, searching: true, defers: false)
        XCTAssertEqual(path, [second])
        XCTAssertNil(pending)
    }

    @MainActor
    func testPlaybackArtworkAutoFillAndLyricsCheckDiscoveryAndBackupKeys() {
        let artworkID = "scraping.playbackArtworkAutoFill"
        let lyricsID = "lyrics.playbackCheck"
        #if os(iOS)
        XCTAssertEqual(SettingsCatalog.byID[artworkID]?.page, .scraping)
        XCTAssertEqual(SettingsCatalog.byID[artworkID]?.anchorID, artworkID)
        XCTAssertEqual(SettingsCatalog.byID[lyricsID]?.page, .lyrics)
        XCTAssertEqual(SettingsCatalog.byID[lyricsID]?.anchorID, lyricsID)
        for query in ["补封面", "missing artwork"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == artworkID }, query)
        }
        for query in ["对不上", "校准", "mismatch"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == lyricsID }, query)
        }
        #elseif os(macOS)
        XCTAssertEqual(SettingsCatalog.byID[artworkID]?.page, .scraping)
        XCTAssertNil(SettingsCatalog.byID[lyricsID])
        #endif
        XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(PlaybackArtworkAutoFill.enabledKey))
        XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(LyricsPlaybackCheckPolicy.modeKey))
        XCTAssertFalse(OfflineSettingsCatalog.standardKeys.contains("lyrics.playbackCheck.checkedSongs"))
    }

    @MainActor
    private func withService(_ body: (SettingsActionService, PlaybackSettingsStore, UserDefaults) throws -> Void) throws {
        let name = "SettingsDiscoveryTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = PlaybackSettingsStore(defaults: defaults)
        try body(SettingsActionService(playback: store, defaults: defaults), store, defaults)
    }
}

#if os(iOS)
@MainActor
final class DiagnosticFeedbackTests: XCTestCase {
    func testFeedbackWithoutAttachmentsDoesNotReadReportsAndKeepsMessage() async throws {
        let message = "希望支持新的播放方式。\n\n建议保留快捷入口。"
        let draft = try await DiagnosticReportMailer.prepare(
            selection: .none,
            reportURLs: [URL(fileURLWithPath: "/missing/diagnostic-report.json")],
            message: message
        )
        XCTAssertTrue(draft.attachments.isEmpty)
        XCTAssertEqual(draft.reportCount, 0)
        XCTAssertEqual(draft.messageBody, message)
        XCTAssertTrue(draft.subject.hasPrefix("Primuse feedback"))
    }
}
#endif
