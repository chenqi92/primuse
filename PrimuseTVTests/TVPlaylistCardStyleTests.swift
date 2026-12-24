#if os(tvOS)
import PrimuseKit
import SwiftUI
import XCTest
@testable import PrimuseTV

/// 一张会变的卡片：测试中途换歌单的内容、换前后台。
@MainActor @Observable
private final class LiveCard {
    /// 按画出来的内容存：`TVPlaylist` 只按 id 判等，换成同一个 id 的新名字时观察系统当成没变，不会通知。
    fileprivate var drawn: TVDrawnPlaylist
    var phase = ScenePhase.active

    init(_ playlist: TVPlaylist) {
        drawn = TVDrawnPlaylist(wrappedValue: playlist)
    }
}

extension LiveCard {
    fileprivate var playlist: TVPlaylist {
        get { drawn.wrappedValue }
        set { drawn = TVDrawnPlaylist(wrappedValue: newValue) }
    }
}

private struct LiveCardPage: View {
    static let origin = CGPoint(x: 120, y: 120)
    let live: LiveCard
    let metrics: TVPlaylistCardMetrics

    var body: some View {
        TVPlaylistCard(playlist: live.playlist, metrics: metrics)
            .padding(.leading, Self.origin.x)
            .padding(.top, Self.origin.y)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.black)
            .ignoresSafeArea()
            .environment(\.scenePhase, live.phase)
    }
}

/// 歌单卡片的封套、碟片、拼贴三种样式：各占各的位置、焦点到得了；底色固定、底图只画一次，退到后台放掉；
/// 名字排得下、不拆单词，歌单改了名、换了歌跟着变。
@MainActor
final class TVPlaylistCardStyleTests: XCTestCase {
    // MARK: - 文字

    func testSectionTitlesInChineseHaveFourCharacters() throws {
        let expected = [
            "zh-Hans": ["playlist_page_in_progress": "歌单续播", "playlist_page_liked_section": "超赞歌单",
                        "smart_playlists_section": "智能歌单"],
            "zh-Hant": ["playlist_page_in_progress": "歌單續播", "playlist_page_liked_section": "超讚歌單",
                        "smart_playlists_section": "智慧歌單"],
        ]
        for (language, titles) in expected {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            for (key, title) in titles {
                XCTAssertEqual(bundle.localizedString(forKey: key, value: nil, table: nil), title, "\(language) \(key)")
                XCTAssertEqual(title.count, 4)
            }
            // 换的只是这一组的标题：歌单自己的名字 Siri、车机、手机和 Mac 都在用。
            XCTAssertEqual(bundle.localizedString(forKey: "playlist_liked_name", value: nil, table: nil),
                           language == "zh-Hans" ? "我喜欢" : "我的最愛")
        }
    }

    func testEveryStyleHasItsOwnNameAndASymbolThatExists() {
        let styles = TVPlaylistCardStyle.allCases
        XCTAssertEqual(Set(styles.map(\.title)).count, styles.count)
        for style in styles {
            XCTAssertFalse(style.title.hasPrefix("playlist_card_style"), "Missing text for \(style)")
            XCTAssertNotNil(UIImage(systemName: style.systemImage), style.systemImage)
        }
        XCTAssertNotNil(UIImage(systemName: "paintbrush"))
    }

    // MARK: - 颜色

    private func playlist(_ id: String, _ name: String = "晚风", _ kind: TVPlaylistKind = .normal,
                          count: Int = 26, songs: [String] = []) -> TVPlaylist {
        TVPlaylist(id: id, name: name, kind: kind, count: count, artworkSignature: id, artworkCandidates: songs.map {
            TVPlaylistArtworkCandidate(id: $0, kind: .song, songID: $0, coverRef: nil, sourceID: nil)
        })
    }

    func testLikedAndRatedListsHaveFixedColoursAndOtherListsFollowTheirID() {
        XCTAssertEqual(playlist("anything", "我喜欢", .liked).cardTone, .liked)
        XCTAssertEqual(playlist("anything", "不喜欢的歌", .disliked).cardTone, .disliked)
        for rating in TVStore.ratingPlaylistRatings {
            XCTAssertEqual(playlist("rating:\(rating)", "", .rated).cardTone, .stars(rating), "\(rating)")
        }
        XCTAssertEqual(playlist("evening").cardTone, .tone(forPlaylistID: "evening"))
        XCTAssertEqual(playlist("evening", "改过名", .smart).cardTone, playlist("evening").cardTone)
    }

    /// 标题栏以前从封面里取色，一排卡片五颜六色；现在每张都是同一种中性的底。
    func testCollageTitleBarsShareOneNeutralColour() async throws {
        let fixture = try await makeFixture(playlists: 0)
        let metrics = TVPlaylistCardMetrics(shelf: .mosaic)
        let caption = TVPlaylistCardCaption(symbol: nil, count: "26", isInProgress: false)
        let ids = ["harbour", "valley", "lantern", "paper-boat"]
        XCTAssertGreaterThan(Set(ids.map { TVLibraryTint.colors($0).0 }).count, 1, "Their own tints differ")
        let page = HStack(spacing: 40) {
            ForEach(ids, id: \.self) { TVPlaylistMosaicCard(playlist: self.playlist($0), caption: caption, metrics: metrics) }
        }
        .padding(80)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.black)
        .ignoresSafeArea()
        try await withPage(page, fixture) { host in
            let image = self.snapshot(host.view)
            var bars: [[Int]] = []
            for index in ids.indices {
                let x = 80 + CGFloat(index) * (metrics.width + 40) + metrics.width - 12
                bars.append(try self.pixel(in: image, at: CGPoint(x: x, y: 80 + metrics.art + 14)))
            }
            for bar in bars {
                XCTAssertGreaterThan(bar[0], 20, "The bar is there: \(bars)")
                XCTAssertLessThan((bar[..<3].max() ?? 0) - (bar[..<3].min() ?? 0), 14, "Neutral: \(bars)")
                XCTAssertTrue(zip(bar, bars[0]).allSatisfy { abs($0 - $1) <= 2 }, "The same for every playlist: \(bars)")
            }
        }
    }

    // MARK: - 底图

    func testArtworkIsPaintedInItsToneInsideATransparentEdge() throws {
        let tone = TVPlaylistCardTone.liked
        let side: CGFloat = 228
        func check(_ piece: TVPlaylistCardPiece, at point: CGPoint, is rgb: UInt32, tolerance: Int = 14) throws {
            let image = try XCTUnwrap(TVPlaylistCardPainter.image(piece, side: side, scale: 1))
            let margin = piece.margin(side: side)
            XCTAssertEqual(image.size, CGSize(width: side + margin * 2, height: side + margin * 2), "\(piece)")
            XCTAssertEqual(try pixel(in: image, at: .zero)[3], 0, "Nothing reaches the corner of the image: \(piece)")
            let seen = try pixel(in: image, at: CGPoint(x: margin + point.x, y: margin + point.y))
            let expected = [16, 8, 0].map { Int((rgb >> UInt32($0)) & 0xFF) }
            XCTAssertEqual(seen[3], 255, "\(piece)")
            XCTAssertTrue(zip(seen, expected).allSatisfy { abs($0 - $1) <= tolerance }, "\(piece): \(seen), not \(expected)")
        }
        try check(.sleeve(tone), at: CGPoint(x: side / 2, y: side / 2), is: tone.paper)
        try check(.disc(tone), at: CGPoint(x: side * 0.5, y: side * 0.25), is: tone.paper)
        try check(.label(tone), at: CGPoint(x: side * 0.5, y: side * 0.3), is: tone.label, tolerance: 24)
        try check(.record, at: CGPoint(x: side / 2, y: side / 2), is: 0x0C0C0D)

        let disc = try XCTUnwrap(TVPlaylistCardPainter.image(.disc(tone), side: side, scale: 2))
        XCTAssertEqual(disc.scale, 2)
        let middle = side / 2 + TVPlaylistCardPiece.disc(tone).margin(side: side)
        XCTAssertLessThan(try pixel(in: disc, at: CGPoint(x: middle, y: middle))[3], 255, "There is a hole in the middle")
        XCTAssertNil(TVPlaylistCardPainter.image(.record, side: 0, scale: 2))
    }

    func testArtworkIsPaintedOnceForEachToneAndSize() async throws {
        TVDecodedArtworkCache.shared.clear()
        let key = TVPlaylistCardArtwork.Key(piece: .label(.stars(5)), side: 61, scale: 1)
        async let first = TVPlaylistCardArtwork.image(key)
        async let second = TVPlaylistCardArtwork.image(key)
        let images = await (first, second)
        let image = try XCTUnwrap(images.0)
        XCTAssertTrue(images.1 === image, "Two cards asking at the same time share one drawing")
        XCTAssertTrue(TVPlaylistCardArtwork.cached(key) === image)
        let larger = TVPlaylistCardArtwork.Key(piece: key.piece, side: 90, scale: 1)
        XCTAssertNil(TVPlaylistCardArtwork.cached(larger))
        let other = TVPlaylistCardArtwork.Key(piece: .label(.stars(4)), side: 61, scale: 1)
        XCTAssertNil(TVPlaylistCardArtwork.cached(other))
    }

    /// 退到后台、解好的图全放掉时，卡片手上的底图也放掉，在后台不重画（那一步不看在不在放歌）；回到前台再画出来。
    /// 前台内存紧张时，看得见的卡片不动。
    func testPaintedCardsLetGoInTheBackgroundAndComeBack() async throws {
        let fixture = try await makeFixture(playlists: 0)
        let metrics = TVPlaylistCardMetrics(shelf: .sleeve)
        let live = LiveCard(playlist("harbour"))
        let cache = TVDecodedArtworkCache.shared
        cache.clear()
        try await withPage(LiveCardPage(live: live, metrics: metrics), fixture) { host in
            let key = TVPlaylistCardArtwork.Key(piece: .sleeve(live.playlist.cardTone), side: metrics.art,
                                                scale: host.traitCollection.displayScale)
            try await self.poll { TVPlaylistCardArtwork.cached(key) != nil }
            weak var sleeve = TVPlaylistCardArtwork.cached(key)
            XCTAssertNotNil(sleeve)
            cache.clear()
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertNotNil(sleeve, "A card on screen keeps its picture when memory runs short")

            live.phase = .background
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertNotNil(sleeve, "Nothing is let go before the system has its snapshot of the app")
            cache.clear()
            try await self.poll { sleeve == nil }
            XCTAssertNil(sleeve, "Nothing holds on to it in the background")
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertNil(TVPlaylistCardArtwork.cached(key), "Nothing is painted while nobody can see it")

            live.phase = .active
            try await self.poll { TVPlaylistCardArtwork.cached(key) != nil }
            XCTAssertNotNil(TVPlaylistCardArtwork.cached(key), "Back on screen it is painted again")
        }
    }

    // MARK: - 歌单变了

    /// 主舞台的大标题和「歌单续播」的卡片也要跟着改名。
    func testTheStageAndTheResumeCardsNoticeARename() {
        let old = playlist("harbour", "晚风"), new = playlist("harbour", "雨天慢车")
        XCTAssertNotEqual(TVPlaylistProgress(playlist: old, index: 2, total: 9), TVPlaylistProgress(playlist: new, index: 2, total: 9))
        XCTAssertEqual(TVPlaylistProgress(playlist: old, index: 2, total: 9), TVPlaylistProgress(playlist: old, index: 2, total: 9))
    }

    func testACardComparesWhatItDrawsNotOnlyTheID() {
        let card = TVDrawnPlaylist(wrappedValue: playlist("harbour", songs: ["a", "b"]))
        XCTAssertEqual(card, TVDrawnPlaylist(wrappedValue: playlist("harbour", songs: ["a", "b"])))
        for changed in [playlist("valley", songs: ["a", "b"]), playlist("harbour", "晨雾", songs: ["a", "b"]),
                        playlist("harbour", count: 27, songs: ["a", "b"]), playlist("harbour", songs: ["a", "c"])] {
            XCTAssertNotEqual(card, TVDrawnPlaylist(wrappedValue: changed), "\(changed)")
        }
    }

    /// 改名（电视上长按改的，或者从 iCloud、服务器同步来的）以后，三种样式的卡片都换成新名字：id 和首数都没变，
    /// 只按 id 判等的话 SwiftUI 不会重画。
    func testARenamedPlaylistIsRedrawnInEveryStyle() async throws {
        let fixture = try await makeFixture(playlists: 0)
        for style in TVPlaylistCardStyle.allCases {
            let metrics = TVPlaylistCardMetrics(shelf: style)
            let card = CGRect(origin: LiveCardPage.origin, size: CGSize(width: metrics.width, height: metrics.height))
            let live = LiveCard(playlist("harbour", "晚风"))
            try await withPage(LiveCardPage(live: live, metrics: metrics), fixture) { host in
                let changed = try await self.pointsRedrawn(live, as: self.playlist("harbour", "雨天慢车与海边的公路"),
                                                           in: card, of: host.view, enough: 200)
                XCTAssertGreaterThan(changed, 200, "\(style)")
            }
        }
    }

    /// 第一次点了喜欢，拼贴从字形换成封面。
    func testTheCollageFollowsWhatIsInThePlaylist() async throws {
        let fixture = try await makeFixture(playlists: 0)
        let metrics = TVPlaylistCardMetrics(shelf: .mosaic)
        let art = CGRect(origin: LiveCardPage.origin, size: CGSize(width: metrics.art, height: metrics.art))
        let live = LiveCard(playlist("liked", "我喜欢", .liked))
        try await withPage(LiveCardPage(live: live, metrics: metrics), fixture) { host in
            let changed = try await self.pointsRedrawn(live, as: self.playlist("liked", "我喜欢", .liked, songs: ["first"]),
                                                       in: art, of: host.view, enough: 10_000)
            XCTAssertGreaterThan(changed, 10_000)
        }
    }

    /// 歌单换成 `next` 以后，卡片上 `area` 这一块有多少个点变了。等画面停下来（焦点的动画、后台画的底图都到位）再换；
    /// 换完变够 `enough` 个点就不再等，最多等五秒。
    private func pointsRedrawn(
        _ live: LiveCard, as next: TVPlaylist, in area: CGRect, of view: UIView, enough: Int
    ) async throws -> Int {
        var before = try drawing(of: view, in: area)
        for _ in 0..<25 {
            try await Task.sleep(for: .milliseconds(200))
            let now = try drawing(of: view, in: area)
            let moving = changedPoints(before, now)
            before = now
            if moving < 40 { break }
        }
        XCTAssertGreaterThan(changedPoints(before, [UInt8](repeating: 0, count: before.count)), enough, "The card is on the picture")
        live.playlist = next
        var changed = 0
        for _ in 0..<25 where changed <= enough {
            try await Task.sleep(for: .milliseconds(200))
            changed = changedPoints(before, try drawing(of: view, in: area))
        }
        return changed
    }

    /// 每 50 毫秒看一次，最多等五秒。
    private func poll(until isDone: () -> Bool) async throws {
        for _ in 0..<100 where !isDone() { try await Task.sleep(for: .milliseconds(50)) }
    }

    // MARK: - 名字

    func testNamesFitTheSleeveAndTheDiscWithoutSplittingWords() {
        let boxes = [
            TVPlaylistSleeveLook.nameBox(TVPlaylistCardMetrics(shelf: .sleeve).art),
            TVPlaylistSleeveLook.nameBox(TVPlaylistCardMetrics(style: .sleeve, width: 291).art),
            TVPlaylistDiscLook.nameBox(TVPlaylistCardMetrics(shelf: .disc).art),
        ]
        let names = ["齐秦", "我喜欢", "超音质收藏", "4 星以上", "Jazz", "Road Trip", "Late Night Drive", "4 Stars & Up"]
        for box in boxes {
            for name in names {
                let fit = TVPlaylistNameSetting.measured(.init(name: name, box: box))
                XCTAssertEqual(fit.lines.joined(separator: name.contains(" ") ? " " : ""), name, "\(fit)")
                XCTAssertLessThanOrEqual(fit.lines.count, box.maximumLines, name)
                XCTAssertGreaterThanOrEqual(fit.fontSize, box.minimumFontSize, name)
                XCTAssertLessThanOrEqual(Double(fit.lines.count) * fit.fontSize * PlaylistNameFit.lineHeight, box.height + 0.01, name)
                for line in fit.lines {
                    XCTAssertLessThanOrEqual(drawnWidth(line, size: fit.fontSize), box.width * 1.03, "\(name): \(line)")
                }
            }
        }
        let short = TVPlaylistNameSetting.measured(.init(name: "齐秦", box: boxes[0]))
        XCTAssertEqual(short.fontSize, boxes[0].maximumFontSize, "Short names use the largest size")
    }

    func testVeryLongNamesKeepAReadableSizeAndTheirLines() {
        let names = ["给孩子睡前听的古典钢琴小品与轻音乐精选合集第三辑（无损，慢慢听，不着急）",
                     "Lo-fi beats to relax and study to while it rains outside all night long, volume three",
                     "Donaudampfschifffahrtsgesellschaftskapitänslieblingslieder"]
        for box in [TVPlaylistSleeveLook.nameBox(228), TVPlaylistDiscLook.nameBox(272)] {
            for name in names {
                let fit = TVPlaylistNameSetting.measured(.init(name: name, box: box))
                XCTAssertGreaterThanOrEqual(fit.fontSize, box.minimumFontSize, name)
                XCTAssertEqual(fit.lines.count, box.maximumLines, name)
                for line in fit.lines.dropLast() {
                    XCTAssertLessThanOrEqual(drawnWidth(line, size: fit.fontSize), box.width * 1.03, "\(name): \(line)")
                }
            }
        }
    }

    private func drawnWidth(_ text: String, size: Double) -> Double {
        let system = UIFont.systemFont(ofSize: CGFloat(size), weight: .heavy)
        let font = system.fontDescriptor.withDesign(.serif).map { UIFont(descriptor: $0, size: CGFloat(size)) } ?? system
        return Double((text as NSString).size(withAttributes: [.font: font]).width)
    }

    // MARK: - 位置与焦点

    func testATurnedOrFocusedCardStaysClearOfItsNeighbours() {
        for style in TVPlaylistCardStyle.allCases {
            let metrics = TVPlaylistCardMetrics(shelf: style)
            let pitch = metrics.width + metrics.shelfSpacing
            XCTAssertGreaterThan(1_840 / pitch, 5, "Five whole cards and the edge of the next: \(style)")
        }
        let sleeve = TVPlaylistCardMetrics(shelf: .sleeve)
        let growth = sleeve.width * (TVPlaylistSleeveLook.focusScale - 1) / 2
        XCTAssertLessThan(growth, sleeve.shelfSpacing / 2)
        XCTAssertLessThanOrEqual(sleeve.art * (1 + TVPlaylistSleeveLook.slideOut), sleeve.width)
        // 绕左边转开、由浅透视投到屏幕上以后，唱片的右沿一直在卡片自己的宽度里。
        let distance = sleeve.width / TVPlaylistSleeveLook.perspective
        for step in 0...10 {
            let turned = 1 - Double(step) / 10
            let angle = TVPlaylistSleeveLook.angle * turned * .pi / 180
            let out = TVPlaylistSleeveLook.slideOut - (TVPlaylistSleeveLook.slideOut - TVPlaylistSleeveLook.peek) * CGFloat(turned)
            let edge = sleeve.art * (1 + out)
            let seen = edge * CGFloat(cos(angle)) / (1 + edge * CGFloat(sin(angle)) / distance)
            XCTAssertLessThanOrEqual(seen, sleeve.width, "\(step)")
        }
        let disc = TVPlaylistCardMetrics(shelf: .disc)
        let ring = 9 * TVPlaylistDiscLook.focusScale + disc.art * (TVPlaylistDiscLook.focusScale - 1) / 2
        XCTAssertLessThan(ring, disc.shelfSpacing - 8)
        XCTAssertLessThan(ring, TVPlaylistShelfRoom.vertical)
    }

    func testCardsOnTheShelfTakeFocusInEveryStyleWithoutMovingEachOther() async throws {
        let fixture = try await makeFixture(playlists: 12)
        for style in TVPlaylistCardStyle.allCases {
            let metrics = TVPlaylistCardMetrics(shelf: style)
            let page = TVPlaylistShelf(title: "Shelf", count: 12, metrics: metrics) {
                ForEach(fixture.store.normalPlaylists.filter { $0.kind == .normal }) {
                    TVPlaylistCard(playlist: $0, metrics: metrics)
                }
            } actions: {
                EmptyView()
            }
            .padding(.top, 200)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(TVColor.bg)
            try await withPage(page, fixture) { host in
                let focus = try XCTUnwrap(UIFocusSystem.focusSystem(for: host.view))
                XCTAssertNotNil(focus.focusedItem, "\(style)")
                let resting = self.cards(in: host.view)
                XCTAssertGreaterThanOrEqual(resting.count, 5, "\(style)")
                guard resting.count >= 5 else { return }
                host.target = resting[2].item
                host.setNeedsFocusUpdate()
                focus.requestFocusUpdate(to: host)
                focus.updateFocusIfNeeded()
                try await Task.sleep(for: .milliseconds(700))
                XCTAssertTrue(focus.focusedItem === resting[2].item, "\(style)")
                self.attach(host.view, named: "Shelf-\(style.rawValue)")
                // 拼贴用系统的卡片焦点，放大归系统管；封套和碟片的转正、滑出、放大只动画面，焦点框一直是那么大、隔那么远。
                guard style != .mosaic else { return }
                for places in [resting, self.cards(in: host.view)] {
                    for (card, next) in zip(places, places.dropFirst()) {
                        XCTAssertEqual(card.rect.width, metrics.width, accuracy: 1, "\(style)")
                        XCTAssertEqual(card.rect.height, metrics.height, accuracy: 1, "\(style)")
                        XCTAssertEqual(next.rect.minX - card.rect.maxX, metrics.shelfSpacing, accuracy: 1, "\(style)")
                        XCTAssertEqual(next.rect.minY, card.rect.minY, accuracy: 1, "\(style)")
                    }
                }
            }
        }
    }

    private func cards(in view: UIView) -> [(item: any UIFocusItem, rect: CGRect)] {
        // 右边缘外预先建出来的那张还没排好，它的位置不作数。
        focusTargets(in: view).filter { $0.rect.maxX <= view.bounds.maxX }.sorted { $0.rect.minX < $1.rect.minX }
    }

    // MARK: - 夹具

    private struct Fixture {
        let store: TVStore
        let defaults: UserDefaults
    }

    private func makeFixture(playlists count: Int) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = directory.lastPathComponent
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let sources = SourcesStore(storageDirectoryURL: directory)
        try sources.addDurably(MusicSource(id: "cards", name: "Cards", type: .local))
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        addTeardownBlock { @MainActor in
            store.engine.stop()
            await library.waitForCatalogMirror()
            await library.stopCatalogMirror()
            library.catalogHost?.mirror.caughtUpCatalog?.close()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        if count > 0 {
            library.addSongs([Song(id: "card", title: "On the road", albumTitle: "Coast", artistName: "Bay",
                                   duration: 200, fileFormat: .flac, filePath: "/card.flac", sourceID: "cards")])
            await library.waitForPendingIndex()
            let names = ["通勤路上", "午后爵士", "雨天慢车", "Late Night Drive", "超音质收藏", "Road Trip"]
            for index in 0..<count {
                _ = library.createPlaylist(name: names[index % names.count] + (index < names.count ? "" : " \(index)"),
                                           songIDs: ["card"])
            }
        }
        return Fixture(store: store, defaults: defaults)
    }

    private final class FocusHost: UIHostingController<AnyView> {
        weak var target: (any UIFocusItem)?
        override var preferredFocusEnvironments: [any UIFocusEnvironment] {
            if let target { return [target] }
            return super.preferredFocusEnvironments
        }
    }

    private func withPage<Page: View>(
        _ page: Page, _ fixture: Fixture, run: @MainActor (FocusHost) async throws -> Void
    ) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 1_920, height: 1_080)
        let host = FocusHost(rootView: AnyView(
            page
                .defaultAppStorage(fixture.defaults)
                .environment(fixture.store).environment(TVThemeState.shared)
                .environment(TVAppearanceState()).environment(MusicIntelligenceService())
                .environment(\.scenePhase, .active)
                .preferredColorScheme(.dark)
        ))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        try await Task.sleep(for: .milliseconds(900))
        host.view.layoutIfNeeded()
        UIFocusSystem.focusSystem(for: window)?.updateFocusIfNeeded()
        try await run(host)
    }

    private func focusTargets(in root: UIView) -> [(item: any UIFocusItem, rect: CGRect)] {
        var visited = Set<ObjectIdentifier>()
        var targets: [(any UIFocusItem, CGRect)] = []
        func scan(_ container: any UIFocusItemContainer, depth: Int) {
            guard depth < 14, visited.insert(ObjectIdentifier(container as AnyObject)).inserted else { return }
            for item in container.focusItems(in: CGRect(x: -5_000, y: -5_000, width: 10_000, height: 10_000)) {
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

    private func snapshot(_ view: UIView) -> UIImage {
        UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
    }

    private func attach(_ view: UIView, named name: String) {
        let attachment = XCTAttachment(image: snapshot(view))
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// 页面上这一块现在画成什么样：一个点一个像素，红、绿、蓝、不透明度依次排开。
    private func drawing(of view: UIView, in area: CGRect) throws -> [UInt8] {
        // 先画整页再裁：画布从半中间开始的话，`drawHierarchy` 什么都画不上去。
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let source = try XCTUnwrap(image.cgImage?.cropping(to: area.integral))
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        var bytes = [UInt8](repeating: 0, count: source.width * source.height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: source.width, height: source.height, bitsPerComponent: 8,
                bytesPerRow: source.width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        }
        return bytes
    }

    /// 两次画出来的，有多少个点的颜色明显不同。
    private func changedPoints(_ first: [UInt8], _ second: [UInt8]) -> Int {
        var count = 0
        for offset in stride(from: 0, to: min(first.count, second.count), by: 4) {
            let isDifferent = (0..<3).contains { abs(Int(first[offset + $0]) - Int(second[offset + $0])) > 48 }
            if isDifferent { count += 1 }
        }
        return count
    }

    /// 图上一个点（从左上角算，单位是点）的红、绿、蓝和不透明度。
    private func pixel(in image: UIImage, at point: CGPoint) throws -> [Int] {
        let source = try XCTUnwrap(image.cgImage)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        var bytes = [UInt8](repeating: 0, count: 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.interpolationQuality = .none
            let width = CGFloat(source.width), height = CGFloat(source.height)
            context.draw(source, in: CGRect(x: -(point.x * image.scale).rounded(),
                                            y: (point.y * image.scale).rounded() + 1 - height, width: width, height: height))
        }
        return bytes.map(Int.init)
    }
}
#endif
