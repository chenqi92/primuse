import Foundation
import Testing
@testable import PrimuseKit

/// R2:被动的界面什么时候可以先用上一份特征表 —— 只在目录刚动过(还不到安静的时长)且上一份还不旧时。
@Suite("Discovery table freshness for passive callers")
struct DiscoveryTableFreshnessPolicyTests {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    @Test("While the catalog is still being written and the previous table is young, passive callers keep it")
    func movingAndYoung() {
        #expect(DiscoveryTableFreshnessPolicy.mayUsePrevious(changedAt: now.addingTimeInterval(-0.5), now: now, previousAge: 10))
        #expect(DiscoveryTableFreshnessPolicy.mayUsePrevious(changedAt: now, now: now, previousAge: 0))
    }

    @Test("Quiet for the debounce, an old previous table, an unknown or future change time: the current table")
    func otherwiseCurrent() {
        let quiet = DiscoveryTableFreshnessPolicy.quietInterval
        let maximum = DiscoveryTableFreshnessPolicy.maximumAge
        #expect(!DiscoveryTableFreshnessPolicy.mayUsePrevious(changedAt: now.addingTimeInterval(-quiet), now: now, previousAge: 1))
        #expect(!DiscoveryTableFreshnessPolicy.mayUsePrevious(changedAt: now.addingTimeInterval(-600), now: now, previousAge: 1))
        #expect(!DiscoveryTableFreshnessPolicy.mayUsePrevious(changedAt: now, now: now, previousAge: maximum))
        #expect(!DiscoveryTableFreshnessPolicy.mayUsePrevious(changedAt: nil, now: now, previousAge: 1))
        #expect(!DiscoveryTableFreshnessPolicy.mayUsePrevious(changedAt: now.addingTimeInterval(5), now: now, previousAge: 1))
        #expect(!DiscoveryTableFreshnessPolicy.mayUsePrevious(changedAt: now, now: now, previousAge: -1))
    }

    @Test("The bounds are Home's own refresh bounds")
    func bounds() {
        #expect(DiscoveryTableFreshnessPolicy.quietInterval == LibraryDerivedRefreshPolicy.debounce)
        #expect(DiscoveryTableFreshnessPolicy.maximumAge == LibraryDerivedRefreshPolicy.scanningMinimumInterval)
    }
}
