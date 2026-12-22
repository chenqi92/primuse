import Foundation
import Testing
@testable import PrimuseKit

@Suite("播放页转轮的翻页排布")
struct NowPlayingCarouselPagingTests {
    private typealias Paging = NowPlayingCarouselPagingPolicy

    @Test("从每一页向两边反复滑动，包括只有两页与首尾交界，换页前后两张画面连续")
    func adjacentChangeKeepsPosition() {
        for count in 2...7 {
            for step in [-1, 1] {
                var from = 0
                for _ in 0..<(3 * count) {
                    let dx = -Double(step) * 160
                    let landing = NowPlayingCarouselPolicy.landing(current: from, translation: dx,
                        predictedEndTranslation: dx, pageWidth: 400, pageCount: count)
                    let to = (from + step + count) % count
                    #expect(landing.index == to)
                    #expect(landing.step == step)
                    #expect(Paging.neighborIndices(of: from, pageCount: count).contains(to))
                    let drag = Double(step) * 0.4
                    let release = drag - Double(landing.step)
                    for index in 0..<count {
                        let before = Paging.slot(pageIndex: index, settledIndex: from, departingIndex: nil, pageCount: count)
                        let after = Paging.slot(pageIndex: index, settledIndex: to, departingIndex: from, pageCount: count)
                        let x = Paging.progress(slot: before, offset: drag, pageCount: count)
                        let y = Paging.progress(slot: after, offset: release, pageCount: count)
                        if index == from || index == to {
                            #expect(abs(x - y) < 1e-9)
                            #expect(Paging.isOnScreen(progress: x))
                        } else {
                            #expect(!Paging.isOnScreen(progress: x))
                            #expect(!Paging.isOnScreen(progress: y))
                        }
                    }
                    from = to
                }
                #expect(from == 0)
            }
        }
    }

    @Test("跳到非相邻页只走一页宽，常驻播放器全程留在屏外")
    func playerStaysHiddenDuringJump() {
        for (from, to) in [(0, 2), (2, 0), (1, 4), (4, 1)] {
            let start = -Double(Paging.distance(from: from, to: to, pageCount: 5).signum())
            let leaving = Paging.slot(pageIndex: from, settledIndex: to, departingIndex: from, pageCount: 5)
            #expect(Paging.progress(slot: leaving, offset: start, pageCount: 5) == 0)
            for index in 0..<5 where index != from && index != to {
                let slot = Paging.slot(pageIndex: index, settledIndex: to, departingIndex: from, pageCount: 5)
                for step in 0...10 {
                    let progress = Paging.progress(slot: slot, offset: start * Double(step) / 10, pageCount: 5)
                    #expect(!Paging.isOnScreen(progress: progress))
                }
            }
        }
    }

    @Test("整页移出去就不画,减弱动态效果时交叉淡入淡出")
    func visibility() {
        #expect(Paging.isOnScreen(progress: 0))
        #expect(Paging.isOnScreen(progress: -0.5))
        #expect(!Paging.isOnScreen(progress: 1))
        #expect(!Paging.isOnScreen(progress: -2))
        #expect(Paging.crossfadeOpacity(progress: 0) == 1)
        #expect(Paging.crossfadeOpacity(progress: 0.25) == 0.75)
        #expect(Paging.crossfadeOpacity(progress: -1.5) == 0)
    }

    @Test("两侧页底下那层玻璃跟着播放器移出去的程度显出来")
    func backdrop() {
        #expect(Paging.backdropAmount(playerProgress: 0) == 0)
        #expect(abs(Paging.backdropAmount(playerProgress: -0.4) - 0.4) < 1e-9)
        #expect(Paging.backdropAmount(playerProgress: 2) == 1)
    }

    @Test("拖动时只挂已经准备好的相邻页，换页途中不急着卸下")
    func mountedPages() {
        // 停在播放器(2),还没预挂:只有它自己。
        #expect(Paging.mountedIndices(settledIndex: 2, departingIndex: nil, warmIndices: [], pageCount: 5) == [2])
        // 预挂好了右边一页。
        #expect(Paging.mountedIndices(settledIndex: 2, departingIndex: nil, warmIndices: [3], pageCount: 5) == [2, 3])
        // 折返后，先前露过的页也留着。
        #expect(Paging.mountedIndices(settledIndex: 2, departingIndex: nil, warmIndices: [1, 3], pageCount: 5) == [1, 2, 3])
        // 转到位途中刚离开的那一页还挂着。
        #expect(Paging.mountedIndices(settledIndex: 3, departingIndex: 2, warmIndices: [], pageCount: 5) == [2, 3])
        // 从播放器翻到 3:原来预挂在 1 的那一页正往外走,先不卸。
        #expect(Paging.mountedIndices(settledIndex: 3, departingIndex: 2, warmIndices: [1, 3], pageCount: 5) == [1, 2, 3])
        // 跳页途中只挂两头,预挂的相邻页先不挂。
        #expect(Paging.mountedIndices(settledIndex: 4, departingIndex: 2, warmIndices: [3], pageCount: 5) == [2, 4])
        #expect(Paging.neighborIndices(of: 1, pageCount: 2) == [0])
        #expect(Paging.neighborIndices(of: 0, pageCount: 5) == [1, 4])
        #expect(Paging.neighborIndices(of: 4, pageCount: 5) == [0, 3])
        #expect(Paging.neighborIndices(of: 0, pageCount: 1).isEmpty)
        // 越界不挂。
        #expect(Paging.mountedIndices(settledIndex: 7, departingIndex: nil, warmIndices: [], pageCount: 5).isEmpty)
    }
}
