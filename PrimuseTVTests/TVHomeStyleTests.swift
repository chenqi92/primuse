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
        XCTAssertTrue(TVHomeRotation.canAdvance(count: 6, visible: true, automatic: true, focus: "home.rotate.next"))
        XCTAssertTrue(TVHomeRotation.canAdvance(count: 6, visible: true, automatic: true, focus: nil))
    }

    func testStageOnlyClaimsItsOwnFocusSoRowsBelowStayReachable() {
        for id in ["home.play", "home.feature", "home.shuffle", "home.more", "home.rotate.previous", "home.rotate.next"] {
            XCTAssertTrue(TVHomeStageFocus.owns(id), id)
        }
        // 「最近播放」下面的流派排、自由画布的「添加」也以 home. 开头，舞台接走它们焦点就移不下去。
        for id in ["home.genre.rock", "home.genres.all", "home.add", "recent:song-1", "added:play-recent", ""] {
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
            Song(id: "c-3", title: "晚风", albumTitle: "长街", artistName: "蓝色公路", duration: 180,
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
        XCTAssertEqual(slides[0].podium.map(\.title), ["潮声", "灯塔", "晚风"])
        XCTAssertEqual(slides[1].title, "北纬")
        XCTAssertEqual(slides[2].title, "海湾乐团")

        let secondRank = try XCTUnwrap(board.topSongs.dropFirst().first)
        XCTAssertEqual(board.playableSongIDs(for: .songs, in: store), ["c-1", "c-2", "c-3"])
        XCTAssertEqual(board.playableSongIDs(for: .songs, startingAt: secondRank.id, in: store), ["c-2", "c-3", "c-1"])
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
            await library.stopCatalogMirror()
            try? FileManager.default.removeItem(at: directory)
        }
        return (directory, defaults, library, store)
    }

    @MainActor
    private func hostInWindow<Content: View>(
        _ content: Content,
        store: TVStore,
        defaults: UserDefaults,
        waitMilliseconds: Int = 500
    ) async throws -> (window: UIWindow, host: UIHostingController<AnyView>, focusSystem: UIFocusSystem, teardown: () -> Void) {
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
                .preferredColorScheme(.dark)
        )
        let host = UIHostingController(rootView: wrapped)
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
        guard let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return 0 }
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

    @MainActor
    func testDiscoveryCollageButtonsClippedToCardGeometryAndBackdropHidesPlaceholder() async throws {
        let env = try await makeTestEnvironment()
        let songs = (0..<5).map { i in
            Song(id: "mix-\(i)", title: "Song \(i)", albumTitle: "Album \(i)", artistName: "Artist \(i)",
                 duration: 200, fileFormat: .flac, filePath: "/m\(i).flac", sourceID: "local")
        }
        env.library.addSongs(songs)
        await env.library.waitForPendingIndex()

        let squareImage = UIGraphicsImageRenderer(size: CGSize(width: 240, height: 240)).image { ctx in
            UIColor.systemPink.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 240, height: 240))
        }
        if let png = squareImage.pngData() {
            for i in 0..<2 {
                _ = await MetadataAssetStore.shared.cacheCover(png, forSongID: "mix-\(i)")
            }
        }

        let albums = Array(env.store.albums.prefix(5))
        let mixItems: [TVHomeMixItem] = albums.enumerated().map { idx, album in
            .album(album, idx < 2 ? "Reason \(idx)" : "")
        }

        struct MixHost: View {
            let items: [TVHomeMixItem]
            @FocusState var focus: String?
            var body: some View {
                TVHomeDiscoveryMix(
                    expanded: false,
                    links: TVHomeLinks(focus: $focus, open: { _, _ in }, album: { _, _ in }, player: {}),
                    items: items,
                    scene: .automatic,
                    chooseScene: { _ in },
                    summary: nil
                )
                .padding(.horizontal, TVSpace.pageH)
                .frame(width: 1920, height: 1080, alignment: .topLeading)
                .background(TVColor.bg)
            }
        }

        let mixWindow = try await hostInWindow(MixHost(items: mixItems), store: env.store, defaults: env.defaults)
        defer { mixWindow.teardown() }

        let rects = collectFocusableRects(in: mixWindow.window)
        let prominentCards = rects.filter { $0.width > 800 }
        let quadCards = rects.filter { (400...450).contains($0.width) }
        XCTAssertEqual(prominentCards.count, 1, "rects=\(rects)")
        XCTAssertEqual(quadCards.count, 4, "rects=\(rects)")

        let prominent = try XCTUnwrap(prominentCards.first)
        XCTAssertEqual(prominent.width, 870, accuracy: 2, "rects=\(rects)")
        XCTAssertEqual(prominent.height, 412, accuracy: 2, "rects=\(rects)")
        for card in quadCards {
            XCTAssertEqual(card.width, 425, accuracy: 2, "rects=\(rects)")
            XCTAssertEqual(card.height, 196, accuracy: 2, "rects=\(rects)")
            XCTAssertFalse(prominent.intersects(card), "prominent=\(prominent) overlaps quad=\(card)")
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

    @MainActor
    func testSpotlightRecommendationsSingleActionRowAndSingleScenePicker() async throws {
        let env = try await makeTestEnvironment()
        let songs = (0..<6).map { i in
            Song(id: "sp-\(i)", title: "Track \(i)", albumTitle: "Album \(i)", artistName: "Artist \(i)",
                 duration: 210, fileFormat: .flac, filePath: "/s\(i).flac", sourceID: "local")
        }
        env.library.addSongs(songs)
        await env.library.waitForPendingIndex()
        for i in 0..<3 {
            env.library.updateLibraryReview(for: .song(songs[i].id), rating: 5 - i, comment: "")
        }

        env.defaults.set(TVHomeStyle.recommendations.rawValue, forKey: TVHomeStyle.storageKey)
        let memory = TVHomeBrowseMemory()
        memory.recommendationCandidates = Array(songs.prefix(4))

        let home = TVHomeView(browseMemory: memory)
        let hosted = try await hostInWindow(home, store: env.store, defaults: env.defaults, waitMilliseconds: 700)
        defer { hosted.teardown() }

        let rects = collectFocusableRects(in: hosted.window)
        // Spotlight action row buttons (`Play`, `Charts`, `Shuffle`, `More`) sit at `y in 330...520`, height `68...76`
        // (`rotationBar` buttons below them have `54×54` size). All 4 must fit on one row with zero wrapped `More`.
        let spotlightActions = rects.filter { $0.minX < 960 && (330...520).contains($0.midY) && $0.height >= 64 }
        XCTAssertEqual(spotlightActions.count, 4, "Expected 4 Spotlight action buttons (no duplicate scene picker): \(spotlightActions) all=\(rects)")
        let midYs = spotlightActions.map { $0.midY }
        if let minY = midYs.min(), let maxY = midYs.max() {
            XCTAssertLessThan(maxY - minY, 6, "Spotlight actions wrapped onto multiple rows: \(spotlightActions)")
        }

        // `智能推荐` retains the single scene picker control below Spotlight (`y in 560...760`).
        let discoveryHeaderPickers = rects.filter { (560...760).contains($0.midY) && $0.height >= 64 }
        XCTAssertEqual(discoveryHeaderPickers.count, 1, "Expected 1 scene picker in Smart Recommendations header: \(discoveryHeaderPickers) all=\(rects)")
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
