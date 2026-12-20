#if os(tvOS)
import SwiftUI
import UIKit
import XCTest
import PrimuseKit
@testable import PrimuseTV

@MainActor
final class TVHomeStyleTests: XCTestCase {
    private func preferences() throws -> UserDefaults {
        let suite = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return preferences
    }

    func testFirstUseAndUpgradePromptOnceWithoutSwallowingNavigationChoice() throws {
        for navigation in [true, false] {
            let defaults = try preferences()
            XCTAssertNil(TVLaunchStylePrompt.pending(defaults: defaults, navigation: nil))
            XCTAssertEqual(TVLaunchStylePrompt.pending(defaults: defaults, navigation: navigation), .home)
            TVHomeStyle.record(.charts, launch: true, defaults: defaults)
            XCTAssertEqual(TVLaunchStylePrompt.pending(defaults: defaults, navigation: navigation),
                           navigation ? .navigation : nil)
            XCTAssertEqual(TVHomeStyle.resolved(defaults.string(forKey: TVHomeStyle.storageKey)), .charts)
            defaults.set(true, forKey: TVNavigationStyle.promptedKey)
            XCTAssertNil(TVLaunchStylePrompt.pending(defaults: defaults, navigation: true))
        }
    }

    func testMenuDismissalKeepsOriginalHomeAndSettingsCanStillSwitch() throws {
        let defaults = try preferences()
        defaults.set("original", forKey: TVHomeLayout.storageKey)
        TVHomeStyle.record(nil, launch: false, defaults: defaults)
        XCTAssertEqual(TVLaunchStylePrompt.pending(defaults: defaults, navigation: false), .home)
        TVHomeStyle.record(nil, launch: true, defaults: defaults)
        XCTAssertNil(TVLaunchStylePrompt.pending(defaults: defaults, navigation: false))
        XCTAssertEqual(TVHomeStyle.resolved(defaults.string(forKey: TVHomeStyle.storageKey)), .classic)
        for style in TVHomeStyle.allCases {
            TVHomeStyle.record(style, launch: false, defaults: defaults)
            TVHomeStyle.record(nil, launch: false, defaults: defaults)
            XCTAssertEqual(TVHomeStyle.resolved(defaults.string(forKey: TVHomeStyle.storageKey)), style)
            XCTAssertEqual(defaults.string(forKey: TVHomeLayout.storageKey), "original")
        }
    }

    func testEarlySettingsSelectionSuppressesLaunchPromptAndPreservesSectionOrder() throws {
        let defaults = try preferences()
        TVHomeStyle.record(.recommendations, launch: false, defaults: defaults)
        XCTAssertNil(TVLaunchStylePrompt.pending(defaults: defaults, navigation: false))
        let saved: [TVHomeSection] = [.genres, .albumPick, .radio, .recommendations, .homeScenes]
        XCTAssertEqual(TVHomeStyle.recommendations.sections(saved), [.genres, .radio, .homeScenes])
        XCTAssertEqual(TVHomeStyle.charts.sections(saved), [.genres, .radio, .recommendations, .homeScenes])
        XCTAssertEqual(TVHomeStyle.classic.sections(saved), saved)
        XCTAssertEqual(TVHomeStyle.resolved("unknown"), .classic)
    }

    func testRotationIsBoundedWrapsAndProtectsFocusedPlayback() {
        let ids = TVHomeRotation.candidates(first: "a", picks: ["b", "a", "b", "c", "d", "e", "f", "g"])
        XCTAssertEqual(ids, ["a", "b", "c", "d", "e", "f"])
        XCTAssertEqual(TVHomeRotation.next(in: ids, current: "f", by: 1), "a")
        XCTAssertEqual(TVHomeRotation.next(in: ids, current: "a", by: -1), "f")
        XCTAssertNil(TVHomeRotation.next(in: ["a"], current: "a", by: 1))
        XCTAssertFalse(TVHomeRotation.canAdvance(count: 1, visible: true, automatic: true, focus: nil))
        XCTAssertFalse(TVHomeRotation.canAdvance(count: 6, visible: false, automatic: true, focus: nil))
        XCTAssertFalse(TVHomeRotation.canAdvance(count: 6, visible: true, automatic: false, focus: nil))
        XCTAssertFalse(TVHomeRotation.canAdvance(count: 6, visible: true, automatic: true, focus: "home.play"))
        XCTAssertTrue(TVHomeRotation.canAdvance(count: 6, visible: true, automatic: true, focus: TVHomeStageFocus.pages))
        XCTAssertTrue(TVHomeRotation.canAdvance(count: 6, visible: true, automatic: true, focus: nil))
    }

    func testStageOnlyClaimsItsOwnFocusSoRowsBelowStayReachable() {
        for id in ["home.play", "home.feature", "home.more", TVHomeStageFocus.pages] {
            XCTAssertTrue(TVHomeStageFocus.owns(id), id)
        }
        // 「最近播放」下面的流派排、自由画布的「添加」也以 home. 开头，舞台接走它们焦点就移不下去。
        for id in ["home.shuffle", "home.rotate.previous", "home.rotate.next", "home.genre.rock", "home.genres.all", "home.add", "recent:song-1", "added:play-recent", ""] {
            XCTAssertFalse(TVHomeStageFocus.owns(id), id)
        }
    }

    func testOnlyTheNewHomeStylesBleedUnderTheTopBarAndOnlyWhileTheStageIsAtTheTop() {
        XCTAssertTrue(TVHomeTopChromePolicy.bleedsUnderTopChrome(.home, style: .charts))
        XCTAssertTrue(TVHomeTopChromePolicy.bleedsUnderTopChrome(.home, style: .recommendations))
        XCTAssertFalse(TVHomeTopChromePolicy.bleedsUnderTopChrome(.home, style: .classic))
        XCTAssertFalse(TVHomeTopChromePolicy.bleedsUnderTopChrome(.library, style: .charts))
        XCTAssertFalse(TVHomeTopChromePolicy.bleedsUnderTopChrome(.search, style: .recommendations))

        XCTAssertTrue(TVHomeTopChromePolicy.isAtTop(stageMinY: 0))
        XCTAssertTrue(TVHomeTopChromePolicy.isAtTop(stageMinY: -TVHomeTopChromePolicy.scrolledAwayThreshold + 1))
        XCTAssertFalse(TVHomeTopChromePolicy.isAtTop(stageMinY: -TVHomeTopChromePolicy.scrolledAwayThreshold))
        XCTAssertFalse(TVHomeTopChromePolicy.isAtTop(stageMinY: -400))
    }

    func testStageBackdropFadesPastTheStageEdgeAndDimsAsTheRowsScrollOver() {
        // 经典顶栏下：上面让出 170，舞台 528，舞台下沿到屏幕下沿 382。
        let fade = TVHomeStageBackdropPolicy.fade(above: 170, stage: 528, below: 382)
        XCTAssertEqual(fade.first?.location, 0)
        XCTAssertEqual(fade.first?.opacity, 1)
        XCTAssertEqual(fade.map(\.location), fade.map(\.location).sorted())
        let edge = (170 + 528) / CGFloat(1080)
        // 舞台下沿还没淡完、也不再是满的：淡出跨过下沿，不在下沿收边。
        let atEdge = fade.first { abs($0.location - edge) < 0.0001 }
        XCTAssertEqual(atEdge?.opacity, 0.5)
        XCTAssertGreaterThan(fade.last?.location ?? 0, edge + 0.1)
        XCTAssertEqual(fade.last?.opacity, 0)
        XCTAssertLessThanOrEqual(fade.last?.location ?? 2, 1)
        // 舞台下面没有空间时也不越界。
        let tight = TVHomeStageBackdropPolicy.fade(above: 60, stage: 528, below: 0)
        XCTAssertEqual(tight.map(\.location), tight.map(\.location).sorted())
        XCTAssertLessThanOrEqual(tight.last?.location ?? 2, 1)

        XCTAssertEqual(TVHomeStageBackdropPolicy.opacity(scrolled: 0), 1)
        XCTAssertEqual(TVHomeStageBackdropPolicy.opacity(scrolled: -30), 1)
        XCTAssertLessThan(TVHomeStageBackdropPolicy.opacity(scrolled: 240), 1)
        XCTAssertGreaterThan(TVHomeStageBackdropPolicy.opacity(scrolled: 240), TVHomeStageBackdropPolicy.dimmedOpacity)
        XCTAssertEqual(TVHomeStageBackdropPolicy.opacity(scrolled: 5_000), TVHomeStageBackdropPolicy.dimmedOpacity, accuracy: 0.0001)

        XCTAssertEqual(TVHomeStageRoom(above: -4, toBottom: -1), TVHomeStageRoom(above: 0, toBottom: 0))
    }

    func testDiscoveryAndChartsUseDifferentCutoffsAtTheTurnOfTheMonth() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 1, hour: 12)))
        let month = PlayHistoryStore.Range.month
        let discovery = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 1, day: 30, hour: 12)))
        let rolling = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 1, day: 31)))
        XCTAssertEqual(month.startDate(now: now, calendar: calendar), discovery)
        XCTAssertEqual(month.statisticsStartDate(now: now, calendar: calendar), calendar.startOfDay(for: now))
        XCTAssertEqual(PlayHistoryStore.Range.last30Days.statisticsStartDate(now: now, calendar: calendar), rolling)
    }

    func testChartsBoardFallsBackFromEmptyWeekAndHonorsManualPeriodSelection() async throws {
        let ledger = try ListeningLedger(path: "")
        let olderDate = Date.now.addingTimeInterval(-20 * 24 * 3600)
        _ = try ledger.insert([
            ListeningLedger.Play(
                songID: "s-1", title: "夜航星", artist: "深海电台", album: "远岸",
                playedAt: olderDate, listenedSec: 210, sourceID: "local"
            )
        ])

        let board = TVHomeChartsBoard()
        XCTAssertEqual(board.period, .week)
        await board.refresh(
            signature: "rev-1",
            listeningHistory: TVListeningHistory(ledger: ledger),
            configuration: .defaultValue
        )
        XCTAssertNotEqual(board.period, .week)
        XCTAssertEqual(board.topSongs.first?.title, "夜航星")

        board.selectPeriod(.week)
        XCTAssertTrue(board.hasManualPeriod)
        await board.refresh(
            signature: "rev-1",
            listeningHistory: TVListeningHistory(ledger: ledger),
            configuration: .defaultValue
        )
        XCTAssertEqual(board.period, .week)
        XCTAssertTrue(board.topSongs.isEmpty)
    }

    func testChartsBoardBuildsChampionSlidesAndCountdownPlayQueue() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let defaults = try preferences()

        let sources = SourcesStore(storageDirectoryURL: directory)
        try sources.addDurably(MusicSource(id: "local", name: "Local", type: .local))
        let library = MusicLibrary(storageDirectory: directory)
        addTeardownBlock { @MainActor in
            await library.waitForCatalogMirror()
            await library.stopCatalogMirror()
            library.catalogHost?.mirror.caughtUpCatalog?.close()
        }
        await library.whenReady()
        let store = TVStore(
            sourcesStore: sources,
            library: library,
            defaults: defaults,
            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        )

        let tracks = [
            Song(id: "c-1", title: "潮声", albumTitle: "北纬", artistName: "海湾乐团", duration: 240,
                 fileFormat: .flac, filePath: "/1.flac", sourceID: "local"),
            Song(id: "c-2", title: "灯塔", albumTitle: "群岛", artistName: "晴岛", duration: 200,
                 fileFormat: .flac, filePath: "/2.flac", sourceID: "local"),
            Song(id: "c-3", title: "晚风", albumTitle: "长街", artistName: "蓝色公路", duration: 267,
                 fileFormat: .flac, filePath: "/3.flac", sourceID: "local"),
        ]
        library.addSongs(tracks)
        await library.waitForPendingIndex()

        let ledger = try ListeningLedger(path: "")
        var plays: [ListeningLedger.Play] = []
        for (idx, count) in [(0, 6), (1, 4), (2, 2)] {
            let song = tracks[idx]
            for step in 0..<count {
                plays.append(ListeningLedger.Play(
                    songID: song.id, title: song.title, artist: song.artistName ?? "", album: song.albumTitle ?? "",
                    playedAt: Date.now.addingTimeInterval(Double(-60 - step - idx * 10)),
                    listenedSec: 180, sourceID: "local"
                ))
            }
        }
        _ = try ledger.insert(plays)

        let board = TVHomeChartsBoard()
        await board.refresh(
            signature: "rev-2",
            listeningHistory: TVListeningHistory(ledger: ledger),
            configuration: .defaultValue
        )

        let snapshot = TVHomeHeroSnapshot.make(store: store)
        let slides = board.slides(store: store, fallback: snapshot)
        XCTAssertGreaterThanOrEqual(slides.count, 5)
        XCTAssertEqual(slides.prefix(3).map(\.category), [.songs, .albums, .artists])
        XCTAssertEqual(slides[0].title, "潮声")
        XCTAssertEqual(board.topSongs.prefix(3).map(\.title), ["潮声", "灯塔", "晚风"])
        let single = try XCTUnwrap(slides.first { $0.category == .songs && $0.ordinal == 3 })
        XCTAssertEqual(single.metricTokens, [String(format: TVDiscoveryText.string("tv_chart_play_count"), 2), "4:27"])
        XCTAssertEqual(slides[0].metricTokens.last, "4:00")
        XCTAssertTrue(slides[1].metricTokens.contains(PMString("ext.tv.minCount", 18)))
        XCTAssertFalse(slides[2].metricTokens.contains("4:00"))
        XCTAssertEqual(slides[1].title, "北纬")
        XCTAssertEqual(slides[2].title, "海湾乐团")

        let secondRank = try XCTUnwrap(board.topSongs.dropFirst().first)
        XCTAssertEqual(board.playableSongIDs(for: .songs, in: store), ["c-1", "c-2", "c-3"])
        XCTAssertEqual(board.playableSongIDs(for: .songs, startingAt: secondRank.id, in: store), ["c-2", "c-3", "c-1"])
    }

    func testMainCoverOnlyEnlargesSmallImagesAndKeepsComposition() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        func artwork(width: Int) throws -> Data {
            let size = CGSize(width: width, height: width / 2)
            let rendered = UIGraphicsImageRenderer(size: size, format: format).image { context in
                UIColor(white: 0.2, alpha: 1).setFill()
                context.fill(CGRect(origin: .zero, size: size))
                UIColor(white: 0.8, alpha: 1).setFill()
                context.fill(CGRect(x: 0, y: 0, width: size.width / 2, height: size.height))
            }
            return try XCTUnwrap(rendered.jpegData(compressionQuality: 0.65))
        }
        let jpeg = try artwork(width: 400)
        let ordinary = await TVArtworkLoader.decodeThumbnail(jpeg, maximumPixelSize: 1_536)
        XCTAssertEqual(ordinary?.width, 400)
        let restored = await TVArtworkLoader.decodeThumbnail(jpeg, maximumPixelSize: 1_536, homeMainCover: true)
        let output = try XCTUnwrap(restored)
        XCTAssertEqual(output.width, 800)
        XCTAssertEqual(output.height, 400)
        let picture = UIImage(cgImage: output)
        let left = CGRect(x: 0, y: 0, width: 396, height: 400)
        let right = CGRect(x: 404, y: 0, width: 396, height: 400)
        XCTAssertEqual(nonBlackPixelCount(in: picture, rect: left, threshold: 185), 396 * 400)
        XCTAssertEqual(nonBlackPixelCount(in: picture, rect: right, threshold: 70), 0)
        // 两侧故意留出明暗余量，以便发现过冲形成的亮边或黑边。
        XCTAssertEqual(nonBlackPixelCount(in: picture, threshold: 211), 0)
        XCTAssertEqual(nonBlackPixelCount(in: picture, threshold: 44), 800 * 400)
        let capped = await TVArtworkLoader.decodeThumbnail(try artwork(width: 900), maximumPixelSize: 1_536, homeMainCover: true)
        XCTAssertEqual(capped?.width, 1_536)
        XCTAssertEqual(capped?.height, 768)
        let original = await TVArtworkLoader.decodeThumbnail(try artwork(width: 1_200), maximumPixelSize: 1_536, homeMainCover: true)
        XCTAssertEqual(original?.width, 1_200)
        let invalid = await TVArtworkLoader.decodeThumbnail(Data(), maximumPixelSize: 1_536, homeMainCover: true)
        XCTAssertNil(invalid)
    }

    // MARK: - tvOS UI & Focus Regressions

    @MainActor
    private func makeTestEnvironment() async throws -> (
        directory: URL,
        defaults: UserDefaults,
        library: MusicLibrary,
        store: TVStore
    ) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaults = try preferences()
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
            try? FileManager.default.removeItem(at: directory)
        }
        return (directory, defaults, library, store)
    }

    private final class FocusHost: UIHostingController<AnyView> {
        weak var target: (any UIFocusItem)?
        override var preferredFocusEnvironments: [any UIFocusEnvironment] {
            if let target { return [target] }
            return super.preferredFocusEnvironments
        }
    }

    @MainActor
    private func hostInWindow<Content: View>(
        _ content: Content,
        store: TVStore,
        defaults: UserDefaults,
        colorScheme: ColorScheme = .dark,
        waitMilliseconds: Int = 500
    ) async throws -> (window: UIWindow, host: FocusHost, focusSystem: UIFocusSystem, teardown: () -> Void) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let wrapped = AnyView(
            content
                .defaultAppStorage(defaults)
                .environment(store)
                .environment(TVThemeState.shared)
                .environment(TVAppearanceState())
                .environment(MusicIntelligenceService())
                .preferredColorScheme(colorScheme)
        )
        let host = FocusHost(rootView: wrapped)
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(waitMilliseconds))
        host.view.layoutIfNeeded()
        window.layoutIfNeeded()
        let focusSystem = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
        focusSystem.updateFocusIfNeeded()
        let teardown: () -> Void = {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        return (window, host, focusSystem, teardown)
    }

    @MainActor
    private func collectFocusableRects(in root: UIWindow) -> [CGRect] {
        focusTargets(in: root).map(\.rect)
    }

    private func focusTargets(in root: UIWindow) -> [(item: any UIFocusItem, rect: CGRect)] {
        var visited = Set<ObjectIdentifier>()
        var targets: [(any UIFocusItem, CGRect)] = []
        func scan(_ container: any UIFocusItemContainer, depth: Int) {
            guard depth < 14, visited.insert(ObjectIdentifier(container as AnyObject)).inserted else { return }
            for item in container.focusItems(in: CGRect(x: -5000, y: -5000, width: 10000, height: 10000)) {
                if item.canBecomeFocused {
                    let frame = (item as? UIView).map { $0.convert($0.bounds, to: root) }
                        ?? container.coordinateSpace.convert(item.frame, to: root.coordinateSpace)
                    targets.append((item, frame))
                }
                if let child = item as? any UIFocusItemContainer {
                    scan(child, depth: depth + 1)
                } else if let childContainer = item.focusItemContainer {
                    scan(childContainer, depth: depth + 1)
                }
            }
        }
        scan(root, depth: 0)
        return targets
    }

    @MainActor
    private func renderImage(of view: UIView) -> UIImage {
        view.layoutIfNeeded()
        return UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
    }

    private func nonBlackPixelCount(in image: UIImage, rect: CGRect? = nil, threshold: UInt8 = 18) -> Int {
        guard let cgImage = image.cgImage else { return 0 }
        let width = cgImage.width
        let height = cgImage.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        let scale = image.scale
        let bounds = rect.map {
            CGRect(x: $0.minX * scale, y: $0.minY * scale, width: $0.width * scale, height: $0.height * scale)
        } ?? CGRect(x: 0, y: 0, width: width, height: height)
        let minX = max(0, Int(bounds.minX.rounded(.down)))
        let maxX = min(width, Int(bounds.maxX.rounded(.up)))
        let minY = max(0, Int(bounds.minY.rounded(.down)))
        let maxY = min(height, Int(bounds.maxY.rounded(.up)))
        guard minX < maxX, minY < maxY else { return 0 }

        var count = 0
        for y in minY..<maxY {
            for x in minX..<maxX {
                let idx = (y * width + x) * 4
                if bytes[idx] > threshold || bytes[idx + 1] > threshold || bytes[idx + 2] > threshold {
                    count += 1
                }
            }
        }
        return count
    }

    func testDiscoveryPreviewAvoidsFirstCoverAndKeepsThreeCardsAndNoBackdropPlaceholder() async throws {
        let env = try await makeTestEnvironment()
        let songs = (0..<5).map { i in
            Song(id: UUID().uuidString, title: "Song \(i)", albumTitle: "Album \(i)", artistName: "Artist \(i)",
                 duration: 200, fileFormat: .flac, filePath: "/m\(i).flac", sourceID: "local")
        }
        env.library.addSongs(songs)
        await env.library.waitForPendingIndex()

        let cover = try XCTUnwrap(UIImage(named: "TVHomeCharts")?.jpegData(compressionQuality: 0.7))
        for song in songs.prefix(2) {
            _ = await MetadataAssetStore.shared.cacheCover(cover, forSongID: song.id)
            addTeardownBlock { await MetadataAssetStore.shared.invalidateCoverCache(forSongID: song.id) }
        }

        let albums = Array(env.store.albums.prefix(5))
        let mixItems: [TVHomeMixItem] = albums.enumerated().map { idx, album in
            .album(album, idx < 2 ? "Reason \(idx)" : "")
        }

        struct MixHost: View {
            let items: [TVHomeMixItem]
            var classic = false
            @FocusState var focus: String?
            var body: some View {
                TVHomeDiscoveryMix(
                    expanded: false,
                    links: TVHomeLinks(focus: $focus, open: { _, _ in }, album: { _, _ in }, player: {}),
                    items: items, scene: .automatic, chooseScene: { _ in }, summary: nil, classic: classic
                )
                .padding(.horizontal, TVSpace.pageH)
                .frame(width: 1920, height: 1080, alignment: .topLeading)
                .background(TVColor.bg)
            }
        }

        let mixWindow = try await hostInWindow(MixHost(items: mixItems), store: env.store, defaults: env.defaults)
        defer { mixWindow.teardown() }

        let rects = collectFocusableRects(in: mixWindow.window)
        let header = rects.filter { $0.height >= 64 && $0.height <= 80 }
        XCTAssertEqual(header.count, 2, "Expected the scene picker and See All in the header")
        let cards = rects.filter { $0.height > 160 }.sorted { $0.minX < $1.minX }
        XCTAssertEqual(cards.count, 3, "rects=\(rects)")
        let first = try XCTUnwrap(cards.first)
        XCTAssertGreaterThan(first.width, 500)
        for (left, right) in zip(cards, cards.dropFirst()) {
            XCTAssertEqual(left.width, right.width, accuracy: 2)
            XCTAssertEqual(left.midY, right.midY, accuracy: 2)
            XCTAssertGreaterThan(right.minX - left.maxX, left.width * 0.025)
        }
        let preview = TVHomeMixItem.preview(mixItems, firstCoverID: albums.first?.id)
        XCTAssertEqual(preview.map(\.id), mixItems.dropFirst().prefix(3).map(\.id))
        let lone = [try XCTUnwrap(mixItems.first)]
        XCTAssertEqual(TVHomeMixItem.preview(lone, firstCoverID: albums.first?.id).map(\.id), lone.map(\.id))

        let mixed = [TVHomeMixItem.song(try XCTUnwrap(env.store.song(songs[0].id)), "Reason")] + mixItems
        let classic = try await hostInWindow(MixHost(items: mixed, classic: true), store: env.store, defaults: env.defaults)
        defer { classic.teardown() }
        let shown = focusTargets(in: classic.window).filter { classic.window.bounds.contains($0.rect) }
        XCTAssertEqual(shown.filter { (64...80).contains($0.rect.height) }.count, 2)
        let row = shown.filter { $0.rect.height >= 155 }.sorted { $0.rect.minX < $1.rect.minX }
        XCTAssertEqual(row.count, 4)
        for card in row.suffix(2).reversed() {
            classic.host.target = card.item
            classic.focusSystem.requestFocusUpdate(to: classic.host)
            classic.focusSystem.updateFocusIfNeeded()
            try await Task.sleep(for: .milliseconds(650))
            XCTAssertTrue(classic.focusSystem.focusedItem === card.item)
            let current = try XCTUnwrap(focusTargets(in: classic.window).first { $0.item === card.item })
            XCTAssertEqual(current.rect.midX, card.rect.midX, accuracy: 2)
        }

        // Coverless backdrop (`showsPlaceholder: false`) must not draw a `music.note` placeholder on black.
        let coverlessAlbum = albums.last
        let hiddenPlaceholder = ZStack {
            Color.black
            TVBorderlessArtwork(album: coverlessAlbum, width: 600, height: 400, showsPlaceholder: false)
        }
        .frame(width: 600, height: 400)
        let backdropWindow = try await hostInWindow(hiddenPlaceholder, store: env.store, defaults: env.defaults, waitMilliseconds: 250)
        defer { backdropWindow.teardown() }
        let rendered = renderImage(of: backdropWindow.host.view)
        XCTAssertEqual(nonBlackPixelCount(in: rendered), 0, "coverless backdrop with showsPlaceholder=false rendered visible placeholder pixels")
    }

    private func attach(_ image: UIImage, named name: String) {
        let shot = XCTAttachment(image: image)
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func homeWithBar(_ memory: TVHomeBrowseMemory, history: TVListeningHistory = .init()) -> some View {
        ZStack(alignment: .top) {
            TVHomeView(browseMemory: memory)
                .modifier(TVTabBarClearance(item: .home))
                .environment(\.tvListeningHistory, history)
            TVTabBar(active: .home, onSelect: { _ in }, onContentDown: { _ in }, focusRequest: 0,
                     onFocusChanged: { _ in }, onSettings: {})
        }
        .environment(\.scenePhase, .active)
    }

    func testChartHomeKeepsThreeEqualCardsAndOnePagerFocusBelowActions() async throws {
        let env = try await makeTestEnvironment()
        env.defaults.set(TVHomeStyle.charts.rawValue, forKey: TVHomeStyle.storageKey)
        let sample = try XCTUnwrap(UIImage(named: "TVHomeCharts"))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let tile = UIGraphicsImageRenderer(size: CGSize(width: 620, height: 620), format: format).image { _ in
            sample.draw(in: CGRect(x: -626, y: -2, width: 1_248, height: 1_248))
        }
        let data = try XCTUnwrap(tile.jpegData(compressionQuality: 0.78))
        let ledger = try ListeningLedger(path: "")
        let titles = ["潮声", "北纬三十度以南的夏天", "夜航星"]
        let artists = ["海湾乐团", "晴岛", "蓝色公路"]
        let albums = ["群岛", "回声与海", "午夜电台"]
        let songs = titles.indices.map { i in
            Song(id: UUID().uuidString, title: titles[i], albumTitle: albums[i], artistName: artists[i],
                 duration: 267, fileFormat: .flac, filePath: "/chart-\(i).flac", sourceID: "local")
        }
        env.library.addSongs(songs)
        await env.library.waitForPendingIndex()
        for (index, song) in songs.enumerated() {
            let id = song.id
            let stored = await MetadataAssetStore.shared.cacheCover(data, forSongID: id)
            XCTAssertTrue(stored)
            addTeardownBlock { await MetadataAssetStore.shared.invalidateCoverCache(forSongID: id) }
            let plays = (0..<[27, 14, 9][index]).map { number in
                ListeningLedger.Play(
                    songID: id, title: titles[index], artist: artists[index], album: albums[index],
                    playedAt: Date.now.addingTimeInterval(-Double(60 + number * 300 + index)), listenedSec: 250, sourceID: "local")
            }
            _ = try ledger.insert(plays)
        }
        for scheme in [ColorScheme.dark, .light] {
            if scheme == .light { try await Task.sleep(for: .milliseconds(180)) }
            let memory = TVHomeBrowseMemory()
            memory.chartsBoard.selectPeriod(.all)
            let home = homeWithBar(memory, history: TVListeningHistory(ledger: ledger))
            let hosted = try await hostInWindow(home, store: env.store, defaults: env.defaults,
                                                colorScheme: scheme, waitMilliseconds: 1_100)
            defer { hosted.teardown() }
            let hero = CGRect(x: 1160, y: 210, width: 580, height: 340)
            func hasArtwork(_ screenshot: UIImage) -> Bool {
                let bright = nonBlackPixelCount(in: screenshot, rect: hero, threshold: 175)
                let pixels = hero.width * hero.height * screenshot.scale * screenshot.scale
                return (0.025...0.94).contains(CGFloat(bright) / pixels)
            }
            var screenshot = renderImage(of: hosted.host.view)
            for _ in 0..<6 {
                if hasArtwork(screenshot) { break }
                try await Task.sleep(for: .milliseconds(250))
                screenshot = renderImage(of: hosted.host.view)
            }
            attach(screenshot, named: scheme == .dark ? "ChartsDark" : "ChartsLight")
            XCTAssertTrue(hasArtwork(screenshot))
            // 焦点进入榜单后页面会自动上滚，只有位于页首时主封面才在固定的取样区。
            if scheme == .dark {
                hosted.host.traitOverrides.accessibilityContrast = .high
                try await Task.sleep(for: .milliseconds(350))
                XCTAssertTrue(hasArtwork(renderImage(of: hosted.host.view)))
            }
            let targets = focusTargets(in: hosted.window)
            let rects = targets.map(\.rect)
            let cards = rects.filter { $0.width > 400 && $0.height > 120 && $0.minY < 1080 }.sorted { $0.minX < $1.minX }
            XCTAssertEqual(cards.count, 3, "rects=\(rects)")
            guard cards.count == 3 else { continue }
            let rtl = hosted.host.view.effectiveUserInterfaceLayoutDirection == .rightToLeft
            let topButtons = rects.filter { $0.maxY < 200 }
            if rtl {
                XCTAssertEqual(try XCTUnwrap(topButtons.map(\.minX).min()), cards[0].minX, accuracy: 2)
            } else {
                XCTAssertEqual(try XCTUnwrap(topButtons.map(\.maxX).max()), cards[2].maxX, accuracy: 2)
            }
            if scheme == .dark {
                let logoX = rtl ? cards[2].maxX - 50 : cards[0].minX
                let logo = CGRect(x: logoX, y: try XCTUnwrap(topButtons.first).midY - 25, width: 50, height: 50)
                XCTAssertGreaterThan(nonBlackPixelCount(in: screenshot, rect: logo, threshold: 105), 60)
            }
            for card in cards {
                XCTAssertEqual(card.width, cards[0].width, accuracy: 2)
                XCTAssertEqual(card.midY, cards[0].midY, accuracy: 2)
                XCTAssertLessThanOrEqual(card.maxY, hosted.window.bounds.maxY)
            }
            let controls = rects.filter { $0.minY > 300 && $0.maxY < cards[0].minY && $0.height < 60 }
            XCTAssertEqual(controls.count, 1, "rects=\(rects)")
            guard scheme == .dark, let pager = controls.first else { continue }
            for rect in [pager, cards[1]] {
                let item = try XCTUnwrap(targets.first { $0.rect == rect }?.item)
                hosted.host.target = item
                hosted.host.setNeedsFocusUpdate()
                hosted.focusSystem.requestFocusUpdate(to: hosted.host)
                hosted.focusSystem.updateFocusIfNeeded()
                try await Task.sleep(for: .milliseconds(300))
                XCTAssertTrue(hosted.focusSystem.focusedItem === item, "Expected focus at \(rect)")
            }
            // 焦点先落到卡片，滚动和顶栏渐变随后结束。等几何位置稳定再采样。
            var lastY: CGFloat?
            var stableFrames = 0
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(100))
                let focused = hosted.focusSystem.focusedItem
                guard let y = focusTargets(in: hosted.window).first(where: { $0.item === focused })?.rect.midY else { continue }
                stableFrames = lastY.map { abs($0 - y) < 1 } == true ? stableFrames + 1 : 0
                if stableFrames >= 3 { break }
                lastY = y
            }
            let highContrast = renderImage(of: hosted.host.view)
            attach(highContrast, named: "ChartsContrast")
            let visibleCards = collectFocusableRects(in: hosted.window).filter {
                $0.width > 400 && $0.height > 120 && $0.intersects(hosted.window.bounds)
            }
            XCTAssertEqual(visibleCards.count, 3)
            for card in visibleCards {
                let artX = rtl ? card.minX + 20 : card.maxX - 130
                let area = CGRect(x: artX, y: card.midY - 70, width: 110, height: 140)
                let ink = nonBlackPixelCount(in: highContrast, rect: area, threshold: 64)
                XCTAssertGreaterThan(ink, 300, "Missing chart texture at \(area)")
            }
            let selected = try XCTUnwrap(hosted.focusSystem.focusedItem)
            hosted.host.traitOverrides.accessibilityContrast = .normal
            try await Task.sleep(for: .milliseconds(450))
            XCTAssertTrue(hosted.focusSystem.focusedItem === selected)
            let glass = renderImage(of: hosted.host.view)
            attach(glass, named: "ChartsFocused")
            let frame = try XCTUnwrap(focusTargets(in: hosted.window).first { $0.item === selected }?.rect)
            let edge = CGRect(x: frame.minX + 40, y: frame.minY - 9, width: frame.width - 80, height: 18)
            let rim = nonBlackPixelCount(in: glass, rect: edge, threshold: 190)
            XCTAssertGreaterThan(CGFloat(rim), edge.width * glass.scale * glass.scale, "Missing focus ring at \(frame)")
        }
    }

    func testClassicAndRecommendedHomeAlignment() async throws {
        let env = try await makeTestEnvironment()
        #if targetEnvironment(simulator)
        typealias AXSetter = @convention(c) (Bool) -> Void
        let lib = try XCTUnwrap(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW))
        defer { dlclose(lib) }
        var setters: [AXSetter] = []
        for name in ["_AXSSetAutomationEnabled", "_AXSApplicationAccessibilitySetEnabled"] {
            setters.append(unsafeBitCast(try XCTUnwrap(dlsym(lib, name)), to: AXSetter.self))
        }
        setters.forEach { $0(true) }
        defer { setters.forEach { $0(false) } }
        #endif
        let samples = try ["TVHomeCharts", "TVHomeSample"].map { try XCTUnwrap(UIImage(named: $0)) }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 620, height: 620), format: format)
        let albums = ["群岛", "回声与海", "午夜电台", "月色来信", "雨的形状", "山谷与风", "日落之前", "旧时光"]
        let artists = ["海湾乐团", "晴岛", "蓝色公路", "南枝", "拾音社", "林夏", "西洲", "北岸乐团"]
        let songs = (0..<16).map { i in
            Song(id: UUID().uuidString, title: "\(albums[i % 8]) · \(i / 8 + 1)", albumTitle: albums[i % 8],
                 artistName: artists[i % 8], duration: 267, fileFormat: .flac, filePath: "/home-\(i).flac", sourceID: "local")
        }
        env.library.addSongs(songs)
        await env.library.waitForPendingIndex()
        for (i, song) in songs.enumerated() {
            let id = song.id
            let tile = renderer.image { _ in
                samples[i % 8 / 4].draw(in: CGRect(x: -2 - 624 * (i % 2), y: -2 - 624 * (i / 2 % 2),
                                                   width: 1_248, height: 1_248))
            }
            let data = try XCTUnwrap(tile.jpegData(compressionQuality: 0.8))
            _ = await MetadataAssetStore.shared.cacheCover(data, forSongID: id)
            addTeardownBlock { await MetadataAssetStore.shared.invalidateCoverCache(forSongID: id) }
            if i < 3 { env.library.updateLibraryReview(for: .song(id), rating: 5 - i, comment: "") }
        }
        for style in [TVHomeStyle.recommendations, .classic] {
            env.defaults.set(style.rawValue, forKey: TVHomeStyle.storageKey)
            let name = style == .classic ? "Classic" : "Smart"
            for scheme in [ColorScheme.dark, .light] {
                if scheme == .light { try await Task.sleep(for: .milliseconds(180)) }
                let memory = TVHomeBrowseMemory()
                memory.recommendationCandidates = Array(songs.prefix(4))
                let home = homeWithBar(memory)
                let hosted = try await hostInWindow(home, store: env.store, defaults: env.defaults,
                                                    colorScheme: scheme, waitMilliseconds: 1_100)
                defer { hosted.teardown() }
                attach(renderImage(of: hosted.host.view), named: name + (scheme == .dark ? "Dark" : "Light"))
                if style == .recommendations { XCTAssertEqual(TVHomeTopChrome.shared.stageAtTop, true) }
                let targets = focusTargets(in: hosted.window).filter { $0.rect.intersects(hosted.window.bounds) }
                let rtl = hosted.host.view.effectiveUserInterfaceLayoutDirection == .rightToLeft
                let nav = targets.map(\.rect).filter { $0.minY < 160 }
                let controls = targets.map(\.rect).filter { $0.minY > 165 && (64...80).contains($0.height) }
                let actions = controls.filter { $0.minY > 300 && $0.minY < 700 }
                XCTAssertEqual(actions.count, 3, "actions=\(actions)")
                XCTAssertEqual(try XCTUnwrap(actions.first).midY, try XCTUnwrap(actions.last).midY, accuracy: 4)
                if rtl {
                    XCTAssertEqual(try XCTUnwrap(controls.map(\.minX).min()), try XCTUnwrap(nav.map(\.minX).min()), accuracy: 2)
                } else {
                    XCTAssertEqual(try XCTUnwrap(controls.map(\.maxX).max()), try XCTUnwrap(nav.map(\.maxX).max()), accuracy: 2)
                }
                let cards = targets.filter { $0.rect.height > 155 && hosted.window.bounds.contains($0.rect) }
                    .sorted { $0.rect.minX < $1.rect.minX }
                let firstCard = try XCTUnwrap(cards.first)
                XCTAssertEqual(firstCard.rect.minX, TVSpace.pageH, accuracy: 2)
                XCTAssertEqual(cards.count, style == .classic ? 4 : 3, "rects=\(targets.map(\.rect))")
                XCTAssertEqual(cards.last?.rect.maxX ?? 0, hosted.window.bounds.maxX - TVSpace.pageH, accuracy: 2)
                guard scheme == .dark else { continue }
                let target = try XCTUnwrap(cards.dropFirst().first?.item)
                hosted.host.target = target
                hosted.host.setNeedsFocusUpdate()
                hosted.focusSystem.requestFocusUpdate(to: hosted.host)
                hosted.focusSystem.updateFocusIfNeeded()
                try await Task.sleep(for: .milliseconds(650))
                XCTAssertTrue(hosted.focusSystem.focusedItem === target)
                hosted.host.target = nil
                attach(renderImage(of: hosted.host.view), named: name + "Focused")
                #if targetEnvironment(simulator)
                guard style == .recommendations else { continue }
                let preview = TVHomeMixItem.preview(memory.cachedMixItems, firstCoverID: memory.cachedRecAlbumIDs.first)
                let middle = try XCTUnwrap(preview.dropFirst().first)
                guard let button = homeButton(in: hosted.window, id: "tv.home." + middle.id) else {
                    XCTFail("Missing recommendation button for \(middle.title)")
                    continue
                }
                guard button.accessibilityActivate() else { XCTFail("Could not open album"); continue }
                try await Task.sleep(for: .milliseconds(850))
                XCTAssertEqual(memory.cardID, middle.id)
                let detail = try XCTUnwrap(hosted.host.presentedViewController)
                detail.dismiss(animated: false)
                try await Task.sleep(for: .milliseconds(650))
                XCTAssertNil(hosted.host.presentedViewController)
                XCTAssertTrue(hosted.focusSystem.focusedItem === target)
                #endif
            }
        }
    }

    private func homeButton(in root: NSObject, id: String) -> NSObject? {
        var visited: Set<ObjectIdentifier> = []
        func find(_ node: NSObject) -> NSObject? {
            guard visited.insert(ObjectIdentifier(node)).inserted else { return nil }
            if node.responds(to: NSSelectorFromString("accessibilityIdentifier")),
               let identifier = node.value(forKey: "accessibilityIdentifier") as? String {
                if identifier == id { return node }
            }
            let count = node.accessibilityElementCount()
            if (1..<2_000).contains(count) {
                for index in 0..<count {
                    if let child = node.accessibilityElement(at: index) as? NSObject, let hit = find(child) { return hit }
                }
            }
            if let view = node as? UIView {
                for child in view.subviews where !child.isHidden {
                    if let hit = find(child) { return hit }
                }
            }
            return nil
        }
        return find(root)
    }

    @MainActor
    func testPodcastCardFocusSpacingClearsTitleBelowArtwork() async throws {
        XCTAssertGreaterThanOrEqual(TVPodcastCardLayout.captionTopPadding(forArtworkWidth: 280), 24)
        XCTAssertGreaterThanOrEqual(TVPodcastCardLayout.captionTopPadding(forArtworkWidth: 323), 28)

        let env = try await makeTestEnvironment()
        let show = PodcastShow(
            id: "pod-show-1",
            feedURL: URL(fileURLWithPath: "/pod-feed.xml"),
            title: "Tomorrow, Today",
            author: "Studio",
            directoryID: 1,
            subscribedAt: Date()
        )
        let cardHost = VStack(alignment: .leading) {
            TVPodcastShowCard(show: show, width: 323, action: {})
        }
        .padding(80)
        .frame(width: 600, height: 600, alignment: .topLeading)
        .background(Color.black)

        let hosted = try await hostInWindow(cardHost, store: env.store, defaults: env.defaults, waitMilliseconds: 450)
        defer { hosted.teardown() }

        let focused = try XCTUnwrap(hosted.focusSystem.focusedItem)
        let artworkRect = focused.frame
        // Card artwork is 323×323; focused `.card` scale plus `captionTopPadding` (`28pt`) must stay clear of title row.
        XCTAssertLessThanOrEqual(artworkRect.width, 360)
        let titleStrip = CGRect(
            x: artworkRect.minX,
            y: artworkRect.maxY + 22,
            width: 323,
            height: 44
        )
        let snapshot = renderImage(of: hosted.host.view)
        XCTAssertGreaterThan(nonBlackPixelCount(in: snapshot, rect: titleStrip), 10, "Title pixels missing below padded focused podcast artwork")
    }

    @MainActor
    func testPlaylistsDownFocusFromLikedBannerLandsOnFirstRatingColumn() async throws {
        let env = try await makeTestEnvironment()
        env.defaults.set(true, forKey: LibraryReviewPreferences.enabledKey)
        let songs = (0..<3).map { i in
            Song(id: "pl-\(i)", title: "Song \(i)", albumTitle: "Album \(i)", artistName: "Artist \(i)",
                 duration: 200, fileFormat: .flac, filePath: "/p\(i).flac", sourceID: "local")
        }
        env.library.addSongs(songs)
        await env.library.waitForPendingIndex()
        env.library.toggleLiked(songID: songs[0].id)
        for i in 0..<3 {
            env.library.updateLibraryReview(for: .song(songs[i].id), rating: 5 - i, comment: "")
        }

        final class RedirectTestContainerVC: UIViewController {
            var nextPreferred: [any UIFocusEnvironment] = []
            override var preferredFocusEnvironments: [any UIFocusEnvironment] {
                nextPreferred.isEmpty ? super.preferredFocusEnvironments : nextPreferred
            }
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let rootVC = RedirectTestContainerVC()
        let playlistsHost = UIHostingController(
            rootView: TVPlaylistsView(focusRequest: 1)
                .defaultAppStorage(env.defaults)
                .environment(env.store)
                .environment(TVThemeState.shared)
                .environment(TVAppearanceState())
                .environment(MusicIntelligenceService())
                .preferredColorScheme(.dark)
        )
        rootVC.addChild(playlistsHost)
        playlistsHost.view.frame = window.bounds
        playlistsHost.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        rootVC.view.addSubview(playlistsHost.view)
        playlistsHost.didMove(toParent: rootVC)
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        try await Task.sleep(for: .milliseconds(700))
        playlistsHost.view.layoutIfNeeded()
        window.layoutIfNeeded()
        let focusSystem = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
        focusSystem.updateFocusIfNeeded()

        let initialItem = try XCTUnwrap(focusSystem.focusedItem)
        XCTAssertGreaterThan(initialItem.frame.width, 1200, "Initial focus should stay on full-width Liked banner: \(initialItem.frame)")

        func collectFocusGuides(in view: UIView) -> [UIFocusGuide] {
            let own = view.layoutGuides.compactMap { $0 as? UIFocusGuide }
            return own + view.subviews.flatMap(collectFocusGuides(in:))
        }

        let guides = collectFocusGuides(in: window).filter(\.isEnabled)
        let downRedirectGuide = try XCTUnwrap(guides.first { guide in
            let rect = guide.owningView?.convert(guide.layoutFrame, to: window) ?? .zero
            return rect.width > 1200 && rect.height <= 20
        }, "Missing active full-width UIFocusGuide below Liked banner; all=\(guides.map(\.layoutFrame))")

        let guideTarget = try XCTUnwrap(downRedirectGuide.preferredFocusEnvironments.first)
        let targetItem = try XCTUnwrap(guideTarget as? any UIFocusItem)
        XCTAssertLessThan(targetItem.frame.minX, 250, "UIFocusGuide preferred target must be column 1 (`5 星`), got \(targetItem.frame)")
        XCTAssertGreaterThan(targetItem.frame.minY, 250, "UIFocusGuide preferred target must NOT be Liked banner itself: \(targetItem.frame)")

        // Move focus through the root UIFocusEnvironment into the guide's target (`5 星`) and verify guide auto-disables.
        rootVC.nextPreferred = [guideTarget]
        rootVC.setNeedsFocusUpdate()
        focusSystem.requestFocusUpdate(to: rootVC)
        focusSystem.updateFocusIfNeeded()
        try await Task.sleep(for: .milliseconds(250))

        let landed = try XCTUnwrap(focusSystem.focusedItem)
        let guideViewRect = downRedirectGuide.owningView?.convert(downRedirectGuide.layoutFrame, to: window) ?? .zero
        XCTAssertGreaterThan(landed.frame.minY, 250, "Expected move down to column 1 (`5 星`), landed=\(landed.frame) target=\(targetItem.frame)")
        XCTAssertLessThan(landed.frame.minX, 250, "Expected column 1 (`5 星`) focus, got \(landed.frame)")
        XCTAssertFalse(
            downRedirectGuide.isEnabled,
            "Guide stayed enabled after leaving Liked banner: landed=\(landed.frame) guideRect=\(guideViewRect)"
        )

        // Returning focus back up to Liked banner re-enables the downward redirect guide.
        rootVC.nextPreferred = [initialItem]
        rootVC.setNeedsFocusUpdate()
        focusSystem.requestFocusUpdate(to: rootVC)
        focusSystem.updateFocusIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertGreaterThan(focusSystem.focusedItem?.frame.width ?? 0, 1200)
        XCTAssertTrue(downRedirectGuide.isEnabled)
    }

    @MainActor
    func testNowPlayingHidesOverlayHintsAndUsesShuffleIcon() async throws {
        let env = try await makeTestEnvironment()
        let song = Song(id: "np-1", title: "Midnight Track", albumTitle: "Night Album", artistName: "Artist",
                        duration: 240, fileFormat: .flac, filePath: "/np1.flac", sourceID: "local")
        env.library.addSongs([song])
        await env.library.waitForPendingIndex()

        var np = TVNowPlaying.none
        np.songID = song.id
        np.title = song.title
        np.artist = song.artistName ?? ""
        np.album = song.albumTitle ?? ""
        np.duration = song.duration
        env.store.nowPlaying = np
        env.store.hasNowPlaying = true
        if env.store.shuffleEnabled { env.store.toggleShuffle() }
        XCTAssertFalse(env.store.shuffleEnabled)

        let playerHosted = try await hostInWindow(
            TVNowPlayingView(focusRequest: TVPlayerFocusRequest(serial: 1, focus: .primary)),
            store: env.store, defaults: env.defaults, waitMilliseconds: 350
        )
        defer { playerHosted.teardown() }

        for _ in 0..<25 {
            playerHosted.focusSystem.updateFocusIfNeeded()
            if playerHosted.focusSystem.focusedItem != nil { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        let artwork = try XCTUnwrap(playerHosted.focusSystem.focusedItem)
        XCTAssertEqual(artwork.frame.width, 420, accuracy: 8, "Expected focused artwork on Now Playing launch: \(artwork.frame)")

        // Capture focused vs unfocused artwork button in a window and verify zero tooltip overlay on bottom-left artwork.
        let focusedArtwork = try await hostInWindow(
            TVNowPlayingArtworkButton(
                np: np, artworkSize: 420, isPlaying: false, isAnimationVisible: false, isFocused: true,
                onOpenShelf: { _ in }, onShowMore: {}
            )
            .frame(width: 460, height: 460)
            .background(Color.white),
            store: env.store, defaults: env.defaults, waitMilliseconds: 200
        )
        defer { focusedArtwork.teardown() }

        let unfocusedArtwork = try await hostInWindow(
            TVNowPlayingArtworkButton(
                np: np, artworkSize: 420, isPlaying: false, isAnimationVisible: false, isFocused: false,
                onOpenShelf: { _ in }, onShowMore: {}
            )
            .frame(width: 460, height: 460)
            .background(Color.white),
            store: env.store, defaults: env.defaults, waitMilliseconds: 200
        )
        defer { unfocusedArtwork.teardown() }

        let focusedImg = renderImage(of: focusedArtwork.host.view)
        let unfocusedImg = renderImage(of: unfocusedArtwork.host.view)
        // Bottom-left artwork interior inside the centered 460x460 host in the 1920x1080 window.
        let cornerRect = CGRect(x: 786, y: 600, width: 220, height: 70)
        let focusedCornerBright = nonBlackPixelCount(in: focusedImg, rect: cornerRect, threshold: 180)
        let unfocusedCornerBright = nonBlackPixelCount(in: unfocusedImg, rect: cornerRect, threshold: 180)
        XCTAssertLessThan(abs(focusedCornerBright - unfocusedCornerBright), 200, "Focused artwork unexpectedly drew overlay caption pixels")

        // Verify off-state shuffle button matches `"shuffle"` SF Symbol rendering rather than `"list.number"`.
        let shuffleButton = try await hostInWindow(
            TVRoundBtn(icon: "shuffle", size: 56, active: false, action: {}).frame(width: 80, height: 80).background(Color.black),
            store: env.store, defaults: env.defaults, waitMilliseconds: 150
        )
        defer { shuffleButton.teardown() }
        let listNumberButton = try await hostInWindow(
            TVRoundBtn(icon: "list.number", size: 56, active: false, action: {}).frame(width: 80, height: 80).background(Color.black),
            store: env.store, defaults: env.defaults, waitMilliseconds: 150
        )
        defer { listNumberButton.teardown() }
        let shufflePixels = nonBlackPixelCount(in: renderImage(of: shuffleButton.host.view))
        let listNumberPixels = nonBlackPixelCount(in: renderImage(of: listNumberButton.host.view))
        XCTAssertNotEqual(shufflePixels, listNumberPixels)

        // Verify shelf handle width/height in TVNowPlayingView is compact chevron without bottom text banner.
        let playerRects = collectFocusableRects(in: playerHosted.window)
        let shelfRects = playerRects.filter { $0.minY > 820 && $0.width > 200 }
        for r in shelfRects {
            XCTAssertLessThan(r.height, 64, "Shelf handle unexpectedly tall due to secondary hint text: \(r)")
        }
    }
}
#endif
