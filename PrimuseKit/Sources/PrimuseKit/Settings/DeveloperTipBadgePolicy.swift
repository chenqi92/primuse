import Foundation

/// StoreKit consumable product identifiers for voluntary developer tips.
/// Product IDs not yet configured/approved in App Store Connect are silently
/// omitted by `Product.products(for:)` and appear automatically once added.
public enum DeveloperTipTier: String, Codable, CaseIterable, Sendable {
    case small = "com.welape.yuanyin.tip.small"
    case medium = "com.welape.yuanyin.tip.medium"
    case large = "com.welape.yuanyin.tip.large"
    case extraLarge = "com.welape.yuanyin.tip.xlarge"

    /// Currency-agnostic canonical support weight used for cross-storefront,
    /// cross-device badge accumulation.
    public var badgeUnits: Int {
        switch self {
        case .small: 1
        case .medium: 3
        case .large: 5
        case .extraLarge: 10
        }
    }
}

/// Four commemorative supporter badges unlocked cumulatively by real App Store tips.
public enum DeveloperTipBadge: String, Codable, CaseIterable, Identifiable, Sendable {
    case firstNote
    case resonance
    case goldenVinyl
    case masterStudio

    public var id: String { rawValue }

    public var requiredUnits: Int {
        switch self {
        case .firstNote: 1
        case .resonance: 3
        case .goldenVinyl: 5
        case .masterStudio: 10
        }
    }

    public var localizationKey: String {
        switch self {
        case .firstNote: "developer_tip_badge_first_note"
        case .resonance: "developer_tip_badge_resonance"
        case .goldenVinyl: "developer_tip_badge_golden_vinyl"
        case .masterStudio: "developer_tip_badge_master_studio"
        }
    }
}

/// Verified real App Store production tip recorded for cumulative badge progress.
public struct DeveloperTipContributionRecord: Codable, Equatable, Hashable, Sendable {
    public let transactionID: UInt64
    public let productID: String
    /// Unix epoch seconds (`Int64(purchaseDate.timeIntervalSince1970)`).
    public let purchasedAt: Int64

    public init(transactionID: UInt64, productID: String, purchasedAt: Int64) {
        self.transactionID = transactionID
        self.productID = productID
        self.purchasedAt = purchasedAt
    }
}

/// Conflict-free set-union ledger keyed by Apple StoreKit `transaction.id` (`UInt64`).
/// Synced across devices via `CloudKVSSync.registerMerging` so tips on macOS, iOS,
/// iPadOS, and tvOS accumulate reliably without double-counting or currency mismatch.
public struct DeveloperTipBadgeLedger: Codable, Equatable, Sendable {
    public static let localStorageKey = "primuse.developerTips.badgeLedger.local.v1"
    public static let cloudStorageKey = "primuse.developerTips.badgeLedger.cloud.v1"
    public static let maximumRetainedRecords = 512

    public private(set) var records: [UInt64: DeveloperTipContributionRecord]
    public private(set) var revokedTransactionIDs: Set<UInt64>
    /// Preserves cumulative units of any records trimmed beyond `maximumRetainedRecords`.
    public private(set) var archivedUnits: Int

    public init(
        records: [UInt64: DeveloperTipContributionRecord] = [:],
        revokedTransactionIDs: Set<UInt64> = [],
        archivedUnits: Int = 0
    ) {
        self.records = records
        self.revokedTransactionIDs = revokedTransactionIDs
        self.archivedUnits = max(0, archivedUnits)
    }

    private enum CodingKeys: String, CodingKey {
        case records
        case revokedTransactionIDs
        case archivedUnits
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedRecords = (try? container.decodeIfPresent([DeveloperTipContributionRecord].self, forKey: .records)) ?? []
        var map: [UInt64: DeveloperTipContributionRecord] = [:]
        for rec in decodedRecords where DeveloperTipTier(rawValue: rec.productID) != nil {
            map[rec.transactionID] = rec
        }
        let revoked = Set((try? container.decodeIfPresent([UInt64].self, forKey: .revokedTransactionIDs)) ?? [])
        for id in revoked {
            map.removeValue(forKey: id)
        }
        self.records = map
        self.revokedTransactionIDs = revoked
        self.archivedUnits = max(0, (try? container.decodeIfPresent(Int.self, forKey: .archivedUnits)) ?? 0)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        let sortedRecords = records.values.sorted {
            if $0.purchasedAt != $1.purchasedAt { return $0.purchasedAt < $1.purchasedAt }
            return $0.transactionID < $1.transactionID
        }
        try container.encode(sortedRecords, forKey: .records)
        try container.encode(revokedTransactionIDs.sorted(), forKey: .revokedTransactionIDs)
        try container.encode(archivedUnits, forKey: .archivedUnits)
    }

    /// Only verified App Store production purchases (never TestFlight or Xcode sandbox) qualify.
    public static func qualifiesForBadge(
        isProductionEnvironment: Bool,
        isRevoked: Bool,
        tier: DeveloperTipTier?
    ) -> Bool {
        isProductionEnvironment && !isRevoked && tier != nil
    }

    public var totalUnits: Int {
        archivedUnits + records.values.reduce(0) { partial, record in
            partial + (DeveloperTipTier(rawValue: record.productID)?.badgeUnits ?? 0)
        }
    }

    public var unlockedBadges: Set<DeveloperTipBadge> {
        let total = totalUnits
        return Set(DeveloperTipBadge.allCases.filter { total >= $0.requiredUnits })
    }

    public func isUnlocked(_ badge: DeveloperTipBadge) -> Bool {
        totalUnits >= badge.requiredUnits
    }

    public var highestUnlockedBadge: DeveloperTipBadge? {
        DeveloperTipBadge.allCases.last { isUnlocked($0) }
    }

    public var nextTargetBadge: DeveloperTipBadge? {
        DeveloperTipBadge.allCases.first { !isUnlocked($0) }
    }

    @discardableResult
    public mutating func recordVerifiedTransaction(
        id: UInt64,
        productID: String,
        purchasedAt: Int64,
        isProductionEnvironment: Bool,
        isRevoked: Bool
    ) -> (changed: Bool, newlyUnlocked: [DeveloperTipBadge]) {
        let previousUnlocked = unlockedBadges
        if isRevoked {
            let removedRecord = records.removeValue(forKey: id) != nil
            let insertedRevocation = revokedTransactionIDs.insert(id).inserted
            return (removedRecord || insertedRevocation, [])
        }
        let tier = DeveloperTipTier(rawValue: productID)
        guard Self.qualifiesForBadge(
            isProductionEnvironment: isProductionEnvironment,
            isRevoked: false,
            tier: tier
        ), !revokedTransactionIDs.contains(id), records[id] == nil else {
            return (false, [])
        }
        records[id] = DeveloperTipContributionRecord(
            transactionID: id,
            productID: productID,
            purchasedAt: purchasedAt
        )
        trimIfNeeded()
        let newlyUnlocked = DeveloperTipBadge.allCases.filter {
            !previousUnlocked.contains($0) && isUnlocked($0)
        }
        return (true, newlyUnlocked)
    }

    public static func merge(
        _ local: Self,
        _ remote: Self
    ) -> (merged: Self, localChanged: Bool, needsCloudPush: Bool) {
        let mergedRevoked = local.revokedTransactionIDs.union(remote.revokedTransactionIDs)
        var mergedRecords = local.records
        for (id, record) in remote.records where !mergedRevoked.contains(id) {
            if mergedRecords[id] == nil {
                mergedRecords[id] = record
            }
        }
        for id in mergedRevoked {
            mergedRecords.removeValue(forKey: id)
        }
        var merged = DeveloperTipBadgeLedger(
            records: mergedRecords,
            revokedTransactionIDs: mergedRevoked,
            archivedUnits: max(local.archivedUnits, remote.archivedUnits)
        )
        merged.trimIfNeeded()
        return (
            merged: merged,
            localChanged: merged != local,
            needsCloudPush: merged != remote
        )
    }

    private mutating func trimIfNeeded() {
        guard records.count > Self.maximumRetainedRecords else { return }
        let ordered = records.values.sorted {
            if $0.purchasedAt != $1.purchasedAt { return $0.purchasedAt < $1.purchasedAt }
            return $0.transactionID < $1.transactionID
        }
        let excess = ordered.count - Self.maximumRetainedRecords
        for item in ordered.prefix(excess) {
            archivedUnits += DeveloperTipTier(rawValue: item.productID)?.badgeUnits ?? 0
            records.removeValue(forKey: item.transactionID)
        }
    }

    public func encoded() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(self)
    }

    public static func decode(_ data: Data?) -> Self? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}
