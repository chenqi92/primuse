import Foundation

/// A compact, deterministic description of one item managed by Primuse's
/// Core Spotlight index. The signature contains only fields exposed to
/// Spotlight, so unrelated library mutations do not cause redundant updates.
public struct SpotlightIndexRecord: Codable, Equatable, Sendable {
    public let identifier: String
    public let signature: String

    public init(identifier: String, signature: String) {
        self.identifier = identifier
        self.signature = signature
    }
}

/// The last library state successfully committed to Core Spotlight.
public struct SpotlightIndexManifest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let signaturesByIdentifier: [String: String]
    /// Only writes checkpointed for this system request can satisfy it on resume.
    public let recoveryRevision: UUID?

    public init(schemaVersion: Int, signaturesByIdentifier: [String: String], recoveryRevision: UUID? = nil) {
        self.schemaVersion = schemaVersion
        self.signaturesByIdentifier = signaturesByIdentifier
        self.recoveryRevision = recoveryRevision
    }
}

/// The minimal set of mutations needed to converge a Spotlight index with the
/// latest library snapshot. Upserts keep the order of the current records, so
/// the caller decides which items become searchable first.
public struct SpotlightIndexPlan: Equatable, Sendable {
    public let identifiersToUpsert: [String]
    public let identifiersToDelete: [String]
    public let requiresFullRebuild: Bool
    public let nextManifest: SpotlightIndexManifest

    public var isEmpty: Bool {
        identifiersToUpsert.isEmpty && identifiersToDelete.isEmpty
    }

    public init(
        identifiersToUpsert: [String],
        identifiersToDelete: [String],
        requiresFullRebuild: Bool,
        nextManifest: SpotlightIndexManifest
    ) {
        self.identifiersToUpsert = identifiersToUpsert
        self.identifiersToDelete = identifiersToDelete
        self.requiresFullRebuild = requiresFullRebuild
        self.nextManifest = nextManifest
    }
}

public enum SpotlightIndexPlanner {
    public static func makePlan(
        currentRecords: [SpotlightIndexRecord],
        previousManifest: SpotlightIndexManifest?,
        schemaVersion: Int,
        forceFullRebuild: Bool = false
    ) -> SpotlightIndexPlan {
        let (ordered, wanted) = snapshot(currentRecords, schemaVersion: schemaVersion, revision: nil)
        return changes(ordered, wanted: wanted, previousManifest: previousManifest, forceFullRebuild: forceFullRebuild)
    }

    public static func synchronizationPlan(
        currentRecords: [SpotlightIndexRecord], storedManifest: SpotlightIndexManifest?,
        schemaVersion: Int, forceFullRebuild: Bool, found: [String: String]?,
        rewriteHints: Set<String>, recovery: SpotlightIndexRecoveryRequest?,
        isManagedIdentifier: (String) -> Bool
    ) -> (previous: SpotlightIndexManifest?, plan: SpotlightIndexPlan) {
        let (ordered, wanted) = snapshot(currentRecords, schemaVersion: schemaVersion, revision: recovery?.revision)
        let previous = storedManifest.map {
            SpotlightIndexVerification.reconciledManifest(
                $0, wanted: wanted, found: found, rewriteHints: rewriteHints,
                recovery: recovery, isManagedIdentifier: isManagedIdentifier
            )
        }
        return (previous, changes(ordered, wanted: wanted, previousManifest: previous, forceFullRebuild: forceFullRebuild))
    }

    private static func snapshot(
        _ currentRecords: [SpotlightIndexRecord], schemaVersion: Int, revision: UUID?
    ) -> ([String], SpotlightIndexManifest) {
        var currentSignatures: [String: String] = [:]
        currentSignatures.reserveCapacity(currentRecords.count)
        var orderedIdentifiers: [String] = []
        orderedIdentifiers.reserveCapacity(currentRecords.count)
        for record in currentRecords {
            if currentSignatures.updateValue(record.signature, forKey: record.identifier) == nil {
                orderedIdentifiers.append(record.identifier)
            }
        }

        return (orderedIdentifiers, SpotlightIndexManifest(
            schemaVersion: schemaVersion, signaturesByIdentifier: currentSignatures, recoveryRevision: revision
        ))
    }

    private static func changes(
        _ orderedIdentifiers: [String], wanted nextManifest: SpotlightIndexManifest,
        previousManifest: SpotlightIndexManifest?, forceFullRebuild: Bool
    ) -> SpotlightIndexPlan {
        let currentSignatures = nextManifest.signaturesByIdentifier
        let requiresFullRebuild = forceFullRebuild
            || previousManifest?.schemaVersion != nextManifest.schemaVersion

        if requiresFullRebuild {
            return SpotlightIndexPlan(
                identifiersToUpsert: orderedIdentifiers,
                identifiersToDelete: [],
                requiresFullRebuild: true,
                nextManifest: nextManifest
            )
        }

        let previousSignatures = previousManifest?.signaturesByIdentifier ?? [:]
        let identifiersToUpsert = orderedIdentifiers.filter { identifier in
            previousSignatures[identifier] != currentSignatures[identifier]
        }
        let identifiersToDelete = previousSignatures.keys.filter {
            currentSignatures[$0] == nil
        }.sorted()

        return SpotlightIndexPlan(
            identifiersToUpsert: identifiersToUpsert,
            identifiersToDelete: identifiersToDelete,
            requiresFullRebuild: false,
            nextManifest: nextManifest
        )
    }
}

/// The manifest an interrupted synchronization leaves behind, so the next run
/// continues where this one stopped instead of rebuilding from nothing.
///
/// Pending writes stay unconfirmed until their batch commits. A committed
/// text-only version can resume at the thumbnail pass for the same request.
public struct SpotlightIndexCheckpoint: Equatable, Sendable {
    /// No real signature is empty, so an unconfirmed item never matches.
    public static let unconfirmedSignature = ""
    public static let textOnlySignatureSuffix = "~text"

    public let schemaVersion: Int
    private let recoveryRevision: UUID?
    public private(set) var signaturesByIdentifier: [String: String]

    public init(plan: SpotlightIndexPlan, previousManifest: SpotlightIndexManifest?) {
        var signatures = plan.requiresFullRebuild
            ? [:]
            : previousManifest?.signaturesByIdentifier ?? [:]
        recoveryRevision = plan.nextManifest.recoveryRevision
        let resuming = recoveryRevision != nil && recoveryRevision == previousManifest?.recoveryRevision
        for identifier in plan.identifiersToUpsert {
            if resuming, let signature = plan.nextManifest.signaturesByIdentifier[identifier],
               signatures[identifier] == signature + Self.textOnlySignatureSuffix { continue }
            signatures[identifier] = Self.unconfirmedSignature
        }
        for identifier in plan.identifiersToDelete {
            signatures[identifier] = Self.unconfirmedSignature
        }
        schemaVersion = plan.nextManifest.schemaVersion
        signaturesByIdentifier = signatures
    }

    public var manifest: SpotlightIndexManifest {
        SpotlightIndexManifest(
            schemaVersion: schemaVersion,
            signaturesByIdentifier: signaturesByIdentifier,
            recoveryRevision: recoveryRevision
        )
    }

    public func needsOnlyThumbnail(for identifier: String) -> Bool {
        signaturesByIdentifier[identifier]?.hasSuffix(Self.textOnlySignatureSuffix) == true
    }

    /// Records committed upserts. A signature other than the one the plan
    /// wants (an item indexed without its thumbnail, say) keeps it due for the
    /// next run.
    public mutating func confirmIndexed(_ signatures: [String: String]) {
        for (identifier, signature) in signatures {
            signaturesByIdentifier[identifier] = signature
        }
    }

    public mutating func confirmDeleted(_ identifiers: some Sequence<String>) {
        for identifier in identifiers {
            signaturesByIdentifier.removeValue(forKey: identifier)
        }
    }
}

/// Search availability and content freshness are independent: an old cover or
/// signature does not remove an item from search. Manifest-only counts are
/// estimates until a system query confirms visibility.
public struct SpotlightIndexCoverage: Equatable, Sendable {
    public let total: Int
    public let indexed: Int
    public let awaitingArtwork: Int
    public let awaitingUpdate: Int
    public let isVerified: Bool

    public init(total: Int, indexed: Int, awaitingArtwork: Int, awaitingUpdate: Int = 0, isVerified: Bool = false) {
        self.total = max(0, total)
        self.indexed = min(max(0, indexed), self.total)
        self.awaitingArtwork = min(max(0, awaitingArtwork), self.total - self.indexed)
        self.awaitingUpdate = min(max(0, awaitingUpdate), self.total - self.indexed - self.awaitingArtwork)
        self.isVerified = isVerified || self.total == 0
    }

    /// Confirmed by a query when `isVerified`; otherwise the current write estimate.
    public var searchable: Int { indexed + awaitingArtwork + awaitingUpdate }
    public var remaining: Int { total - searchable }
    public var isComplete: Bool { indexed == total && isVerified }
    public var fraction: Double { total > 0 ? Double(searchable) / Double(total) : 1 }

    /// - Parameters:
    ///   - wanted: the manifest the library wants (`SpotlightIndexPlan.nextManifest`).
    ///   - stored: what the index holds (the saved manifest or a checkpoint);
    ///     another schema version means the index is rebuilt and holds none.
    ///   - textOnlySuffix: what marks an item indexed without its cover.
    ///   - foundIdentifiers: identifiers returned by the system, if available.
    ///   - isVerified: false when identifiers include writes not yet queried.
    public static func measure(
        wanted: SpotlightIndexManifest,
        stored: SpotlightIndexManifest?,
        textOnlySuffix: String,
        foundIdentifiers: Set<String>? = nil,
        isVerified: Bool = true
    ) -> SpotlightIndexCoverage {
        let wantedSignatures = wanted.signaturesByIdentifier
        guard let stored, stored.schemaVersion == wanted.schemaVersion else {
            return SpotlightIndexCoverage(total: wantedSignatures.count, indexed: 0, awaitingArtwork: 0)
        }
        var indexed = 0
        var awaitingArtwork = 0
        var awaitingUpdate = 0
        for (identifier, signature) in wantedSignatures {
            let held = stored.signaturesByIdentifier[identifier] ?? ""
            if let foundIdentifiers {
                guard foundIdentifiers.contains(identifier) else { continue }
            } else if held.isEmpty {
                continue
            }
            if held == signature {
                indexed += 1
            } else if !textOnlySuffix.isEmpty, held == signature + textOnlySuffix {
                awaitingArtwork += 1
            } else {
                awaitingUpdate += 1
            }
        }
        return SpotlightIndexCoverage(
            total: wantedSignatures.count,
            indexed: indexed,
            awaitingArtwork: awaitingArtwork,
            awaitingUpdate: awaitingUpdate,
            isVerified: isVerified && foundIdentifiers != nil
        )
    }
}

/// 清单记着已经写进去、系统索引里却查不到的条目 (#346)。进度原来只拿 App 自己的清单算,
/// 系统那边丢了一部分时照样显示「都能搜到」。设置页打开时把 App 自己的条目从索引里查一遍,
/// 跟清单对上。
public enum SpotlightIndexVerification {
    public enum Outcome: Equatable, Sendable {
        case consistent
        case needsRewrite(missing: Set<String>, outdated: Set<String>)
        case unavailable

        public var identifiersToRewrite: Set<String> {
            if case let .needsRewrite(missing, outdated) = self { return missing.union(outdated) }
            return []
        }
    }

    public static func compare(
        manifest: SpotlightIndexManifest,
        found: [String: String]?
    ) -> Outcome {
        guard let found else { return .unavailable }
        var missing: Set<String> = []
        var outdated: Set<String> = []
        for (identifier, signature) in manifest.signaturesByIdentifier where !signature.isEmpty {
            guard let actual = found[identifier] else {
                missing.insert(identifier)
                continue
            }
            if actual != signature { outdated.insert(identifier) }
        }
        return missing.isEmpty && outdated.isEmpty ? .consistent : .needsRewrite(missing: missing, outdated: outdated)
    }

    /// Queries supersede local hints, but cannot prove that a requested rewrite
    /// was committed after the system asked for it.
    public static func reconciledManifest(
        _ stored: SpotlightIndexManifest,
        wanted: SpotlightIndexManifest,
        found: [String: String]?,
        rewriteHints: Set<String>,
        recovery: SpotlightIndexRecoveryRequest? = nil,
        isManagedIdentifier: (String) -> Bool = { _ in false }
    ) -> SpotlightIndexManifest {
        var signatures = stored.signaturesByIdentifier
        if let found {
            for identifier in wanted.signaturesByIdentifier.keys {
                signatures[identifier] = found[identifier] ?? SpotlightIndexCheckpoint.unconfirmedSignature
            }
        } else {
            for identifier in rewriteHints where signatures[identifier] != nil {
                signatures[identifier] = SpotlightIndexCheckpoint.unconfirmedSignature
            }
        }
        recovery?.reconcile(&signatures, stored: stored, wanted: wanted, found: found, isManagedIdentifier: isManagedIdentifier)
        return SpotlightIndexManifest(schemaVersion: stored.schemaVersion, signaturesByIdentifier: signatures,
                                      recoveryRevision: stored.recoveryRevision)
    }

    /// 查不到的条目改回未确认, 下一轮计划会重新写它们。清单里没有的标识不加进去。
    public static func manifest(
        _ manifest: SpotlightIndexManifest,
        markingUnconfirmed identifiers: Set<String>
    ) -> SpotlightIndexManifest {
        var signatures = manifest.signaturesByIdentifier
        for identifier in identifiers where signatures[identifier] != nil {
            signatures[identifier] = SpotlightIndexCheckpoint.unconfirmedSignature
        }
        return SpotlightIndexManifest(
            schemaVersion: manifest.schemaVersion,
            signaturesByIdentifier: signatures,
            recoveryRevision: manifest.recoveryRevision
        )
    }
}
