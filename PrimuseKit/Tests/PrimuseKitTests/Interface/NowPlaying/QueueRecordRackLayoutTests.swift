import CoreGraphics
import Testing
@testable import PrimuseKit

@Suite("播放队列唱片架")
struct QueueRecordRackLayoutTests {
    private func restingIndex(_ rack: QueueRecordRackLayout, offset: Double, count: Int) -> Int? {
        rack.rests(count: count).rest(near: offset, limit: rack.scrollOffset(index: 0, count: count)).map { count - 1 - $0.slot }
    }

    @Test("Duo 外屏唱片架上方完整居中显示正在播放的封面")
    func artworkAboveSheet() throws {
        let canvas = CGSize(width: 466, height: 678)
        for (sheet, top) in [(CGSize(width: 450, height: 390), 280.0), (CGSize(width: 466, height: 438), 240.0)] {
            let cover = try #require(QueueRecordRackLayout.artworkAboveSheet(in: canvas, sheet: sheet))
            #expect(cover.width == cover.height)
            #expect(abs(cover.midX - canvas.width / 2) < 0.01)
            #expect(abs(cover.midY - top / 2) < 0.01)
            #expect(cover.minY >= 12 && cover.maxY <= top - 12)
            #expect(cover.height > top * 0.7)
        }
        #expect(QueueRecordRackLayout.artworkAboveSheet(in: canvas, sheet: .zero) == nil)
        #expect(QueueRecordRackLayout.artworkAboveSheet(in: canvas, sheet: canvas) == nil)
        #expect(QueueRecordRackLayout.artworkAboveSheet(in: CGSize(width: 678, height: 466),
                                                       sheet: CGSize(width: 640, height: 300)) == nil)
    }

    @Test("顺序播放从中间开播，不展开整库或生成下一轮")
    func bounded() {
        let order = QueueRackOrder(queueCount: 500_000, currentIndex: 236_800, shuffled: [], anchor: nil) {
            Issue.record("顺序播放不应准备下一轮随机播放")
            return []
        }
        let rack = QueueRecordRackLayout(width: 380, height: 520)
        let visible = rack.visible(at: Double(order.current), count: order.count)
        #expect(visible == 236_798..<236_813)
        #expect(order.occurrence(at: order.current)?.queueIndex == 236_800)
        #expect(rack.visible(at: 0, count: 0).isEmpty)
        #expect(rack.visible(at: 500_001, count: order.count).last == 499_999)
        #expect(order.occurrence(at: -1) == nil)
        #expect(order.occurrence(at: 500_000) == nil)
    }

    @Test("随机播放时与队列的已播放、正在播放和下一轮逐项对齐")
    func shuffle() {
        let round = [2, 3, 0, 1], next = [3, 2, 1, 0]
        for mode in QueueListOrder.allCases {
            let order = QueueRackOrder(queueCount: 4, currentIndex: 3, shuffled: round, anchor: 1) {
                mode.previewsNextRound ? next : []
            }
            let list = mode.arrangement(queueCount: 4, currentIndex: 3, shuffledIndices: round, shufflePosition: 1,
                                        repeatsAll: true, historyLimit: 4, nextRound: { next })
            let expected = list.rowsBeforeCurrent + [QueuePresentationOccurrence(queueIndex: 3, roundOffset: 0)] + list.upcoming
            #expect((0..<order.count).compactMap { order.occurrence(at: $0) } == expected)
            #expect(order.current == list.rowsBeforeCurrent.count)
        }
    }

    @Test("弹出页里的唱片架停在队尾也不在滚动区最顶上，再拉到底也到不了")
    func sheetNeverRestsAtTheTop() {
        for (width, height) in [(382.0, 544.0), (326, 216), (394, 330), (620, 1_180)] {
            let sheet = QueueRecordRackLayout(width: width, height: height, inSheet: true)
            let pane = QueueRecordRackLayout(width: width, height: height)
            #expect(sheet.stride == pane.stride && sheet.side == pane.side)
            for count in [2, 16, 500_000] {
                let last = sheet.scrollOffset(index: count - 1, count: count)
                // 一次拖动最多和屏幕一样长，13 英寸 iPad 是 1,376 点。
                #expect(last - 1_376 > 0)
                #expect(pane.scrollOffset(index: count - 1, count: count) == 0)
                #expect(restingIndex(sheet, offset: last - 900, count: count) == count - 1)
                for index in [0, count / 2, count - 1] {
                    let offset = sheet.scrollOffset(index: index, count: count)
                    #expect(abs(sheet.location(offset: offset, count: count) - Double(index)) < 1e-7)
                    #expect(restingIndex(sheet, offset: offset, count: count) == index)
                }
            }
        }
    }

    @Test("拨过头尾时略微倾过去就顶住，松手停在头尾那一张")
    func pastEitherEnd() {
        for inSheet in [false, true] {
            let rack = QueueRecordRackLayout(width: 382, height: 544, inSheet: inSheet)
            let first = rack.scrollOffset(index: 0, count: 5), last = rack.scrollOffset(index: 4, count: 5)
            var previous = 0.0
            for pull in stride(from: 10.0, through: 1_200, by: 70) {
                let past = rack.location(offset: last - pull, count: 5) - 4
                #expect(past > previous && past < QueueRecordRackLayout.give)
                #expect(abs(rack.location(offset: first + pull, count: 5) + past) < 1e-7)
                #expect(restingIndex(rack, offset: last - pull, count: 5) == 4)
                #expect(restingIndex(rack, offset: first + pull, count: 5) == 0)
                previous = past
            }
            #expect(restingIndex(rack, offset: first - rack.stride * 1.4, count: 5) == 1)
            #expect(restingIndex(rack, offset: first - rack.stride * 1.6, count: 5) == 2)
            #expect(restingIndex(rack, offset: -.infinity, count: 5) == 4)
            #expect(restingIndex(rack, offset: .infinity, count: 5) == 0)
        }
    }

    @Test("按封套遮挡关系命中，后排与翻到前面的封套都只能浏览")
    func tapTargets() {
        let rack = QueueRecordRackLayout(width: 382, height: 544)
        func tap(_ delta: Int, at index: Int = 3) -> QueueRecordRackLayout.Tap? {
            rack.tap(x: rack.centerX, y: rack.sleeve(distance: Double(delta)).top + 5, focused: index, count: 10)
        }
        #expect(tap(0) == .play)
        #expect(tap(-1) == .browse(2))
        #expect(tap(-2) == .browse(1))
        #expect(tap(6) == .browse(9))
        #expect(tap(6, at: 9) == nil)
        #expect(rack.tap(x: 0, y: rack.top, focused: 3, count: 10) == nil)
    }

    @Test("外屏、普通手机、分栏和半屏队列的封套有序叠放，旋转后保持选中位置")
    func viewports() {
        for (width, height) in [(382.0, 582.0), (366, 578), (393, 540), (320, 240), (270, 152), (430, 788)] {
            let rack = QueueRecordRackLayout(width: width, height: height)
            #expect(rack.centerX - rack.side / 2 > 0)
            #expect(rack.top - rack.side * 0.2 > 0)
            #expect(rack.sleeve(distance: 0).angle == 0)
            #expect(rack.sleeve(distance: -1).angle > 45)
            #expect(rack.sleeve(distance: -1).top < height)
            for n in 0...20 {
                let t = Double(n) / 20
                let a = rack.sleeve(distance: -t)
                let b = rack.sleeve(distance: 1 - t)
                #expect(abs(a.focus + b.focus - 1) < 1e-8)
                #expect(a.top > b.top)
                #expect(a.width >= b.width)
            }
            for index in [0, 68, 499_999] {
                let y = rack.scrollOffset(index: index, count: 500_000)
                #expect(abs(rack.location(offset: y, count: 500_000) - Double(index)) < 1e-7)
            }
            let reduced = QueueRecordRackLayout(width: width, height: height, reducedMotion: true)
            #expect(reduced.sleeve(distance: -1).angle == 0)
        }
    }
}

extension QueueRecordRackLayoutTests {
    @Test("极长队列末尾只准备最后几张唱片")
    func boundedTailWindows() {
        let rack = QueueRecordRackLayout(width: 390, height: 550)
        let tail = rack.visible(at: Double(Int.max), count: .max)
        #expect(tail == (Int.max - 3)..<Int.max)
        #expect(QueueRecordRackLayout.discs(around: .max, count: .max) == (Int.max - 2)..<Int.max)
        #expect(rack.visible(at: 5.8, count: .max) == 3..<18)
        #expect(rack.scrollOffset(index: .min, count: 12) == rack.scrollOffset(index: 0, count: 12))
        #expect(rack.scrollOffset(index: .max, count: 12) == rack.lead)
    }

    @Test("队列消失或窗口暂时没有尺寸时不会产生无效位置或误触")
    func invalidQueueAndTransientSizes() {
        let order = QueueRackOrder(queueCount: .min, currentIndex: -1, shuffled: [-1], anchor: 0, nextRound: { [1] })
        #expect(order.count == 0 && order.occurrence(at: 0) == nil)
        let rack = QueueRecordRackLayout(width: .nan, height: .infinity, inSheet: true)
        #expect(rack.side.isFinite && rack.top.isFinite && rack.centerX.isFinite)
        #expect(rack.location(offset: .nan, count: 5) == 0)
        #expect(rack.location(offset: 20, count: .min) == 0)
        #expect(rack.scrollOffset(index: .min, count: .min) == rack.lead)
        #expect(rack.tap(x: 0, y: 0, focused: 0, count: .min) == nil)
        #expect(rack.tap(x: .nan, y: 0, focused: 0, count: 3) == nil)
    }
}
