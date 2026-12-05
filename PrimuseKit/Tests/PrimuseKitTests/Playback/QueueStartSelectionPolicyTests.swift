import Testing
@testable import PrimuseKit

@Suite struct QueueStartSelectionPolicyTests {
    // 队列:0 能放,1 离线没下载,2 能放,3 离线没下载。
    private let blocked: Set<Int> = [1, 3]

    private func decide(_ index: Int, chosen: Bool, count: Int = 4) -> QueueStartSelectionPolicy.Decision? {
        QueueStartSelectionPolicy.decide(
            requestedIndex: index, count: count, startsAtChosenSong: chosen,
            isBlocked: { blocked.contains($0) }, isAvailable: { !blocked.contains($0) }
        )
    }

    @Test func chosenSongThatCannotPlayIsRefusedInsteadOfReplaced() {
        #expect(decide(1, chosen: true) == .refuseChosenSong(1))
        #expect(decide(3, chosen: true) == .refuseChosenSong(3))
    }

    @Test func playAllStartsAtTheNextSongThatCanPlay() {
        #expect(decide(1, chosen: false) == .movedPastUnavailable(from: 1, to: 2))
        // 末尾放不了时绕回开头。
        #expect(decide(3, chosen: false) == .movedPastUnavailable(from: 3, to: 0))
    }

    @Test func aSingleSongQueueIsAlwaysTheChosenSong() {
        #expect(decide(0, chosen: false, count: 1) == .start(0))
        let refused = QueueStartSelectionPolicy.decide(
            requestedIndex: 0, count: 1, startsAtChosenSong: false,
            isBlocked: { _ in true }, isAvailable: { _ in false }
        )
        #expect(refused == .refuseChosenSong(0))
    }

    @Test func playableStartIsKeptAndIndexIsClamped() {
        #expect(decide(2, chosen: true) == .start(2))
        #expect(decide(0, chosen: false) == .start(0))
        #expect(decide(9, chosen: false) == .movedPastUnavailable(from: 3, to: 0))
        #expect(decide(-4, chosen: true) == .start(0))
        #expect(QueueStartSelectionPolicy.decide(
            requestedIndex: 0, count: 0, startsAtChosenSong: true,
            isBlocked: { _ in false }, isAvailable: { _ in true }
        ) == nil)
    }

    @Test func playAllWithNothingPlayableStillStartsWhereAsked() {
        let decision = QueueStartSelectionPolicy.decide(
            requestedIndex: 1, count: 3, startsAtChosenSong: false,
            isBlocked: { _ in true }, isAvailable: { _ in false }
        )
        #expect(decision == .start(1))
    }

    // MARK: 整库请求:点的那首被滤掉时不从别的歌放起

    private let ids = ["a", "b", "c", "d"]

    private func plan(
        start: Int, order: LargeQueueRequestOrder, keeps: Bool,
        excluded: Set<String> = [], unresolved: Set<String> = []
    ) -> PreparedQueueRequest<String>? {
        LargeQueueRequestPlanner.plan(
            ids: ids, startIndex: start, order: order,
            includes: { !excluded.contains($0) },
            resolve: { unresolved.contains($0) ? nil : $0 },
            keepsRequestedStart: keeps,
            shuffle: { $0 }
        )
    }

    @Test func plannerKeepsTheChosenSongByIdentityAfterFiltering() {
        // 前面一首被滤掉,起点仍是点的那首「c」,不是原下标 2 上的「d」。
        let planned = plan(start: 2, order: .asGiven, keeps: true, excluded: ["a"])
        #expect(planned.map { $0.items[$0.selectedIndex] } == "c")
    }

    @Test func plannerRefusesWhenTheChosenSongIsFilteredOut() {
        #expect(plan(start: 1, order: .asGiven, keeps: true, excluded: ["b"]) == nil)
        #expect(plan(start: 1, order: .rotatedToStart, keeps: true, excluded: ["b"]) == nil)
        #expect(plan(start: 1, order: .shuffledAfterStart, keeps: true, excluded: ["b"]) == nil)
        #expect(plan(start: 1, order: .asGiven, keeps: true, unresolved: ["b"]) == nil)
    }

    @Test func plannerWithoutAChosenSongStillMovesOn() {
        let planned = plan(start: 1, order: .asGiven, keeps: false, excluded: ["b"])
        #expect(planned.map { $0.items[$0.selectedIndex] } == "c")
        // 「随机全部」没有点的那首,参数不起作用。
        #expect(plan(start: 1, order: .shuffled, keeps: true, excluded: ["b"]) != nil)
    }

    @Test func plannerStartsWithTheChosenSongWhenShufflingTheRest() {
        let planned = plan(start: 2, order: .shuffledAfterStart, keeps: true)
        #expect(planned?.selectedIndex == 0)
        #expect(planned?.items.first == "c")
    }
}
