import Foundation
import Testing
@testable import PrimuseKit

/// 艺人、专辑排序在覆盖索引用不上时按名次排(`LibraryCatalogSongSort+TextRanks.swift`):排出的行、分节、并列组与按
/// `COLLATE` 排的逐个相同。随机曲库里有字节不同而比较器判等的艺人名(全角、控制字符、大小写)、同名专辑的专辑 id 的
/// 两种组合写法、同碟同轨同名的歌。索引用不上时的整套排序与比较器一致见 `LibraryCatalogCollationChangeTests`。
@Suite("Library catalog song sort text ranks")
struct LibraryCatalogSongSortTextRankTests {
    static let orders: [LibrarySongSortOrder] = [.artist, .artistDescending, .album, .albumDescending]

    @Test("Ranked artist and album orders equal the collation orders", arguments: [UInt64(5), 29, 63, 88])
    func rankedEqualsCollated(seed: UInt64) throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: seed, count: 600)
        let catalog = fixture.temporary.catalog
        for order in Self.orders {
            for scope in [LibrarySongScope.everything, .visibleMusic, .source("src-smb")] {
                let context = "seed \(seed) \(order.rawValue) \(scope)"
                let collated = try catalog.buildSongRowList(
                    order: order, scope: scope, includeAggregates: true, sourceRanking: .name
                )
                let ranked = try catalog.buildSongRowList(
                    order: order, scope: scope, includeAggregates: true, sourceRanking: .name, sortIndexAvailable: false
                )
                #expect(Array(ranked.list.rowids) == Array(collated.list.rowids), "\(context)")
                #expect(ranked.list.sections == collated.list.sections, "\(context)")
                #expect(ranked.ties == collated.ties, "\(context)")
                #expect(ranked.list.count > 0, "\(context): the fixture needs songs")
            }
        }
    }

    @Test("Only artist and album have a ranked plan, and it changes nothing but the ORDER BY")
    func rankedPlanShape() {
        for order in LibrarySongSortOrder.allCases {
            let ranked = LibraryCatalogSongSort.rankedPlan(for: order)
            guard order.criterion == .artist || order.criterion == .album else {
                #expect(ranked == nil, "\(order.rawValue)")
                continue
            }
            let base = LibraryCatalogSongSort.plan(for: order, sourceRank: "NULL")
            #expect(ranked?.orderBy != base.orderBy, "\(order.rawValue)")
            #expect(ranked?.ties.map(\.sql) == base.ties.map(\.sql), "\(order.rawValue)")
            #expect(ranked?.joins == base.joins, "\(order.rawValue)")
        }
    }

    @Test("Values the comparator ties share a rank; the rest keep its order")
    func ranks() {
        let names = ["b", "Rock", "Ｒｏｃｋ", "rock", "Cafe\u{301}", "Caf\u{E9}", "a", ""]
        let ranks = LibraryCatalogSongSort.ranked(names) { $0.localizedCompare($1) }
        let sorted = names.sorted { $0.localizedCompare($1) == .orderedAscending }
        for (lhs, rhs) in zip(sorted, sorted.dropFirst()) {
            let same = lhs.localizedCompare(rhs) == .orderedSame
            #expect((ranks[lhs] == ranks[rhs]) == same, "\(lhs) / \(rhs)")
            #expect(ranks[lhs]! <= ranks[rhs]!, "\(lhs) / \(rhs)")
        }
        #expect(ranks["Cafe\u{301}"] == ranks["Caf\u{E9}"])
        #expect(LibraryCatalogSongSort.unicodeOrder("e\u{301}", "\u{E9}") == .orderedSame)
        #expect(LibraryCatalogSongSort.unicodeOrder("a", "b") == .orderedAscending)
    }
}
