import Foundation
import Testing
@testable import PrimuseKit

@Suite("Server favorite order")
struct ServerFavoriteOrderPolicyTests {
    private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

    /// 服务器按歌名排好的清单,交给「我喜欢」时按收藏的先后、早的在前。
    @Test func favoriteTimesOrderTheBatchOldestFirst() {
        let entries = [
            ServerFavoriteOrderPolicy.Entry(id: "a-title", favoritedAt: at(300), addedAt: at(10)),
            ServerFavoriteOrderPolicy.Entry(id: "b-title", favoritedAt: at(100), addedAt: at(30)),
            ServerFavoriteOrderPolicy.Entry(id: "c-title", favoritedAt: at(200), addedAt: at(20)),
        ]
        #expect(ServerFavoriteOrderPolicy.oldestFirst(entries) == ["b-title", "c-title", "a-title"])
    }

    /// 没有收藏时间的用入库时间;两样都没有的排在最前,彼此照服务器给的先后;时间相同的也照原来的先后。
    @Test func fallsBackToTheAddedTimeThenToTheServerOrder() {
        let entries = [
            ServerFavoriteOrderPolicy.Entry(id: "rated-late", favoritedAt: at(500), addedAt: nil),
            ServerFavoriteOrderPolicy.Entry(id: "unknown-1", favoritedAt: nil, addedAt: nil),
            ServerFavoriteOrderPolicy.Entry(id: "added-early", favoritedAt: nil, addedAt: at(50)),
            ServerFavoriteOrderPolicy.Entry(id: "unknown-2", favoritedAt: nil, addedAt: nil),
            ServerFavoriteOrderPolicy.Entry(id: "same-1", favoritedAt: at(200), addedAt: nil),
            ServerFavoriteOrderPolicy.Entry(id: "same-2", favoritedAt: nil, addedAt: at(200)),
        ]
        let ordered = ServerFavoriteOrderPolicy.oldestFirst(entries)
        #expect(ordered == ["unknown-1", "unknown-2", "added-early", "same-1", "same-2", "rated-late"])
        #expect(ServerFavoriteOrderPolicy.oldestFirst([]).isEmpty)
    }

    @Test func epochSecondsIgnoreMissingAndNonPositiveValues() {
        #expect(ServerFavoriteOrderPolicy.date(epochSeconds: 1_700_000_000) == at(1_700_000_000))
        #expect(ServerFavoriteOrderPolicy.date(epochSeconds: nil) == nil)
        #expect(ServerFavoriteOrderPolicy.date(epochSeconds: 0) == nil)
        #expect(ServerFavoriteOrderPolicy.date(epochSeconds: -5) == nil)
        #expect(ServerFavoriteOrderPolicy.date(epochSeconds: .nan) == nil)
    }
}
