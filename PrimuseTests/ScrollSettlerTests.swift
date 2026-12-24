#if os(iOS)
import PrimuseKit
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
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

// MARK: - 唱片架

/// 播放队列的唱片架：真的滚动视图接上 `QueueRackScroller`。停在哪、差多少怎么算由 Kit 的 `QueueRackTurnTests` 管，这里看接得对不对。
extension ScrollSettlerTests {
    private typealias Rack = (motion: QueueRackMotion, scroller: QueueRackScroller, turn: QueueRackTurn)

    /// 默认是 iPhone Duo 外屏弹出的队列里架子那么大。
    private func makeRack(
        count: Int, at index: Int, inSheet: Bool = true, onTap: @escaping (CGPoint, CGSize) -> Void = { _, _ in }
    ) throws -> Rack {
        let size = CGSize(width: 212, height: 330)
        let motion = QueueRackMotion(at: index)
        let scroller = QueueRackScroller(motion: motion)
        let turn = QueueRackTurn(layout: .init(width: 212, height: 330, inSheet: inSheet && count > 1), count: count)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let page = UIViewController()
        window.rootViewController = page
        window.isHidden = false
        scroller.view.frame = CGRect(origin: CGPoint(x: 20, y: 120), size: size)
        page.view.addSubview(scroller.view)
        scroller.update(turn, isEnabled: true, yieldsToPaging: false, onTap: onTap)
        window.layoutIfNeeded()
        self.window = window
        XCTAssertEqual(Double(scroller.view.contentOffset.y), turn.rest(at: index).offset, accuracy: 0.5)
        return (motion, scroller, turn)
    }

    private func settles(within seconds: Double = 3, _ condition: () -> Bool) async throws -> Bool {
        let deadline = CACurrentMediaTime() + seconds
        while !condition(), CACurrentMediaTime() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        return condition()
    }

    /// 按下、拖了 `records` 张、松手：照着系统回报的顺序走一遍。返回告诉系统停在哪。
    @discardableResult
    private func fling(_ rack: Rack, by records: Double, releasing velocity: Double, decelerates: Bool = false) -> CGPoint {
        let view = rack.scroller.view
        rack.scroller.scrollViewWillBeginDragging(view)
        view.contentOffset.y -= CGFloat(records * rack.turn.layout.stride)
        // 系统原来打算顺着惯性滑到的地方，出不了内容的头尾。
        let coasted = view.contentOffset.y + CGFloat(velocity * 499)
        var target = CGPoint(x: 0, y: max(0, min(view.contentSize.height - view.bounds.height, coasted)))
        withUnsafeMutablePointer(to: &target) {
            rack.scroller.scrollViewWillEndDragging(view, withVelocity: CGPoint(x: 0, y: velocity), targetContentOffset: $0)
        }
        rack.scroller.scrollViewDidEndDragging(view, willDecelerate: decelerates)
        return target
    }

    /// 系统的滚动要等手指挪过十点才起步：在那以前架子已经一点对一点地跟着走；没拖够就放开，回到原来那一张。横着划不跟。
    func testRackFollowsTheFingerBeforeTheScrollStarts() async throws {
        let rack = try makeRack(count: 30, at: 10)
        let (motion, scroller) = (rack.motion, rack.scroller)
        let rest = scroller.view.contentOffset.y
        scroller.touchDown(at: CGPoint(x: 100, y: 200))
        for travel in [5.0, 7, 9] {
            scroller.touchMoved(to: CGPoint(x: 101, y: 200 + travel))
            XCTAssertEqual(motion.position, 10 + travel / rack.turn.layout.stride, accuracy: 0.02)
            XCTAssertEqual(scroller.view.contentOffset.y, rest, accuracy: 0.01)
        }
        scroller.touchUp(handedOver: false)
        let returned = try await settles { motion.position == 10 && !motion.isTurning }
        XCTAssertTrue(returned, "\(motion.position)")
        scroller.touchDown(at: CGPoint(x: 100, y: 200))
        scroller.touchMoved(to: CGPoint(x: 112, y: 205))
        XCTAssertEqual(motion.position, 10)
        scroller.touchUp(handedOver: false)
    }

    /// 松手那一刻就定下停在哪一张：系统的滚动停在原处，剩下的由架子接着手指的速度自己滑；要停的那几张当场换成清楚的大图，
    /// 不等停稳。
    func testReleasedRackStopsOnARecord() async throws {
        let rack = try makeRack(count: 40, at: 10)
        let (motion, scroller, turn) = rack
        for velocity in [0.0, -0.9, 0.9] {
            let start = turn.rest(at: motion.focused).offset
            let dragged = Double(scroller.view.contentOffset.y) - 1.6 * turn.layout.stride
            let landing = try XCTUnwrap(turn.landing(from: dragged, velocity: velocity * 1_000, start: start))
            let target = fling(rack, by: 1.6, releasing: velocity)
            XCTAssertEqual(Double(target.y), dragged, accuracy: 0.5)
            XCTAssertEqual(motion.destination, landing.index)
            // 刚才停着的那张还清楚着，不在翻着时变糊。
            XCTAssertTrue(motion.isSharp(landing.index) && motion.isSharp(landing.index + 1) && motion.isSharp(motion.rested))
            XCTAssertTrue(motion.isTurning)
            let rested = try await settles(within: 5) { !motion.isTurning }
            XCTAssertTrue(rested, "\(velocity), \(motion.position) instead of \(landing.index)")
            XCTAssertEqual(motion.position, Double(landing.index))
            XCTAssertEqual(motion.focused, landing.index)
            XCTAssertTrue(motion.isSharp(landing.index) && !motion.isSharp(landing.index + 2) && !motion.isSharp(landing.index - 2))
            XCTAssertEqual(Double(scroller.view.contentOffset.y), landing.offset, accuracy: 0.5)
        }
    }

    /// 在队尾狠狠一甩、拉过头再松手：停在最后一张，滚动视图不往上方垫着的那一段里跑，弹出页看不到它停在最顶上，不会跟着收起；
    /// 接着往回推，头几点就翻得动。
    func testHardFlickAtTheEndStaysOnTheLastRecord() async throws {
        let rack = try makeRack(count: 40, at: 38)
        let (motion, scroller, turn) = rack
        let end = turn.rest(at: 39).offset
        fling(rack, by: 2, releasing: -9)
        XCTAssertEqual(motion.destination, 39)
        var topmost = Double(scroller.view.contentOffset.y)
        let rested = try await settles {
            topmost = min(topmost, Double(scroller.view.contentOffset.y))
            return !motion.isTurning
        }
        XCTAssertTrue(rested, "\(motion.position)")
        XCTAssertEqual(motion.position, 39)
        XCTAssertGreaterThan(topmost, end - 1.1 * turn.layout.stride)

        fling(rack, by: 150 / turn.layout.stride, releasing: 0)
        XCTAssertGreaterThan(motion.position, 39)
        let returning = try await settles { motion.position < 39.05 }
        XCTAssertTrue(returning, "\(motion.position)")
        scroller.touchDown(at: CGPoint(x: 100, y: 200))
        scroller.touchMoved(to: CGPoint(x: 100, y: 188))
        XCTAssertLessThan(motion.position, 39)
        scroller.touchUp(handedOver: false)
    }

    /// 嵌在播放页里的架子队尾上方没有垫着的那一段：惯性冲过队尾时由系统减速、回弹，停稳还是最后一张。
    func testSystemBounceSettlesOnTheLastRecord() throws {
        let rack = try makeRack(count: 40, at: 37, inSheet: false)
        let (motion, scroller, _) = rack
        let target = fling(rack, by: 0.5, releasing: -3, decelerates: true)
        XCTAssertEqual(target.y, 0)
        XCTAssertEqual(motion.destination, 39)
        XCTAssertTrue(motion.isSharp(39))
        for offset in [60, 10, -30, -12, 0] as [CGFloat] { scroller.view.contentOffset.y = offset }
        XCTAssertEqual(motion.position, 39, accuracy: 0.01)
        XCTAssertTrue(motion.isTurning)
        scroller.scrollViewDidEndDecelerating(scroller.view)
        XCTAssertEqual(motion.position, 39)
        XCTAssertFalse(motion.isTurning)
    }

    /// 松手以后系统收尾时再挪一下滚动视图，画着的不跟着跳。只有把停在两张之间的摆正时，又滚起来（鼠标滚轮）才让开；
    /// 触控板没有先落下手指，接过去时也从画着的地方走起。
    func testOtherScrollingOnlyTakesOverWhenItShould() async throws {
        let rack = try makeRack(count: 40, at: 10)
        let (motion, scroller, turn) = rack
        let view = scroller.view, stride = turn.layout.stride
        fling(rack, by: 1, releasing: -0.9)
        let destination = motion.destination, seen = motion.position
        view.contentOffset.y -= CGFloat(3 * stride)
        XCTAssertEqual(motion.position, seen)
        let rested = try await settles(within: 5) { !motion.isTurning }
        XCTAssertTrue(rested, "\(motion.position)")
        XCTAssertEqual(motion.position, Double(destination))

        view.contentOffset.y -= CGFloat(0.4 * stride)
        XCTAssertEqual(motion.position, Double(destination) + 0.4, accuracy: 0.02)
        let aligning = try await settles { motion.position < Double(destination) + 0.35 }
        XCTAssertTrue(aligning, "\(motion.position)")
        view.contentOffset.y -= CGFloat(1.1 * stride)
        XCTAssertGreaterThan(motion.position, Double(destination) + 1)
        let settled = try await settles { !motion.isTurning }
        XCTAssertTrue(settled, "\(motion.position)")
        XCTAssertEqual(motion.position, Double(destination) + 1)

        fling(rack, by: 1, releasing: 0.6)
        let moving = try await settles { motion.position < Double(destination) }
        XCTAssertTrue(moving, "\(motion.position)")
        let caught = motion.position
        scroller.scrollViewWillBeginDragging(view)
        XCTAssertEqual(motion.position, caught)
        view.contentOffset.y -= 12
        XCTAssertEqual(motion.position, caught + 12 / stride, accuracy: 0.02)
    }

    /// 手指还按着、停下来看时，面前那张就换成清楚的大图，不用等松手。
    func testFrontCoverSharpensWhileTheFingerRests() async throws {
        let rack = try makeRack(count: 40, at: 10)
        let (motion, scroller, turn) = rack
        scroller.touchDown(at: CGPoint(x: 100, y: 200))
        scroller.touchMoved(to: CGPoint(x: 100, y: 200 + 3 * turn.layout.stride))
        XCTAssertEqual(motion.focused, 13)
        XCTAssertFalse(motion.isSharp(13))
        let sharpened = try await settles { motion.isSharp(13) }
        XCTAssertTrue(sharpened, "\(motion.sharp)")
        XCTAssertEqual(motion.focused, 13)
        XCTAssertTrue(motion.isTurning)
        scroller.touchUp(handedOver: false)
        let rested = try await settles { !motion.isTurning }
        XCTAssertTrue(rested)

        // 正翻着时按停，一动不动地看着也一样。
        fling(rack, by: 1, releasing: -1.2)
        let moving = try await settles { motion.position > 16 }
        XCTAssertTrue(moving, "\(motion.position)")
        scroller.touchDown(at: CGPoint(x: 100, y: 200))
        let caught = motion.focused
        let readable = try await settles { motion.sharp == caught }
        XCTAssertTrue(readable, "\(motion.sharp) instead of \(caught)")
        scroller.touchUp(handedOver: false)
    }

    /// 滑到一半开合、拉高弹出页：接着滑，停的还是原来要停的那一张。
    func testGlideSurvivesResizing() async throws {
        let rack = try makeRack(count: 40, at: 10)
        let (motion, scroller, _) = rack
        fling(rack, by: 1, releasing: -0.9)
        let destination = motion.destination
        let moving = try await settles { motion.position > 12 }
        XCTAssertTrue(moving, "\(motion.position)")
        let seen = motion.position
        let pane = QueueRackTurn(layout: .init(width: 400, height: 510), count: 40)
        scroller.view.frame.size = CGSize(width: 400, height: 510)
        scroller.update(pane, isEnabled: true, yieldsToPaging: false, onTap: { _, _ in })
        scroller.view.layoutIfNeeded()
        XCTAssertEqual(motion.position, seen, accuracy: 0.001)
        XCTAssertEqual(motion.destination, destination)
        let rested = try await settles(within: 5) { !motion.isTurning }
        XCTAssertTrue(rested, "\(motion.position)")
        XCTAssertEqual(motion.position, Double(destination))
        XCTAssertEqual(Double(scroller.view.contentOffset.y), pane.rest(at: destination).offset, accuracy: 0.5)
    }

    /// 没走完就停住、没有任何回报（被手指按停、翻页打断）：过一会儿自己摆正，不会停在两张之间。
    func testRackNeverStaysBetweenTwoRecords() async throws {
        let rack = try makeRack(count: 40, at: 10)
        let motion = rack.motion
        rack.scroller.view.contentOffset.y -= CGFloat(2.4 * rack.turn.layout.stride)
        XCTAssertEqual(motion.position, 12.4, accuracy: 0.02)
        let settled = try await settles { motion.position == 12 && !motion.isTurning }
        XCTAssertTrue(settled, "\(motion.position)")
        XCTAssertEqual(Double(rack.scroller.view.contentOffset.y), rack.turn.rest(at: 12).offset, accuracy: 0.5)
    }

    private final class RackTouch: UITouch {
        /// 不给就是现在。
        var time: TimeInterval?
        override var timestamp: TimeInterval { time ?? ProcessInfo.processInfo.systemUptime }
        override func location(in view: UIView?) -> CGPoint { CGPoint(x: 100, y: 150) }
    }

    /// 还在翻时落下的手指只是把架子按住，不算点；停着、或者看上去已经停了，就照常算点。
    func testTouchOnATurningRackOnlyHoldsIt() async throws {
        let rack = try makeRack(count: 40, at: 10)
        let (motion, scroller, turn) = rack
        let tap = UITapGestureRecognizer(), touch = RackTouch()
        XCTAssertTrue(scroller.gestureRecognizer(tap, shouldReceive: touch))
        fling(rack, by: 1, releasing: -1)
        let moving = try await settles { motion.position > 13 }
        XCTAssertTrue(moving, "\(motion.position)")
        XCTAssertFalse(scroller.gestureRecognizer(tap, shouldReceive: touch))
        // 按住：当场停在手底下，不再往前，从这里接着跟手指走。
        scroller.touchDown(at: CGPoint(x: 100, y: 200))
        let caught = motion.position
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(motion.position, caught)
        scroller.touchMoved(to: CGPoint(x: 100, y: 208))
        let held = motion.position
        XCTAssertEqual(held, caught + 8 / turn.layout.stride, accuracy: 0.02)
        scroller.touchUp(handedOver: false)
        let rested = try await settles { !motion.isTurning }
        XCTAssertTrue(rested, "\(motion.position)")
        XCTAssertEqual(motion.position, held, accuracy: 0.51)

        fling(rack, by: 0.6, releasing: 0)
        let close = try await settles { abs(motion.position - Double(motion.destination)) < 0.1 }
        XCTAssertTrue(close, "\(motion.position)")
        XCTAssertTrue(scroller.gestureRecognizer(tap, shouldReceive: touch))
    }

    private final class RackPan: UIPanGestureRecognizer {
        var phase = UIGestureRecognizer.State.possible
        var travel = CGPoint.zero
        override var state: UIGestureRecognizer.State {
            get { phase }
            set { phase = newValue }
        }
        override func translation(in view: UIView?) -> CGPoint { travel }
    }

    /// 从播放、定位按钮上起手的一拨，滚动视图收不到：架子照样跟着手指走，松手接着惯性停到某一张；
    /// 按钮跟着的那一下松手不算点。
    func testDraggingFromAButtonTurnsTheRack() async throws {
        let rack = try makeRack(count: 40, at: 10)
        let (motion, scroller, turn) = rack
        let stride = turn.layout.stride, pan = RackPan()
        try XCTUnwrap(scroller.view.superview).addGestureRecognizer(pan)
        func drag(by records: Double) {
            pan.phase = .began
            scroller.handleBegan(pan, at: CGPoint(x: 300, y: 310), travel: CGPoint(x: 1, y: 10))
            pan.phase = .changed
            scroller.handleMoved(to: CGPoint(x: 340, y: 300 + records * stride))
        }
        func letGo(velocity: Double) {
            pan.phase = .ended
            // 按钮和拖动谁先收到松手不一定，两边都算。
            XCTAssertTrue(motion.swallowsTap)
            scroller.handleEnded(speed: QueueRackTurn.speed(ofFinger: velocity, restedFor: 0))
            pan.phase = .possible
            XCTAssertTrue(motion.swallowsTap)
        }

        XCTAssertFalse(motion.swallowsTap)
        pan.phase = .began
        scroller.handleBegan(pan, at: CGPoint(x: 300, y: 310), travel: CGPoint(x: 1, y: 10))
        // 认出是拖动的那一下不跳。
        XCTAssertEqual(motion.position, 10, accuracy: 0.1)
        scroller.handleMoved(to: CGPoint(x: 340, y: 300 + 2.2 * stride))
        XCTAssertEqual(motion.position, 12.2, accuracy: 0.02)
        XCTAssertEqual(Double(scroller.view.contentOffset.y), turn.rest(at: 10).offset, accuracy: 0.5)
        letGo(velocity: 0)
        XCTAssertEqual(motion.destination, 12)
        let rested = try await settles { !motion.isTurning }
        XCTAssertTrue(rested, "\(motion.position)")
        XCTAssertEqual(motion.position, 12)
        XCTAssertEqual(Double(scroller.view.contentOffset.y), turn.rest(at: 12).offset, accuracy: 0.5)
        let released = try await settles { !motion.swallowsTap }
        XCTAssertTrue(released)

        drag(by: 1)
        letGo(velocity: 900)
        XCTAssertGreaterThan(motion.destination, 20)
        let flicked = try await settles(within: 5) { !motion.isTurning }
        XCTAssertTrue(flicked, "\(motion.position)")

        // 按着时页面收走了按钮（开合、翻页），收不到松手：架子自己看得出来，摆正。
        let before = Double(motion.focused)
        drag(by: 1.4)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(motion.position, before + 1.4, accuracy: 0.02)
        pan.view?.removeGestureRecognizer(pan)
        let alone = try await settles { !motion.isTurning }
        XCTAssertTrue(alone, "\(motion.position)")
        XCTAssertEqual(motion.position, before + 1)
    }

    /// 横着划留给翻页；弹出页拉高、收起的手势等这边先认，按钮自己的点按不等，另一根手指拨架子也不等。
    func testButtonDragLeavesSidewaysSwipesAndTapsAlone() throws {
        let coordinator = QueueRackButtonDrag.Coordinator(), pan = RackPan()
        pan.travel = CGPoint(x: 4, y: -11)
        XCTAssertTrue(coordinator.gestureRecognizerShouldBegin(pan))
        pan.travel = CGPoint(x: 12, y: 5)
        XCTAssertFalse(coordinator.gestureRecognizerShouldBegin(pan))
        XCTAssertTrue(coordinator.gestureRecognizer(pan, shouldBeRequiredToFailBy: UIPanGestureRecognizer()))
        XCTAssertFalse(coordinator.gestureRecognizer(pan, shouldBeRequiredToFailBy: UITapGestureRecognizer()))
        let rack = try makeRack(count: 40, at: 10)
        XCTAssertFalse(coordinator.gestureRecognizer(pan, shouldBeRequiredToFailBy: rack.scroller.view.panGestureRecognizer))
    }

    /// 从按钮上拨过一张、停住再抬手：手势还报着停下以前的速度，架子就停在那一张，不再多翻。
    func testRestingFingerOnAButtonDoesNotFlick() async throws {
        let rack = try makeRack(count: 40, at: 10)
        let (motion, scroller, turn) = rack
        let stride = turn.layout.stride, pan = RackPan(), touch = RackTouch()
        let coordinator = QueueRackButtonDrag.Coordinator()
        try XCTUnwrap(scroller.view.superview).addGestureRecognizer(pan)
        func drag(startingAt began: TimeInterval) {
            touch.time = began
            XCTAssertTrue(coordinator.gestureRecognizer(pan, shouldReceive: touch))
            XCTAssertEqual(coordinator.rested, 0)
            pan.phase = .began
            scroller.handleBegan(pan, at: CGPoint(x: 300, y: 310), travel: CGPoint(x: 0, y: 10))
            pan.phase = .changed
            touch.time = began + 0.5
            let end = CGPoint(x: 300, y: 300 + 1.1 * stride)
            scroller.handleMoved(to: end)
            coordinator.moved(to: end)
            // 没有挪动的回报不算动过。
            touch.time = began + 0.6
            coordinator.moved(to: end)
        }
        func letGo(at time: TimeInterval) {
            touch.time = time
            pan.phase = .ended
            scroller.handleEnded(speed: QueueRackTurn.speed(ofFinger: 140, restedFor: coordinator.rested))
            pan.phase = .possible
        }
        drag(startingAt: 100)
        letGo(at: 100.75)
        XCTAssertEqual(motion.destination, 11)
        let rested = try await settles { !motion.isTurning }
        XCTAssertTrue(rested, "\(motion.position)")
        XCTAssertEqual(motion.position, 11)
        // 没停住就抬手的照样接着翻。
        drag(startingAt: 200)
        letGo(at: 200.51)
        XCTAssertGreaterThan(motion.destination, 12)
    }

    /// 定位很远的一首：先跳到跟前，只真的翻过最后几张。
    func testLocatingAFarRecordOnlyTurnsTheLastFew() async throws {
        let rack = try makeRack(count: 500, at: 3)
        let motion = rack.motion
        motion.show(400, on: rack.turn, animated: true)
        XCTAssertGreaterThan(motion.position, 393)
        XCTAssertEqual(motion.destination, 400)
        XCTAssertEqual(motion.sharp, 400)
        let arrived = try await settles { motion.position == 400 && !motion.isTurning }
        XCTAssertTrue(arrived, "\(motion.position)")
        XCTAssertEqual(Double(rack.scroller.view.contentOffset.y), rack.turn.rest(at: 400).offset, accuracy: 0.5)
        motion.show(12, on: rack.turn, animated: false)
        XCTAssertEqual(motion.position, 12)
        XCTAssertEqual(motion.sharp, 12)
        // 回到前台那一行日志里还看得到唱片架刚定过位。
        let trace = ForegroundReturnRecorder.shared.returned(at: Date().timeIntervalSinceReferenceDate, isPlaying: false)
        XCTAssertTrue(trace.scrolls.contains { $0.scroller == .queueRack })
    }

    /// 开合、拉高弹出页、队列里多了几首：面前还是原来那一张；手指正按着时也不跳，接着跟手指走。
    func testRackKeepsItsRecordWhenItsSizeOrCountChanges() throws {
        let rack = try makeRack(count: 40, at: 12)
        let (motion, scroller, turn) = rack
        func resize(_ size: CGSize, _ turn: QueueRackTurn) {
            scroller.view.frame.size = size
            scroller.update(turn, isEnabled: true, yieldsToPaging: false, onTap: { _, _ in })
            scroller.view.layoutIfNeeded()
        }
        let pane = QueueRackTurn(layout: .init(width: 400, height: 510), count: 60)
        resize(CGSize(width: 400, height: 510), pane)
        XCTAssertEqual(motion.position, 12)
        XCTAssertEqual(Double(scroller.view.contentOffset.y), pane.rest(at: 12).offset, accuracy: 0.5)
        scroller.touchDown(at: CGPoint(x: 100, y: 300))
        scroller.touchMoved(to: CGPoint(x: 100, y: 308))
        let held = motion.position
        XCTAssertGreaterThan(held, 12)
        resize(CGSize(width: 212, height: 330), turn)
        XCTAssertEqual(motion.position, held)
        scroller.touchMoved(to: CGPoint(x: 100, y: 308))
        scroller.touchMoved(to: CGPoint(x: 100, y: 318))
        XCTAssertEqual(motion.position, held + 10 / turn.layout.stride, accuracy: 0.02)
        // 手指按着时换了歌，不把架子从手底下抽走。
        motion.show(30, on: turn, animated: false)
        XCTAssertEqual(motion.position, held + 10 / turn.layout.stride, accuracy: 0.02)
        scroller.touchUp(handedOver: false)
    }

    /// 只有一首时滚动关着，上下拖留给弹出页和播放页去收起。
    func testSingleRecordLeavesTheDragToThePage() throws {
        let rack = try makeRack(count: 1, at: 0)
        let view = rack.scroller.view
        XCTAssertFalse(view.isScrollEnabled)
        XCTAssertEqual(view.contentSize.height, view.bounds.height, accuracy: 0.5)
        rack.scroller.touchDown(at: CGPoint(x: 100, y: 200))
        rack.scroller.touchMoved(to: CGPoint(x: 100, y: 260))
        XCTAssertEqual(rack.motion.position, 0)
        rack.scroller.touchUp(handedOver: false)
        let pan = RackPan()
        try XCTUnwrap(view.superview).addGestureRecognizer(pan)
        pan.phase = .changed
        rack.scroller.handleBegan(pan, at: CGPoint(x: 300, y: 310), travel: CGPoint(x: 0, y: 10))
        rack.scroller.handleMoved(to: CGPoint(x: 300, y: 400))
        XCTAssertEqual(rack.motion.position, 0)
        rack.scroller.handleEnded(speed: 0)
    }

    #if DEBUG
    /// 真的队列页：连着翻过十张，封套和黑胶轮着用，一张也不新建；最后停在整张上。
    func testTurningTheRackReusesItsSleeves() async throws {
        let directory = try makeDirectory()
        let library = closingAtTeardown(MusicLibrary(storageDirectory: directory.appendingPathComponent("library")))
        let player = try makePlayer(directory)
        let songs = (0..<40).map {
            Song(id: "rack-\($0)", title: "Track \($0)", artistName: "Artist", duration: 180, fileFormat: .flac, filePath: "", sourceID: "test")
        }
        player.queueEntries = songs.map { QueueEntry(song: $0) }
        player.currentIndex = 12
        player.currentSong = songs[12]
        let rackWasOn = UserDefaults.standard.object(forKey: QueueView.recordRackKey)
        UserDefaults.standard.set(true, forKey: QueueView.recordRackKey)
        defer { UserDefaults.standard.set(rackWasOn, forKey: QueueView.recordRackKey) }
        let before = QueueRackProbe.mounts
        try show(QueueView(player: player, isEmbedded: true)
            .environment(library).environment(SourceManager(sourcesProvider: { [] })))
        func surface() -> QueueRackScrollView? { scrollViews().lazy.compactMap { $0 as? QueueRackScrollView }.first }
        let ready = try await settles {
            surface().map { $0.contentSize.height > $0.bounds.height + 1 } == true && QueueRackProbe.mounts > before
        }
        XCTAssertTrue(ready)
        try await Task.sleep(for: .milliseconds(300))
        let scroll = try XCTUnwrap(surface())
        let mounted = QueueRackProbe.mounts
        let layout = QueueRecordRackLayout(width: Double(scroll.bounds.width), height: Double(scroll.bounds.height))
        let turn = QueueRackTurn(layout: layout, count: songs.count)
        XCTAssertEqual(Double(scroll.contentOffset.y), turn.rest(at: 12).offset, accuracy: 0.5)
        for _ in 0..<10 {
            scroll.contentOffset.y -= CGFloat(layout.stride)
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(QueueRackProbe.mounts, mounted)
        let rested = try await comesToRest(at: turn.rest(at: 22).offset) { Double(scroll.contentOffset.y) }
        XCTAssertTrue(rested, "\(scroll.contentOffset.y)")
        XCTAssertEqual(QueueRackProbe.mounts, mounted)
    }
    #endif
}
#endif
