import AppKit
import os
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// U10:Mac 主窗口各入口落到哪种页 —— 侧栏的「音乐源」与单个源、标题栏「工具」的四个弹框 —— 以及它们的显示规则:
/// 音乐源、单个源、歌词转换、重复歌曲、缓存同步读目录(或不读曲库),随可用就画;设备互传自 U12 起也从目录列,
/// 随可用就画。新建智能歌单、AI 歌单的编辑器读目录,收用户输入(模型被放掉时挂着不拆)。
@MainActor
final class MacPageKindRoutingTests: XCTestCase {
    func testSourcesToolsAndEditorsRouteToTheirReadiness() {
        XCTAssertEqual(MacRoute.sources.pageKind, .sources)
        XCTAssertEqual(MacRoute.source("a-source").pageKind, .source)
        XCTAssertEqual(MacRoute.section(.releaseDate).pageKind, .section(.releaseDate))
        for route in [MacRoute.sources, .source("a-source"), .section(.releaseDate)] {
            XCTAssertEqual(route.pageKind.readiness, .catalog, "\(route)")
        }
        for tool in MacTool.allCases {
            let kind = tool.pageKind
            if tool == .deviceTransfer {
                XCTAssertEqual(kind, .transferTool)
                XCTAssertEqual(kind.readiness, .catalog, "U12: the send side lists each source from the catalog")
                XCTAssertTrue(MacPageKind.showsContent(kind.readiness, isUsable: true, isReady: false))
            } else {
                XCTAssertEqual(kind, .tool, "\(tool)")
                XCTAssertEqual(kind.readiness, .catalog, "\(tool)")
                XCTAssertTrue(MacPageKind.showsContent(kind.readiness, isUsable: true, isReady: false), "\(tool)")
            }
        }
        XCTAssertEqual(MacPageKind.smartPlaylistEditor.readiness, .catalog)
        XCTAssertTrue(MacPageKind.smartPlaylistEditor.keepsInputOnRelease)
    }
}

@MainActor
final class MacSongScrollAuditOptimizationTests: XCTestCase {
    func testToolbarLayoutKeepsWindowWidthStableWhenFilterCountAppears() async throws {
        let model = ToolbarWidthFixtureModel()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 180),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ToolbarWidthFixtureView(model: model))
        window.contentView = host
        window.orderFront(nil)
        defer { window.contentView = nil; window.orderOut(nil); window.close() }

        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        let widthBefore = window.frame.width
        let minWidthBefore = window.minSize.width

        model.showsResultCount = true
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertEqual(window.frame.width, widthBefore, accuracy: 0.5)
        XCTAssertLessThanOrEqual(window.minSize.width, widthBefore + 0.5)
        XCTAssertEqual(window.minSize.width, minWidthBefore, accuracy: 0.5)
        XCTAssertEqual(host.bounds.width, widthBefore, accuracy: 0.5)
        let narrowHeight = model.measuredHeight

        window.setContentSize(NSSize(width: 1_400, height: 180))
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        let wideHeight = model.measuredHeight
        XCTAssertGreaterThan(narrowHeight, wideHeight + 10, "Narrow toolbar must wrap vertically instead of widening window")
    }

    func testScrollChromeModelTracksHeroScrollPinnedInsetAndVisibility() {
        let model = MacSongScrollChromeModel()
        model.heroHeight = 250
        model.stickyBarHeight = 70
        model.lastKnownViewportHeight = 600
        model.lastKnownScrollY = 0

        XCTAssertEqual(model.rowsOriginY, 320)
        XCTAssertTrue(model.isRowVisible(rowIndex: 0, rowCount: 1_472, rowHeight: 40))
        XCTAssertFalse(model.isRowVisible(rowIndex: 500, rowCount: 1_472, rowHeight: 40))

        let centered = model.centeredScrollOffset(forRow: 500, rowCount: 1_472, rowHeight: 40)
        XCTAssertNotNil(centered)
        model.lastKnownScrollY = centered ?? 0
        XCTAssertTrue(model.isRowVisible(rowIndex: 500, rowCount: 1_472, rowHeight: 40))
    }

    func testOnDemandContextMenuBuildsExpectedSongActions() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaultsName = "MacSongContextMenuTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer {
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        await library.whenReady()
        let sources = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        let manager = SourceManager(sourcesProvider: { [] })
        let backfill = MetadataBackfillService(library: library, sourceManager: manager)
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
        let song = Song(
            id: "audit-song-1", title: "Audit Track 0001", albumTitle: "Audit Album 01",
            artistName: "Audit Artist 01", duration: 73, fileFormat: .wav, filePath: "/audit/01.wav",
            sourceID: "local-audit"
        )
        var playedID: String?
        let menu = MacSongContextMenuBuilder.buildMenu(
            for: song,
            library: library,
            player: player,
            sourceManager: manager,
            sourcesStore: sources,
            backfill: backfill,
            actions: MacSongContextMenuActions(
                play: { playedID = $0.id },
                showInfo: { _ in },
                scrape: { _ in },
                editTags: { _ in },
                editLyrics: { _ in },
                addToPlaylist: { _ in },
                rereadTags: { _ in },
                openPlaybackRange: { _, _ in },
                share: { _ in }
            )
        )
        XCTAssertGreaterThanOrEqual(menu.items.count, 10)
        let playItem: NSMenuItem = try XCTUnwrap(menu.items.first)
        XCTAssertTrue(playItem.isEnabled)
        _ = playItem.target?.perform(playItem.action, with: playItem)
        XCTAssertEqual(playedID, song.id)
    }

    func testBottomBarExposesAccessibleLyricsQueueAndAdjustableScrubber() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaultsName = "MacBottomBarA11yTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let previousPlayback = PlaybackState.load()
        let previousLyrics = LyricsSnapshot.load()
        defer {
            if let previousPlayback { previousPlayback.save() } else { PlaybackState.clear() }
            if let previousLyrics { previousLyrics.save() } else { LyricsSnapshot.clear() }
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        await library.whenReady()
        let sources = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        let manager = SourceManager(sourcesProvider: { [] })
        let scraper = MusicScraperService(sourceManager: manager, checkpointDirectory: directory.appendingPathComponent("scrape"))
        let scraperSettings = ScraperSettingsStore(defaults: defaults)
        let playbackSettings = PlaybackSettingsStore(defaults: defaults)
        let player = AudioPlayerService(
            library: library,
            playbackSettings: playbackSettings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
        let batchRemoval = SongBatchRemovalService(
            library: library, sourceManager: manager, sourcesStore: sources, player: player
        )
        let song = Song(
            id: "a11y-song", title: "Audit Track", artistName: "Audit Artist",
            duration: 300, fileFormat: .wav, filePath: "/audit.wav", sourceID: "local-audit"
        )
        player.currentSong = song
        player.duration = 300
        player.currentTime = 60
        defer { player.currentSong = nil }

        let bar = MacBottomBar()
            .environment(ThemeService())
            .environment(player)
            .environment(player.audioEngine)
            .environment(player.equalizerService)
            .environment(player.audioEffectsService)
            .environment(playbackSettings)
            .environment(library)
            .environment(manager)
            .environment(sources)
            .environment(scraper)
            .environment(scraperSettings)
            .environment(batchRemoval)
            .environment(\.locale, Locale(identifier: "en"))
            .defaultAppStorage(defaults)
        let host = NSHostingView(rootView: bar)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 90),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.contentView = nil; window.orderOut(nil); window.close() }

        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))

        var visited = Set<ObjectIdentifier>()
        var elements: [NSObject] = []
        func collect(_ object: NSObject) {
            guard visited.insert(ObjectIdentifier(object)).inserted else { return }
            elements.append(object)
            if let ax = object as? NSAccessibilityProtocol, let kids = ax.accessibilityChildren() as? [NSObject] {
                for child in kids { collect(child) }
            } else if object.responds(to: #selector(NSAccessibilityProtocol.accessibilityChildren)),
                      let kids = object.perform(#selector(NSAccessibilityProtocol.accessibilityChildren))?.takeUnretainedValue() as? [NSObject] {
                for child in kids { collect(child) }
            }
            if let view = object as? NSView {
                for subview in view.subviews { collect(subview) }
            }
        }
        collect(host)

        func axLabel(_ object: NSObject) -> String? {
            if let ax = object as? NSAccessibilityProtocol, let value = ax.accessibilityLabel(), !value.isEmpty {
                return value
            }
            if object.responds(to: #selector(NSAccessibilityProtocol.accessibilityLabel)),
               let value = object.perform(#selector(NSAccessibilityProtocol.accessibilityLabel))?.takeUnretainedValue() as? String,
               !value.isEmpty {
                return value
            }
            return nil
        }

        func axValue(_ object: NSObject) -> String? {
            if let ax = object as? NSAccessibilityProtocol {
                if let value = ax.accessibilityValue() as? String, !value.isEmpty { return value }
                if let desc = ax.accessibilityValueDescription(), !desc.isEmpty { return desc }
            }
            for selector in [#selector(NSAccessibilityProtocol.accessibilityValue), #selector(NSAccessibilityProtocol.accessibilityValueDescription)] {
                if object.responds(to: selector),
                   let value = object.perform(selector)?.takeUnretainedValue() as? String,
                   !value.isEmpty {
                    return value
                }
            }
            return nil
        }

        func performBoolSelector(_ object: NSObject, _ selector: Selector) -> Bool {
            guard object.responds(to: selector),
                  let imp = object.method(for: selector) else { return false }
            typealias ActionFn = @convention(c) (AnyObject, Selector) -> Bool
            return unsafeBitCast(imp, to: ActionFn.self)(object, selector)
        }

        let labels = elements.compactMap(axLabel)
        XCTAssertTrue(labels.contains("Lyrics"), "Expected Lyrics control in \(labels)")
        XCTAssertTrue(labels.contains("Queue"), "Expected Queue control in \(labels)")

        let scrubber = elements.first { axLabel($0) == "Playback Progress" }
        XCTAssertNotNil(scrubber, "Expected Playback Progress scrubber in \(labels)")
        if let scrubber {
            XCTAssertEqual(axValue(scrubber), "1:00 / 5:00")
            XCTAssertTrue(performBoolSelector(scrubber, #selector(NSAccessibilityProtocol.accessibilityPerformIncrement)))
            XCTAssertTrue(performBoolSelector(scrubber, #selector(NSAccessibilityProtocol.accessibilityPerformDecrement)))
        }
    }

    func testNativeNSTableViewPoolsCellsPrefetchesPreparedRectAndSyncsColumnsAndLocate() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaultsName = "MacNativeTableTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer {
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        await library.whenReady()
        let manager = SourceManager(sourcesProvider: { [] })
        let tableLayout = MacSongTableLayout(scope: .library, defaults: defaults)
        let chromeModel = MacSongScrollChromeModel()
        let selection = SongSelectionModel()
        let songs = (0..<1_500).map { index in
            Song(
                id: "native-\(index)",
                title: "Native Track \(index)",
                albumTitle: "Album \(index % 20)",
                artistName: "Artist \(index % 30)",
                duration: 180 + Double(index % 120),
                fileFormat: .flac,
                filePath: "/native/\(index).flac",
                sourceID: "src-1"
            )
        }

        let state = NativeTableFixtureState()
        var prefetchedRanges: [Range<Int>] = []
        var sortedCriteria: [LibrarySongSortCriterion] = []
        var menuBuiltForIDs: [String] = []
        var revealedSongIDs: [String] = []

        let rootView = NativeTableFixtureView(
            state: state,
            songs: songs,
            chromeModel: chromeModel,
            tableLayout: tableLayout,
            library: library,
            sourceManager: manager,
            selection: selection,
            onPrefetchRange: { prefetchedRanges.append($0) },
            onSort: { sortedCriteria.append($0) },
            onBuildMenu: { song in
                menuBuiltForIDs.append(song.id)
                let menu = NSMenu()
                menu.addItem(withTitle: "Play \(song.title)", action: nil, keyEquivalent: "")
                return menu
            },
            onLocateRevealed: { songID, _ in revealedSongIDs.append(songID) }
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: rootView)
        window.contentView = host
        window.orderFront(nil)
        defer { window.contentView = nil; window.orderOut(nil); window.close() }

        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()

        let scrollView = try XCTUnwrap(findDescendant(ofType: MacSongNativeScrollView.self, in: host))
        let tableView = try XCTUnwrap(scrollView.documentView as? MacSongNativeTableNSView)

        XCTAssertTrue(MacSongNativeTableNSView.isCompatibleWithResponsiveScrolling)
        XCTAssertEqual(tableView.numberOfRows, 1_500)
        XCTAssertNotNil(tableView.headerView, "Table mode must mount native pinned NSTableHeaderView")
        XCTAssertTrue(scrollView.hasHorizontalScroller)
        XCTAssertTrue(menuBuiltForIDs.isEmpty, "Context menus must never build during initial mount or scroll")

        // Verify preparedContentRect drives proactive prefetching and pooled row count stays bounded.
        let initialPrepared = NSRect(x: 0, y: 0, width: tableView.bounds.width, height: 1_200)
        tableView.prepareContent(in: initialPrepared)
        XCTAssertFalse(prefetchedRanges.isEmpty)

        var mountedRowViews = 0
        tableView.enumerateAvailableRowViews { _, _ in mountedRowViews += 1 }
        XCTAssertGreaterThan(mountedRowViews, 0)
        XCTAssertLessThan(mountedRowViews, 120, "Pooled NSTableView must only materialize viewport/prepared rows")

        // Verify native column resize & click-to-sort sync back to MacSongTableLayout / onSort.
        let artistColID = NSUserInterfaceItemIdentifier(MacSongsColumn.artist.rawValue)
        let artistCol: NSTableColumn = try XCTUnwrap(tableView.tableColumn(withIdentifier: artistColID))
        artistCol.width = 240
        NotificationCenter.default.post(
            name: NSTableView.columnDidResizeNotification,
            object: tableView,
            userInfo: ["NSTableColumn": artistCol]
        )
        XCTAssertEqual(tableLayout.width(.artist), 240, accuracy: 0.5)

        if let delegate = tableView.delegate {
            delegate.tableView?(tableView, didClick: artistCol)
        }
        XCTAssertEqual(sortedCriteria, [.artist])

        // Verify native column reorder blocks locked prefix/trailing columns and syncs valid moves.
        XCTAssertEqual(tableView.delegate?.tableView?(tableView, shouldReorderColumn: 0, toColumn: 4), false)
        XCTAssertEqual(tableView.delegate?.tableView?(tableView, shouldReorderColumn: 3, toColumn: 1), false)
        XCTAssertEqual(tableView.delegate?.tableView?(tableView, shouldReorderColumn: 3, toColumn: 4), true)
        let beforeOrder = tableLayout.activeColumns
        tableView.moveColumn(3, toColumn: 4)
        XCTAssertNotEqual(tableLayout.activeColumns, beforeOrder)

        // Verify Locate collapses hero, jumps to row 800, reveals it, and reports visibility.
        let locateID = UUID()
        state.locateRequest = MacSongNativeLocateRequest(requestID: locateID, songID: "native-800", rowIndex: 800)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()

        XCTAssertEqual(chromeModel.clampedVerticalOffset, chromeModel.heroHeight, accuracy: 0.5)
        XCTAssertGreaterThan(scrollView.contentView.bounds.minY, 20_000)
        XCTAssertEqual(revealedSongIDs, ["native-800"])
        XCTAssertEqual(chromeModel.nativeRowVisibilityProvider?("native-800"), true)
        XCTAssertEqual(chromeModel.nativeRowVisibilityProvider?("native-0"), false)

        // Verify on-demand context menu only constructs when invoked for a specific row.
        let builtMenu = tableView.onBuildMenuForRow?(800)
        XCTAssertEqual(menuBuiltForIDs, ["native-800"])
        XCTAssertEqual(builtMenu?.items.first?.title, "Play Native Track 800")

        // Verify switching to Compact mode hides header and horizontal scroller.
        state.isCompact = true
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertNil(tableView.headerView)
        XCTAssertFalse(scrollView.hasHorizontalScroller)
    }

    func testNativeTableAndCompactKeyboardMultiSelectionLocateAndContextMenu() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacNativeVerify-\(UUID().uuidString)")
        let defaultsName = "MacNativeVerify.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer {
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }

        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        await library.whenReady()
        let sourcesStore = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        let sourceManager = SourceManager(sourcesProvider: { [] })
        let backfill = MetadataBackfillService(
            library: library,
            sourceManager: sourceManager,
            storageDirectory: directory.appendingPathComponent("backfill")
        )
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )

        let songs = (0..<900).map { index in
            Song(
                id: "verify-\(index)",
                title: "Verify Track \(index)",
                albumTitle: "Album \(index % 12)",
                artistName: "Artist \(index % 8)",
                duration: 210,
                fileFormat: .flac,
                filePath: "/music/verify-\(index).flac",
                sourceID: "src-local"
            )
        }

        let previousClickBehavior = UserDefaults.standard.string(forKey: SongRowClickBehavior.storageKey)
        UserDefaults.standard.set(SongRowClickBehavior.select.rawValue, forKey: SongRowClickBehavior.storageKey)
        defer { UserDefaults.standard.set(previousClickBehavior, forKey: SongRowClickBehavior.storageKey) }

        for modeIsCompact in [false, true] {
            let chromeModel = MacSongScrollChromeModel()
            let tableLayout = MacSongTableLayout(scope: .library, defaults: defaults)
            let selection = SongSelectionModel()
            let state = NativeTableFixtureState()
            state.isCompact = modeIsCompact

            var playedIDs: [String] = []
            var infoIDs: [String] = []
            var scrapedIDs: [String] = []
            var editedTagIDs: [String] = []
            var editedLyricsIDs: [String] = []
            var addedPlaylistIDs: [String] = []
            var sharedIDs: [String] = []
            var revealedIDs: [String] = []
            var returnEmptySyncOrderedIDs = false

            let view = NativeTableFixtureView(
                state: state,
                songs: songs,
                chromeModel: chromeModel,
                tableLayout: tableLayout,
                library: library,
                sourceManager: sourceManager,
                selection: selection,
                orderedSongIDsProvider: { returnEmptySyncOrderedIDs ? [] : songs.map(\.id) },
                resolveAllSongIDs: { completion in completion(songs.map(\.id)) },
                onPrefetchRange: { _ in },
                onPlay: { playedIDs.append($0.id) },
                onSort: { _ in },
                onBuildMenu: { song in
                    MacSongContextMenuBuilder.buildMenu(
                        for: song,
                        library: library,
                        player: player,
                        sourceManager: sourceManager,
                        sourcesStore: sourcesStore,
                        backfill: backfill,
                        actions: MacSongContextMenuActions(
                            play: { playedIDs.append($0.id) },
                            showInfo: { infoIDs.append($0.id) },
                            scrape: { scrapedIDs.append($0.id) },
                            editTags: { editedTagIDs.append($0.id) },
                            editLyrics: { editedLyricsIDs.append($0.id) },
                            addToPlaylist: { addedPlaylistIDs.append($0.id) },
                            rereadTags: { _ in },
                            openPlaybackRange: { _, _ in },
                            share: { sharedIDs.append($0.id) }
                        )
                    )
                },
                onLocateRevealed: { songID, _ in revealedIDs.append(songID) }
            )

            let host = NSHostingView(rootView: view)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1120, height: 680),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.orderOut(nil); window.close() }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            host.layoutSubtreeIfNeeded()

            let tableView = try XCTUnwrap(findDescendant(ofType: MacSongNativeTableNSView.self, in: host))
            window.makeFirstResponder(tableView)

            func makeKeyEvent(keyCode: UInt16, characters: String = "", modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
                try XCTUnwrap(NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: modifiers,
                    timestamp: 0,
                    windowNumber: window.windowNumber,
                    context: nil,
                    characters: characters,
                    charactersIgnoringModifiers: characters,
                    isARepeat: false,
                    keyCode: keyCode
                ))
            }

            // 1. Keyboard multi-selection: Down, Shift+Down range, Cmd+Down + Space toggle, Cmd+A async fallback, Escape.
            tableView.keyDown(with: try makeKeyEvent(keyCode: 125)) // Down -> row 0
            tableView.keyDown(with: try makeKeyEvent(keyCode: 125)) // Down -> row 1
            XCTAssertFalse(selection.isActive)
            XCTAssertEqual(tableView.focusedRow, 1)
            // 上下键移动单击选中的那一首,不进多选。
            XCTAssertEqual(selection.selectedIDs, ["verify-1"])

            // Even if catalog orderedSongIDs hasn't populated synchronously yet, Shift+Down still selects range.
            returnEmptySyncOrderedIDs = true
            tableView.keyDown(with: try makeKeyEvent(keyCode: 125, modifiers: .shift)) // Shift+Down -> rows 1..2
            XCTAssertTrue(selection.isActive)
            XCTAssertEqual(selection.selectedIDs, ["verify-1", "verify-2"])

            tableView.keyDown(with: try makeKeyEvent(keyCode: 125, modifiers: .shift)) // Shift+Down -> rows 1..3
            XCTAssertEqual(selection.selectedIDs, ["verify-1", "verify-2", "verify-3"])

            // Cmd+Down moves focus without replacing selection, Space toggles row 4 into non-contiguous/extended set.
            tableView.keyDown(with: try makeKeyEvent(keyCode: 125, modifiers: .command)) // focus row 4
            XCTAssertEqual(tableView.focusedRow, 4)
            XCTAssertEqual(selection.selectedIDs, ["verify-1", "verify-2", "verify-3"])
            tableView.keyDown(with: try makeKeyEvent(keyCode: 49, characters: " ")) // Space toggles row 4
            XCTAssertEqual(selection.selectedIDs, ["verify-1", "verify-2", "verify-3", "verify-4"])

            // Plain Down replaces selection with single row; Return plays focused row.
            tableView.keyDown(with: try makeKeyEvent(keyCode: 125)) // row 5
            XCTAssertEqual(selection.selectedIDs, ["verify-5"])
            tableView.keyDown(with: try makeKeyEvent(keyCode: 36, characters: "\r")) // Return plays row 5
            XCTAssertEqual(playedIDs.last, "verify-5")

            // Edit -> Select All validation & Cmd+A async fallback selects all 900 tracks.
            let selectAllItem = NSMenuItem(title: "Select All", action: #selector(NSTableView.selectAll(_:)), keyEquivalent: "a")
            XCTAssertTrue(tableView.validateUserInterfaceItem(selectAllItem))
            tableView.selectAll(nil)
            XCTAssertEqual(selection.count, 900)

            // Escape exits selection cleanly.
            tableView.keyDown(with: try makeKeyEvent(keyCode: 53, characters: "\u{1b}"))
            XCTAssertFalse(selection.isActive)
            XCTAssertTrue(selection.isEmpty)

            // 「单击歌曲」设为选中(默认):⌘ 点只选中这一首、不进多选也不播放;⇧ 点连到第 12 首,选到多首才进多选。
            returnEmptySyncOrderedIDs = false
            tableView.onClickRow?(10, .command, 1, false)
            XCTAssertFalse(selection.isActive)
            XCTAssertEqual(selection.selectedIDs, ["verify-10"])
            tableView.onClickRow?(12, .shift, 1, false)
            XCTAssertTrue(selection.isActive)
            XCTAssertEqual(selection.selectedIDs, ["verify-10", "verify-11", "verify-12"])
            tableView.cancelOperation(nil)
            XCTAssertFalse(selection.isActive)

            // 单击只选中,不播放;双击播放;点在序号那一格(悬停时的播放键)直接播放;Esc 取消单击选中。
            let playedBefore = playedIDs.count
            tableView.onClickRow?(20, [], 1, false)
            XCTAssertFalse(selection.isActive)
            XCTAssertEqual(selection.selectedIDs, ["verify-20"])
            XCTAssertEqual(playedIDs.count, playedBefore)
            tableView.onClickRow?(20, [], 2, false)
            XCTAssertEqual(playedIDs.last, "verify-20")
            tableView.onClickRow?(22, [], 1, true)
            XCTAssertEqual(playedIDs.last, "verify-22")
            XCTAssertEqual(selection.selectedIDs, ["verify-20"])
            tableView.cancelOperation(nil)
            XCTAssertFalse(selection.hasSelection)

            // 设为播放:单击就播放,双击的第二下不再播一遍;⌘ 点照旧进入多选。
            UserDefaults.standard.set(SongRowClickBehavior.play.rawValue, forKey: SongRowClickBehavior.storageKey)
            let playedBeforeLegacy = playedIDs.count
            tableView.onClickRow?(30, [], 1, false)
            tableView.onClickRow?(30, [], 2, false)
            XCTAssertEqual(playedIDs.count, playedBeforeLegacy + 1)
            XCTAssertEqual(playedIDs.last, "verify-30")
            XCTAssertFalse(selection.hasSelection)
            tableView.onClickRow?(31, .command, 1, false)
            XCTAssertTrue(selection.isActive)
            XCTAssertEqual(selection.selectedIDs, ["verify-31"])
            tableView.cancelOperation(nil)
            UserDefaults.standard.set(SongRowClickBehavior.select.rawValue, forKey: SongRowClickBehavior.storageKey)

            // 2. Locate current track: top row keeps hero open; far row collapses hero, scrolls, and reveals.
            state.locateRequest = MacSongNativeLocateRequest(requestID: UUID(), songID: "verify-1", rowIndex: 1)
            host.layoutSubtreeIfNeeded()
            let revealTopDeadline = ContinuousClock.now + .seconds(1)
            while revealedIDs.last != "verify-1", ContinuousClock.now < revealTopDeadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(chromeModel.clampedVerticalOffset, 0, accuracy: 0.5)
            XCTAssertEqual(revealedIDs.last, "verify-1")

            let targetIndex = modeIsCompact ? 650 : 750
            let targetID = "verify-\(targetIndex)"
            state.locateRequest = MacSongNativeLocateRequest(requestID: UUID(), songID: targetID, rowIndex: targetIndex)
            host.layoutSubtreeIfNeeded()
            let revealFarDeadline = ContinuousClock.now + .seconds(1)
            while revealedIDs.last != targetID, ContinuousClock.now < revealFarDeadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(chromeModel.clampedVerticalOffset, chromeModel.heroHeight, accuracy: 0.5)
            XCTAssertEqual(revealedIDs.last, targetID)
            XCTAssertEqual(chromeModel.nativeRowVisibilityProvider?(targetID), true)
            XCTAssertEqual(tableView.focusedRow, targetIndex)

            // 3. Context-menu actions execute in both Table and Compact modes.
            let menu = try XCTUnwrap(tableView.onBuildMenuForRow?(targetIndex))
            func trigger(_ localizedKey: String) throws {
                let title = String(localized: String.LocalizationValue(localizedKey))
                let idx: Int = try XCTUnwrap(menu.items.firstIndex(where: { $0.title == title }), "Missing menu item \(localizedKey)")
                XCTAssertTrue(menu.items[idx].isEnabled)
                menu.performActionForItem(at: idx)
            }
            try trigger("play")
            try trigger("song_info")
            try trigger("scrape_song")
            try trigger("tag_editor_menu")
            try trigger("lyrics_editor_menu")
            // 「添加到歌单」直接展开歌单子菜单(最上面「新建歌单…」),不再先弹那张表。
            let addSubmenu = try XCTUnwrap(menu.items.first { $0.title == String(localized: "add_to_playlist") }?.submenu)
            XCTAssertEqual(addSubmenu.items.first?.title, String(localized: "playlist_quick_add_new"))
            try trigger("share")
            XCTAssertEqual(playedIDs.last, targetID)
            XCTAssertEqual(infoIDs, [targetID])
            XCTAssertEqual(scrapedIDs, [targetID])
            XCTAssertEqual(editedTagIDs, [targetID])
            XCTAssertEqual(editedLyricsIDs, [targetID])
            XCTAssertTrue(addedPlaylistIDs.isEmpty)
            XCTAssertEqual(sharedIDs, [targetID])
        }
    }

    func testNativeTableResizedWidthsAndReorderedColumnsSurvivePageReopen() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacNativePersist-\(UUID().uuidString)")
        let defaultsName = "MacNativePersist.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer {
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }

        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        await library.whenReady()
        let sourceManager = SourceManager(sourcesProvider: { [] })
        let songs = (0..<20).map { index in
            Song(
                id: "persist-\(index)",
                title: "Persist Track \(index)",
                albumTitle: "Album",
                artistName: "Artist",
                duration: 180,
                fileFormat: .flac,
                filePath: "/music/persist-\(index).flac",
                sourceID: "src-local"
            )
        }

        var expectedOrder: [MacSongsColumn] = []

        // Session 1: resize columns, reorder columns, toggle Table -> Compact -> Table, then leave page.
        do {
            let chromeModel = MacSongScrollChromeModel()
            let layout = MacSongTableLayout(scope: .library, defaults: defaults)
            let selection = SongSelectionModel()
            let state = NativeTableFixtureState()
            let host = NSHostingView(rootView: NativeTableFixtureView(
                state: state,
                songs: songs,
                chromeModel: chromeModel,
                tableLayout: layout,
                library: library,
                sourceManager: sourceManager,
                selection: selection,
                onPrefetchRange: { _ in },
                onSort: { _ in },
                onBuildMenu: { _ in NSMenu() },
                onLocateRevealed: { _, _ in }
            ))
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1120, height: 620),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.orderOut(nil); window.close() }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))

            let tableView = try XCTUnwrap(findDescendant(ofType: MacSongNativeTableNSView.self, in: host))
            let titleCol = try XCTUnwrap(tableView.tableColumn(withIdentifier: .init(MacSongsColumn.title.rawValue)))
            let artistCol = try XCTUnwrap(tableView.tableColumn(withIdentifier: .init(MacSongsColumn.artist.rawValue)))
            titleCol.width = 345
            NotificationCenter.default.post(name: NSTableView.columnDidResizeNotification, object: tableView, userInfo: ["NSTableColumn": titleCol])
            artistCol.width = 235
            NotificationCenter.default.post(name: NSTableView.columnDidResizeNotification, object: tableView, userInfo: ["NSTableColumn": artistCol])

            // Reorder: move album (index 5) before artist (index 4), then move format (index 6) to index 3 (before title).
            tableView.moveColumn(5, toColumn: 4)
            tableView.moveColumn(6, toColumn: 3)
            expectedOrder = layout.activeColumns
            XCTAssertEqual(expectedOrder.prefix(4), [.format, .title, .album, .artist])

            // Switching to Compact and back must not clobber Table widths or column order.
            state.isCompact = true
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            state.isCompact = false
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            XCTAssertEqual(layout.activeColumns, expectedOrder)
            XCTAssertEqual(layout.width(.title), 345, accuracy: 0.5)
            XCTAssertEqual(layout.width(.artist), 235, accuracy: 0.5)
        }

        // Session 2: reopen page with brand-new MacSongTableLayout & MacSongNativeTableView from same UserDefaults.
        do {
            let chromeModel = MacSongScrollChromeModel()
            let reopenedLayout = MacSongTableLayout(scope: .library, defaults: defaults)
            let selection = SongSelectionModel()
            let state = NativeTableFixtureState()
            let host = NSHostingView(rootView: NativeTableFixtureView(
                state: state,
                songs: songs,
                chromeModel: chromeModel,
                tableLayout: reopenedLayout,
                library: library,
                sourceManager: sourceManager,
                selection: selection,
                onPrefetchRange: { _ in },
                onSort: { _ in },
                onBuildMenu: { _ in NSMenu() },
                onLocateRevealed: { _, _ in }
            ))
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1120, height: 620),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.orderOut(nil); window.close() }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))

            let reopenedTable = try XCTUnwrap(findDescendant(ofType: MacSongNativeTableNSView.self, in: host))
            let mountedDataColumns = reopenedTable.tableColumns.compactMap { MacSongsColumn(rawValue: $0.identifier.rawValue) }
            XCTAssertEqual(mountedDataColumns, expectedOrder)
            XCTAssertEqual(
                reopenedTable.tableColumn(withIdentifier: .init(MacSongsColumn.title.rawValue))?.width ?? 0,
                345,
                accuracy: 0.5
            )
            XCTAssertEqual(
                reopenedTable.tableColumn(withIdentifier: .init(MacSongsColumn.artist.rawValue))?.width ?? 0,
                235,
                accuracy: 0.5
            )
        }
    }

    func testCatalogListModelPrefetchPopulatesAheadWithoutBumpingLoadedGeneration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacListModel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = try LibraryCatalog(path: directory.appendingPathComponent("library-catalog.sqlite").path)
        defer { catalog.close() }
        let songs = (0..<60).map { i in
            Song(
                id: String(format: "s-%03d", i),
                title: String(format: "Track %03d", i),
                albumTitle: "Album \(i % 5)",
                artistName: "Artist \(i % 4)",
                duration: 180,
                fileFormat: .flac,
                filePath: "/music/\(i).flac",
                sourceID: "src-1"
            )
        }
        _ = try catalog.apply(upserts: songs)
        try catalog.markAuthoritative(minimumSongsContentRevision: try catalog.songsContentRevision())
        let host = LibraryCatalogHost(directory: directory, startDelay: .zero, log: { _ in })
        await host.mirror.waitUntilIdle()
        for _ in 0..<5 { await Task.yield() }

        let model = LibraryListModel(
            query: LibrarySongListQuery(.sorted(.title, .visibleMusic)),
            reader: host.reader,
            revisions: host.revisions,
            pageSize: 5,
            prefetchDistance: 10,
            debounce: .milliseconds(10)
        )
        model.activate()
        let deadline = ContinuousClock.now + .seconds(5)
        while model.isLoading, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        _ = await model.waitForItem(at: 0)

        let baselineGeneration = model.loadedGeneration
        model.prefetch(visibleRange: 10..<15)
        while model.cachedItem(at: 20) == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(model.cachedItem(at: 12))
        XCTAssertNotNil(model.cachedItem(at: 20))
        XCTAssertEqual(model.loadedGeneration, baselineGeneration)

        XCTAssertNil(model.item(at: 50))
        while model.cachedItem(at: 50) == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(model.loadedGeneration, baselineGeneration)
        await host.mirror.stop()
        host.mirror.caughtUpCatalog?.close()
    }

    func testSongRowDeferredMenuAndLatestAvoidEagerWorkDuringRowBuild() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let song = Song(id: "deferred-1", title: "Deferred Track", fileFormat: .flac, filePath: "/deferred.flac", sourceID: "src-1")
        library.addSongs([song])
        await library.waitForCatalogMirror()
        let observed = OSAllocatedUnfairLock(initialState: false)
        let resolved = withObservationTracking { SongRowLatest.song(song, library: library) }
            onChange: { observed.withLock { $0 = true } }
        XCTAssertEqual(resolved, song)
        library.visibleSongCollectionRevision &+= 1
        XCTAssertFalse(observed.withLock { $0 })
        var evaluations = 0
        let deferred = SongRowDeferredMenuContent { evaluations += 1; return EmptyView() }
        XCTAssertEqual(evaluations, 0)
        _ = deferred.body
        XCTAssertEqual(evaluations, 1)
        await library.stopCatalogMirror()
        library.catalogHost?.mirror.caughtUpCatalog?.close()
    }

    private func findDescendant<T: NSView>(ofType type: T.Type, in root: NSView) -> T? {
        if let matched = root as? T { return matched }
        for subview in root.subviews {
            if let found = findDescendant(ofType: type, in: subview) { return found }
        }
        return nil
    }
}

@MainActor @Observable
private final class ToolbarWidthFixtureModel {
    var showsResultCount = false
    var searchText = ""
    var measuredHeight: CGFloat = 0
}

private struct ToolbarWidthFixtureView: View {
    @Bindable var model: ToolbarWidthFixtureModel

    var body: some View {
        MacSongToolbarLayout(horizontalSpacing: 8, verticalSpacing: 8) {
            Color.clear.frame(width: 28, height: 26).macSongToolbarRole(.leading)
            MacLibraryFindField(text: $model.searchText, prompt: "filter_songs_placeholder", width: 220)
                .macSongToolbarRole(.flexibleLeading)
            if model.showsResultCount {
                Text(verbatim: "1,472 results").lineLimit(1).macSongToolbarRole(.leading)
            }
            ForEach(0..<6, id: \.self) { _ in
                Color.clear.frame(width: 100, height: 26).macSongToolbarRole(.trailing)
            }
        }
        .padding(.horizontal, 28)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.measuredHeight = $0 }
    }
}

@MainActor @Observable
private final class NativeTableFixtureState {
    var isCompact = false
    var locateRequest: MacSongNativeLocateRequest?
}

private struct NativeTableFixtureView: View {
    let state: NativeTableFixtureState
    let songs: [Song]
    let chromeModel: MacSongScrollChromeModel
    let tableLayout: MacSongTableLayout
    let library: MusicLibrary
    let sourceManager: SourceManager
    let selection: SongSelectionModel
    var orderedSongIDsProvider: (@MainActor () -> [String])? = nil
    var resolveAllSongIDs: (@MainActor (@escaping @MainActor ([String]) -> Void) -> Void)? = nil
    let onPrefetchRange: @MainActor (Range<Int>) -> Void
    var onPlay: @MainActor (Song) -> Void = { _ in }
    let onSort: @MainActor (LibrarySongSortCriterion) -> Void
    let onBuildMenu: @MainActor (Song) -> NSMenu
    let onLocateRevealed: @MainActor (String, UUID?) -> Void

    var body: some View {
        let columns = tableLayout.activeColumns
        let widths = Dictionary(uniqueKeysWithValues: columns.map { ($0, tableLayout.width($0)) })
        let config = MacSongNativeTableConfig(
            rowCount: songs.count,
            rowRevision: 1,
            loadedGeneration: 1,
            visualRevision: 1,
            isCompact: state.isCompact,
            rowHeight: state.isCompact ? 24 : 40,
            showsRowNumbers: true,
            ordinalWidth: 36,
            showsHeader: true,
            columns: columns,
            columnWidths: widths,
            sortOrder: .title,
            currentSongID: nil,
            locatedSongID: state.locateRequest?.songID,
            selectionIsActive: selection.isActive,
            selectionRevision: selection.selectionRevision,
            locale: Locale(identifier: "en"),
            playCountsBySongID: [:],
            isSongDownloaded: { _ in false },
            sourceLookup: [:],
            resetKey: "fixture",
            locateRequest: state.locateRequest,
            chromeModel: chromeModel,
            tableLayout: tableLayout,
            library: library,
            sourceManager: sourceManager,
            selection: selection,
            songAt: { songs.indices.contains($0) ? songs[$0] : nil },
            cachedSongAt: { songs.indices.contains($0) ? songs[$0] : nil },
            orderedSongIDs: { orderedSongIDsProvider?() ?? songs.map(\.id) },
            resolveAllSongIDs: { completion in
                if let resolveAllSongIDs { resolveAllSongIDs(completion) }
                else { completion(songs.map(\.id)) }
            },
            resolveRangeSongIDs: { range, completion in
                let ids = songs.map(\.id)
                guard !ids.isEmpty else { return }
                let lo = max(0, min(range.lowerBound, ids.count - 1))
                let hi = max(lo, min(range.upperBound, ids.count - 1))
                completion(Array(ids[lo...hi]))
            },
            onPrefetchRange: onPrefetchRange,
            onPlay: onPlay,
            onSort: onSort,
            buildContextMenu: onBuildMenu,
            onScrollInteractionChanged: { _ in },
            onLocateRevealed: onLocateRevealed
        )
        MacSongNativeTableSurface(config: config, chromeModel: chromeModel) {
            Color.clear.frame(height: 180)
        } stickyChrome: {
            Color.clear.frame(height: 44)
        } emptyState: {
            EmptyView()
        }
    }
}
