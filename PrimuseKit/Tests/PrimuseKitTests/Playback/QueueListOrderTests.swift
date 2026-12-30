import Testing
@testable import PrimuseKit

@Suite("Queue list order (keep playlist order)")
struct QueueListOrderTests {
    /// 整张列表从上往下的队列下标:排在正在播放前面的(画出来的那段)、正在播放、接下来(本轮)。
    private func flattened(_ arrangement: QueueListArrangement, current: Int) -> [Int] {
        arrangement.rowsBeforeCurrent.map(\.queueIndex)
            + [current]
            + arrangement.upcoming.filter { $0.roundOffset == 0 }.map(\.queueIndex)
    }

    @Test("The switch maps to the two orders; sections is the default look")
    func switchMapsToOrders() {
        #expect(QueueListOrder(keepsOrder: false) == .playbackSections)
        #expect(QueueListOrder(keepsOrder: true) == .kept)

        let sections = QueueListOrder.playbackSections
        #expect(sections.showsSectionHeaders && sections.dimsRowsBeforeCurrent && sections.previewsNextRound)
        #expect(!sections.centersCurrentOnReveal)

        let kept = QueueListOrder.kept
        #expect(!kept.showsSectionHeaders && !kept.dimsRowsBeforeCurrent && !kept.previewsNextRound)
        #expect(kept.centersCurrentOnReveal)
    }

    @Test("Without shuffle both orders list the queue in its own order and number rows 1…n")
    func sequentialQueueKeepsQueueOrder() {
        for order in QueueListOrder.allCases {
            let arrangement = order.arrangement(
                queueCount: 8, currentIndex: 3, shuffledIndices: nil, shufflePosition: 0,
                repeatsAll: true, historyLimit: 100, nextRound: { [7, 6, 5, 4, 3, 2, 1, 0] }
            )
            #expect(flattened(arrangement, current: 3) == Array(0..<8))
            #expect(arrangement.upcoming.allSatisfy { $0.roundOffset == 0 })
            #expect(arrangement.layout.currentOrdinal == 4)
            #expect(arrangement.layout.totalCount == 8)
        }
    }

    @Test("Under shuffle the kept list is this round's shuffled order, the current song in place")
    func shuffledRoundIsTheKeptOrder() {
        let round = [4, 0, 6, 2, 5, 1, 3]
        for position in round.indices {
            let current = round[position]
            let arrangement = QueueListOrder.kept.arrangement(
                queueCount: 7, currentIndex: current, shuffledIndices: round, shufflePosition: position,
                repeatsAll: false, historyLimit: 100, nextRound: { [] }
            )
            // 一首放完往下走,整张列表的先后不变,正在播放只是往下挪了一行。
            #expect(flattened(arrangement, current: current) == round)
            #expect(arrangement.layout.currentOrdinal == position + 1)
        }
    }

    @Test("Repeat-all with shuffle previews the next round only in sections; kept never prepares it")
    func repeatAllNextRoundOnlyInSections() {
        let round = [2, 0, 3, 1]
        let next = [1, 3, 0, 2]

        let sections = QueueListOrder.playbackSections.arrangement(
            queueCount: 4, currentIndex: 0, shuffledIndices: round, shufflePosition: 1,
            repeatsAll: true, historyLimit: 100, nextRound: { next }
        )
        #expect(sections.upcoming.filter { $0.roundOffset == 1 }.map(\.queueIndex) == next)
        // 刚放完的 2 在已播放里,又在末尾的下一轮里出现一次:这就是「放完挪到最后面」的样子。
        #expect(sections.rowsBeforeCurrent.map(\.queueIndex) == [2])
        #expect(sections.layout.totalCount == 8)

        var preparedNextRound = false
        let kept = QueueListOrder.kept.arrangement(
            queueCount: 4, currentIndex: 0, shuffledIndices: round, shufflePosition: 1,
            repeatsAll: true, historyLimit: 100, nextRound: { preparedNextRound = true; return next }
        )
        #expect(!preparedNextRound)
        #expect(kept.upcoming.allSatisfy { $0.roundOffset == 0 })
        #expect(flattened(kept, current: 0) == round)
        #expect(kept.layout.totalCount == 4)
    }

    @Test("A library-sized queue only expands one page before the current song, in both orders")
    func largeQueueExpandsOnePage() {
        let count = 50_000
        for order in QueueListOrder.allCases {
            let arrangement = order.arrangement(
                queueCount: count, currentIndex: 30_000, shuffledIndices: nil, shufflePosition: 0,
                repeatsAll: true, historyLimit: QueueHistoryLayout.pageSize, nextRound: { [] }
            )
            #expect(arrangement.rowsBeforeCurrent.count == QueueHistoryLayout.pageSize)
            #expect(arrangement.rowsBeforeCurrent.first?.queueIndex == 29_900)
            #expect(arrangement.rowsBeforeCurrent.last?.queueIndex == 29_999)
            #expect(arrangement.layout.playedCount == 30_000)
            #expect(arrangement.layout.hiddenHistoryCount == 29_900)
            #expect(arrangement.layout.historyOrdinal(visibleOffset: 0) == 29_901)
            #expect(arrangement.layout.currentOrdinal == 30_001)
            #expect(arrangement.layout.revealsCurrentOnAppear)
            #expect(arrangement.upcoming.count == count - 30_001)
        }

        let round = Array((0..<count).reversed())
        let shuffled = QueueListOrder.kept.arrangement(
            queueCount: count, currentIndex: round[40_000], shuffledIndices: round, shufflePosition: 40_000,
            repeatsAll: true, historyLimit: QueueHistoryLayout.pageSize, nextRound: { [] }
        )
        #expect(shuffled.rowsBeforeCurrent.map(\.queueIndex) == Array(round[39_900..<40_000]))
        #expect(shuffled.layout.playedCount == 40_000)
    }

    @Test("An empty queue arranges nothing")
    func emptyQueue() {
        for order in QueueListOrder.allCases {
            let arrangement = order.arrangement(
                queueCount: 0, currentIndex: 0, shuffledIndices: [], shufflePosition: 0,
                repeatsAll: true, historyLimit: 100, nextRound: { [1, 2] }
            )
            #expect(arrangement.rowsBeforeCurrent.isEmpty && arrangement.upcoming.isEmpty)
            #expect(arrangement.layout.playedCount == 0 && arrangement.layout.upcomingCount == 0)
        }
    }

    @Test("Tapping a song under shuffle: sections swaps it into place, kept jumps to its row")
    func tapUnderShuffle() {
        let round = [4, 0, 6, 2, 5, 1, 3]

        let swapped = QueueListOrder.playbackSections.traversalAfterTap(
            indices: round, anchorPosition: 1, tappedPosition: 4
        )
        #expect(swapped.indices == [4, 5, 6, 2, 0, 1, 3])
        #expect(swapped.position == 1)

        let jumped = QueueListOrder.kept.traversalAfterTap(indices: round, anchorPosition: 1, tappedPosition: 4)
        #expect(jumped.indices == round)
        #expect(jumped.position == 4)
        let back = QueueListOrder.kept.traversalAfterTap(indices: round, anchorPosition: 4, tappedPosition: 0)
        #expect(back.indices == round && back.position == 0)

        // 点的位置不在这一轮里:什么也不动。
        let outside = QueueListOrder.kept.traversalAfterTap(indices: round, anchorPosition: 2, tappedPosition: 9)
        #expect(outside.indices == round && outside.position == 2)
    }

    @Test func staleShufflePositionFindsCurrentSongBeforeSlicingBothSections() {
        for position in [Int.min, 0, 1, 2, Int.max] {
            let result = QueueListOrder.playbackSections.arrangement(
                queueCount: 5, currentIndex: 4, shuffledIndices: [1, 0, 4, 3, 2], shufflePosition: position,
                repeatsAll: true, historyLimit: 1, nextRound: { [4, 1, 2, 0, 3] }
            )
            #expect(result.layout.playedCount == 2)
            #expect(result.rowsBeforeCurrent.map(\.queueIndex) == [0])
            #expect(result.upcoming.map(\.queueIndex) == [3, 2, 4, 1, 2, 0, 3])
            #expect(result.upcoming.map(\.roundOffset) == [0, 0, 1, 1, 1, 1, 1])
        }
    }

    @Test func missingShuffleAnchorKeepsEveryLinearRowWithoutPreview() {
        let cases: [(Int, [Int], [Int])] = [
            (Int.min, [], [0, 1, 2, 3]), (1, [0], [2, 3]), (Int.max, [0, 1, 2, 3], [])
        ]
        for (current, history, upcoming) in cases {
            var requests = 0
            let result = QueueListOrder.playbackSections.arrangement(
                queueCount: 4, currentIndex: current, shuffledIndices: [2, 0, 3], shufflePosition: 1,
                repeatsAll: true, historyLimit: 10, nextRound: { requests += 1; return [1] }
            )
            #expect(requests == 0)
            #expect(result.rowsBeforeCurrent.map(\.queueIndex) == history)
            #expect(result.upcoming.map(\.queueIndex) == upcoming)
        }
    }

    @Test func validDuplicateAnchorKeepsItsOwnPosition() {
        let result = QueueListOrder.kept.arrangement(
            queueCount: 4, currentIndex: 2, shuffledIndices: [2, 3, 2, 1, 0], shufflePosition: 2,
            repeatsAll: false, historyLimit: 2, nextRound: { [] }
        )
        #expect(result.rowsBeforeCurrent.map(\.queueIndex) == [3])
        #expect(result.upcoming.map(\.queueIndex) == [1, 0])
    }
}
