#if os(iOS)
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// `ScrollSettler` 装进真的滚动视图里：排版之前、内容还没长出来时要求的位置最后都到得了，到了就不再动。
/// 手指松开以后停在哪一格由 `ScrollSettlementTests` 管。
@MainActor
final class ScrollSettlerTests: XCTestCase {
    @MainActor @Observable
    fileprivate final class Model {
        var count = 1
        /// 后来又要求挪到第几张。
        var picked: Int?
        /// 每一张此刻在窗口里的横向中心。
        @ObservationIgnored var middles: [Int: Double] = [:]
    }

    /// 和唱片架一样：只有一格时没有可滚的，多一格就在上方垫一大段，定位和内容在同一次更新里变。
    private struct Column: View {
        static let height = 400.0
        let model: Model
        @State private var scroll = ScrollPosition()
        @State private var settler = ScrollSettler(.queueRack)

        static func grid(_ count: Int) -> ScrollRestGrid {
            ScrollRestGrid(origin: count > 1 ? 2_000 : 0, pitch: 100, count: count)
        }

        var body: some View {
            let grid = Self.grid(model.count)
            ScrollView(.vertical) {
                Color.clear.frame(height: CGFloat(Self.height + grid.offset(of: model.count - 1)))
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .scrollPosition($scroll)
            .settlesOnSlots(settler, grid, axis: .vertical, cards: false) { move in
                scroll.scrollTo(y: CGFloat(move.offset))
            }
            .frame(height: CGFloat(Self.height))
            .onChange(of: model.count, initial: true) { _, count in
                settler.place(count - 1, on: grid) { move in scroll.scrollTo(y: CGFloat(move.offset)) }
            }
        }
    }

    /// 居中停的一排封面，出现时直接摆到第几张。
    private struct Row: View {
        static let pitch = 130.0
        let model: Model
        let slot: Int
        @State private var settler = ScrollSettler(.tabletopStrip)

        var body: some View {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        ForEach(0..<9, id: \.self) { index in
                            Color.gray
                                .frame(width: 120, height: 80)
                                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).midX } action: { middle in
                                    model.middles[index] = Double(middle)
                                }
                        }
                    }
                }
                .contentMargins(.horizontal, 100, for: .scrollContent)
                .frame(width: 320, height: 100)
                .settlesOnSlots(settler, grid) { proxy.center($0.slot, of: Array(0..<9)) }
                .onAppear { place(slot, proxy) }
                .onChange(of: model.picked) { _, picked in
                    if let picked { place(picked, proxy, animation: .snappy(duration: 0.2)) }
                }
            }
        }

        private var grid: ScrollRestGrid { ScrollRestGrid(pitch: Self.pitch, count: 9) }

        private func place(_ slot: Int, _ proxy: ScrollViewProxy, animation: Animation? = nil) {
            settler.place(slot, on: grid, animation: animation) { proxy.center($0.slot, of: Array(0..<9)) }
        }
    }

    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
    }

    private func show(_ view: some View) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        window.layoutIfNeeded()
        self.window = window
    }

    private func scrollView() -> UIScrollView? { scrollViews().first }

    private func scrollViews() -> [UIScrollView] {
        func find(in view: UIView) -> [UIScrollView] {
            ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap { find(in: $0) }
        }
        return window.map { find(in: $0) } ?? []
    }

    private func reaches(_ expected: Double, _ position: () -> Double?) async throws -> Bool {
        func arrived() -> Bool { position().map { abs($0 - expected) < 1 } == true }
        for _ in 0..<150 where !arrived() { try await Task.sleep(for: .milliseconds(20)) }
        guard arrived() else { return false }
        // 到了就停住，不来回滚。
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(20))
            if !arrived() { return false }
        }
        return true
    }

    /// 换了尺寸、换了歌以后重新停稳：要求的位置可能和原来一样，中途挪开不算，连着一段时间都在那里才算。
    private func comesToRest(at expected: Double, within tolerance: Double = 1, _ position: () -> Double?) async throws -> Bool {
        var still = 0
        for _ in 0..<250 {
            try await Task.sleep(for: .milliseconds(20))
            still = position().map { abs($0 - expected) < tolerance } == true ? still + 1 : 0
            if still == 20 { return true }
        }
        return false
    }

    func testRequestMadeWhileTheContentGrowsIsKept() async throws {
        let model = Model()
        try show(Column(model: model))
        func position() -> Double? { scrollView().map { Double($0.contentOffset.y + $0.adjustedContentInset.top) } }
        let still = try await reaches(0, position)
        XCTAssertTrue(still, "offset \(String(describing: position()))")
        for count in [2, 3, 1, 2] {
            model.count = count
            let arrived = try await reaches(Column.grid(count).offset(of: count - 1), position)
            XCTAssertTrue(arrived, "\(count) slots, offset \(String(describing: position()))")
        }
    }

    func testRowOpensOnTheRequestedSlotInBothDirections() async throws {
        for direction in [LayoutDirection.leftToRight, .rightToLeft] {
            let model = Model()
            try show(Row(model: model, slot: 5).environment(\.layoutDirection, direction))
            let center = try Double(XCTUnwrap(window).bounds.midX)
            let arrived = try await reaches(center) { model.middles[5] }
            XCTAssertTrue(arrived, "\(direction), \(String(describing: model.middles[5])) instead of \(center)")
        }
    }

    /// 刚要求摆到一张、还在核对到没到，视图自己又挪到另一张：停在后来那一张，不会被拉回去。
    func testLaterChoiceReplacesAnEarlierRequest() async throws {
        let model = Model()
        try show(Row(model: model, slot: 7))
        model.picked = 2
        let center = try Double(XCTUnwrap(window).bounds.midX)
        let arrived = try await reaches(center) { model.middles[2] }
        XCTAssertTrue(arrived, "\(String(describing: model.middles[2])) instead of \(center)")
    }

    /// 前一次还在滑就又点了下一张：停在最后点的那张。
    func testQuickChoicesEndOnTheLastOne() async throws {
        let model = Model()
        try show(Row(model: model, slot: 1))
        let center = try Double(XCTUnwrap(window).bounds.midX)
        let opened = try await reaches(center) { model.middles[1] }
        XCTAssertTrue(opened)
        for slot in 2...5 {
            model.picked = slot
            try await Task.sleep(for: .milliseconds(60))
        }
        let arrived = try await reaches(center) { model.middles[5] }
        XCTAssertTrue(arrived, "\(String(describing: model.middles[5])) instead of \(center)")
    }

    // MARK: - 居中的就是选中的

    @MainActor @Observable
    fileprivate final class Choice {
        var ids = Array(0..<9)
        var selection = 4
        var side = 120.0
        var width = 320.0
        @ObservationIgnored var middles: [Int: Double] = [:]
    }

    /// 和刮削核对页的封面流、歌词卡片一样：滑到哪张选哪张。
    private struct Cards: View {
        @Bindable var choice: Choice

        var body: some View {
            ScrollView(.horizontal) {
                HStack(spacing: -30) {
                    ForEach(choice.ids, id: \.self) { id in
                        Color.gray
                            .frame(width: CGFloat(choice.side), height: 80)
                            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).midX } action: { middle in
                                choice.middles[id] = Double(middle)
                            }
                            .id(id)
                    }
                }
            }
            .contentMargins(.horizontal, CGFloat(choice.width - choice.side) / 2, for: .scrollContent)
            .selectsCentered($choice.selection, of: choice.ids, pitch: choice.side - 30, width: CGFloat(choice.width), kind: .scrapeReview)
            .frame(width: CGFloat(choice.width), height: 100)
        }
    }

    /// 手划、点选、变宽、前面或者后面多了几张以后，选中的那张都停在正中，选中的也不会自己变。
    func testChosenCardStaysCentered() async throws {
        for direction in [LayoutDirection.leftToRight, .rightToLeft] {
            let choice = Choice()
            try show(Cards(choice: choice).environment(\.layoutDirection, direction))
            let center = try Double(XCTUnwrap(window).bounds.midX)
            func rests(on id: Int, _ step: String) async throws {
                let arrived = try await comesToRest(at: center) { choice.middles[id] }
                XCTAssertTrue(arrived, "\(direction) \(step), \(String(describing: choice.middles[id])) instead of \(center)")
                XCTAssertEqual(choice.selection, id, "\(direction) \(step)")
            }
            try await rests(on: 4, "opened")
            // 不是程序要求的滚动，停在两张之间。放在点选前面：系统刚做完一次带动画的滚动时，会把从 UIKit 挪的拉回去。
            let scroll = try XCTUnwrap(scrollView())
            let ahead: CGFloat = direction == .leftToRight ? 205 : -205
            scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x + ahead, y: scroll.contentOffset.y), animated: true)
            try await rests(on: 6, "scrolled")
            choice.selection = 7
            try await rests(on: 7, "chosen")
            choice.side = 150
            try await rests(on: 7, "resized")
            choice.ids.insert(contentsOf: [20, 21], at: 1)
            try await rests(on: 7, "inserted")
            choice.ids.append(contentsOf: [30, 31, 32])
            try await rests(on: 7, "appended")
        }
    }

    /// 卡片不变、只是这一排变宽变窄（iPad 拖窗口、折叠屏开合，封面已经到了最大）：选中的那张还在正中。
    func testChosenCardStaysCenteredWhenOnlyTheMarginsChange() async throws {
        for direction in [LayoutDirection.leftToRight, .rightToLeft] {
            for id in [0, 4, 8] {
                let choice = Choice()
                choice.selection = id
                try show(Cards(choice: choice).environment(\.layoutDirection, direction))
                let center = try Double(XCTUnwrap(window).bounds.midX)
                for width in [320.0, 390, 260, 390] {
                    choice.width = width
                    let arrived = try await comesToRest(at: center) { choice.middles[id] }
                    XCTAssertTrue(arrived, "\(direction) card \(id) width \(width), \(String(describing: choice.middles[id])) instead of \(center)")
                    XCTAssertEqual(choice.selection, id, "\(direction) card \(id) width \(width)")
                }
            }
        }
    }

    /// 刚打开、预选的那张还没摆好就点了另一张：停在后来点的那张，选中的也不会变回去。
    func testChoiceMadeWhileOpeningIsKept() async throws {
        for direction in [LayoutDirection.leftToRight, .rightToLeft] {
            for wait in [0, 40, 120] {
                let choice = Choice()
                choice.selection = 7
                try show(Cards(choice: choice).environment(\.layoutDirection, direction))
                if wait > 0 { try await Task.sleep(for: .milliseconds(wait)) }
                choice.selection = 2
                let center = try Double(XCTUnwrap(window).bounds.midX)
                let arrived = try await comesToRest(at: center) { choice.middles[2] }
                XCTAssertTrue(arrived, "\(direction) \(wait), \(String(describing: choice.middles[2])) instead of \(center)")
                XCTAssertEqual(choice.selection, 2, "\(direction) \(wait)")
            }
        }
    }

    // MARK: - 首页横滑卡片

    private struct Shelf: View {
        let moving: (Bool) -> Void

        var body: some View {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 14) {
                    ForEach(0..<9, id: \.self) { index in
                        Color.gray.frame(width: 200, height: 80).id(index)
                    }
                }
            }
            .contentMargins(.horizontal, 20, for: .scrollContent)
            .settlesOnCards(Array(0..<9), spacing: 14, moving: moving)
            .frame(width: 320, height: 100)
        }
    }

    /// 滑过中间几张时一直算在滚，停稳了才算停：首页推荐卡的背景动画滚动时要停着。
    func testShelfKeepsMovingUntilItRests() async throws {
        var reports: [(isMoving: Bool, offset: Double)] = []
        try show(Shelf { [weak self] isMoving in
            reports.append((isMoving, Double(self?.scrollView()?.contentOffset.x ?? 0)))
        })
        let scroll = try XCTUnwrap(scrollView())
        let start = Double(scroll.contentOffset.x)
        let opened = try await comesToRest(at: start) { Double(scroll.contentOffset.x) }
        XCTAssertTrue(opened)
        reports = []
        let target = start + 3 * 214
        scroll.setContentOffset(CGPoint(x: target, y: scroll.contentOffset.y), animated: true)
        let arrived = try await comesToRest(at: target) { reports.last?.isMoving == false ? Double(scroll.contentOffset.x) : nil }
        XCTAssertTrue(arrived, "\(reports)")
        XCTAssertEqual(reports.first?.isMoving, true, "\(reports)")
        for report in reports where !report.isMoving {
            XCTAssertEqual(report.offset, target, accuracy: 1, "\(reports)")
        }
    }

    // MARK: - 效果抽屉

    @MainActor @Observable
    fileprivate final class Wheel {
        var effect = FullscreenPlayerEffect.groupedCases[5]
        var size = CGSize(width: 402, height: 874)
    }

    private struct Drawer: View {
        @Bindable var wheel: Wheel

        var body: some View {
            ImmersiveEffectDrawer(
                selection: $wheel.effect, effects: FullscreenPlayerEffect.groupedCases, palette: .fallback,
                appliesOnSettle: true, viewportSize: wheel.size, safeAreaInsets: EdgeInsets(), onClose: {}
            )
            .frame(width: wheel.size.width, height: wheel.size.height)
        }
    }

    private func makePlayer(_ directory: URL) throws -> AudioPlayerService {
        let suite = "ScrollSettlerTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.lockScreenLyricsEnabled = false
        return AudioPlayerService(
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ScrollSettlerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    /// 开着抽屉转屏：转轮还停在正在用的那种效果上，效果也不会自己换成第一种。
    func testEffectWheelKeepsTheEffectWhenTheScreenTurns() async throws {
        let directory = try makeDirectory()
        let library = closingAtTeardown(MusicLibrary(storageDirectory: directory.appendingPathComponent("library")))
        let player = try makePlayer(directory)
        let effects = FullscreenPlayerEffect.groupedCases
        for direction in [LayoutDirection.leftToRight, .rightToLeft] {
            let wheel = Wheel()
            let effect = wheel.effect
            try show(Drawer(wheel: wheel).environment(player).environment(library)
                .environment(SourceManager(sourcesProvider: { [] })).environment(\.layoutDirection, direction))
            for size in [wheel.size, CGSize(width: 874, height: 402), wheel.size] {
                wheel.size = size
                let isVertical = size.width > size.height
                func slot() -> Double? { wheelSlot(isVertical: isVertical, count: effects.count * 3, direction) }
                // 三遍连着排，停在中间那一遍里。
                let expected = Double(effects.count + (effects.firstIndex(of: effect) ?? 0))
                let arrived = try await comesToRest(at: expected, within: 0.02, slot)
                XCTAssertTrue(arrived, "\(direction) \(size), \(String(describing: slot())) instead of \(expected)")
                XCTAssertEqual(wheel.effect, effect, "\(direction) \(size)")
            }
        }
    }

    /// 转轮停在第几格，两格之间带小数。
    private func wheelSlot(isVertical: Bool, count: Int, _ direction: LayoutDirection) -> Double? {
        guard let scroll = scrollViews().max(by: { max($0.contentSize.width, $0.contentSize.height) < max($1.contentSize.width, $1.contentSize.height) }),
              isVertical == (scroll.contentSize.height > scroll.contentSize.width) else { return nil }
        let length = Double(isVertical ? scroll.contentSize.height : scroll.contentSize.width) + 12
        return distance(scroll, isVertical: isVertical, direction) / (length / Double(count))
    }

    /// 从第一格停稳时算起滚了多远。从右往左排版时，第一张在内容的最右边。
    private func distance(_ scroll: UIScrollView, isVertical: Bool, _ direction: LayoutDirection) -> Double {
        let insets = scroll.adjustedContentInset
        if isVertical { return Double(scroll.contentOffset.y + insets.top) }
        guard direction == .rightToLeft else { return Double(scroll.contentOffset.x + insets.left) }
        return Double(scroll.contentSize.width + insets.right - scroll.bounds.width - scroll.contentOffset.x)
    }

    // MARK: - 接下来播放那一排

    @MainActor @Observable
    fileprivate final class Stage {
        var size = CGSize(width: 402, height: 120)
    }

    private struct Strip: View {
        let stage: Stage
        let player: AudioPlayerService

        var body: some View {
            TabletopQueueStrip(player: player).frame(width: stage.size.width, height: stage.size.height)
        }
    }

    /// 换歌、开合换了宽度以后，正在放的那首都停在正中。
    func testUpcomingStripFollowsTheCurrentSong() async throws {
        let directory = try makeDirectory()
        let library = closingAtTeardown(MusicLibrary(storageDirectory: directory.appendingPathComponent("library")))
        let player = try makePlayer(directory)
        let songs = (0..<12).map {
            Song(id: "strip-\($0)", title: "Track \($0)", artistName: "Artist", duration: 180, fileFormat: .flac, filePath: "", sourceID: "test")
        }
        player.queueEntries = songs.map { QueueEntry(song: $0) }
        func play(_ index: Int) {
            player.currentIndex = index
            player.currentSong = songs[index]
        }
        for direction in [LayoutDirection.leftToRight, .rightToLeft] {
            let stage = Stage()
            play(5)
            try show(Strip(stage: stage, player: player)
                .environment(library).environment(SourceManager(sourcesProvider: { [] })).environment(\.layoutDirection, direction))
            for (index, width) in [(5, 402.0), (6, 402), (6, 300), (7, 300), (1, 300), (1, 440), (11, 440), (11, 300)] {
                play(index)
                stage.size.width = width
                // 封面边长是高度减去上下各 8，间距 8。
                func slot() -> Double? {
                    scrollView().map { distance($0, isVertical: false, direction) / (Double($0.bounds.height) - 8) }
                }
                // 左边最多露出三张刚放过的。
                let expected = Double(min(3, index))
                let arrived = try await comesToRest(at: expected, within: 0.02, slot)
                XCTAssertTrue(arrived, "\(direction) song \(index) width \(width), \(String(describing: slot())) instead of \(expected)")
            }
        }
    }
}
#endif
