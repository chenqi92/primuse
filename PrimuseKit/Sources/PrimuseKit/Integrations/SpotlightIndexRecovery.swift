import Foundation

public struct SpotlightIndexRecoveryRequest: Codable, Equatable, Sendable {
    public let revision: UUID
    public let allItems: Bool
    public let identifiers: Set<String>

    /// 系统点名要重建的条目都记成没确认写成；点了名、曲库里已经没有的，照要拿掉的算。
    public func markUnconfirmed(in contents: inout [String: String], isManagedIdentifier: (String) -> Bool) {
        let named = allItems ? Array(contents.keys) : identifiers.filter(isManagedIdentifier)
        for identifier in named { contents[identifier] = SpotlightIndexCheckpoint.unconfirmedSignature }
    }

    func reconcile(
        _ signatures: inout [String: String], stored: SpotlightIndexManifest,
        wanted: SpotlightIndexManifest, found: [String: String]?, isManagedIdentifier: (String) -> Bool
    ) {
        let resuming = stored.recoveryRevision == revision
        for id in wanted.signaturesByIdentifier.keys where allItems || identifiers.contains(id) {
            // An old item can already have the right version before the first batch.
            // Keep only versions this revision wrote and the query did not contradict.
            if !resuming || stored.signaturesByIdentifier[id] != signatures[id] {
                signatures[id] = SpotlightIndexCheckpoint.unconfirmedSignature
            }
        }

        // Missing from the library but still in Spotlight: include these keys in
        // the ordinary deletion plan, even if the previous manifest lost them.
        if allItems, let found {
            for id in found.keys where wanted.signaturesByIdentifier[id] == nil && isManagedIdentifier(id) {
                signatures[id] = SpotlightIndexCheckpoint.unconfirmedSignature
            }
        }
        for id in identifiers where wanted.signaturesByIdentifier[id] == nil && isManagedIdentifier(id) {
            if !resuming || found == nil || found?[id] != nil {
                signatures[id] = SpotlightIndexCheckpoint.unconfirmedSignature
            }
        }
    }
}

/// System requests are acknowledged only after this journal is durable. A
/// completed run may clear its own revision, never a newer request's work.
public final class SpotlightIndexRecoveryJournal: @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private var pending: SpotlightIndexRecoveryRequest?
    public let recoveredUnreadableState: Bool

    public init(url: URL) {
        self.url = url
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                pending = try JSONDecoder().decode(SpotlightIndexRecoveryRequest.self, from: Data(contentsOf: url))
                recoveredUnreadableState = false
            } catch {
                pending = SpotlightIndexRecoveryRequest(revision: UUID(), allItems: true, identifiers: [])
                recoveredUnreadableState = true
            }
        } else {
            pending = nil
            recoveredUnreadableState = false
        }
    }

    public var request: SpotlightIndexRecoveryRequest? { lock.withLock { pending } }

    @discardableResult
    public func record(identifiers: Set<String>?) throws -> SpotlightIndexRecoveryRequest {
        try lock.withLock {
            let allItems = pending?.allItems == true || identifiers == nil
            let next = SpotlightIndexRecoveryRequest(
                revision: UUID(), allItems: allItems,
                identifiers: (pending?.identifiers ?? []).union(identifiers ?? [])
            )
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: url, options: .atomic)
            pending = next
            return next
        }
    }

    @discardableResult
    public func complete(revision: UUID) throws -> Bool {
        try lock.withLock {
            guard let pending else { return true }
            guard pending.revision == revision else { return false }
            try FileManager.default.removeItem(at: url)
            self.pending = nil
            return true
        }
    }
}
