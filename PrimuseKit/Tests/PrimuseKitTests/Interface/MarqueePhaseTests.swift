import Testing
@testable import PrimuseKit

@Suite("Marquee phase")
struct MarqueePhaseTests {
    @Test("A cycle pauses first, then scrolls the whole distance and starts over")
    func pausesThenScrolls() {
        #expect(MarqueePhase.at(elapsed: 0, pause: 2.5, duration: 10) == MarqueePhase(progress: 0, isScrolling: false, remaining: 2.5))
        #expect(MarqueePhase.at(elapsed: 1, pause: 2.5, duration: 10) == MarqueePhase(progress: 0, isScrolling: false, remaining: 1.5))
        #expect(MarqueePhase.at(elapsed: 7.5, pause: 2.5, duration: 10) == MarqueePhase(progress: 0.5, isScrolling: true, remaining: 5))
        // 一轮 12.5 秒，第二轮的同一时刻回到同一位置。
        #expect(MarqueePhase.at(elapsed: 20, pause: 2.5, duration: 10) == MarqueePhase(progress: 0.5, isScrolling: true, remaining: 5))
        #expect(MarqueePhase.at(elapsed: 12.5, pause: 2.5, duration: 10) == MarqueePhase(progress: 0, isScrolling: false, remaining: 2.5))
    }

    @Test("A copy made mid-scroll lands where the running copy is, not at the start")
    func laterCopyJoinsInPhase() {
        let running = MarqueePhase.at(elapsed: 6.1, pause: 2.5, duration: 9)
        let copy = MarqueePhase.at(elapsed: 6.1, pause: 2.5, duration: 9)
        #expect(copy == running)
        #expect(copy.isScrolling && copy.progress > 0.39 && copy.progress < 0.41)
    }

    @Test("Odd inputs stay at the start instead of trapping or jumping")
    func oddInputs() {
        #expect(MarqueePhase.at(elapsed: -3, pause: 2, duration: 4) == MarqueePhase(progress: 0, isScrolling: false, remaining: 2))
        #expect(MarqueePhase.at(elapsed: .nan, pause: 2, duration: 4) == MarqueePhase(progress: 0, isScrolling: false, remaining: 2))
        let zeroLength = MarqueePhase.at(elapsed: 5, pause: 0, duration: 0)
        #expect(zeroLength.progress >= 0 && zeroLength.progress <= 1)
        #expect(MarqueePhase.at(elapsed: 1, pause: .infinity, duration: 4).progress >= 0)
    }
}
