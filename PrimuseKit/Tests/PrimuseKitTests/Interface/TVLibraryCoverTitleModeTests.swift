import Foundation
import Testing
@testable import PrimuseKit

@Suite("Apple TV library wall cover titles")
struct TVLibraryCoverTitleModeTests {
    @Test("A fresh install shows titles below every cover")
    func defaultsToAlways() {
        #expect(TVLibraryCoverTitleMode.default == .always)
        #expect(TVLibraryCoverTitleMode.resolved("") == .always)
    }

    @Test("Stored choices survive a round trip; unknown values fall back to the default")
    func resolvesStoredValues() {
        for mode in TVLibraryCoverTitleMode.allCases {
            #expect(TVLibraryCoverTitleMode.resolved(mode.rawValue) == mode)
        }
        #expect(TVLibraryCoverTitleMode.resolved("always") == .always)
        #expect(TVLibraryCoverTitleMode.resolved("twoLines") == .always)
    }

    @Test("The preference stays on this TV under its own key")
    func storageKeyIsStable() {
        #expect(TVLibraryCoverTitleMode.storageKey == "primuse.tv.libraryCoverTitles.v1")
    }
}
