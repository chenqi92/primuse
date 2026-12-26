import Foundation
import PrimuseKit

extension CloudKVSSync {
    /// Posted when KVS hits `NSUbiquitousKeyValueStoreQuotaViolationChange` or
    /// refuses an oversized push that would breach Apple's 1 MB store limit.
    static let quotaViolationNotification = Notification.Name("primuse.cloudkvs.quotaViolation")

    /// Registers a callback invoked during quota-violation recovery to compact a
    /// large KVS document (e.g. trimming oldest entries) under tighter budgets.
    func registerQuotaTrimmer(key: String, trim: @escaping @MainActor () -> Void) {
        quotaTrimmers[key] = trim
    }

    /// Ensures writing `incomingValue` for `key` stays within Apple's 1 MB KVS
    /// limit BEFORE mutating `kvs`. Prunes only explicitly retired legacy keys
    /// first if needed (preserving unknown, cross-platform, and future-version
    /// keys); returns `false` if the projected store would still breach the hard
    /// limit so callers never poison the store into permanent quota violation.
    func ensureBudgetForWrite(key: String, incomingValue: Any?, in kvs: any CloudKeyValueStore) -> Bool {
        let incomingSize = CloudKVSBudgetPolicy.estimatedValueBytes(incomingValue)
        // Small scalar preferences (< 32 KB) skip full dictionary serialization on hot paths.
        guard incomingSize >= 32 * 1024 else { return true }
        func projectedBytes() -> Int {
            var projected = kvs.dictionaryRepresentation
            if let incomingValue {
                projected[key] = incomingValue
            } else {
                projected.removeValue(forKey: key)
            }
            return CloudKVSBudgetPolicy.estimatedBytes(of: projected)
        }
        if projectedBytes() <= CloudKVSBudgetPolicy.totalByteLimit { return true }

        let pruned = pruneRetiredKeys(in: kvs)
        let afterPrune = projectedBytes()
        if afterPrune <= CloudKVSBudgetPolicy.totalByteLimit {
            if pruned > 0 {
                plog("☁️ CloudKVS pruned \(pruned) retired key(s) before write key=\(key)")
            }
            return true
        }
        plog("⚠️ CloudKVS blocked oversized write key=\(key) estimatedStoreBytes=\(afterPrune) limit=\(CloudKVSBudgetPolicy.totalByteLimit)")
        recordQuotaViolation(rejectedKeys: [key])
        return false
    }

    /// Handles `NSUbiquitousKeyValueStoreQuotaViolationChange`: prunes only
    /// explicitly retired legacy keys, invokes registered trimmers largest-first
    /// if still over budget, and notifies observers without overwriting local
    /// `UserDefaults`.
    func handleQuotaViolation(rejectedKeys: [String]) {
        guard let kvs else { return }
        let pruned = pruneRetiredKeys(in: kvs)
        let values = kvs.dictionaryRepresentation
        let estimated = CloudKVSBudgetPolicy.estimatedBytes(of: values)
        var trimmedKeys: [String] = []
        if estimated > CloudKVSBudgetPolicy.safeAggregateByteBudget {
            let candidates = CloudKVSBudgetPolicy.trimOrder(
                for: values,
                trimmableKeys: Set(quotaTrimmers.keys),
                targetBytes: CloudKVSBudgetPolicy.safeAggregateByteBudget
            )
            for candidate in candidates {
                quotaTrimmers[candidate]?()
                trimmedKeys.append(candidate)
                if CloudKVSBudgetPolicy.estimatedBytes(of: kvs.dictionaryRepresentation)
                    <= CloudKVSBudgetPolicy.safeAggregateByteBudget {
                    break
                }
            }
        }
        plog("⚠️ CloudKVS quota violation: rejected=\(rejectedKeys.count) prunedRetired=\(pruned) trimmed=\(trimmedKeys.count) estimatedBytes=\(estimated)")
        recordQuotaViolation(rejectedKeys: rejectedKeys)
    }

    @discardableResult
    func pruneRetiredKeys(
        in kvs: any CloudKeyValueStore,
        retiredKeys: Set<String> = CloudKVSBudgetPolicy.retiredKeys
    ) -> Int {
        let retired = CloudKVSBudgetPolicy.prunableRetiredKeys(
            in: kvs.dictionaryRepresentation.keys,
            retiredKeys: retiredKeys,
            registeredKeys: Set(registrations.keys)
        )
        guard !retired.isEmpty else { return 0 }
        for key in retired {
            kvs.removeObject(forKey: key)
        }
        enqueueSystemKeyRemovals(retired)
        return retired.count
    }

    private func recordQuotaViolation(rejectedKeys: [String]) {
        lastQuotaViolationAt = Date()
        quotaViolationCount += 1
        NotificationCenter.default.post(
            name: Self.quotaViolationNotification,
            object: nil,
            userInfo: ["keys": rejectedKeys]
        )
    }
}
