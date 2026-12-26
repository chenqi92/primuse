import Foundation

/// Pure recovery decision for `InPlaceFileRewrite.restorePending`.
///
/// Safety invariants:
/// - Unreachable or unreadable targets (`observed == nil` or missing modified
///   date when comparing against a recorded date) never delete the backup.
/// - When no failure-time snapshot was captured (`damagedSize == nil`, e.g. an
///   external volume disconnected mid-write), the backup is dropped only when
///   the live target's SHA-256 equals `originalSHA256`. Otherwise the target is
///   restored only when demonstrably damaged or matching the interrupted write,
///   and ambiguous non-empty targets keep both the target and the backup.
public enum InPlaceFileRewriteRestorePolicy {
    public struct RecordedState: Sendable, Equatable {
        public let originalSHA256: String
        public let damagedSize: Int64?
        public let damagedModified: Date?
        public let attemptedWriteSHA256: String?
        public let attemptedWritePrefixSHA256: String?
        public let attemptedWritePrefixByteCount: Int?
        public let damagedSHA256: String?

        public init(
            originalSHA256: String,
            damagedSize: Int64?,
            damagedModified: Date?,
            attemptedWriteSHA256: String? = nil,
            attemptedWritePrefixSHA256: String? = nil,
            attemptedWritePrefixByteCount: Int? = nil,
            damagedSHA256: String? = nil
        ) {
            self.originalSHA256 = originalSHA256
            self.damagedSize = damagedSize
            self.damagedModified = damagedModified
            self.attemptedWriteSHA256 = attemptedWriteSHA256
            self.attemptedWritePrefixSHA256 = attemptedWritePrefixSHA256
            self.attemptedWritePrefixByteCount = attemptedWritePrefixByteCount
            self.damagedSHA256 = damagedSHA256
        }
    }

    public struct ObservedTarget: Sendable, Equatable {
        public let size: Int64
        public let modified: Date?

        public init(size: Int64, modified: Date?) {
            self.size = size
            self.modified = modified
        }
    }

    public enum Decision: Sendable, Equatable {
        case restoreFromBackup
        case dropBackup
        case keepBackupForRetry
    }

    public static func decide(
        recorded: RecordedState,
        observed: ObservedTarget?,
        readTargetSHA256: () -> String?,
        readTargetPrefixSHA256: (Int) -> String? = { _ in nil }
    ) -> Decision {
        guard let observed else {
            return .keepBackupForRetry
        }

        if let damagedSize = recorded.damagedSize {
            if let damagedModified = recorded.damagedModified {
                guard let observedModified = observed.modified else {
                    return .keepBackupForRetry
                }
                if observed.size == damagedSize && sameDate(observedModified, damagedModified) {
                    return .restoreFromBackup
                }
            } else if observed.size == damagedSize && observed.modified == nil {
                return .restoreFromBackup
            }
        }

        guard let currentSHA256 = readTargetSHA256() else {
            return .keepBackupForRetry
        }
        if currentSHA256 == recorded.originalSHA256 {
            return .dropBackup
        }
        if observed.size == 0 {
            return .restoreFromBackup
        }
        if let damagedSHA256 = recorded.damagedSHA256,
           currentSHA256 == damagedSHA256 {
            return .restoreFromBackup
        }
        if let attemptedWriteSHA256 = recorded.attemptedWriteSHA256,
           currentSHA256 == attemptedWriteSHA256 {
            return .restoreFromBackup
        }
        if let prefixSHA256 = recorded.attemptedWritePrefixSHA256,
           let prefixByteCount = recorded.attemptedWritePrefixByteCount,
           prefixByteCount > 0,
           observed.size >= Int64(prefixByteCount),
           readTargetPrefixSHA256(prefixByteCount) == prefixSHA256 {
            return .restoreFromBackup
        }
        if let damagedSize = recorded.damagedSize,
           recorded.damagedModified != nil,
           observed.modified != nil {
            if observed.size != damagedSize {
                return .dropBackup
            }
            if recorded.damagedSHA256 == nil,
               recorded.attemptedWriteSHA256 == nil,
               recorded.attemptedWritePrefixSHA256 == nil {
                return .dropBackup
            }
        }
        return .keepBackupForRetry
    }

    private static func sameDate(_ lhs: Date, _ rhs: Date) -> Bool {
        abs(lhs.timeIntervalSince(rhs)) < 0.001
    }
}
