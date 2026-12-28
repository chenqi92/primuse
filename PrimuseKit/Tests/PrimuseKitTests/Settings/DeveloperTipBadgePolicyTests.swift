import Foundation
import Testing
@testable import PrimuseKit

@Suite("Developer tip badge policy")
struct DeveloperTipBadgePolicyTests {
    @Test("Single real production purchase unlocks matching tier and lower badges")
    func singleTierDirectUnlocks() {
        var s = DeveloperTipBadgeLedger()
        let r1 = s.recordVerifiedTransaction(
            id: 1, productID: DeveloperTipTier.small.rawValue,
            purchasedAt: 1_700_000_001, isProductionEnvironment: true, isRevoked: false
        )
        #expect(r1.changed)
        #expect(r1.newlyUnlocked == [.firstNote])
        #expect(s.unlockedBadges == [.firstNote])

        var m = DeveloperTipBadgeLedger()
        let r2 = m.recordVerifiedTransaction(
            id: 2, productID: DeveloperTipTier.medium.rawValue,
            purchasedAt: 1_700_000_002, isProductionEnvironment: true, isRevoked: false
        )
        #expect(r2.newlyUnlocked == [.firstNote, .resonance])

        var l = DeveloperTipBadgeLedger()
        let r3 = l.recordVerifiedTransaction(
            id: 3, productID: DeveloperTipTier.large.rawValue,
            purchasedAt: 1_700_000_003, isProductionEnvironment: true, isRevoked: false
        )
        #expect(r3.newlyUnlocked == [.firstNote, .resonance, .goldenVinyl])

        var xl = DeveloperTipBadgeLedger()
        let r4 = xl.recordVerifiedTransaction(
            id: 4, productID: DeveloperTipTier.extraLarge.rawValue,
            purchasedAt: 1_700_000_004, isProductionEnvironment: true, isRevoked: false
        )
        #expect(r4.newlyUnlocked == DeveloperTipBadge.allCases)
        #expect(xl.highestUnlockedBadge == .masterStudio)
        #expect(xl.nextTargetBadge == nil)
    }

    @Test("TestFlight and sandbox virtual payments never award badges")
    func sandboxAndTestFlightExcluded() {
        var ledger = DeveloperTipBadgeLedger()
        for (idx, tier) in DeveloperTipTier.allCases.enumerated() {
            let outcome = ledger.recordVerifiedTransaction(
                id: UInt64(100 + idx),
                productID: tier.rawValue,
                purchasedAt: 1_700_000_100 + Int64(idx),
                isProductionEnvironment: false,
                isRevoked: false
            )
            #expect(!outcome.changed)
            #expect(outcome.newlyUnlocked.isEmpty)
        }
        #expect(ledger.totalUnits == 0)
        #expect(ledger.unlockedBadges.isEmpty)
        #expect(ledger.records.isEmpty)
    }

    @Test("Cross-device CRDT merge accumulates Mac and iOS tips without double counting")
    func crossDeviceAccumulationAndIdempotency() {
        var mac = DeveloperTipBadgeLedger()
        _ = mac.recordVerifiedTransaction(
            id: 1001, productID: DeveloperTipTier.large.rawValue,
            purchasedAt: 1_700_001_000, isProductionEnvironment: true, isRevoked: false
        )
        #expect(mac.totalUnits == 5)
        #expect(!mac.isUnlocked(.masterStudio))

        var ios = DeveloperTipBadgeLedger()
        _ = ios.recordVerifiedTransaction(
            id: 2002, productID: DeveloperTipTier.large.rawValue,
            purchasedAt: 1_700_002_000, isProductionEnvironment: true, isRevoked: false
        )
        #expect(ios.totalUnits == 5)

        let mergedOnIOS = DeveloperTipBadgeLedger.merge(ios, mac)
        #expect(mergedOnIOS.localChanged)
        #expect(mergedOnIOS.needsCloudPush)
        #expect(mergedOnIOS.merged.totalUnits == 10)
        #expect(mergedOnIOS.merged.isUnlocked(.masterStudio))

        // Re-merging identical snapshot is idempotent and never double-counts.
        let again = DeveloperTipBadgeLedger.merge(mergedOnIOS.merged, mergedOnIOS.merged)
        #expect(!again.localChanged)
        #expect(!again.needsCloudPush)
        #expect(again.merged.totalUnits == 10)
    }

    @Test("Revocation tombstones remove refunded tips and prevent resurrection on merge")
    func revocationTombstonePropagates() {
        var deviceA = DeveloperTipBadgeLedger()
        _ = deviceA.recordVerifiedTransaction(
            id: 500, productID: DeveloperTipTier.large.rawValue,
            purchasedAt: 1_700_000_500, isProductionEnvironment: true, isRevoked: false
        )
        var deviceB = deviceA
        let revoked = deviceB.recordVerifiedTransaction(
            id: 500, productID: DeveloperTipTier.large.rawValue,
            purchasedAt: 1_700_000_500, isProductionEnvironment: true, isRevoked: true
        )
        #expect(revoked.changed)
        #expect(deviceB.totalUnits == 0)

        let merged = DeveloperTipBadgeLedger.merge(deviceA, deviceB)
        #expect(merged.localChanged)
        #expect(merged.merged.totalUnits == 0)
        #expect(merged.merged.unlockedBadges.isEmpty)
        #expect(merged.merged.revokedTransactionIDs.contains(500))
    }

    @Test("Deterministic JSON round-trip preserves records, revocations, and archived units")
    func jsonRoundTrip() throws {
        var ledger = DeveloperTipBadgeLedger(archivedUnits: 2)
        _ = ledger.recordVerifiedTransaction(
            id: 42, productID: DeveloperTipTier.medium.rawValue,
            purchasedAt: 1_700_000_042, isProductionEnvironment: true, isRevoked: false
        )
        _ = ledger.recordVerifiedTransaction(
            id: 99, productID: DeveloperTipTier.small.rawValue,
            purchasedAt: 1_700_000_099, isProductionEnvironment: true, isRevoked: true
        )
        let data = try #require(ledger.encoded())
        let decoded = try #require(DeveloperTipBadgeLedger.decode(data))
        #expect(decoded == ledger)
        #expect(decoded.totalUnits == 5)
        #expect(decoded.unlockedBadges == [.firstNote, .resonance, .goldenVinyl])
    }
}
