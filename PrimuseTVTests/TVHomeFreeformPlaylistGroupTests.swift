#if os(tvOS)
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import PrimuseTV

@MainActor
final class TVHomeFreeformPlaylistGroupTests: XCTestCase {
    func testTVFreeformPlaylistGroupResolvesChosenOrderAndRendersFocusableCards() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tv-freeform-pl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "TVFreeformPlaylists-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))

        let sources = SourcesStore(storageDirectoryURL: directory)
        try sources.addDurably(MusicSource(id: "local", name: "Local", type: .local))
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let store = TVStore(
            sourcesStore: sources,
            library: library,
            defaults: defaults,
            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        )
        addTeardownBlock { @MainActor in
            store.engine.stop()
            await library.waitForCatalogMirror()
            await library.stopCatalogMirror()
            library.catalogHost?.mirror.caughtUpCatalog?.close()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let songs = [
            Song(id: "tv-1", title: "Cinema One", albumTitle: "Reel A", artistName: "Ensemble",
                 duration: 210, fileFormat: .flac, filePath: "/tv1.flac", sourceID: "local"),
            Song(id: "tv-2", title: "Cinema Two", albumTitle: "Reel B", artistName: "Ensemble",
                 duration: 195, fileFormat: .flac, filePath: "/tv2.flac", sourceID: "local"),
        ]
        library.addSongs(songs)
        let lounge = library.createPlaylist(name: "Living Room Lounge", songIDs: ["tv-1", "tv-2"])
        let jazz = library.createPlaylist(name: "Midnight Jazz", songIDs: ["tv-2"])
        let smart = SmartPlaylist(
            id: "tv-smart-1",
            name: "TV Smart Picks",
            ruleGroups: [SmartPlaylistRuleGroup(rules: [SmartPlaylistRule(field: .title, op: .contains, value: "Cinema")])]
        )
        library.saveSmartPlaylist(smart)
        await library.waitForPendingIndex()
        for _ in 0..<40 where !store.playlists.contains(where: { $0.id == smart.id }) {
            try await Task.sleep(for: .milliseconds(50))
        }

        let entries: [HomeFreeformCuratedEntry] = [
            HomeFreeformCuratedEntry(id: "playlist:missing-tv", kind: .playlist, targetID: "missing-tv", title: "Missing"),
            HomeFreeformPlaylistGroupPolicy.curatedEntry(for: .playlist(lounge)),
            HomeFreeformPlaylistGroupPolicy.curatedEntry(for: .smart(smart)),
            HomeFreeformPlaylistGroupPolicy.curatedEntry(for: .playlist(jazz)),
        ]
        let block = HomeFreeformBlock(
            id: "tv-pl-group",
            title: "",
            displayStyle: .coverCarousel,
            itemLimit: 3,
            source: .curatedGroup(entries: entries)
        )

        let reader = try XCTUnwrap(store.readableCatalogReader)
        let items = try await store.homeItems(block, reader: reader)
        XCTAssertEqual(items.map(\.title), ["Living Room Lounge", "TV Smart Picks", "Midnight Jazz"])

        // 挂载 1920x1080 TVHomeCanvas 与 TVHomeSourcePicker,校验遥控器焦点项在屏幕内且可正常聚焦
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
        }

        struct CanvasHarness: View {
            let scheme: HomeFreeformScheme
            @FocusState private var focus: String?
            var body: some View {
                ScrollView {
                    TVHomeCanvas(
                        scheme: scheme,
                        links: TVHomeLinks(focus: $focus, open: { _, _ in }, album: { _, _ in }, player: {})
                    )
                    .padding(.horizontal, TVSpace.pageH)
                    .padding(.vertical, 48)
                }
                .frame(width: 1920, height: 1080)
                .background(TVColor.bg)
            }
        }

        let scheme = HomeFreeformScheme(id: "tv-scheme", name: "TV 歌单方案", blocks: [block])
        let host = UIHostingController(
            rootView: CanvasHarness(scheme: scheme)
                .defaultAppStorage(defaults)
                .environment(store)
                .environment(TVThemeState.shared)
                .environment(TVAppearanceState())
                .environment(MusicIntelligenceService())
        )
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(900))
        host.view.layoutIfNeeded()
        window.layoutIfNeeded()

        let focusSystem = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
        focusSystem.updateFocusIfNeeded()
        let focusRects = collectFocusableRects(in: window)
        XCTAssertGreaterThanOrEqual(focusRects.count, 3, "TV 自由首页歌单组合行必须生成至少 3 张可聚焦歌单卡片: \(focusRects)")
        for rect in focusRects where rect.intersects(window.bounds) {
            XCTAssertGreaterThanOrEqual(rect.minX, 0)
            XCTAssertLessThanOrEqual(rect.maxX, 1920)
        }
    }

    private func collectFocusableRects(in root: UIWindow) -> [CGRect] {
        var visited = Set<ObjectIdentifier>()
        var rects: [CGRect] = []
        func scan(_ container: any UIFocusItemContainer, depth: Int) {
            guard depth < 14, visited.insert(ObjectIdentifier(container as AnyObject)).inserted else { return }
            for item in container.focusItems(in: CGRect(x: -5000, y: -5000, width: 10000, height: 10000)) {
                if item.canBecomeFocused {
                    let frame = (item as? UIView).map { $0.convert($0.bounds, to: root) }
                        ?? container.coordinateSpace.convert(item.frame, to: root.coordinateSpace)
                    rects.append(frame)
                }
                if let child = item as? any UIFocusItemContainer {
                    scan(child, depth: depth + 1)
                } else if let childContainer = item.focusItemContainer {
                    scan(childContainer, depth: depth + 1)
                }
            }
        }
        scan(root, depth: 0)
        return rects
    }
}
#endif
