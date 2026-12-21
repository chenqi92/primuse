import Foundation
import Testing
@testable import PrimuseKit

@Suite("Library derived refresh policy")
struct LibraryDerivedRefreshPolicyTests {
    @Test("Whole-catalog statistics keep their usual pace on a small library")
    func smallLibraryKeepsTheMinimum() {
        #expect(LibraryDerivedRefreshPolicy.catalogStatisticsInterval(minimum: .seconds(1), lastCost: nil) == .seconds(1))
        #expect(LibraryDerivedRefreshPolicy.catalogStatisticsInterval(minimum: .seconds(1), lastCost: .zero) == .seconds(1))
        #expect(LibraryDerivedRefreshPolicy.catalogStatisticsInterval(minimum: .seconds(1), lastCost: .milliseconds(8))
            == .seconds(1))
        #expect(LibraryDerivedRefreshPolicy.catalogStatisticsInterval(minimum: .seconds(2), lastCost: .milliseconds(90))
            == .seconds(2))
    }

    /// 一百多万行的库一次计数一两秒:扫描每一两秒落一页时,原来按一秒节流几乎一直在算。
    @Test("An expensive pass waits twenty times its cost, at most a minute")
    func expensivePassesSpreadOut() {
        #expect(LibraryDerivedRefreshPolicy.catalogStatisticsInterval(minimum: .seconds(1), lastCost: .milliseconds(1_500))
            == .seconds(30))
        #expect(LibraryDerivedRefreshPolicy.catalogStatisticsInterval(minimum: .seconds(2), lastCost: .milliseconds(250))
            == .seconds(5))
        #expect(LibraryDerivedRefreshPolicy.catalogStatisticsInterval(minimum: .seconds(1), lastCost: .seconds(9))
            == LibraryDerivedRefreshPolicy.catalogStatisticsMaximumInterval)
    }
}
