import AppKit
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

    func testCatalogListModelPrefetchPopulatesAheadWithoutBumpingLoadedGeneration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacListModel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let catalog = try LibraryCatalog(path: directory.appendingPathComponent("library-catalog.sqlite").path)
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
        defer {
            Task { await host.mirror.stop() }
            try? FileManager.default.removeItem(at: directory)
        }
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
    let onPrefetchRange: @MainActor (Range<Int>) -> Void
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
            orderedSongIDs: { songs.map(\.id) },
            onPrefetchRange: onPrefetchRange,
            onPlay: { _ in },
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
