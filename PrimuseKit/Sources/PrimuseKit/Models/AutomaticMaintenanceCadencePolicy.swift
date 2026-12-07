import Foundation

/// Keeps best-effort file maintenance from turning every scene transition
/// into a directory walk. Callers persist `lastCompletedAt` only after the
/// entire maintenance pass finishes successfully.
public enum AutomaticMaintenanceCadencePolicy {
    public static func isDue(
        lastCompletedAt: Date?,
        now: Date = Date(),
        minimumInterval: TimeInterval
    ) -> Bool {
        guard minimumInterval > 0 else { return true }
        guard let lastCompletedAt else { return true }

        let elapsed = now.timeIntervalSince(lastCompletedAt)
        if elapsed < 0 {
            // A large clock rollback should not park cleanup indefinitely.
            return abs(elapsed) >= minimumInterval
        }
        return elapsed >= minimumInterval
    }
}
