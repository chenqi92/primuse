import Foundation
import Testing
@testable import PrimuseKit

struct QueueDragPlanTests {
    private typealias Row = QueueReorderOccurrenceID

    @Test func replayAgreesWithListInsertionForEverySmallSelection() throws {
        let ids = (0..<7).map { _ in UUID() }
        let rows = ids.map { Row(queueEntryID: $0, roundOffset: 0) }
        for mask in 1..<(1 << rows.count) {
            let offsets = IndexSet(rows.indices.filter { mask & (1 << $0) != 0 })
            let moving = offsets.map { rows[$0] }
            for slot in 0...rows.count {
                var expected = rows.indices.filter { !offsets.contains($0) }.map { rows[$0] }
                expected.insert(contentsOf: moving, at: slot - offsets.filter { $0 < slot }.count)
                let steps = QueueUpcomingReorderPolicy.moveSteps(fromOffsets: offsets, toOffset: slot, in: rows)
                var actual = rows
                var dragged = Set<Row>()
                for step in steps {
                    let selected = moving.contains(step.dragged) && dragged.insert(step.dragged).inserted
                    try #require(selected)
                    actual = try #require(QueueUpcomingReorderPolicy.reorderedOccurrences(
                        dragging: step.dragged, over: step.over, queueEntryIDs: ids, upcomingOccurrences: actual
                    ))
                }
                #expect(actual == expected)
                if expected == rows { #expect(steps.isEmpty) }
            }
        }
    }

    @Test func aDragCannotPartiallyMoveRowsIntoAnotherRound() {
        let ids = [UUID(), UUID(), UUID()]
        let rows = [0, 1].flatMap { round in ids.map { Row(queueEntryID: $0, roundOffset: round) } }
        for (offsets, slot) in [([0, 1], 4), ([2, 4], 0), ([1], 6), ([1, 8], 0)] {
            let plan = QueueUpcomingReorderPolicy.moveSteps(fromOffsets: IndexSet(offsets), toOffset: slot, in: rows)
            #expect(plan.isEmpty)
        }
        let legal = QueueUpcomingReorderPolicy.moveSteps(fromOffsets: IndexSet([3, 4]), toOffset: 6, in: rows)
        #expect(!legal.isEmpty)
        #expect(legal.allSatisfy { $0.dragged.roundOffset == 1 && $0.over.roundOffset == 1 })
    }
}
