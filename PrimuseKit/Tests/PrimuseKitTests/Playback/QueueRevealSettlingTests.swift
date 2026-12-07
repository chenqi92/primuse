import Testing
@testable import PrimuseKit

// `#expect` 里不能调改状态的方法,这里先把每一次的回答记下来,再一起断言。
@Suite("Queue reveal settling")
struct QueueRevealSettlingTests {
    private typealias Geometry = QueueRevealSettling.Geometry

    private static let first = Geometry(containerHeight: 783, contentHeight: 4_000, topInset: 0, offset: 1_342)

    @Test("Each geometry change while the opened queue settles asks to reveal the current song again")
    func revealsAgainOnEveryGeometryChange() {
        var settling = QueueRevealSettling(revealsOnAppear: true)
        #expect(settling.isSettling)
        var answers: [Bool] = []
        // 第一次量到的几何:出现时那一下可能是在别的高度上定的。
        answers.append(settling.geometryChanged(to: Self.first))
        // 弹出页落到半屏:可视高度变了。
        var settled = Self.first
        settled.containerHeight = 398
        answers.append(settling.geometryChanged(to: settled))
        // 导航栏让出的边距到位。
        settled.topInset = 56
        answers.append(settling.geometryChanged(to: settled))
        // 惰性列表把估计的行高换成量出来的。
        settled.contentHeight = 3_615
        answers.append(settling.geometryChanged(to: settled))
        // 位置被挪走(系统为了保住底边或别的内容挪了滚动位置)。
        settled.offset = 1_727
        answers.append(settling.geometryChanged(to: settled))
        // 再定一次以后几何不再变:不会来回定。
        answers.append(settling.geometryChanged(to: settled))
        #expect(answers == [true, true, true, true, true, false])
    }

    @Test("Sub-point jitter is not a change")
    func ignoresJitter() {
        var settling = QueueRevealSettling(revealsOnAppear: true)
        var jittered = Self.first
        jittered.containerHeight += 0.25
        jittered.offset -= 0.3
        let answers = [settling.geometryChanged(to: Self.first), settling.geometryChanged(to: jittered)]
        #expect(answers == [true, false])
    }

    @Test("A list that has not been laid out yet waits for its first real height")
    func waitsForAHeight() {
        var settling = QueueRevealSettling(revealsOnAppear: true)
        let empty = Geometry(containerHeight: 0, contentHeight: 0, topInset: 0, offset: 0)
        let answers = [settling.geometryChanged(to: empty), settling.geometryChanged(to: Self.first)]
        #expect(answers == [false, true])
    }

    @Test("Once the listener drags the list it is theirs")
    func userScrollEndsSettling() {
        var settling = QueueRevealSettling(revealsOnAppear: true)
        var answers = [settling.geometryChanged(to: Self.first)]
        settling.userBeganScrolling()
        #expect(!settling.isSettling)
        var scrolled = Self.first
        scrolled.offset = 600
        answers.append(settling.geometryChanged(to: scrolled))
        // 开着时切歌、内容高度变了,也不再去抢位置。
        scrolled.contentHeight = 4_056
        answers.append(settling.geometryChanged(to: scrolled))
        #expect(answers == [true, false, false])
    }

    @Test("After the short window the list stays where it is")
    func windowEndsSettling() {
        var settling = QueueRevealSettling(revealsOnAppear: true)
        var answers = [settling.geometryChanged(to: Self.first)]
        settling.windowElapsed()
        var changed = Self.first
        changed.contentHeight = 4_056
        answers.append(settling.geometryChanged(to: changed))
        #expect(answers == [true, false])
        #expect(QueueRevealSettling.window > .zero)
    }

    @Test("A queue with nothing played above the current song never repositions")
    func nothingToRevealNeverSettles() {
        var settling = QueueRevealSettling(revealsOnAppear: false)
        #expect(!settling.isSettling)
        var changed = Self.first
        changed.containerHeight = 398
        let answers = [settling.geometryChanged(to: Self.first), settling.geometryChanged(to: changed)]
        #expect(answers == [false, false])
    }

    @Test("Oscillating lazy-stack geometries stop immediately instead of looping synchronously")
    func stopsOnTwoStateOscillation() {
        var settling = QueueRevealSettling(revealsOnAppear: true)
        let stateA = Geometry(containerHeight: 783, contentHeight: 52_000, topInset: 0, offset: 1_200)
        let stateB = Geometry(containerHeight: 783, contentHeight: 52_048, topInset: 0, offset: 1_218)
        let answers = [
            settling.geometryChanged(to: stateA),
            settling.geometryChanged(to: stateB),
            settling.geometryChanged(to: stateA),
            settling.geometryChanged(to: stateB),
        ]
        #expect(answers == [true, true, false, false])
        #expect(!settling.isSettling)
    }

    @Test("Monotonic drift caps out at maximumCorrections when main actor cannot yield")
    func stopsAtMaximumCorrections() {
        var settling = QueueRevealSettling(revealsOnAppear: true)
        var answers: [Bool] = []
        for step in 0..<(QueueRevealSettling.maximumCorrections + 3) {
            let g = Geometry(
                containerHeight: 783,
                contentHeight: 40_000 + Double(step * 20),
                topInset: 0,
                offset: 1_000 + Double(step * 10)
            )
            answers.append(settling.geometryChanged(to: g))
        }
        #expect(answers.prefix(QueueRevealSettling.maximumCorrections).allSatisfy { $0 })
        #expect(answers.suffix(3) == [false, false, false])
        #expect(!settling.isSettling)
    }
}
