import Foundation
import Testing
@testable import PrimuseKit

@Suite("A book's own chapter order")
struct SpokenWordChapterOrderTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func chapterReorderKeepsUnresolvedSlots() {
        let all = ["intro", "one", "gap", "two", "three", "tail"]
        let visible = ["one", "two", "three"]
        #expect(SpokenWordChapterOrderPolicy.mergingDraft(["three", "one", "two"], visible: visible, all: all)
            == ["intro", "three", "gap", "one", "two", "tail"])
        #expect(SpokenWordChapterOrderPolicy.mergingDraft(visible, visible: visible, all: all) == all)
        let reverse = Array(all.reversed())
        #expect(SpokenWordChapterOrderPolicy.mergingDraft(reverse, visible: all, all: all) == reverse)
    }

    @Test func invalidChapterDraftCannotReplaceTheFullOrder() {
        let visible = ["one", "two"]
        let all = ["one", "gap", "two"]
        for invalid in [["one"], ["one", "one"], ["gap", "two"], ["two", "stale"]] {
            #expect(SpokenWordChapterOrderPolicy.mergingDraft(invalid, visible: visible, all: all) == nil)
        }
        #expect(SpokenWordChapterOrderPolicy.mergingDraft(visible, visible: visible, all: all + ["gap"]) == nil)
        #expect(SpokenWordChapterOrderPolicy.mergingDraft(visible, visible: visible, all: ["two", "one"]) == nil)
    }

    /// 从播客挪来的有声书(#573):曲目号是服务器列表里的位置,和编号对不上,编号只写在标题里。
    private func importedBatch(finished: Set<String> = []) -> [SpokenWordBookItem] {
        let titles = ["048 真性情下", "002 钓之夏下", "010 蜀道难", "001 良辰美景", "003 江湖夜雨"]
        return titles.enumerated().map { offset, title in
            SpokenWordBookItem(
                id: "e\(offset)",
                title: title,
                albumTitle: "听书节目",
                albumArtist: "主播",
                trackNumber: offset + 1,
                duration: 1_200,
                fileName: "/items/show/e\(offset)",
                sourceID: "abs",
                finishedAt: finished.contains("e\(offset)") ? t0 : nil
            )
        }
    }

    private func ids(_ items: [SpokenWordBookItem]) -> [String] { items.map(\.id) }

    @Test("Title order compares the numbers in titles by value and keeps equal titles in place")
    func titleOrder() {
        let ordered = SpokenWordChapterOrderPolicy.ordered(importedBatch(), settings: .init(order: .title))
        #expect(ids(ordered) == ["e3", "e1", "e4", "e2", "e0"])
        let plain = ["第10集", "第2集", "第1集", "第2集"].enumerated().map { offset, title in
            SpokenWordBookItem(id: "p\(offset)", title: title, duration: 60)
        }
        #expect(ids(SpokenWordChapterOrderPolicy.ordered(plain, settings: .init(order: .title)))
            == ["p2", "p1", "p3", "p0"])
    }

    @Test("The standard order and a book without settings keep the grouping's order")
    func standardOrder() {
        let items = importedBatch()
        #expect(ids(SpokenWordChapterOrderPolicy.ordered(items, settings: nil)) == ids(items))
        #expect(ids(SpokenWordChapterOrderPolicy.ordered(items, settings: .init(order: .standard, customOrder: ["e4"])))
            == ids(items))
        #expect(ids(SpokenWordChapterOrderPolicy.ordered(items, settings: .init(order: .custom))) == ids(items))
    }

    @Test("A dragged order puts chapters added later at the end, in their own order")
    func customOrder() {
        let settings = SpokenWordChapterOrderSettings(order: .custom, customOrder: ["e3", "gone", "e1", "e3", "e0"])
        let ordered = SpokenWordChapterOrderPolicy.ordered(importedBatch(), settings: settings)
        // 删掉的章节(gone)和重复的 id 不算;没拖过的 e2、e4 按本来的顺序接在最后。
        #expect(ids(ordered) == ["e3", "e1", "e0", "e2", "e4"])
    }

    @Test("Grouping gives a book its own order, and continuing starts from its first unheard chapter")
    func groupingAppliesTheBooksOrder() throws {
        let other = SpokenWordBookItem(
            id: "o1", title: "Other 2", albumTitle: "Other", albumArtist: "Someone", trackNumber: 2,
            duration: 60, fileName: "/items/other/o1", sourceID: "abs"
        )
        let other2 = SpokenWordBookItem(
            id: "o2", title: "Other 1", albumTitle: "Other", albumArtist: "Someone", trackNumber: 1,
            duration: 60, fileName: "/items/other/o2", sourceID: "abs"
        )
        let items = importedBatch(finished: ["e3"]) + [other, other2]
        let plain = SpokenWordBookGrouping.books(from: items, catalogSourceIDs: ["abs"], chapterOrders: [:])
        let show = try #require(plain.first { $0.title == "听书节目" })
        #expect(ids(show.items) == ["e0", "e1", "e2", "e3", "e4"])
        #expect(show.resumeItemID == "e0")

        let ordered = SpokenWordBookGrouping.books(
            from: items, catalogSourceIDs: ["abs"],
            chapterOrders: [show.id: .init(order: .title)]
        )
        let reordered = try #require(ordered.first { $0.id == show.id })
        #expect(ids(reordered.items) == ["e3", "e1", "e4", "e2", "e0"])
        // 001 听完了,接着听的是 002。
        #expect(reordered.resumeItemID == "e1")
        let untouched = try #require(ordered.first { $0.title == "Other" })
        #expect(ids(untouched.items) == ["o2", "o1"])
    }

    @Test("Books read from the catalog take the same order")
    func preplacedGroupingAppliesTheBooksOrder() {
        let entries = importedBatch().map { SpokenWordBookGrouping.PreplacedItem(item: $0, bookID: "book-1") }
        let books = SpokenWordBookGrouping.books(
            fromPreplaced: entries, catalogSourceIDs: ["abs"],
            chapterOrders: ["book-1": .init(order: .custom, customOrder: ["e4", "e0"])]
        )
        #expect(books.count == 1)
        #expect(ids(books[0].items) == ["e4", "e0", "e1", "e2", "e3"])
        let plain = SpokenWordBookGrouping.books(fromPreplaced: entries, catalogSourceIDs: ["abs"], chapterOrders: [:])
        #expect(ids(plain[0].items) == ["e0", "e1", "e2", "e3", "e4"])
    }

    @Test("Settings survive a round trip and fall back instead of failing")
    func settingsCoding() throws {
        let settings = SpokenWordChapterOrderSettings(order: .custom, customOrder: ["b", "a"])
        #expect(try JSONDecoder().decode(SpokenWordChapterOrderSettings.self, from: JSONEncoder().encode(settings)) == settings)
        let title = String(decoding: try JSONEncoder().encode(SpokenWordChapterOrderSettings(order: .title)), as: UTF8.self)
        #expect(title.contains(#""order":"title""#))
        #expect(!title.contains("customOrder"))
        #expect(try JSONDecoder().decode(SpokenWordChapterOrderSettings.self, from: Data(#"{"order":"shuffled"}"#.utf8))
            == .default)
        #expect(try JSONDecoder().decode(SpokenWordChapterOrderSettings.self, from: Data("{}".utf8)) == .default)
    }

    @Test("The stored table drops default entries and reads unreadable data as empty")
    func storedTable() {
        let table: SpokenWordBookChapterOrders.Table = [
            "a": .init(order: .title),
            "b": .default,
            "c": .init(order: .standard, customOrder: ["x"]),
        ]
        let data = SpokenWordBookChapterOrders.encoded(table)
        let decoded = SpokenWordBookChapterOrders.decode(data)
        #expect(decoded == ["a": .init(order: .title), "c": .init(order: .standard, customOrder: ["x"])])
        #expect(SpokenWordBookChapterOrders.encoded(["b": .default]) == nil)
        #expect(SpokenWordBookChapterOrders.decode(Data("not json".utf8)).isEmpty)
        #expect(SpokenWordBookChapterOrders.decode(nil).isEmpty)
    }
}
