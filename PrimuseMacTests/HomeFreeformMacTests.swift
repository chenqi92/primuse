#if os(macOS)
import AppKit
import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// macOS 物理本机自由首页工作区、全 8 种展示样式渲染与设置面板集成测试。
@MainActor
final class HomeFreeformMacTests: XCTestCase {
    func testMacFreeformCanvasAndSettingsRenderWithoutCrashOrOverflow() async throws {
        let services = AppServices.shared
        let library = services.musicLibrary
        let player = services.playerService
        let radio = services.radioStationsStore

        let starterBlocks = HomeFreeformPreset.makeStarterBlocks(
            localizedPresetTitle: HomeFreeformText.presetTitle,
            recentlyPlayedTitle: HomeFreeformText.string(HomeFreeformDynamicFeedKind.recentlyPlayed.titleKey),
            recentAlbumsTitle: HomeFreeformText.string(HomeFreeformDynamicFeedKind.recentlyAddedAlbums.titleKey)
        ) + [
            HomeFreeformBlock(
                id: "mac-collage",
                title: HomeFreeformText.presetTitle(.nineties),
                displayStyle: .collageCard,
                itemLimit: 1,
                source: .customRule(
                    group: HomeFreeformPreset.nineties.ruleGroup,
                    granularity: .summaryCard,
                    presetID: HomeFreeformPreset.nineties.rawValue
                )
            ),
            HomeFreeformBlock(
                id: "mac-hero",
                title: HomeFreeformText.presetTitle(.lossless),
                displayStyle: .heroBanner,
                itemLimit: 1,
                source: .customRule(
                    group: HomeFreeformPreset.lossless.ruleGroup,
                    granularity: .summaryCard,
                    presetID: HomeFreeformPreset.lossless.rawValue
                )
            ),
            HomeFreeformBlock(
                id: "mac-grid",
                title: HomeFreeformText.presetTitle(.rock),
                displayStyle: .coverGrid,
                itemLimit: 6,
                columnCount: 3,
                source: .customRule(
                    group: HomeFreeformPreset.rock.ruleGroup,
                    granularity: .songs,
                    presetID: HomeFreeformPreset.rock.rawValue
                )
            ),
        ]

        let scheme = HomeFreeformScheme(id: "mac-verify", name: "Mac 自由首页核验", blocks: starterBlocks)
        let snapshot = HomeFreeformSnapshotContext()

        for block in starterBlocks {
            let resolved = await HomeFreeformDataResolver.resolve(
                block: block, library: library, snapshot: snapshot, books: nil, radioStore: radio
            )
            XCTAssertFalse(resolved.headerTitle.isEmpty)
        }

        // 1. 渲染 Mac 宽屏自由首页画布（1080x760）
        try await mountMacView(
            name: "mac-01-freeform-canvas",
            size: NSSize(width: 1080, height: 760)
        ) {
            ScrollView {
                HomeFreeformCanvasView(
                    scheme: scheme,
                    snapshot: snapshot,
                    editorMode: false,
                    usesWideMetrics: true,
                    horizontalInset: 28,
                    cardSurface: Color(nsColor: .controlBackgroundColor),
                    onOpenSlice: { _ in }
                )
                .padding(.vertical, 20)
            }
            .environment(library)
            .environment(player)
            .environment(radio)
        }

        // 2. 渲染 Mac 添加区块面板与分类详情页
        try await mountMacView(
            name: "mac-02-block-editor-sheet",
            size: NSSize(width: 640, height: 680)
        ) {
            HomeFreeformBlockEditorSheet(initialBlock: nil) { _ in }
                .environment(library)
        }

        try await mountMacView(
            name: "mac-03-slice-detail",
            size: NSSize(width: 960, height: 680)
        ) {
            HomeFreeformSliceDetailView(
                destination: .ruleSlice(
                    title: HomeFreeformText.presetTitle(.mandopop),
                    group: HomeFreeformPreset.mandopop.ruleGroup,
                    sortOrder: .recentlyAdded,
                    granularity: .songs,
                    tintHex: HomeFreeformPreset.mandopop.tintHex
                ),
                onClose: {}
            )
        }

        try await mountMacView(
            name: "mac-04-settings-mode-row",
            size: NSSize(width: 720, height: 180)
        ) {
            MacHomeFreeformModeRow()
        }

        // 保持宿主存活满 8.5 秒以上，让 MacLaunchDiagnostics 自然清理启动哨兵文件 mac-launch.json
        try await Task.sleep(for: .milliseconds(6_500))
    }

    /// 抓着手柄拖到一半，别的设备经 iCloud 换了正在用的方案：这一下排的还是抓着的那一套，换过去的那一套先后不动。
    func testDraggingABlockReordersTheLayoutItWasGrabbedIn() async throws {
        let suite = "HomeFreeformDrag-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func blocks(_ ids: [String]) -> [HomeFreeformBlock] {
            ids.map { HomeFreeformBlock(id: $0, source: .dynamicFeed(.recentlyAddedSongs)) }
        }
        var workspace = HomeFreeformWorkspace()
        let evening = workspace.createScheme(name: "Evening", blocks: blocks(["lamp", "tide", "reed"]))
        let morning = workspace.createScheme(name: "Morning", blocks: blocks(["kite", "fern", "dune"]))
        workspace.selectScheme(id: evening.id)
        defaults.set(workspace.encoded(), forKey: HomeFreeformWorkspace.storageKey)

        let host = NSHostingView(rootView: MacHomeFreeformBlocksSettingsGroup().defaultAppStorage(defaults))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 420),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        func findHandles(in view: NSView) -> [ScraperReorderHandleNSView] {
            if let handle = view as? ScraperReorderHandleNSView { return [handle] }
            return view.subviews.flatMap { findHandles(in: $0) }
        }
        /// 三行的拖动手柄，从上到下；`old` 是要等它从页面上换掉的那一行。
        func rowHandles(after old: ScraperReorderHandleNSView? = nil) async throws -> [ScraperReorderHandleNSView] {
            let deadline = ContinuousClock.now + .seconds(10)
            var found: [ScraperReorderHandleNSView] = []
            repeat {
                try await Task.sleep(for: .milliseconds(40))
                host.layoutSubtreeIfNeeded()
                found = findHandles(in: host).sorted { $0.index < $1.index }
            } while (found.count != 3 || found.contains { $0 === old }) && ContinuousClock.now < deadline
            return found
        }
        func mouse(_ type: NSEvent.EventType, y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 20, y: y), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        let shown = try await rowHandles()
        XCTAssertEqual(shown.count, 3)
        let grabbed = try XCTUnwrap(shown.first)
        grabbed.mouseDown(with: try mouse(.leftMouseDown, y: 300))

        workspace.selectScheme(id: morning.id)
        defaults.set(workspace.encoded(), forKey: HomeFreeformWorkspace.storageKey)
        let switched = try await rowHandles(after: grabbed)
        XCTAssertFalse(switched.contains { $0 === grabbed }, "the page shows the other layout by now")
        grabbed.mouseDragged(with: try mouse(.leftMouseDragged, y: 100))
        grabbed.mouseUp(with: try mouse(.leftMouseUp, y: 100))

        let stored = HomeFreeformWorkspace.decode(defaults.string(forKey: HomeFreeformWorkspace.storageKey) ?? "")
        XCTAssertEqual(stored.schemes.first { $0.id == evening.id }?.blocks.map(\.id), ["tide", "lamp", "reed"])
        XCTAssertEqual(stored.activeFreeformScheme, morning)
    }

    func testMacFreeformPlaylistGroupCanvasEditorAndDetailNavigation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mac-freeform-pl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let sources = SourcesStore(storageDirectoryURL: directory)
        try sources.addDurably(MusicSource(id: "local", name: "Local", type: .local))
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        defer {
            Task { @MainActor in
                await library.stopCatalogMirror()
                library.catalogHost?.mirror.caughtUpCatalog?.close()
            }
        }

        let songs = [
            Song(id: "m-1", title: "Track One", albumTitle: "Album A", artistName: "Artist A",
                 duration: 180, fileFormat: .flac, filePath: "/m1.flac", sourceID: "local"),
            Song(id: "m-2", title: "Track Two", albumTitle: "Album B", artistName: "Artist B",
                 duration: 205, fileFormat: .flac, filePath: "/m2.flac", sourceID: "local"),
        ]
        library.addSongs(songs)
        let focus = library.createPlaylist(name: "Mac Focus", songIDs: ["m-1", "m-2"])
        let acoustic = library.createPlaylist(name: "Mac Acoustic", songIDs: ["m-2"])
        let smart = SmartPlaylist(id: "mac-smart-1", name: "Mac Lossless")
        library.saveSmartPlaylist(smart)
        await library.waitForPendingIndex()
        _ = await library.playlistsOffTheMain()

        let entries = HomeFreeformPlaylistGroupPolicy.adding(
            [.playlist(focus), .smart(smart), .playlist(acoustic)],
            to: []
        )
        let block = HomeFreeformBlock(
            id: "mac-pl-block",
            title: "",
            displayStyle: .compactCards,
            itemLimit: 2,
            source: .curatedGroup(entries: entries)
        )
        let scheme = HomeFreeformScheme(id: "mac-pl-scheme", name: "Mac 歌单组", blocks: [block])

        let resolved = await HomeFreeformDataResolver.resolve(
            block: block,
            library: library,
            snapshot: HomeFreeformSnapshotContext(),
            books: nil,
            radioStore: AppServices.shared.radioStationsStore
        )
        XCTAssertEqual(resolved.headerTitle, String(localized: "home_section_playlists"))
        XCTAssertEqual(resolved.items.map(\.title), ["Mac Focus", "Mac Lossless"])
        XCTAssertNotNil(resolved.viewAllSlice)

        // 挂载 Mac 自由画布、区块编辑器(带回填歌单组)与「查看全部」切片页,核验零崩溃零溢出
        try await mountMacView(
            name: "mac-05-playlist-group-canvas",
            size: NSSize(width: 1080, height: 640),
            overrideLibrary: library
        ) {
            ScrollView {
                HomeFreeformCanvasView(
                    scheme: scheme,
                    snapshot: HomeFreeformSnapshotContext(),
                    usesWideMetrics: true,
                    horizontalInset: 24,
                    cardSurface: Color(nsColor: .controlBackgroundColor),
                    onOpenSlice: { _ in }
                )
            }
        }

        try await mountMacView(
            name: "mac-06-playlist-group-editor",
            size: NSSize(width: 640, height: 680),
            overrideLibrary: library
        ) {
            HomeFreeformBlockEditorSheet(initialBlock: block) { _ in }
        }

        try await mountMacView(
            name: "mac-07-playlist-group-slice-detail",
            size: NSSize(width: 960, height: 640),
            overrideLibrary: library
        ) {
            HomeFreeformSliceDetailView(destination: .blockAll(block), onClose: {})
        }

        // 验证 Mac 默认歌单详情栈通知投递
        var openedObjects: [Any] = []
        let token = NotificationCenter.default.addObserver(
            forName: .primuseDetailOpenPlaylist,
            object: nil,
            queue: .main
        ) { note in
            if let obj = note.object { openedObjects.append(obj) }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        NotificationCenter.default.post(name: .primuseDetailOpenPlaylist, object: focus)
        NotificationCenter.default.post(name: .primuseDetailOpenPlaylist, object: smart)
        XCTAssertEqual((openedObjects.first as? Playlist)?.id, focus.id)
        XCTAssertEqual((openedObjects.last as? SmartPlaylist)?.id, smart.id)

        // 保持宿主存活满 8.5 秒以上,让 MacLaunchDiagnostics 自然清理启动哨兵文件
        try await Task.sleep(for: .milliseconds(6_500))
    }

    private func mountMacView<V: View>(
        name: String,
        size: NSSize,
        overrideLibrary: MusicLibrary? = nil,
        @ViewBuilder content: () -> V
    ) async throws {
        let services = AppServices.shared
        let wrapped = content()
            .environment(services.themeService)
            .environment(services.playerService)
            .environment(services.playerService.audioEngine)
            .environment(services.playerService.equalizerService)
            .environment(services.playerService.audioEffectsService)
            .environment(overrideLibrary ?? services.musicLibrary)
            .environment(services.sourcesStore)
            .environment(services.radioStationsStore)
            .environment(services.sourceManager)
            .environment(services.scraperSettingsStore)
            .environment(services.scraperService)
            .environment(services.playbackSettingsStore)
            .environment(services.scanService)
            .environment(services.cloudSync)
            .environment(services.metadataBackfill)
            .environment(services.coverTintProvider)
            .environment(services.appleMusic)
            .environment(services.appleMusicLibrary)
            .environment(services.audioCacheSync)
        let hosting = NSHostingView(rootView: wrapped)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(600))
        hosting.layoutSubtreeIfNeeded()

        XCTAssertEqual(hosting.bounds.width, size.width, accuracy: 0.5)
        if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let image = NSImage(size: hosting.bounds.size)
            image.addRepresentation(rep)
            if let tiff = image.tiffRepresentation,
               let bitmap = NSBitmapImageRep(data: tiff),
               let png = bitmap.representation(using: .png, properties: [:]) {
                let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                attachment.name = "\(name).png"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
        window.orderOut(nil)
    }
}
#endif
