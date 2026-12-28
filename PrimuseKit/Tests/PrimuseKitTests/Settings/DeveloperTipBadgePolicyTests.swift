import Foundation
import Testing
@testable import PrimuseKit

@Suite("Developer tip badge policy")
struct DeveloperTipBadgePolicyTests {
    @discardableResult
    private func add(
        _ id: UInt64, _ tier: DeveloperTipTier, to ledger: inout DeveloperTipBadgeLedger,
        price: Decimal? = nil, currency: String? = "CNY", revoked: Bool = false, production: Bool = true
    ) -> Bool {
        ledger.recordVerifiedTransaction(
            id: id, productID: tier.rawValue, purchasedAt: 1_700_000_000 + Int64(id),
            isProductionEnvironment: production, isRevoked: revoked,
            amount: DeveloperTipAmount(price: price, currency: currency)
        )
    }

    @Test("Only the purchased badge progresses, at 1, 3, 5 and 10 tips")
    func independentStages() {
        var ledger = DeveloperTipBadgeLedger()
        #expect(ledger.summary.earned.isEmpty)
        add(30, .extraLarge, to: &ledger, price: 68)
        #expect(ledger.summary.earned == [.masterStudio])
        for (index, stage) in [1, 1, 2, 2, 3, 3, 3, 3, 3, 4, 4].enumerated() {
            add(UInt64(index), .small, to: &ledger, price: 6)
            let summary = ledger.summary
            #expect(summary[.firstNote].stage == stage)
            #expect(summary[.masterStudio].stage == 1)
            #expect(summary[.resonance].stage == 0)
            #expect(summary[.goldenVinyl].stage == 0)
            #expect(summary.latestBadge == .masterStudio)
        }
        #expect(ledger.summary.total.count == 12)
        #expect(ledger.summary.total.amounts == ["CNY": 134])
    }

    @Test("Amounts reflect each purchase and keep currencies separate")
    func purchasePrices() {
        var ledger = DeveloperTipBadgeLedger()
        add(1, .medium, to: &ledger, price: 18)
        add(2, .medium, to: &ledger, price: 15)
        add(3, .medium, to: &ledger, price: Decimal(299) / 100, currency: "usd")
        add(4, .large, to: &ledger, price: Decimal(499) / 100, currency: "USD")
        add(5, .large, to: &ledger, price: 30, currency: nil)
        let summary = ledger.summary
        #expect(summary[.resonance].amounts == ["CNY": 33, "USD": Decimal(299) / 100])
        #expect(summary[.goldenVinyl].count == 2)
        #expect(summary[.goldenVinyl].missingPrices == 1)
        #expect(summary.total.amounts == ["CNY": 33, "USD": Decimal(798) / 100])
        #expect(summary.total.count == 5)
        #expect(summary.total.missingPrices == 1)
    }

    @Test("Legacy transactions are counted once and enriched in either merge direction")
    func legacyHistory() throws {
        let data = Data("""
        {"archivedUnits":8,"records":[{"transactionID":42,"productID":"com.welape.yuanyin.tip.medium","purchasedAt":1700000042}],"revokedTransactionIDs":[]}
        """.utf8)
        let legacy = try #require(DeveloperTipBadgeLedger.decode(data))
        #expect(legacy.summary.earned == [.resonance])
        #expect(legacy.summary.total.count == 1)
        #expect(legacy.summary.total.missingPrices == 1)
        #expect(legacy.summary.total.amounts.isEmpty)
        var updated = legacy
        #expect(add(42, .medium, to: &updated, price: 18))
        #expect(!add(42, .medium, to: &updated))
        #expect(!add(42, .medium, to: &updated, price: 18))
        #expect(updated.summary.total.count == 1)
        #expect(updated.summary.total.amounts == ["CNY": 18])
        #expect(updated.summary.total.missingPrices == 0)
        #expect(legacy.merging(updated) == updated)
        #expect(updated.merging(legacy) == updated)
        #expect(DeveloperTipBadgeLedger.decode(updated.encoded()) == updated)
    }

    @Test("Sandbox payments and revocations have no effect")
    func sandboxExcluded() {
        var ledger = DeveloperTipBadgeLedger()
        for (index, tier) in DeveloperTipTier.allCases.enumerated() {
            #expect(!add(UInt64(index), tier, to: &ledger, price: 10, production: false))
        }
        #expect(ledger.summary.earned.isEmpty)
        add(1, .small, to: &ledger, price: 6)
        #expect(!add(1, .small, to: &ledger, revoked: true, production: false))
        #expect(ledger.summary.total.count == 1)
        #expect(ledger.revokedTransactionIDs.isEmpty)
    }

    @Test("Concurrent purchases and refunds converge across devices")
    func mergeAndRefund() {
        var mac = DeveloperTipBadgeLedger()
        add(1, .large, to: &mac, price: 30)
        var phone = mac
        add(2, .large, to: &mac, price: 30)
        add(3, .large, to: &phone, price: 29)
        add(4, .small, to: &phone, price: 6)
        let all = phone.merging(mac)
        #expect(all == mac.merging(phone))
        #expect(all.summary[.goldenVinyl].stage == 2)
        #expect(all.summary.total.count == 4)
        #expect(all.summary.total.amounts == ["CNY": 95])
        add(1, .large, to: &mac, revoked: true)
        #expect(!add(1, .large, to: &mac, price: 30))
        let refunded = mac.merging(all)
        #expect(refunded.summary[.goldenVinyl].stage == 1)
        #expect(refunded.summary[.goldenVinyl].amounts == ["CNY": 59])
        #expect(refunded.summary.total.amounts == ["CNY": 65])
        #expect(refunded.merging(phone) == refunded)
        #expect(DeveloperTipBadgeLedger.decode(refunded.encoded()) == refunded)
    }

    @Test("Cloud limits never turn old tips into points or duplicate historical transactions")
    func replayBeyondCloudLimit() {
        var ledger = DeveloperTipBadgeLedger()
        let limit = DeveloperTipBadgeLedger.maximumCloudRecords
        for i in 0...limit { add(UInt64(i), .small, to: &ledger, price: 6) }
        let snapshot = ledger.cloudSnapshot
        #expect(snapshot.records.count == limit)
        #expect(ledger.summary.total.count == limit + 1)
        #expect(ledger.merging(snapshot) == ledger)
        #expect(!add(0, .small, to: &ledger, price: 6))
        var second = snapshot
        add(0, .small, to: &second, revoked: true)
        let result = ledger.merging(second)
        #expect(result.summary.total.count == limit)
        #expect(result.summary.total.amounts == ["CNY": Decimal(limit * 6)])
    }
}
