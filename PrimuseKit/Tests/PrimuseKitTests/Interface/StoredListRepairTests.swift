import Foundation
import Testing
@testable import PrimuseKit

@Suite("Stored interface lists survive one unreadable entry and keep stable ids")
struct StoredListRepairTests {
    private struct Row: Equatable {
        var id: String
        var note: String
    }

    @Test("Entries that cannot be read are skipped and the rest keep their order")
    func readableListSkipsBrokenEntries() throws {
        let raw = #"["radio","fromANewerVersion",null,7,{"a":1},"playlists"]"#
        let list = try JSONDecoder().decode(ReadableList<HomeSectionKind>.self, from: Data(raw.utf8))
        #expect(list.elements == [.radio, .playlists])
        #expect(try JSONDecoder().decode(ReadableList<HomeSectionKind>.self, from: Data("[]".utf8)).elements.isEmpty)
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(ReadableList<HomeSectionKind>.self, from: Data(#"{"radio":true}"#.utf8))
        }
    }

    @Test("Repeated ids are told apart the same way every time, without touching the first one or the order")
    func repeatedIDsBecomeDistinct() {
        let rows = ["a", "b", "a", "a#2", "a"].enumerated().map { Row(id: $1, note: "\($0)") }
        let repaired = StoredItemIdentity.distinct(rows, by: \.id)
        #expect(repaired.map(\.id) == ["a", "b", "a#3", "a#2", "a#4"])
        #expect(repaired.map(\.note) == ["0", "1", "2", "3", "4"])
        #expect(StoredItemIdentity.distinct(rows, by: \.id) == repaired)
        #expect(StoredItemIdentity.distinct(repaired, by: \.id) == repaired)
        #expect(StoredItemIdentity.distinct([Row](), by: \.id).isEmpty)
    }
}
