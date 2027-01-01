import Testing
@testable import PrimuseKit

struct TVHomeLayoutRecoveryTests {
    typealias Layout = TVHomeSectionConfiguration

    @Test func missingAndInvalidKeysOnlyLoseTheirOwnChoices() {
        let visibility = Layout.decode(#"{"hidden":["radio","gone","recentlyAdded",null]}"#)
        #expect(visibility.order == Layout.defaultOrder)
        #expect(visibility.hidden == [.radio, .recentlyAdded, .allSongs])
        let partial = Layout.decode(#"{"order":["radio","radio",null,42,"albumPick"],"hidden":true}"#)
        #expect(partial.order.first == .radio)
        #expect(partial.hidden == Layout.offByDefault)
        #expect(partial.order.count == Layout.defaultOrder.count)
        #expect(Layout.decode(partial.encoded()) == partial)
        #expect(Layout.decode("not json").encoded().isEmpty)
    }

    @Test func remoteMovesRemainBoundedWithoutLosingTheLastVisibleRow() {
        var layout = Layout(order: [.radio, .albumPick], hidden: Set(TVHomeSection.allCases))
        #expect(layout.visibleSections == [.radio])
        #expect(!layout.canMove(.albumPick, by: .max))
        layout.move(.albumPick, by: .max)
        #expect(layout.order.last == .albumPick)
        layout.move(.albumPick, by: .min)
        #expect(layout.order.first == .albumPick)
        #expect(layout.visibleSections == [.radio])
        let hidden = layout.setShown(false, for: .radio)
        #expect(!hidden)
    }
}
