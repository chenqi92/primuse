import Testing
@testable import PrimuseKit

@Suite("松手后停在哪一格")
struct ScrollRestGridTests {
    private typealias Rest = ScrollRestGrid.Rest
    /// 手机上的首页卡片：五张，一屏露一张多。
    private let cards = ScrollRestGrid(pitch: 342, count: 5)
    private let end = 1_368.0

    private func landing(
        _ offset: Double, velocity: Double, start: Double, momentum: ScrollRestGrid.Momentum = .cards(limited: true)
    ) -> ScrollRestGrid.Move? {
        cards.landing(from: offset, velocity: velocity, start: start, limit: end, container: 358, momentum: momentum)
    }

    @Test("停在最近的一格，滚到头也算停稳")
    func nearestRest() {
        #expect(cards.rest(near: 170, limit: end) == Rest(slot: 0, offset: 0))
        #expect(cards.rest(near: 172, limit: end) == Rest(slot: 1, offset: 342))
        #expect(cards.rest(near: -80, limit: end) == Rest(slot: 0, offset: 0))
        #expect(cards.rest(near: 5_000, limit: end) == Rest(slot: 4, offset: end))
        // iPad 上一屏露好几张：末尾几张贴不到边，停在最后就是滚到头的位置。
        #expect(cards.rest(near: 690, limit: 700) == Rest(slot: 2, offset: 684))
        #expect(cards.rest(near: 700, limit: 700) == Rest(slot: 3, offset: 700))
        // 内容比一屏短，没有可滚的。
        #expect(cards.rest(near: 0, limit: 0) == Rest(slot: 0, offset: 0))
        #expect(cards.rest(near: .nan, limit: end) == nil)
        #expect(ScrollRestGrid(pitch: 0, count: 5).rest(near: 10, limit: end) == nil)
        #expect(ScrollRestGrid(pitch: 40, count: 0).rest(near: 10, limit: end) == nil)
    }

    @Test("超长队列末端按实际最后一格停稳")
    func extremeSlotAtEnd() {
        let grid = ScrollRestGrid(pitch: 1, count: .max)
        let limit = Double(Int.max)
        #expect(grid.rest(near: limit, limit: limit)?.slot == Int.max - 1)
        #expect(grid.rest(near: -.infinity, limit: limit)?.slot == 0)
        #expect(grid.rest(near: .infinity, limit: limit)?.slot == Int.max - 1)
        let empty = ScrollRestGrid(pitch: 12, count: .min)
        #expect(empty.offset(of: .max) == 0)
        #expect(empty.rest(near: 0, limit: 200) == nil)
    }

    @Test("无效测量不替换已经排好的格距，也不会触发吸附")
    func transientMeasurement() {
        let shelf = ScrollRestGrid(spacing: -10, count: 4).fitted(contentLength: 90)
        #expect(shelf.pitch == 20)
        #expect(shelf.fitted(contentLength: 5) == shelf)
        #expect(shelf.fitted(contentLength: .infinity) == shelf)
        #expect(ScrollRestGrid(pitch: .infinity, count: 3).rest(near: 5, limit: 200) == nil)
        #expect(ScrollRestGrid(origin: .nan, pitch: 4, count: 3).rest(near: 5, limit: 200) == nil)
        #expect(landing(80, velocity: 40, start: .nan) == nil)
    }

    @Test("只知道间距时从内容总长反推格距，互相压住的封面也一样")
    func fittedPitch() {
        let shelf = ScrollRestGrid(spacing: 12, count: 5).fitted(contentLength: 5 * 330 + 4 * 12)
        #expect(shelf.pitch == 342)
        let covers = ScrollRestGrid(spacing: -63, count: 4).fitted(contentLength: 4 * 185 - 3 * 63)
        #expect(covers.pitch == 122)
        // 总长变了照样重新算；格距写死的不受影响。
        #expect(shelf.fitted(contentLength: 5 * 360 + 4 * 12).pitch == 372)
        #expect(cards.fitted(contentLength: 9_999) == cards)
        // 把第三张露到正中，贴边的是第二张；靠头靠尾时不越过两头。
        #expect(shelf.slot(centering: 2, container: 1_000, limit: 698) == 1)
        #expect(shelf.slot(centering: 0, container: 1_000, limit: 698) == 0)
    }

    @Test("轻轻一划换一张，窄屏一次最多一屏，慢慢放开回到最近的一张")
    func cardThrows() {
        #expect(landing(40, velocity: 300, start: 0)?.slot == 1)
        #expect(landing(300, velocity: -600, start: 342)?.slot == 0)
        #expect(landing(150, velocity: 0, start: 0)?.slot == 0)
        #expect(landing(200, velocity: 0, start: 0)?.slot == 1)
        #expect(landing(400, velocity: 1_500, start: 342)?.slot == 2)
        #expect(landing(400, velocity: 1_500, start: 342, momentum: .cards(limited: false))?.slot == 3)
        // 往前拖过一点又往回带一下，是想留在原处。
        #expect(landing(700, velocity: -400, start: 684)?.slot == 2)
    }

    @Test("拉过头、惯性会冲到头时交给系统回弹")
    func leavesTheEndsToTheSystem() {
        #expect(landing(-20, velocity: -900, start: 0) == nil)
        #expect(landing(20, velocity: -900, start: 342) == nil)
        #expect(landing(1_300, velocity: 3_000, start: 1_026) == nil)
        #expect(landing(end + 30, velocity: 0, start: end) == nil)
        #expect(landing(200, velocity: .nan, start: 0) == nil)
        // 到不了头的照常停到最后一张。
        #expect(landing(1_250, velocity: 100, start: 1_026)?.offset == end)
    }

    @Test("唱片架顺着惯性停，队尾上方垫着的那一段停不住")
    func rackInertia() {
        let rack = ScrollRestGrid(origin: 2_000, pitch: 108, count: 40)
        let limit = rack.offset(of: 39)
        func slot(_ offset: Double, _ velocity: Double) -> Int? {
            rack.landing(from: offset, velocity: velocity, start: 2_300, limit: limit, container: 544, momentum: .inertia)?.slot
        }
        #expect(slot(2_300, 0) == 3)
        #expect(slot(2_300, 2_500) == 14)
        #expect(slot(2_300, -3_000) == 0)
        #expect(slot(1_900, 0) == 0)
        #expect(rack.rest(near: 0, limit: limit) == Rest(slot: 0, offset: 2_000))
    }

    @Test("接着手指的速度滑过去，不冲过头")
    func springNeverOvershoots() {
        let flicks: [(Double, Double)] = [(282, 900), (142, 3_000), (-150, 0), (20, 1_500), (1_400, 3_000), (-300, -2_000)]
        for (distance, velocity) in flicks {
            let spring = ScrollRestGrid.Spring(distance: distance, velocity: velocity, pitch: 342)
            #expect(abs(spring.damping - 2 * spring.stiffness.squareRoot()) < 1e-9)
            // 临界阻尼下，起步速度不超过收敛的快慢就不会冲过头。
            #expect(spring.initialVelocity <= spring.rate)
            #expect(spring.rate >= 4.5 && spring.rate <= 60)
            #expect(abs(spring.initialVelocity * distance) <= abs(velocity) + 1e-6)
        }
        let flick = ScrollRestGrid.Spring(distance: 282, velocity: 900, pitch: 342)
        #expect(abs(flick.initialVelocity * 282 - 900) < 1e-6)
        #expect(ScrollRestGrid.Spring(distance: 0, velocity: 800, pitch: 342).initialVelocity == 0)
    }

    @Test("系统报的速度换成每秒多少点")
    func velocityUnits() {
        #expect(ScrollRestGrid.pointsPerSecond(1.5) == 1_500)
        #expect(ScrollRestGrid.pointsPerSecond(-0.4) == -400)
        #expect(ScrollRestGrid.pointsPerSecond(1_500) == 1_500)
        #expect(ScrollRestGrid.pointsPerSecond(19) == 12_000)
        #expect(ScrollRestGrid.pointsPerSecond(.infinity) == 0)
    }

    @Test("从右往左排版时，两种起点都换算到同一格")
    func mirroredPosition() {
        typealias Start = ScrollRestGrid.MirroredStart
        func position(_ raw: Double, _ start: Start?) -> Double {
            ScrollRestGrid.position(raw: raw, leading: 130, trailing: 130, mirrored: start)
        }
        #expect(position(276, nil) == 406)
        // 从还没滚过的那一次认出起点，滚到第三张、滚到两张之间都用同一种换算。
        for unscrolled in [130.0, -130.0] {
            let start = Start(unscrolled: unscrolled, leading: 130, trailing: 130)
            #expect(start != nil)
            #expect(position(unscrolled, start) == 0)
            #expect(position(3 * 138.0 + unscrolled, start) == 414)
            #expect(position(200 + unscrolled, start) == 200)
        }
        #expect(Start(unscrolled: 276, leading: 130, trailing: 130) == nil)
        // 没有留白，两种起点是同一个，认不出也不用认。
        #expect(Start(unscrolled: 0, leading: 0, trailing: 0) == nil)
        #expect(ScrollRestGrid.position(raw: 20, leading: 20, trailing: 20, mirrored: .trailing) == 0)
    }
}

@Suite("滚动从松手、定位到停稳")
struct ScrollSettlementTests {
    private typealias Reading = ScrollSettlement.Reading
    private typealias Move = ScrollRestGrid.Move

    /// `#expect` 里不能直接调用会改自己的方法，包一层引用类型。
    private final class Run {
        private var settlement: ScrollSettlement

        init(_ grid: ScrollRestGrid, momentum: ScrollRestGrid.Momentum?, keepsAligned: Bool = false) {
            settlement = ScrollSettlement(keepsAligned: keepsAligned)
            settlement.adopt(grid, momentum: momentum)
        }

        func place(_ slot: Int, on grid: ScrollRestGrid, glides: Bool) -> Move {
            settlement.place(slot, on: grid, glides: glides)
        }

        func changed(to phase: ScrollSettlement.Phase, velocity: Double = 0, reading: Reading) -> ScrollSettlement.Step {
            settlement.changed(to: phase, velocity: velocity, reading: reading)
        }

        func adopt(_ grid: ScrollRestGrid) { settlement.adopt(grid, momentum: .cards(limited: true)) }
        func laidOut(_ reading: Reading) -> ScrollSettlement.Step { settlement.laidOut(reading) }
        func check() -> ScrollSettlement.Step { settlement.check() }
        func look() -> ScrollSettlement.Step { settlement.look() }
        func isResting(on slot: Int) -> Bool { settlement.isResting(on: slot) }
        var nearestSlot: Int? { settlement.nearestSlot }
    }

    private let phone = ScrollRestGrid.Momentum.cards(limited: true)

    /// 首页卡片滚到 `offset`。
    private func cards(_ offset: Double) -> Reading { Reading(offset: offset, limit: 1_368, container: 358) }

    private let grid = ScrollRestGrid(pitch: 342, count: 5)
    private let twoSongs = ScrollRestGrid(origin: 2_000, pitch: 108, count: 2)

    @Test("内容还没长出来时要求的位置一直记着，长出来补一次就到")
    func requestSurvivesUntilTheContentFits() {
        // 弹出的唱片架只有一首，没有可滚的；再加一首，内容和定位在同一次更新里变。
        let rack = Run(ScrollRestGrid(origin: 2_000, pitch: 108, count: 1), momentum: .inertia)
        #expect(rack.laidOut(Reading(offset: 0, limit: 0, container: 544)) == .none)
        let first = rack.place(1, on: twoSongs, glides: false)
        #expect(first == Move(slot: 1, offset: 2_108))
        // 那一次丢了：内容还是旧的，先等着。
        #expect(rack.check() == .wait)
        guard case .move(let again) = rack.laidOut(Reading(offset: 0, limit: 2_108, container: 544)) else {
            Issue.record("内容放得下了却没有补")
            return
        }
        #expect(again.slot == 1 && again.spring == nil && abs(again.offset - 2_108) < 0.1)
        // 位置要和上一次差一点点，一模一样的会被当成没变。
        #expect(again.offset != first.offset)
        #expect(rack.laidOut(Reading(offset: 2_108, limit: 2_108, container: 544)) == .none)
        #expect(rack.check() == .settled(1))
        #expect(rack.check() == .settled(1))
    }

    @Test("怎么要求都到不了时，补几次就停手")
    func givesUp() {
        let shelf = Run(grid, momentum: phone)
        _ = shelf.place(3, on: grid, glides: true)
        var moves = 0
        var step = shelf.laidOut(cards(0))
        for _ in 0..<30 {
            if case .settled = step { break }
            if case .move = step { moves += 1 }
            step = shelf.check()
        }
        #expect(step == .settled(3))
        #expect(moves == ScrollSettlement.maximumTries)

        // 内容一直放不下：不再空等，尺寸变了还会接着补。
        let rack = Run(twoSongs, momentum: .inertia)
        _ = rack.place(1, on: twoSongs, glides: false)
        _ = rack.laidOut(Reading(offset: 0, limit: 0, container: 544))
        var steps: [ScrollSettlement.Step] = []
        for _ in 0..<ScrollSettlement.maximumHolds { steps.append(rack.check()) }
        #expect(steps.last == .settled(nil))
        guard case .move = rack.laidOut(Reading(offset: 0, limit: 2_108, container: 544)) else {
            Issue.record("等久了以后才长出来的内容没有补")
            return
        }
    }

    @Test("松手后接着滑到停的位置，起步前那一瞬间的「停了」不算")
    func continuesTheFlick() {
        let shelf = Run(grid, momentum: phone)
        #expect(shelf.changed(to: .touching, reading: cards(342)) == .none)
        #expect(shelf.changed(to: .dragging, reading: cards(350)) == .none)
        guard case .move(let move) = shelf.changed(to: .coasting, velocity: 900, reading: cards(420)) else {
            Issue.record("松手后没有接过来")
            return
        }
        #expect(move.slot == 2 && move.offset == 684 && move.spring != nil)
        #expect(shelf.changed(to: .idle, reading: cards(424)) == .wait)
        #expect(shelf.changed(to: .animating, reading: cards(430)) == .none)
        #expect(shelf.check() == .none)
        #expect(shelf.changed(to: .idle, reading: cards(684)) == .settled(2))
    }

    @Test("停稳放开、滑过去的路上被按住，都停到最近的一格")
    func settlesWithoutVelocity() {
        let shelf = Run(grid, momentum: phone)
        _ = shelf.changed(to: .dragging, reading: cards(0))
        guard case .move(let near) = shelf.changed(to: .idle, reading: cards(240)) else {
            Issue.record("两格之间放开没有对齐")
            return
        }
        #expect(near.slot == 1 && near.spring != nil)
        _ = shelf.changed(to: .animating, reading: cards(250))
        _ = shelf.changed(to: .touching, reading: cards(120))
        guard case .move(let caught) = shelf.changed(to: .idle, reading: cards(120)) else {
            Issue.record("按停以后没有对齐")
            return
        }
        #expect(caught.slot == 0)
        // 只是点一下，没挪动。
        _ = shelf.changed(to: .touching, reading: cards(342))
        #expect(shelf.changed(to: .idle, reading: cards(342)) == .settled(1))
    }

    @Test("手指一拖，程序要求的位置就作废；只是按住不算")
    func fingerWins() {
        let shelf = Run(grid, momentum: phone)
        _ = shelf.changed(to: .idle, reading: cards(0))
        _ = shelf.place(4, on: grid, glides: false)
        _ = shelf.changed(to: .touching, reading: cards(0))
        guard case .move(let kept) = shelf.changed(to: .idle, reading: cards(0)) else {
            Issue.record("按一下就把要求的位置丢了")
            return
        }
        #expect(kept.slot == 4)
        _ = shelf.changed(to: .dragging, reading: cards(1_368))
        #expect(shelf.changed(to: .idle, reading: cards(1_026)) == .settled(3))
        // 手指正按着时照做一次，不记着。
        _ = shelf.changed(to: .dragging, reading: cards(1_026))
        #expect(shelf.place(0, on: grid, glides: false).offset == 0)
        #expect(shelf.changed(to: .idle, reading: cards(342)) == .settled(1))
    }

    @Test("Mac 上不接惯性，滚停以后隔一会儿再对齐")
    func macWaitsForTheWheel() {
        let shelf = Run(grid, momentum: nil)
        _ = shelf.changed(to: .dragging, reading: cards(0))
        #expect(shelf.changed(to: .coasting, velocity: 900, reading: cards(200)) == .none)
        #expect(shelf.changed(to: .idle, reading: cards(300)) == .wait)
        _ = shelf.changed(to: .dragging, reading: cards(400))
        #expect(shelf.changed(to: .idle, reading: cards(420)) == .wait)
        guard case .move(let move) = shelf.check() else {
            Issue.record("滚停以后没有对齐")
            return
        }
        #expect(move.slot == 1)
    }

    @Test("转屏换了格距，停着的还是原来那一格；自己会定位的滚动区不插手")
    func keepsTheSameCardAfterRotation() {
        for keepsAligned in [true, false] {
            let shelf = Run(ScrollRestGrid(spacing: 12, count: 5), momentum: phone, keepsAligned: keepsAligned)
            _ = shelf.changed(to: .dragging, reading: cards(1_000))
            #expect(shelf.changed(to: .idle, reading: Reading(offset: 1_026, limit: 1_340, container: 358)) == .settled(3))
            let turned = shelf.laidOut(Reading(offset: 1_026, limit: 5 * 372 - 12 - 700, container: 700))
            #expect(turned == (keepsAligned ? .move(Move(slot: 3, offset: 1_116)) : .none))
        }
    }

    @Test("后来又要求挪到别处，之前要求的位置不再把它拉回去")
    func laterRequestReplacesTheEarlierOne() {
        let shelf = Run(grid, momentum: phone, keepsAligned: true)
        #expect(shelf.changed(to: .idle, reading: cards(0)) == .settled(0))
        _ = shelf.place(4, on: grid, glides: true)
        _ = shelf.place(2, on: grid, glides: true)
        // 新的那一次还没轮到，量到的是旧位置，不能当成停在旧的那格。
        #expect(shelf.laidOut(Reading(offset: 0, limit: 1_300, container: 426)) == .wait)
        guard case .move(let again) = shelf.check() else {
            Issue.record("后来要求的位置丢了却没有补")
            return
        }
        #expect(again.slot == 2)
        #expect(shelf.laidOut(cards(684)) == .wait)
        #expect(shelf.check() == .settled(2))
        // 正往第五格滑又改去第四格：滑的途中不管，停在第五格也会回到第四格。
        _ = shelf.place(4, on: grid, glides: true)
        #expect(shelf.changed(to: .animating, reading: cards(700)) == .none)
        _ = shelf.place(3, on: grid, glides: true)
        #expect(shelf.check() == .none)
        #expect(shelf.changed(to: .idle, reading: cards(1_368)) == .wait)
        guard case .move(let last) = shelf.check() else {
            Issue.record("停在了先前要求的那一格")
            return
        }
        #expect(last.slot == 3)
        #expect(shelf.changed(to: .idle, reading: cards(1_026)) == .settled(3))
    }

    @Test("滑动一直没报结束时，看几次位置都不动就当已经停了")
    func animationThatNeverReportsItsEnd() {
        let shelf = Run(grid, momentum: phone, keepsAligned: true)
        #expect(shelf.changed(to: .idle, reading: cards(342)) == .settled(1))
        #expect(shelf.isResting(on: 1) && !shelf.isResting(on: 2))
        _ = shelf.place(2, on: grid, glides: true)
        #expect(shelf.changed(to: .animating, reading: cards(342)) == .none)
        #expect(!shelf.isResting(on: 1))
        // 位置还在变，就一直等。
        for offset in stride(from: 400.0, to: 684, by: 40) {
            #expect(shelf.laidOut(cards(offset)) == .none)
            #expect(shelf.look() == .wait)
        }
        #expect(shelf.laidOut(cards(684)) == .none)
        for _ in 0..<ScrollSettlement.maximumStillLooks { #expect(shelf.look() == .wait) }
        #expect(shelf.look() == .settled(2))
        // 之后换了宽度照样重新对齐。
        shelf.adopt(ScrollRestGrid(pitch: 372, count: 5))
        #expect(shelf.laidOut(Reading(offset: 684, limit: 1_488, container: 388)) == .move(Move(slot: 2, offset: 744)))
    }

    @Test("惰性容器量到的位置偏了一点，仍认停着的那一格，往两边也数得对")
    func driftingLazyRowKeepsItsSlot() {
        // 四十张、间距 10：前面没画过的按估的宽度排，停在第二十张时量到的位置少了半格。
        let row = ScrollRestGrid(spacing: 10, count: 40)
        func reading(_ offset: Double) -> Reading { Reading(offset: offset, limit: 40 * 130 - 10 - 320, container: 320) }
        let shelf = Run(row, momentum: phone)
        _ = shelf.changed(to: .dragging, reading: reading(20 * 130 - 60))
        #expect(shelf.changed(to: .idle, reading: reading(20 * 130 - 60)) != .settled(20))
        _ = shelf.changed(to: .animating, reading: reading(20 * 130 - 60))
        var step = shelf.changed(to: .idle, reading: reading(20 * 130 - 60))
        for _ in 0..<10 {
            if case .settled = step { break }
            step = shelf.check()
        }
        #expect(step == .settled(20))
        #expect(shelf.isResting(on: 20))
        #expect(shelf.nearestSlot == 20)
        #expect(shelf.changed(to: .animating, reading: reading(21 * 130 - 60)) == .none)
        #expect(shelf.changed(to: .idle, reading: reading(21 * 130 - 60)) == .settled(21))
    }

    @Test("惰性容器滚到了头再变窄：系统接着排时又挪开了，过一会儿回到头上")
    func lazyRowStaysAtTheEndAfterResizing() {
        let shelf = Run(ScrollRestGrid(spacing: 14, count: 7), momentum: phone, keepsAligned: true)
        #expect(shelf.changed(to: .idle, reading: Reading(offset: 1_974, limit: 1_974, container: 362)) == .settled(6))
        // 刚变窄时总长还是按旧的宽度估的。
        #expect(shelf.laidOut(Reading(offset: 1_974, limit: 1_912, container: 260)) == .wait)
        #expect(shelf.laidOut(Reading(offset: 1_402, limit: 1_912, container: 260)) == .none)
        guard case .move(let move) = shelf.look() else {
            Issue.record("被挪开以后没有回到头上")
            return
        }
        #expect(move.slot == 6 && move.spring == nil)
        #expect(shelf.laidOut(Reading(offset: 1_504, limit: 1_504, container: 260)) == .wait)
        #expect(shelf.look() == .settled(6))
    }

    @Test("惰性容器里的卡片变少，原来停的那张没有了，停到最后一张")
    func lazyRowMovesToTheLastCardWhenItsOwnIsGone() {
        let shelf = Run(ScrollRestGrid(spacing: 14, count: 9), momentum: phone, keepsAligned: true)
        #expect(shelf.changed(to: .idle, reading: Reading(offset: 2_013.6, limit: 2_644.4, container: 362)) == .settled(6))
        shelf.adopt(ScrollRestGrid(spacing: 14, count: 3))
        // 系统先按估的总长压了一下位置，格距也跟着变了。
        guard case .move(let move) = shelf.laidOut(Reading(offset: 345, limit: 650, container: 362)) else {
            Issue.record("停在了两张之间")
            return
        }
        #expect(move.slot == 2)
    }

    @Test("转屏分几步报：中间碰巧对上不算到，最后还停在原来那一格")
    func resizingInSeveralSteps() {
        let flow = Run(ScrollRestGrid(pitch: 122, count: 8), momentum: phone, keepsAligned: true)
        #expect(flow.changed(to: .idle, reading: Reading(offset: 488, limit: 854, container: 185)) == .settled(4))
        flow.adopt(ScrollRestGrid(pitch: 98, count: 8))
        #expect(flow.laidOut(Reading(offset: 392, limit: 854, container: 149)) == .wait)
        // 留白跟着改过来，量到的位置正好落在下一格上。
        guard case .move(let move) = flow.laidOut(Reading(offset: 490, limit: 686, container: 149)) else {
            Issue.record("停到了下一格")
            return
        }
        #expect(move.slot == 4)

        // 先只报一屏变窄、格距还没换：从右往左排版时位置跟着挪了一格，认的还是原来那一格。
        let mirrored = Run(ScrollRestGrid(pitch: 122, count: 8), momentum: phone, keepsAligned: true)
        #expect(mirrored.changed(to: .idle, reading: Reading(offset: 488, limit: 854, container: 185)) == .settled(4))
        #expect(mirrored.laidOut(Reading(offset: 610, limit: 926, container: 113)) == .move(Move(slot: 4, offset: 488)))
    }

    @Test("居中停的一排只变宽、卡片不变：只有留白变了，也要回到原来那一格")
    func onlyTheMarginsChange() {
        func reading(_ offset: Double, margins: Double) -> Reading { Reading(offset: offset, limit: 720, container: 120, margins: margins) }
        for slot in [0, 4, 8] {
            let row = Run(ScrollRestGrid(pitch: 90, count: 9), momentum: phone, keepsAligned: true)
            let rested = Double(slot) * 90
            #expect(row.changed(to: .idle, reading: reading(rested, margins: 200)) == .settled(slot))
            // 系统没有跟着挪，量到的位置差了留白变化的一半。
            guard case .move(let move) = row.laidOut(reading(rested - 70, margins: 60)) else {
                Issue.record("第 \(slot) 格变窄以后没有回到正中")
                continue
            }
            #expect(move == Move(slot: slot, offset: rested))
            #expect(row.laidOut(reading(rested, margins: 60)) == .none)
            #expect(row.look() == .settled(slot))
        }
    }

    @Test("惰性容器变宽时，原来那张还没按新宽度排就碰到了头，不算停在头上")
    func lazyRowIsNotAtTheEndOnlyBecauseItGrewWider() {
        let shelf = Run(ScrollRestGrid(spacing: 14, count: 7), momentum: phone, keepsAligned: true)
        #expect(shelf.changed(to: .idle, reading: Reading(offset: 1_680, limit: 1_976, container: 362)) == .settled(5))
        #expect(shelf.laidOut(Reading(offset: 1_680, limit: 1_678, container: 660)) == .move(Move(slot: 5, offset: 1_678)))
        guard case .move(let move) = shelf.laidOut(Reading(offset: 1_680, limit: 3_344, container: 660)) else {
            Issue.record("变宽以后没有回到原来那张")
            return
        }
        #expect(move.slot == 5)
    }

    @Test("从右往左排版时后面多了几张，位置整段挪开，停着的还是原来那张")
    func lazyRowKeepsItsCardWhenTheRowGrows() {
        let shelf = Run(ScrollRestGrid(spacing: 14, count: 7), momentum: phone, keepsAligned: true)
        func reading(_ slot: Double, count: Double) -> Reading { Reading(offset: slot * 336, limit: count * 336 - 14 - 362, container: 362) }
        #expect(shelf.changed(to: .idle, reading: reading(3, count: 7)) == .settled(3))
        shelf.adopt(ScrollRestGrid(spacing: 14, count: 9))
        #expect(shelf.laidOut(reading(5, count: 9)) == .move(Move(slot: 3, offset: 1_008)))
    }

    @Test("前面多了几格再转屏，认的是新的序号；格子变窄时不会被挤到最后一格")
    func remembersTheRenumberedSlot() {
        func strip(_ pitch: Double, _ count: Int) -> ScrollRestGrid { .init(pitch: pitch, count: count) }
        func reading(_ offset: Double, limit: Double) -> Reading { .init(offset: offset, limit: limit, container: 138) }
        let row = Run(strip(138, 9), momentum: phone, keepsAligned: true)
        #expect(row.changed(to: .idle, reading: reading(414, limit: 1_104)) == .settled(3))
        row.adopt(strip(138, 11))
        #expect(row.laidOut(reading(690, limit: 1_380)) == .none)
        row.adopt(strip(100, 11))
        #expect(row.laidOut(reading(690, limit: 1_000)) == .move(Move(slot: 5, offset: 500)))

        // 内容变短，系统先把位置压到了头上。
        let folds: [(Int, ScrollSettlement.Step)] = [(7, .move(Move(slot: 7, offset: 700))), (8, .wait)]
        for (slot, expected) in folds {
            let folded = Run(strip(138, 9), momentum: phone, keepsAligned: true)
            #expect(folded.changed(to: .idle, reading: reading(Double(slot) * 138, limit: 1_104)) == .settled(slot))
            folded.adopt(strip(100, 9))
            #expect(folded.laidOut(reading(800, limit: 800)) == expected)
            // 系统接着排的时候又挪开了一段，静下来还是回到该停的那一格。
            #expect(folded.laidOut(reading(600, limit: 800)) == .none)
            guard case .move(let back) = folded.look() else {
                Issue.record("第 \(slot) 格被挪开以后没有回来")
                return
            }
            #expect(back.slot == slot)
        }
    }
}
