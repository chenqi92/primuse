#if os(iOS)
import Observation
import os
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor @Observable
private final class OpenMenuDriver {
    /// 菜单里那几行读得到、但不显示的东西,像曲库的修订号。
    var revision = 0
    var song = Song(id: "menu-song", title: "Paper Lantern", albumTitle: "Quiet Harbor", artistName: "Mira Vale",
                    duration: 200, fileFormat: .flac, filePath: "/lantern.flac", sourceID: "music")
    /// 自己重算了几次、菜单内容真的重建了几次,最后显示的是什么。
    @ObservationIgnored var bodies = 0
    @ObservationIgnored var built = 0
    @ObservationIgnored var shown = ""
}

/// 和播放页「更多」里自己读状态的那几行一个写法:读着会动的状态和带点号的设置键,显示的只有歌名。
private struct OpenMenuRowProbe: View {
    let driver: OpenMenuDriver
    @AppStorage("primuse.test.openMenu.setting") private var setting = false

    var body: some View {
        let _ = {
            _ = driver.revision
            _ = setting
            driver.bodies += 1
        }()
        StableMenuContent(driver.song.title) { title in
            let _ = {
                driver.built += 1
                driver.shown = title
            }()
            Button(title) {}
        }
    }
}

/// 歌单页的一行:父视图每重画一次,菜单都拿到一份新的闭包。
private struct OpenRowMenuProbe: View {
    let driver: OpenMenuDriver

    var body: some View {
        let song = driver.song
        let _ = {
            _ = driver.revision
            driver.bodies += 1
        }()
        SongRowStableMenuContent(key: SongRowView(song: song).menuKey(.songRowActionMenu)) {
            let _ = {
                driver.built += 1
                driver.shown = song.title
            }()
            Button(song.title) {}
        }
    }
}

/// 歌曲行菜单里自己读状态的两项:离线下载问音乐源,播放时间段问时间段记录。
private struct RowMenuItemsProbe: View {
    let driver: OpenMenuDriver

    var body: some View {
        VStack {
            SongOfflineActionButtons(song: driver.song, snapshot: .notCached)
            SongPlaybackRangeMenuItems(song: driver.song, shown: .all) { _ in }
        }
    }
}

/// 歌曲行菜单里问歌单成员的两项:喜欢 / 不喜欢,随机时连播。
private struct RowPlaylistItemsProbe: View {
    let driver: OpenMenuDriver

    var body: some View {
        VStack {
            SongFeedbackMenuButtons(songID: driver.song.id)
            SongShuffleLinkMenu(songID: driver.song.id)
        }
    }
}

@MainActor
final class NowPlayingMenuItemsEditorTests: XCTestCase {
    private var testLibrary: MusicLibrary?
    private var tempDirectory: URL?

    override func tearDown() async throws {
        await testLibrary?.waitForCatalogMirror()
        await testLibrary?.stopCatalogMirror()
        testLibrary?.catalogHost?.mirror.caughtUpCatalog?.close()
        testLibrary = nil
        if let tempDirectory {
            await withCheckedContinuation { finished in
                SourceCacheReclamationQueue.enqueue { finished.resume() }
            }
            try? FileManager.default.removeItem(at: tempDirectory)
            self.tempDirectory = nil
        }
    }

    func testEveryMenuItemHasAnEditorSwitchAndSavedTransitionIsConfigurable() {
        let musicItems = NowPlayingMenuItemsEditor.groups.flatMap(\.1)
        let audiobookItems = SpokenWordMenuItemsEditor.audiobookGroups.flatMap(\.1)
        let podcastItems = SpokenWordMenuItemsEditor.podcastGroups.flatMap(\.1)

        XCTAssertTrue(musicItems.contains(.savedTransition))
        XCTAssertEqual(Set(musicItems).count, musicItems.count)
        XCTAssertEqual(
            Set(musicItems + audiobookItems + podcastItems),
            Set(NowPlayingMenuItem.allCases)
        )

        XCTAssertTrue(NowPlayingMenuItem.savedTransition.isOfferedInEditor)
        XCTAssertEqual(NowPlayingMenuItem.savedTransition.editorSymbol, SavedTransitionEditor.symbol)
        XCTAssertEqual(NowPlayingMenuItem.savedTransition.editorTitleKey, LocalizedStringKey("saved_transition_menu"))
        XCTAssertEqual(NowPlayingMenuItem.like.editorTitleKey, LocalizedStringKey("player_controls_action_like"))
        XCTAssertEqual(NowPlayingMenuItem.exportText.editorTitleKey, LocalizedStringKey("lyrics_export_menu"))
        for key in ["saved_transition_menu", "player_menu_unlike", "player_controls_action_like", "a11y_like", "a11y_unlike"] {
            let value = String(localized: String.LocalizationValue(key))
            XCTAssertNotEqual(value, key)
            XCTAssertFalse(value.isEmpty)
        }
    }

    func testMixWithOthersUsesPlaybackSettingTitleAndOnlyAppearsInMusicPlaybackGroup() throws {
        let item = NowPlayingMenuItem.mixWithOthers
        let setting = try XCTUnwrap(SettingsCatalog.byID["playback.mixWithOthers"])
        XCTAssertEqual(item.editorTitleKey, LocalizedStringKey(setting.titleKey))
        XCTAssertTrue(item.isOfferedInEditor)
        let groups = NowPlayingMenuItemsEditor.groups.filter { $0.1.contains(item) }
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.0, NowPlayingMenuGroup.playback.titleKey)
        XCTAssertFalse(SpokenWordMenuItemsEditor.audiobookGroups.flatMap(\.1).contains(item))
        XCTAssertFalse(SpokenWordMenuItemsEditor.podcastGroups.flatMap(\.1).contains(item))
        let hidden = NowPlayingControlLayout.default.settingMenuItem(item, visible: false)
        XCTAssertTrue(hidden.showsMenuItem(.audioEffects))
        XCTAssertTrue(hidden.showingAllMenuItems().showsMenuItem(item))
    }

    func testShowInLibraryIgnoresTagUpdatesButTracksMembershipAndVisibility() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MenuLibrary-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectory = directory
        let library = MusicLibrary(storageDirectory: directory)
        testLibrary = library
        let song = Song(id: "now", title: "Now", fileFormat: .flac, filePath: "/now.flac", sourceID: "music")
        library.addSongs([song])
        let revisions = try XCTUnwrap(library.catalogHost?.revisions)
        func target() -> String? {
            ShowCurrentSongInLibraryButton.visibleSongID(for: song, library: library)
        }

        let changed = OSAllocatedUnfairLock(initialState: false)
        func observeTarget() -> String? {
            changed.withLock { $0 = false }
            return withObservationTracking {
                target()
            } onChange: {
                changed.withLock { $0 = true }
            }
        }
        XCTAssertEqual(observeTarget(), song.id)
        revisions.apply(LibraryCatalogChange(
            insertedRowids: [], updatedRowids: [1], deletedRowids: [], touchedSourceIDs: [song.sourceID],
            invalidatesEverything: false, catalogRevision: revisions.catalogRevision + 1
        ))
        XCTAssertFalse(changed.withLock { $0 }, "A metadata-only write must not invalidate an open menu action")
        revisions.apply(LibraryCatalogChange(
            insertedRowids: [2], updatedRowids: [], deletedRowids: [], touchedSourceIDs: [song.sourceID],
            invalidatesEverything: false, catalogRevision: revisions.catalogRevision + 1
        ))
        XCTAssertTrue(changed.withLock { $0 })
        XCTAssertEqual(observeTarget(), song.id)
        library.updateDisabledSourceIDs([song.sourceID])
        XCTAssertTrue(changed.withLock { $0 })
        XCTAssertNil(target())
        library.updateDisabledSourceIDs([])
        XCTAssertEqual(target(), song.id)
        _ = library.deleteSong(song)
        XCTAssertNil(target())
    }

    // MARK: - 开着的菜单不重建,也不留旧资料(REQ-451)

    /// 挂到窗口上,等这一轮排版和随后的更新落定。`probe` 只数这份视图里的菜单内容,`defaults` 是它读的设置。
    private func show(
        _ view: some View, probe: StableMenuContentProbe? = nil, defaults: UserDefaults = .standard
    ) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(
            rootView: view.environment(\.stableMenuContentProbe, probe).defaultAppStorage(defaults)
        )
        window.isHidden = false
        addTeardownBlock { @MainActor in
            window.isHidden = true
            window.rootViewController = nil
        }
        window.rootViewController?.view.layoutIfNeeded()
        try await settle()
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(200))
    }

    /// 编译机忙时一次更新可能晚到:等到为止,最多三秒。
    private func waitUntil(_ reached: () -> Bool) async throws {
        for _ in 0..<150 where !reached() { try await Task.sleep(for: .milliseconds(20)) }
    }

    /// 菜单内容一共换到第几份:等够这个数,再多等一轮,看有没有接着换。对不上时报出是哪几行换的。
    private func expectSources(
        _ count: Int, in probe: StableMenuContentProbe, _ message: String = "",
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await waitUntil { probe.sourcesMade.count >= count }
        try await settle()
        XCTAssertEqual(probe.sourcesMade.count, count, "\(message) \(probe.sourcesMade)", file: file, line: line)
    }

    /// 同一张专辑的两首,第一首正在放。
    private static let playing = Song(
        id: "menu-playing", title: "Paper Lantern", albumTitle: "Quiet Harbor", artistName: "Mira Vale",
        trackNumber: 1, duration: 200, fileFormat: .flac, filePath: "/lantern.flac", sourceID: "music"
    )
    private static let next = Song(
        id: "menu-other", title: "Glass Orchard", albumTitle: "Quiet Harbor", artistName: "Mira Vale",
        trackNumber: 2, duration: 180, fileFormat: .flac, filePath: "/orchard.flac", sourceID: "music"
    )

    /// 真的曲库和播放器。目录答得出专辑曲序了才交出来。
    private func makePlayingLibrary() async throws -> (library: MusicLibrary, player: AudioPlayerService) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("OpenMenu-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectory = directory
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("Library"))
        testLibrary = library
        await library.whenReady()
        library.addSongs([Self.playing, Self.next])
        await library.waitForCatalogMirror()
        try await waitUntil { library.shuffleLinkNeighbor(of: Self.playing.id, direction: .next)?.id == Self.next.id }
        let player = AudioPlayerService(
            library: library,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
        player.currentSong = Self.playing
        addTeardownBlock { @MainActor in player.currentSong = nil }
        return (library, player)
    }

    /// 后台写回一首歌:等目录落定,跟着它重算的视图也重算过了。
    private func writeBack(_ song: Song, to library: MusicLibrary) async throws {
        let revisions = try XCTUnwrap(library.catalogHost?.revisions)
        let songs = revisions.songs
        library.replaceSong(song)
        await library.waitForCatalogMirror()
        try await waitUntil { revisions.songs > songs }
        XCTAssertGreaterThan(revisions.songs, songs)
        XCTAssertEqual(library.song(id: song.id)?.title, song.title)
        try await settle()
    }

    /// 扫描进来一首新歌。
    private func scanInAnotherSong(to library: MusicLibrary) async throws {
        let revisions = try XCTUnwrap(library.catalogHost?.revisions)
        let membership = revisions.membership
        library.addSongs([Song(id: "menu-new", title: "Slow Tide", artistName: "Tove Lind", duration: 150,
                               fileFormat: .flac, filePath: "/tide.flac", sourceID: "music")], pruneMissingSongs: false)
        await library.waitForCatalogMirror()
        try await waitUntil { revisions.membership > membership }
        XCTAssertGreaterThan(revisions.membership, membership)
        try await settle()
    }

    /// 正在放的这首被刮到了新的标签和封面。
    private static var retagged: Song {
        var song = playing
        song.title = "Paper Lantern (2026 Mix)"
        song.coverArtFileName = "lantern-new.jpg"
        return song
    }

    func testMenuContentKeepsTheSameSourceUntilWhatItShowsChanges() {
        let keeper = StableMenuContentKeeper<String, Text>()
        let first = keeper.source(showing: "Paper Lantern") { Text(verbatim: $0) }
        // 父视图每重画一次都带来一份新的闭包;要显示的没变就还是同一个引用,逐字节比也认得出没变。
        let redrawn = keeper.source(showing: "Paper Lantern") { Text(verbatim: $0 + "!") }
        XCTAssertTrue(redrawn === first)
        let renamed = keeper.source(showing: "Quiet Harbor") { Text(verbatim: $0) }
        XCTAssertFalse(renamed === first)
        XCTAssertEqual(renamed.shown, "Quiet Harbor")
    }

    func testOpenMenuRowIgnoresUnrelatedUpdatesAndFollowsWhatItShows() async throws {
        let driver = OpenMenuDriver()
        try await show(OpenMenuRowProbe(driver: driver))
        let built = driver.built
        XCTAssertGreaterThan(built, 0)

        let unrelated = "primuse.test.openMenu.position"
        defer { UserDefaults.standard.removeObject(forKey: unrelated) }
        for round in 1...4 {
            let bodies = driver.bodies
            driver.revision += 1
            UserDefaults.standard.set(round, forKey: unrelated)
            try await waitUntil { driver.bodies > bodies }
            XCTAssertGreaterThan(driver.bodies, bodies, "The row still follows everything it reads")
        }
        try await settle()
        XCTAssertEqual(driver.built, built, "Nothing shown has changed, so the open menu must not be rebuilt")

        driver.song.title = "Paper Lantern (2026 Mix)"
        try await waitUntil { driver.shown == driver.song.title }
        XCTAssertEqual(driver.shown, "Paper Lantern (2026 Mix)")
        XCTAssertGreaterThan(driver.built, built)
    }

    func testRowMenuIsRebuiltOnlyForItsOwnRow() async throws {
        let driver = OpenMenuDriver()
        try await show(OpenRowMenuProbe(driver: driver))
        let built = driver.built
        XCTAssertGreaterThan(built, 0)
        for _ in 1...4 {
            let bodies = driver.bodies
            driver.revision += 1
            try await waitUntil { driver.bodies > bodies }
            XCTAssertGreaterThan(driver.bodies, bodies)
        }
        try await settle()
        XCTAssertEqual(driver.built, built, "Other rows being written back must not rebuild this row's open menu")

        driver.song.title = "Paper Lantern (2026 Mix)"
        try await waitUntil { driver.shown == driver.song.title }
        XCTAssertEqual(driver.shown, "Paper Lantern (2026 Mix)")
        XCTAssertGreaterThan(driver.built, built)

        let song = driver.song
        let key = SongRowView(song: song).menuKey(.songRowActionMenu)
        XCTAssertEqual(SongRowView(song: song, isPlaying: true, trackNumber: 7).menuKey(.songRowActionMenu), key)
        XCTAssertNotEqual(SongRowView(song: song, onRemoveFromPlaylist: {}).menuKey(.songRowActionMenu), key)
        XCTAssertNotEqual(SongRowView(song: song, canDeleteSourceFile: true).menuKey(.songRowActionMenu), key)
        XCTAssertNotEqual(SongRowView(song: song).menuKey(.songRowContextMenu), key)
    }

    /// 扫描一直在改源的歌曲数,开着的歌曲菜单不能跟着重建;这一行自己换了资料,那几项带着的歌要换成新的,
    /// 不然下载、设置播放时间段还照着旧的那份做。
    func testRowMenuItemsIgnoreSourceCountersButTakeTheirRowsNewValues() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("RowMenu-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectory = directory
        let sources = SourcesStore(storageDirectoryURL: directory)
        try sources.addDurably(MusicSource(id: "music", name: "Music", type: .webdav))
        let driver = OpenMenuDriver()
        let probe = StableMenuContentProbe()
        try await show(RowMenuItemsProbe(driver: driver)
            .environment(sources)
            .environment(SourceManager(sourcesProvider: { [] })), probe: probe)
        try await expectSources(2, in: probe)

        sources.reconcileLocalSongCounts(["music": 12])
        XCTAssertEqual(sources.source(id: "music")?.songCount, 12)
        try await expectSources(2, in: probe, "A song count is not on the menu")

        driver.song.title = "Paper Lantern (2026 Mix)"
        try await expectSources(4, in: probe, "Both items must act on the new row")
    }

    /// 任何一张歌单换了成员(扫描后跟服务器同步、iCloud 送来),这两项都要重问一遍;问出来没变,开着的菜单就不重建。
    /// 同一行换成另一首、真的点了喜欢、连上了相邻那首才换。
    func testRowPlaylistItemsIgnoreOtherPlaylists() async throws {
        let library = try await makePlayingLibrary().library
        let driver = OpenMenuDriver()
        driver.song = Self.playing
        let probe = StableMenuContentProbe()
        try await show(RowPlaylistItemsProbe(driver: driver).environment(library), probe: probe)
        try await expectSources(2, in: probe)

        let playlist = library.createPlaylist(name: "Evening Walk", songIDs: [Self.next.id])
        XCTAssertTrue(library.contains(songID: Self.next.id, inPlaylist: playlist.id))
        try await expectSources(2, in: probe, "Another playlist's members are not on the menu")

        driver.song = Self.next
        try await expectSources(4, in: probe, "A row showing another song must not keep the last one's buttons")

        library.toggleLiked(songID: Self.next.id)
        XCTAssertTrue(library.isLiked(songID: Self.next.id))
        try await expectSources(5, in: probe, "Only the like item shows something else")
        library.setShuffleLinked(songID: Self.next.id, direction: .previous, isLinked: true)
        XCTAssertTrue(library.isShuffleLinked(songID: Self.next.id, direction: .previous))
        try await expectSources(6, in: probe, "Only the shuffle link shows something else")
    }

    /// 整份迷你条长按菜单,加上播放页「更多」里自己读状态的几行,接着真的曲库和播放器:批量刮削写回别的歌、
    /// 给正在放的这首换标签、扫描进来新歌、别处写一次设置,都不重建;这首歌真的不在资料库里了才跟着变。
    func testPlayerMenuRowsStayPutWhileTheLibraryIsRewritten() async throws {
        let (library, player) = try await makePlayingLibrary()
        // 模拟器里可能留着别的测试改过的菜单设置,少显示一行份数就对不上:设置另放一份。
        let suite = "OpenMenu-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let probe = StableMenuContentProbe()
        try await show(VStack {
            MiniPlayerMenuItems(libraryActions: NowPlayingLibraryActions())
            LyricsLanguageFontMenu()
            SongPlaybackRangeMenuItems(currentSong: { player.currentSong }) { _ in }
        }
        .onOpenLibraryDestination { _ in }
        .environment(library)
        .environment(player), probe: probe, defaults: defaults)
        // 迷你条菜单自己、里面的悬浮歌词那一组、「迷你条歌词」的开关、「在资料库中显示」,再加歌词字体和播放时间段。
        // 正好六份:哪一行丢了外面那一层,这里就少一份。
        try await expectSources(6, in: probe)

        var scraped = Self.next
        scraped.title = "Glass Orchard (Live)"
        scraped.genre = "Folk"
        try await writeBack(scraped, to: library)
        player.currentSong = Self.retagged
        try await writeBack(Self.retagged, to: library)
        try await scanInAnotherSong(to: library)
        defaults.set(15, forKey: "primuse.test.openMenu.position")
        try await expectSources(6, in: probe, "Rows written back in the background must not rebuild an open menu")

        _ = library.deleteSong(Self.retagged)
        try await waitUntil { probe.sourcesMade.count > 6 }
        XCTAssertGreaterThan(probe.sourcesMade.count, 6)
    }

    /// 「在资料库中显示」单独挂一份:扫描每进来一批歌它都要重问,曾经次次带着开着的菜单重建。
    /// 数的是它自己那一份,少了外面那一层就一份也没有。
    func testShowInLibraryRowStaysPutThroughRetagsAndScans() async throws {
        let (library, player) = try await makePlayingLibrary()
        let probe = StableMenuContentProbe()
        try await show(ShowCurrentSongInLibraryButton()
            .onOpenLibraryDestination { _ in }
            .environment(library)
            .environment(player), probe: probe)
        try await expectSources(1, in: probe)

        player.currentSong = Self.retagged
        try await writeBack(Self.retagged, to: library)
        try await expectSources(1, in: probe, "New tags on the playing song do not move it")
        try await scanInAnotherSong(to: library)
        try await expectSources(1, in: probe, "Songs scanned in do not move it either")

        _ = library.deleteSong(Self.retagged)
        try await expectSources(2, in: probe, "Gone from the library, so the row goes too")
    }

    /// 播放页整份「更多」拿来比的那一份里,跟着正在放的这首走的几样。原来把整首歌、连同下一首放进来比,
    /// 后台每写回一次就算变了;现在给它换标签封面、写回下一首,算出来都是同一份,菜单上真有的变了才不同。
    func testPlayerMenuStateStaysEqualWhileItsSongsAreWrittenBack() async throws {
        typealias SongState = NowPlayingMoreMenuSnapshot.CurrentSong
        let (library, player) = try await makePlayingLibrary()
        let sources = SourcesStore(storageDirectoryURL: try XCTUnwrap(tempDirectory))
        try sources.addDurably(MusicSource(id: "music", name: "Music", type: .webdav))
        player.setQueue([Self.playing, Self.next])
        player.shuffleEnabled = false
        player.repeatMode = .off
        player.currentSong = Self.playing
        func state(hidden: Set<NowPlayingMenuItem> = []) -> SongState {
            SongState.shown(player: player, library: library, sourcesStore: sources, hidden: hidden)
        }
        let opened = state()
        XCTAssertEqual(opened.id, Self.playing.id)
        XCTAssertTrue(opened.isInLibrary)
        XCTAssertTrue(opened.canDeleteSourceFile)
        XCTAssertTrue(opened.canDislike)
        XCTAssertTrue(opened.offersPlaybackRange)
        XCTAssertTrue(opened.offersSavedTransition)
        XCTAssertEqual(opened.shuffleLink?.nextTitle, Self.next.title)
        XCTAssertFalse(opened.offersCueRemoval)

        var scraped = Self.next
        scraped.genre = "Folk"
        scraped.coverArtFileName = "orchard-new.jpg"
        try await writeBack(scraped, to: library)
        XCTAssertEqual(state(), opened, "Writing back the next song must not rebuild the open menu")
        player.currentSong = Self.retagged
        try await writeBack(Self.retagged, to: library)
        XCTAssertEqual(state(), opened, "New tags on the playing song must not rebuild it either")

        // 相邻那首的歌名写在「随机时连播」里,改了要跟上。
        scraped.title = "Glass Orchard (Live)"
        try await writeBack(scraped, to: library)
        XCTAssertEqual(state().shuffleLink?.nextTitle, scraped.title)
        let renamed = state()
        library.setDisliked(songID: Self.playing.id, isDisliked: true)
        XCTAssertTrue(state().isDisliked)
        XCTAssertNotEqual(state(), renamed)

        let trimmed = state(hidden: [.delete, .dislike, .savedTransition, .shuffleLink])
        XCTAssertFalse(trimmed.canDeleteSourceFile || trimmed.canDislike || trimmed.offersSavedTransition)
        XCTAssertNil(trimmed.shuffleLink)
        player.currentSong = nil
        XCTAssertEqual(state(), SongState())
    }

    func testPlaybackRangeRowsFollowTheRangeAndRecordTheNewestTags() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MenuRange-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectory = directory
        let store = SongPlaybackRangeStore(storeURL: directory.appendingPathComponent("ranges.json"))
        func shown(_ song: Song?) -> SongPlaybackRangeMenuItems.Shown {
            SongPlaybackRangeMenuItems.shown(for: song, showsPlaybackRange: true, showsClipExport: true, store: store)
        }
        let song = OpenMenuDriver().song
        store.setRange(SongPlaybackRange(start: 12, end: 48, isEnabled: true), for: song)
        let opened = shown(song)
        XCTAssertEqual(opened.range, SongPlaybackRange(start: 12, end: 48, isEnabled: true))

        var scraped = song
        scraped.title = "Paper Lantern (2026 Mix)"
        scraped.coverArtFileName = "lantern-new.jpg"
        XCTAssertEqual(shown(scraped), opened, "New tags on the same song must not rebuild its open menu")

        // 拨开关时按此刻的资料记,别的设备靠歌名认这首歌。
        store.setEnabled(false, for: scraped)
        XCTAssertEqual(store.records[song.id]?.title, scraped.title)
        XCTAssertEqual(shown(scraped).range?.isEnabled, false)
        XCTAssertNotEqual(shown(scraped), opened)
        XCTAssertEqual(shown(nil), SongPlaybackRangeMenuItems.Shown())
    }

    func testAlbumAndArtistLinksStayWhileTheSameSongIsResolvedAgain() {
        var song = OpenMenuDriver().song
        let links = NowPlayingResolvedSongLinks(
            identity: NowPlayingSongLinkIdentity(song: song),
            artists: [Artist(id: "artist-1", name: "Mira Vale")],
            album: Album(id: "album-1", title: "Quiet Harbor", artistName: "Mira Vale")
        )
        song.albumTitle = "Quiet Harbor (Deluxe)"
        XCTAssertNotEqual(links.identity, NowPlayingSongLinkIdentity(song: song))
        XCTAssertEqual(links.knownAlbum(for: song)?.id, "album-1")
        XCTAssertEqual(links.knownArtists(for: song).map(\.id), ["artist-1"])

        let next = Song(id: "menu-next", title: "Slow Tide", artistName: "Tove Lind",
                        fileFormat: .flac, filePath: "/tide.flac", sourceID: "music")
        XCTAssertNil(links.knownAlbum(for: next))
        XCTAssertTrue(links.knownArtists(for: next).isEmpty)
    }

    func testSongInfoShowsASavedEditUntilTheLibraryRowMovesOn() {
        let opened = OpenMenuDriver().song
        var edited = opened
        edited.title = "Paper Lantern (Edited)"
        let edit = SongInfoSheet.SavedEdit(song: edited, storedRow: opened)
        XCTAssertEqual(SongInfoSheet.shownSong(opened: opened, stored: opened, edit: nil), opened)
        XCTAssertEqual(SongInfoSheet.shownSong(opened: opened, stored: opened, edit: edit), edited)

        var scraped = edited
        scraped.genre = "Folk"
        XCTAssertEqual(SongInfoSheet.shownSong(opened: opened, stored: scraped, edit: edit), scraped,
                       "A row written back later must replace the copy saved from this page")
        XCTAssertEqual(SongInfoSheet.shownSong(opened: opened, stored: nil, edit: .init(song: edited, storedRow: nil)), edited)
        XCTAssertEqual(SongInfoSheet.shownSong(opened: opened, stored: nil, edit: nil), opened)
    }

    func testTranscriptProgressDoesNotRewriteTheOpenMenu() {
        typealias Sheet = SpokenTranscriptGenerationSheet
        XCTAssertEqual(Sheet.menuPhaseText(.transcribing(0.1)), Sheet.menuPhaseText(.transcribing(0.9)))
        XCTAssertEqual(Sheet.menuPhaseText(.fetchingAudio(0.1)), Sheet.menuPhaseText(.fetchingAudio(0.9)))
        XCTAssertEqual(Sheet.menuPhaseText(.uploadingAudio(0.1)), Sheet.menuPhaseText(.uploadingAudio(0.9)))
        XCTAssertNotEqual(Sheet.menuPhaseText(.convertingAudio), Sheet.menuPhaseText(.finishing))
        XCTAssertTrue(Sheet.phaseText(.transcribing(0.42)).contains("42"), "The page and the panel keep the percentage")
    }

    func testMusicHapticsVisibilityPersistsIndependentlyOfOtherPlaybackActions() {
        XCTAssertTrue(NowPlayingMenuGroup.playback.defaultItems.contains(.musicHaptics))
        XCTAssertFalse(SpokenWordMenuItemsEditor.audiobookGroups.flatMap(\.1).contains(.musicHaptics))
        XCTAssertFalse(SpokenWordMenuItemsEditor.podcastGroups.flatMap(\.1).contains(.musicHaptics))
        let hidden = NowPlayingControlLayout.default.settingMenuItem(.musicHaptics, visible: false)
        let restored = NowPlayingControlLayout.decode(hidden.encoded())
        XCTAssertFalse(restored.showsMenuItem(.musicHaptics))
        XCTAssertTrue(restored.showsMenuItem(.equalizer))
        XCTAssertTrue(restored.settingMenuItem(.musicHaptics, visible: true).showsMenuItem(.musicHaptics))
    }

    func testMiniPlayerArtistInGapsAndCarouselAreConfigurableInMusicPlaybackGroup() {
        let audiobookItems = SpokenWordMenuItemsEditor.audiobookGroups.flatMap(\.1)
        let podcastItems = SpokenWordMenuItemsEditor.podcastGroups.flatMap(\.1)
        let specs: [(NowPlayingMenuItem, String, String)] = [
            (.miniPlayerArtistInGaps, "person", "mini_player_show_artist_in_gaps"),
            (.carousel, "rectangle.3.group", "player_carousel_title"),
        ]
        for (item, symbol, key) in specs {
            let groups = NowPlayingMenuItemsEditor.groups.filter { $0.1.contains(item) }
            XCTAssertEqual(groups.count, 1)
            XCTAssertEqual(groups.first?.0, NowPlayingMenuGroup.playback.titleKey)
            XCTAssertFalse(audiobookItems.contains(item))
            XCTAssertFalse(podcastItems.contains(item))
            XCTAssertTrue(item.isOfferedInEditor)
            XCTAssertEqual(item.editorSymbol, symbol)
            XCTAssertEqual(item.editorTitleKey, LocalizedStringKey(key))
            let localized = String(localized: String.LocalizationValue(key))
            XCTAssertNotEqual(localized, key)
            XCTAssertFalse(localized.isEmpty)
        }
    }

    func testHidingMiniPlayerArtistInGapsAndCarouselRemovesTheirMenuRows() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MenuToggleHide-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectory = directory

        let suite = "MenuToggleHide-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: PlayerAppearancePreferences.miniPlayerLyricsKey)

        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.lockScreenLyricsEnabled = false
        let player = AudioPlayerService(
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
        player.currentSong = Self.playing
        defer { player.currentSong = nil }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        window.rootViewController = host
        window.isHidden = false
        addTeardownBlock { @MainActor in
            window.rootViewController = nil
            AccessibilityTreeForTests.tearDown(window)
        }

        func render(_ view: some View) async throws {
            host.rootView = AnyView(view.environment(player).defaultAppStorage(defaults))
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try await settle()
        }

        func hasIdentifier(_ identifier: String) -> Bool {
            AccessibilityTreeForTests.first(in: window) {
                AccessibilityTreeForTests.identifier(of: $0) == identifier
            } != nil
        }

        // 默认配置下，迷你歌词开启时菜单中同时出现「迷你歌词」和「间奏显示歌手」。
        try await render(VStack { FloatingLyricsMenuItems() })
        XCTAssertTrue(hasIdentifier("miniPlayerLyricsToggle"))
        XCTAssertTrue(hasIdentifier("miniPlayerArtistInGapsToggle"))

        // 自定义播放组顺序时按单项渲染，两项互不重复。
        try await render(VStack { FloatingLyricsMenuItems(item: .miniPlayerLyrics) })
        XCTAssertTrue(hasIdentifier("miniPlayerLyricsToggle"))
        XCTAssertFalse(hasIdentifier("miniPlayerArtistInGapsToggle"))

        try await render(VStack { FloatingLyricsMenuItems(item: .miniPlayerArtistInGaps) })
        XCTAssertFalse(hasIdentifier("miniPlayerLyricsToggle"))
        XCTAssertTrue(hasIdentifier("miniPlayerArtistInGapsToggle"))

        // 关闭「间奏显示歌手」菜单项后，菜单里只保留「迷你歌词」，设置页两项仍保持完整。
        let hiddenArtist = NowPlayingControlLayout.default.settingMenuItem(.miniPlayerArtistInGaps, visible: false)
        defaults.set(hiddenArtist.encoded(), forKey: NowPlayingControlLayout.musicStorageKey)
        try await render(VStack { FloatingLyricsMenuItems() })
        XCTAssertTrue(hasIdentifier("miniPlayerLyricsToggle"))
        XCTAssertFalse(hasIdentifier("miniPlayerArtistInGapsToggle"))

        try await render(VStack { FloatingLyricsMenuItems(item: .miniPlayerArtistInGaps) })
        XCTAssertFalse(hasIdentifier("miniPlayerLyricsToggle"))
        XCTAssertFalse(hasIdentifier("miniPlayerArtistInGapsToggle"))

        try await render(Form { MiniPlayerLyricsToggles(inMenu: false) })
        XCTAssertTrue(hasIdentifier("miniPlayerLyricsToggle"))
        XCTAssertTrue(hasIdentifier("miniPlayerArtistInGapsToggle"))

        // 「转轮切换」受 NowPlayingMoreMenuSnapshot.shows(.carousel) 控制。
        func makeMenuItems(hidden: Set<NowPlayingMenuItem>) -> NowPlayingMoreMenuItems {
            let snapshot = NowPlayingMoreMenuSnapshot(
                hiddenMenuItems: hidden, lyricsOnly: false, song: .init(id: Self.playing.id),
                isSpokenWord: false, isPodcastEpisode: false,
                canOpenPodcastEpisode: false, canOpenPodcastShow: false,
                showsPodcastMarkPlayed: false, showsPodcastDownload: false,
                spokenWordVideoShown: nil, transcriptGeneration: nil,
                canImportTranscripts: false, textExportFormats: [],
                podcastShareURL: nil, canOpenBook: false, hasChapterList: false,
                hasSong: true, isScrapingCurrentSong: false,
                canReloadLyricsFromSource: false, isReloadingLyricsFromSource: false,
                isAppleMusicMode: false, appleMusicCatalogURL: nil,
                offersTextPreferences: false, showsLyricsWeight: false,
                showsFullScreenAction: false, canOpenAlbum: false, canOpenArtist: false,
                canShare: false, showsAddToPlaylist: false, showsCastAction: false,
                showsSleepTimer: false, showsRepeatChapter: false, isRepeatingChapter: false,
                offersPlaybackRateControls: false, castingRendererName: nil,
                isSleepTimerActive: false, sleepTimerSummary: nil,
                lyricsFontScale: 1.0, lyricsTranslationFontScale: 0.0,
                showsCompanionFontSize: false, transcriptOffsetItemKey: nil,
                transcriptOffsetItemDelay: 0, lyricsTimingDelay: nil,
                canChangePlaybackRate: false, showsEqualizer: false, showsAudioEffects: false,
                equalizerBypassTitle: nil, playbackRate: 1.0, isSpeedOnlyForThisSong: false,
                pitchSemitones: 0, pitchAvailability: .notOffered,
                isLyricsTranslationEnabled: false, lyricsTranslationMode: .system,
                offersSmartLyricsTranslation: false, offersBaiduLyricsTranslation: false,
                lyricsHaveBundledTranslations: false, showsBundledLyricsTranslations: false,
                fallbackActions: [], spokenFallbackActions: [],
                isLandscape: false, isShowingLyrics: false, isShuffleEnabled: false,
                shufflePreference: .uniform, repeatBehavior: .off, offersEachTrackStops: false,
                showsContinueMedley: false, canStartMedley: false, canStartKaraoke: false,
                medleyPlayQueueTitle: "", colorScheme: .light, colorSchemeContrast: .standard,
                columnOverflow: .init(), barToolColumnSide: nil, isBarToolColumnOn: false,
                isCurrentLiked: false, isSavingLibrarySong: false,
                showsPlaybackRange: false, showsClipExport: false, showsScrape: false,
                showsSongRadio: false, isStartingSongRadio: false, showsSimilarSongs: false,
                showsComments: false, showsTagEditor: false, showsLyricsEditor: false,
                showsSongInfo: false, showsLyricsMotion: false, fullscreenEffectIsNative: false,
                immersiveShowsArtwork: nil, menuOrder: .default
            )
            return NowPlayingMoreMenuItems(
                snapshot: snapshot,
                barToolColumn: .constant(false),
                lyricsFontScale: .constant(1.0),
                lyricsTranslationFontScale: .constant(0.0),
                playbackRate: .constant(1.0),
                pitchSemitones: .constant(0),
                equalizer: player.equalizerService,
                onEnterFullScreen: {}, onAddToPlaylist: {}, onScrape: {},
                onReloadLyricsFromSource: {}, onStartSongRadio: {}, onShowSimilarSongs: {},
                onShowComments: {}, onEditTags: {}, onEditLyrics: {}, onShowSongInfo: {},
                onOpenAlbum: {}, onOpenArtist: {}, onOpenBook: {}, onOpenPodcastShow: {},
                onMarkPodcastPlayed: {}, onSetShowsSpokenWordVideo: { _ in },
                onGenerateTranscript: {}, onImportTranscripts: {}, onExportText: { _ in },
                onShowChapterList: {}, onOpenInAppleMusic: {}, onShare: {},
                onShowCastPicker: {}, onToggleLike: {}, onToggleLyrics: {}, onOpenQueue: {},
                onAddBookmark: {}, onOpenUpNext: {}, onToggleDislike: {},
                playbackRangeSong: { nil }, onEditPlaybackRange: { _ in },
                onSaveTransition: {}, onSetShuffleLink: { _, _ in },
                onShowEffectPicker: {}, onAdjustLyricsTiming: {}, onLockControls: {},
                onToggleOrientation: {}, onSelectLyricsTranslation: { _ in },
                onSetBundledLyricsTranslationsShown: { _ in }, onToggleImmersiveArtwork: {},
                onShowSleepTimer: {}, onToggleRepeatChapter: {}, onOpenAudioPanel: { _ in },
                onShowEqualizerBypassNotice: {}, onShowPitchNotice: { _, _ in },
                onToggleShuffle: {}, onSelectShufflePreference: { _ in },
                onSelectRepeatBehavior: { _ in }, onStartMedley: {},
                onContinueMedleySongInFull: {}, onStartKaraoke: {},
                singAlongDock: SingAlongDockPresentation(),
                onRemoveCueTrack: {}, onDelete: {}
            )
        }

        let onlyCarouselVisible = Set(NowPlayingMenuItem.allCases).subtracting([.carousel])
        try await render(VStack { makeMenuItems(hidden: onlyCarouselVisible).menuGroupSection(.playback) })
        XCTAssertTrue(hasIdentifier("nowPlaying.menu.carouselSettings"))

        try await render(VStack { makeMenuItems(hidden: Set(NowPlayingMenuItem.allCases)).menuGroupSection(.playback) })
        XCTAssertFalse(hasIdentifier("nowPlaying.menu.carouselSettings"))
    }

    func testDuoTitleGroupOnlyReservesSpaceForVisibleButtonTargets() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TitleGroup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectory = directory
        let player = AudioPlayerService(
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
        defer { player.currentSong = nil }
        let appearance = NowPlayingAppearance(colorScheme: .light, contrast: .standard)
        let context = NowPlayingPreviewContext(
            canvas: .current(verticalBar: .trailing), selectedSlot: nil, slotMode: .plain,
            strokeScale: 1, animatesStage: false, onSelect: { _ in }
        )
        func previewSize(_ controls: NowPlayingToolColumnTitleControls, lyrics: Bool = false) -> CGSize {
            let preview = PreviewTitleToolGroup(
                context: context, appearance: appearance, layout: .default,
                lyrics: lyrics ? .default : nil, titleStorage: controls.encoded()
            )
            let host = UIHostingController(rootView: preview.environment(player).fixedSize())
            return host.sizeThatFits(in: CGSize(width: 400, height: 80))
        }

        var song = Song(id: "title", title: "Lantern", duration: 180, fileFormat: .flac,
                        filePath: "lantern.flac", sourceID: "test")
        player.currentSong = song
        let single = NowPlayingToolColumnTitleControls.default.placing(.action(.like), in: .primary)
        let pair = single.placing(.action(.queue), in: .secondary)
        XCTAssertEqual(previewSize(.default), .zero)
        XCTAssertEqual(previewSize(single), CGSize(width: 44, height: 44))
        XCTAssertEqual(previewSize(pair), CGSize(width: 88, height: 44))
        XCTAssertEqual(previewSize(pair, lyrics: true), CGSize(width: 132, height: 44))
        XCTAssertEqual(previewSize(pair.placing(.action(.karaoke), in: .primary), lyrics: true), CGSize(width: 88, height: 44))

        song.mvPath = "lantern.mp4"
        player.currentSong = song
        XCTAssertEqual(previewSize(.default), CGSize(width: 44, height: 44))
        XCTAssertEqual(previewSize(pair, lyrics: true), CGSize(width: 176, height: 44))
        song.mvPath = song.filePath
        player.currentSong = song
        XCTAssertEqual(previewSize(.default), .zero)
    }

    func testQueueToolbarUsesBorderlessMoreIconAndShufflePreferenceActivatesShuffle() throws {
        XCTAssertEqual(QueueView.moreToolbarSymbolName, "ellipsis")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QueueToolbar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectory = directory

        let suite = "QueueToolbar-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.lockScreenLyricsEnabled = false
        let player = AudioPlayerService(
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )

        let one = Song(id: "q-1", title: "One", artistName: "Artist", duration: 180, fileFormat: .flac, filePath: "", sourceID: "s")
        let two = Song(id: "q-2", title: "Two", artistName: "Artist", duration: 180, fileFormat: .flac, filePath: "", sourceID: "s")

        player.queueEntries = [QueueEntry(song: one)]
        player.currentSong = one
        QueueView.selectShufflePreference(.rareSongs, on: player)
        XCTAssertEqual(player.playbackSettings.shufflePreference, .rareSongs)
        XCTAssertFalse(player.shuffleEnabled)

        player.queueEntries = [one, two].map { QueueEntry(song: $0) }
        QueueView.selectShufflePreference(.frequentSongs, on: player)
        XCTAssertEqual(player.playbackSettings.shufflePreference, .frequentSongs)
        XCTAssertTrue(player.shuffleEnabled)
        XCTAssertEqual(player.repeatMode, .off)

        player.applyPlaybackOrderMode(.repeatAll)
        XCTAssertFalse(player.shuffleEnabled)
        XCTAssertEqual(player.repeatMode, .all)
        QueueView.selectShufflePreference(.rareArtists, on: player)
        XCTAssertEqual(player.playbackSettings.shufflePreference, .rareArtists)
        XCTAssertTrue(player.shuffleEnabled)
        XCTAssertEqual(player.repeatMode, .all)

        player.applyPlaybackOrderMode(.repeatOne)
        XCTAssertEqual(player.repeatMode, .one)
        QueueView.selectShufflePreference(.uniform, on: player)
        XCTAssertEqual(player.playbackSettings.shufflePreference, .uniform)
        XCTAssertTrue(player.shuffleEnabled)
        XCTAssertEqual(player.repeatMode, .all)

        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("Library"))
        testLibrary = library
        let host = UIHostingController(
            rootView: QueueView(player: player)
                .environment(library)
                .environment(SourceManager(sourcesProvider: { [] }))
        )
        host.loadViewIfNeeded()
        host.view.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        host.view.layoutIfNeeded()
    }
}
#endif
