import Foundation
import Testing
@testable import PrimuseKit

@Suite("回到前台时的界面记录")
struct ForegroundReturnTraceTests {
    @Test("一行写全播放页、歌词、底下的页面、窗口、铰链和刚被要求定位的滚动区")
    func fullLine() {
        let trace = ForegroundReturnTrace(
            player: .open, isPlaying: true,
            lyrics: .init(isVisible: false, lineCount: 43, isLazy: true),
            page: .init(tab: 1, depth: 2, hasSheet: true),
            window: .init(width: 466, height: 678, insets: [0, 0, 20.6, 84]),
            hinge: .closed,
            scrolls: [
                .init(scroller: .queueRack, time: 1_000, inBackground: true),
                .init(scroller: .sectionRail, time: 889, inBackground: false)
            ]
        )
        #expect(trace.line(at: 1_009.2) == "foreground return player=open playing=yes lyrics=hidden/43/lazy "
            + "page=tab1/depth2/sheet window=466x678 insets=0/0/21/84 hinge=closed scrollers=queueRack(9s ago background),sectionRail(120s ago)")
    }

    @Test("没开播放页、没有被要求定位的滚动区时也说得清楚")
    func emptyLine() {
        let trace = ForegroundReturnTrace(player: .closed, isPlaying: false)
        #expect(trace.line(at: 0) == "foreground return player=closed playing=no scrollers=none")
    }

    @Test("时间往回调过、尺寸量不出来时照样写出一行")
    func unusualValues() {
        let trace = ForegroundReturnTrace(
            player: .standby, isPlaying: false, page: .init(tab: nil, depth: 1, hasSheet: false),
            window: .init(width: .nan, height: .infinity, insets: []),
            scrolls: [.init(scroller: .tabletopStrip, time: 500, inBackground: false)]
        )
        let line = trace.line(at: 100)
        #expect(line.contains("page=tab?/depth1 window=?x?"))
        #expect(line.hasSuffix("scrollers=tabletopStrip(0s ago)"))
        #expect(!line.contains("\n"))
    }

    @Test("只记回到前台后头几秒的定位，记满就停，下次回来重新记")
    func scrollLogWindow() {
        var log = ForegroundScrollLogWindow()
        let beforeAnyReturn = log.elapsedMilliseconds(at: 10)
        #expect(beforeAnyReturn == nil)

        log.open(at: 100)
        let end = 100 + ForegroundScrollLogWindow.duration
        let times: [TimeInterval] = [99.5, 100.516, end, end + 0.5]
        let logged = times.map { log.elapsedMilliseconds(at: $0) }
        #expect(logged == [nil, 516, 3_000, nil])

        // 上面已经记了两行。窗口尺寸连着变时，剩下的名额用完就不再记。
        let burst = (0..<50).compactMap { _ in log.elapsedMilliseconds(at: 101) }
        #expect(burst.count == ForegroundScrollLogWindow.limit - 2)

        log.open(at: 200)
        let nextReturn = log.elapsedMilliseconds(at: 200)
        #expect(nextReturn == 0)
    }
}
