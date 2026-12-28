import Foundation

public enum DeveloperTipTier: String, Codable, CaseIterable, Sendable {
    case small = "com.welape.yuanyin.tip.small"
    case medium = "com.welape.yuanyin.tip.medium"
    case large = "com.welape.yuanyin.tip.large"
    case extraLarge = "com.welape.yuanyin.tip.xlarge"

    public var badge: DeveloperTipBadge {
        switch self {
        case .small: .firstNote
        case .medium: .resonance
        case .large: .goldenVinyl
        case .extraLarge: .masterStudio
        }
    }
}

public enum DeveloperTipBadge: String, Codable, CaseIterable, Identifiable, Sendable {
    case firstNote
    case resonance
    case goldenVinyl
    case masterStudio

    public var id: String { rawValue }

    public var localizationKey: String {
        switch self {
        case .firstNote: "developer_tip_badge_first_note"
        case .resonance: "developer_tip_badge_resonance"
        case .goldenVinyl: "developer_tip_badge_golden_vinyl"
        case .masterStudio: "developer_tip_badge_master_studio"
        }
    }
}

public struct DeveloperTipAmount: Codable, Equatable, Sendable {
    public let price: Decimal
    public let currency: String

    public init?(price: Decimal?, currency: String?) {
        guard let price, price >= 0, !price.isNaN,
              let currency, currency.utf8.count == 3,
              currency.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }) else { return nil }
        self.price = price
        self.currency = currency.uppercased()
    }
}

public struct DeveloperTipStats: Equatable, Sendable {
    public private(set) var count = 0
    public private(set) var amounts: [String: Decimal] = [:]
    public private(set) var missingPrices = 0

    public var stage: Int {
        switch count {
        case 0: 0
        case 1...2: 1
        case 3...4: 2
        case 5...9: 3
        default: 4
        }
    }

    fileprivate mutating func add(_ amount: DeveloperTipAmount?) {
        count += 1
        if let amount {
            amounts[amount.currency, default: 0] += amount.price
        } else {
            missingPrices += 1
        }
    }
}

public struct DeveloperTipSummary: Equatable, Sendable {
    public private(set) var total = DeveloperTipStats()
    public private(set) var latestBadge: DeveloperTipBadge?
    private var byBadge: [DeveloperTipBadge: DeveloperTipStats] = [:]

    public subscript(badge: DeveloperTipBadge) -> DeveloperTipStats {
        byBadge[badge] ?? DeveloperTipStats()
    }

    public var earned: [DeveloperTipBadge] {
        DeveloperTipBadge.allCases.filter { byBadge[$0] != nil }
    }

    fileprivate init(records: Dictionary<UInt64, DeveloperTipContributionRecord>.Values) {
        var latest: (Int64, UInt64)?
        for record in records {
            guard let badge = DeveloperTipTier(rawValue: record.productID)?.badge else { continue }
            byBadge[badge, default: DeveloperTipStats()].add(record.amount)
            total.add(record.amount)
            let key = (record.purchasedAt, record.transactionID)
            if latest.map({ $0 < key }) ?? true {
                latest = key
                latestBadge = badge
            }
        }
    }
}

public struct DeveloperTipContributionRecord: Codable, Equatable, Sendable {
    public let transactionID: UInt64
    public let productID: String
    public let purchasedAt: Int64
    public let amount: DeveloperTipAmount?

    // 同一笔交易可能先从旧设备同步，稍后才由 StoreKit 补齐原价。合并顺序不应影响结果。
    fileprivate func preferred(over other: Self) -> Self {
        if (amount != nil) != (other.amount != nil) { return amount != nil ? self : other }
        let lhs = (purchasedAt, productID, amount?.currency ?? "", amount?.price ?? 0)
        let rhs = (other.purchasedAt, other.productID, other.amount?.currency ?? "", other.amount?.price ?? 0)
        return lhs < rhs ? self : other
    }
}

public struct DeveloperTipBadgeLedger: Codable, Equatable, Sendable {
    public static let localStorageKey = "primuse.developerTips.badgeLedger.local.v1"
    public static let cloudStorageKey = "primuse.developerTips.badgeLedger.cloud.v1"
    public static let maximumCloudRecords = 512

    public private(set) var records: [UInt64: DeveloperTipContributionRecord] = [:]
    public private(set) var revokedTransactionIDs: Set<UInt64> = []
    // 旧版只保留了部分历史的加权分数，无法反推档位、次数或实付金额。保留用于兼容旧设备。
    private var archivedUnits = 0

    public init() {}

    public var summary: DeveloperTipSummary { DeveloperTipSummary(records: records.values) }

    private enum CodingKeys: String, CodingKey {
        case records, revokedTransactionIDs, archivedUnits
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rows = try container.decodeIfPresent([DeveloperTipContributionRecord].self, forKey: .records) ?? []
        revokedTransactionIDs = try container.decodeIfPresent(Set<UInt64>.self, forKey: .revokedTransactionIDs) ?? []
        archivedUnits = try container.decodeIfPresent(Int.self, forKey: .archivedUnits) ?? 0
        for row in rows where !revokedTransactionIDs.contains(row.transactionID) {
            guard DeveloperTipTier(rawValue: row.productID) != nil else { continue }
            insert(row)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(orderedRecords, forKey: .records)
        try container.encode(revokedTransactionIDs.sorted(), forKey: .revokedTransactionIDs)
        try container.encode(archivedUnits, forKey: .archivedUnits)
    }

    private var orderedRecords: [DeveloperTipContributionRecord] {
        records.values.sorted { ($0.purchasedAt, $0.transactionID) < ($1.purchasedAt, $1.transactionID) }
    }

    @discardableResult
    private mutating func insert(_ record: DeveloperTipContributionRecord) -> Bool {
        let id = record.transactionID
        if let existing = records[id], record.preferred(over: existing) == existing { return false }
        records[id] = record
        return true
    }

    @discardableResult
    public mutating func recordVerifiedTransaction(
        id: UInt64,
        productID: String,
        purchasedAt: Int64,
        isProductionEnvironment: Bool,
        isRevoked: Bool,
        amount: DeveloperTipAmount? = nil
    ) -> Bool {
        guard isProductionEnvironment, DeveloperTipTier(rawValue: productID) != nil else { return false }
        if isRevoked {
            records.removeValue(forKey: id)
            return revokedTransactionIDs.insert(id).inserted
        }
        guard !revokedTransactionIDs.contains(id) else { return false }
        return insert(DeveloperTipContributionRecord(
            transactionID: id, productID: productID, purchasedAt: purchasedAt, amount: amount
        ))
    }

    // 仅限制 KVS 快照。保留本地交易 ID，使重放完整历史和撤销较早的交易都能精确对账。
    public var cloudSnapshot: Self {
        guard records.count > Self.maximumCloudRecords else { return self }
        var snapshot = self
        snapshot.records = Dictionary(uniqueKeysWithValues: orderedRecords.suffix(Self.maximumCloudRecords).map {
            ($0.transactionID, $0)
        })
        return snapshot
    }

    public func merging(_ other: Self) -> Self {
        var result = self
        result.archivedUnits = max(archivedUnits, other.archivedUnits)
        result.revokedTransactionIDs.formUnion(other.revokedTransactionIDs)
        for id in result.revokedTransactionIDs { result.records.removeValue(forKey: id) }
        for row in other.records.values where !result.revokedTransactionIDs.contains(row.transactionID) {
            result.insert(row)
        }
        return result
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
