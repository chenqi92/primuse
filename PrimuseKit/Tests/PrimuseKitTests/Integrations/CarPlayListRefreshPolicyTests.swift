import Foundation
import Testing
@testable import PrimuseKit

struct CarPlayListRefreshPolicyTests {
    private func state(
        songID: String? = "song-a",
        currentIndex: Int = 3,
        isPlaying: Bool = true,
        shuffleEnabled: Bool = false,
        repeatMode: String = "off",
        radioMetadataTitle: String? = nil
    ) -> CarPlayPlayerState {
        CarPlayPlayerState(
            songID: songID,
            songTitle: songID,
            isPlaying: isPlaying,
            shuffleEnabled: shuffleEnabled,
            repeatModeRawValue: repeatMode,
            currentIndex: currentIndex,
            radioMetadataTitle: radioMetadataTitle
        )
    }

    @Test("Root and detail lists only rebuild when the playing song or station changes")
    func listsIgnoreTransportAndOrderChanges() {
        let base = state()
        #expect(CarPlayListRefreshPolicy.listsNeedRebuild(from: nil, to: base))
        #expect(!CarPlayListRefreshPolicy.listsNeedRebuild(from: base, to: state(isPlaying: false)))
        #expect(!CarPlayListRefreshPolicy.listsNeedRebuild(from: base, to: state(shuffleEnabled: true)))
        #expect(!CarPlayListRefreshPolicy.listsNeedRebuild(from: base, to: state(repeatMode: "all")))
        #expect(!CarPlayListRefreshPolicy.listsNeedRebuild(from: base, to: state(currentIndex: 4)))
        #expect(CarPlayListRefreshPolicy.listsNeedRebuild(from: base, to: state(songID: "song-b")))
    }

    @Test("The Up Next page also follows queue position, shuffle and repeat")
    func queuePageFollowsOrderChanges() {
        let base = state()
        #expect(CarPlayListRefreshPolicy.queuePageNeedsRebuild(from: nil, to: base))
        #expect(!CarPlayListRefreshPolicy.queuePageNeedsRebuild(from: base, to: base))
        #expect(!CarPlayListRefreshPolicy.queuePageNeedsRebuild(from: base, to: state(isPlaying: false)))
        #expect(!CarPlayListRefreshPolicy.queuePageNeedsRebuild(
            from: base, to: state(radioMetadataTitle: "Live title")
        ))
        #expect(CarPlayListRefreshPolicy.queuePageNeedsRebuild(from: base, to: state(currentIndex: 4)))
        #expect(CarPlayListRefreshPolicy.queuePageNeedsRebuild(from: base, to: state(shuffleEnabled: true)))
        #expect(CarPlayListRefreshPolicy.queuePageNeedsRebuild(from: base, to: state(repeatMode: "all")))
        #expect(CarPlayListRefreshPolicy.queuePageNeedsRebuild(from: base, to: state(songID: "song-b")))
    }

    @Test("A chapter renamed or named late by the server rebuilds the open Up Next page; a mark inside the file does not")
    func queuePageFollowsChapterNames() {
        var base = state()
        base.songTitle = "第一章 来信"
        base.queueTitle = "第一卷"
        var nextMark = base
        nextMark.songTitle = "第二章 灯塔"
        #expect(!CarPlayListRefreshPolicy.queuePageNeedsRebuild(from: base, to: nextMark))
        #expect(CarPlayListRefreshPolicy.listsNeedRebuild(from: base, to: nextMark))
        var renamed = base
        renamed.queueTitle = "卷一 海边"
        #expect(CarPlayListRefreshPolicy.queuePageNeedsRebuild(from: base, to: renamed))
        var othersNamed = base
        othersNamed.queueNamesRevision = 7
        #expect(CarPlayListRefreshPolicy.queuePageNeedsRebuild(from: base, to: othersNamed))
        #expect(!CarPlayListRefreshPolicy.listsNeedRebuild(from: base, to: othersNamed))
    }

    @Test func firstSortedMatchesSortingTheWholeList() {
        var generator = SystemRandomNumberGenerator()
        let values = (0..<5_000).map { _ in Int.random(in: 0..<800, using: &generator) }
        let expected = Array(values.enumerated().sorted { $0.element < $1.element }.prefix(500))
        let selected = CarPlayListSelection.firstSorted(values.enumerated(), limit: 500) { $0.element < $1.element }
        #expect(selected.map(\.offset) == expected.map(\.offset))
        #expect(CarPlayListSelection.firstSorted([3, 1, 2], limit: 10, by: <) == [1, 2, 3])
        #expect(CarPlayListSelection.firstSorted([3, 1, 2], limit: 0, by: <).isEmpty)
    }

    @Test func firstSortedKeepsTiesInInputOrderWhateverTheInputOrder() {
        // Few distinct keys, so most comparisons are ties.
        let ascending = (0..<3_000).map { (key: $0 / 7, offset: $0) }
        for input in [ascending, Array(ascending.reversed()), ascending.shuffled()] {
            for limit in [1, 2, 13, 500, 2_999, 3_000, 4_000] {
                let newestFirst = CarPlayListSelection.firstSorted(input, limit: limit) { $0.key > $1.key }
                let expected = Array(input.enumerated().sorted { lhs, rhs in
                    lhs.element.key != rhs.element.key ? lhs.element.key > rhs.element.key : lhs.offset < rhs.offset
                }.prefix(limit).map(\.element))
                #expect(newestFirst.map(\.offset) == expected.map(\.offset))
            }
        }
    }

    /// A library is stored oldest-first, so "newest N" sees every song as a
    /// newcomer that beats everything kept so far.
    @Test func firstSortedStaysCheapWhenEveryElementIsANewcomer() {
        let count = 100_000
        let selected = CarPlayListSelection.firstSorted(0..<count, limit: 5_000, by: >)
        #expect(selected == Array((count - 5_000..<count).reversed()))
    }

    @Test func artworkCacheKeyIncorporatesContentRevision() {
        let base = CarPlayArtworkCacheKey.make(identity: "playlist:p1", pixelSize: 88, overrideRevision: 2)
        let same = CarPlayArtworkCacheKey.make(identity: "playlist:p1", pixelSize: 88, overrideRevision: 2, contentRevision: "")
        let rev1 = CarPlayArtworkCacheKey.make(identity: "playlist:p1", pixelSize: 88, overrideRevision: 2, contentRevision: "i:0:m:1")
        let rev2 = CarPlayArtworkCacheKey.make(identity: "playlist:p1", pixelSize: 88, overrideRevision: 2, contentRevision: "i:0:m:2")
        #expect(base == same)
        #expect(rev1 != base)
        #expect(rev1 != rev2)
    }

}
