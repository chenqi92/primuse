import Testing
@testable import PrimuseKit

struct TVPagingBoundaryTests {
    private typealias Policy = TVLongListPagingPolicy

    @Test func staleFocusAfterProviderChangeDoesNotExpandTheNewList() {
        #expect(Policy.limit(after: 120, focusedRow: 1500, totalCount: 1500) == 120)
        #expect(Policy.limit(after: 60, focusedRow: .max, totalCount: 1500) == 60)
        #expect(Policy.limit(after: 60, focusedRow: 720, totalCount: 1500) == 736)
        #expect(Policy.initialLimit(revealing: .max, totalCount: 1500) == 1500)
    }

    @Test func nearIntegerLimitPageAndGridSaturateWithoutOverflow() {
        let end = Int.max
        #expect(Policy.limit(after: end - 2, focusedRow: end - 6, totalCount: end) == end)
        #expect(Policy.limit(after: 60, focusedRow: end - 1, totalCount: end) == end)
        #expect(Policy.wholeRows(end - 1, columns: 4, totalCount: end) == end)
        #expect(Policy.wholeRows(5, columns: end, totalCount: 59) == 59)
        #expect(Policy.wholeRows(end - 1, columns: .min, totalCount: end) == end - 1)
        #expect(Policy.wholeRows(.min, columns: .max, totalCount: end) == 0)
    }
}
