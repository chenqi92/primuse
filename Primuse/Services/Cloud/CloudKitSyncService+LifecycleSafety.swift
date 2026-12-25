import CloudKit
import Foundation
import PrimuseKit

extension CloudKitSyncService {
    /// Drains pending changes in BOTH the private `engine` and the Family Sharing
    /// `sharedEngine` before dropping fetch cursors so participant edits are never lost.
    func drainEnginesBeforeCatchUp() async -> Bool {
        guard let engine else { return false }
        let drained = (try? await sendChangesResolvingRecoverableFailures(using: engine)) ?? false
        guard self.engine === engine, drained, engine.state.pendingRecordZoneChanges.isEmpty else {
            plog("CloudKitSync: catch-up keeps the cursor — pending changes could not be drained first")
            return false
        }
        if let sharedEngine {
            let sharedDrained = (try? await sendChangesResolvingRecoverableFailures(using: sharedEngine)) ?? false
            guard self.sharedEngine === sharedEngine,
                  sharedDrained,
                  sharedEngine.state.pendingRecordZoneChanges.isEmpty else {
                plog("CloudKitSync: catch-up keeps the cursor — shared pending changes could not be drained first")
                return false
            }
        }
        return true
    }

    /// Clears all cross-account CloudKit & snapshot bookkeeping when signing out
    /// or switching iCloud accounts so pending saves and upload fingerprints from
    /// Account A cannot leak into or suppress Account B.
    func resetStateForAccountChange() {
        pendingUserLyricsMerges.removeAll()
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Self.deferredRecordChangesKey)
        defaults.removeObject(forKey: Self.rememberedFailedSavesKey)
        defaults.removeObject(forKey: Self.seededRecordTypesKey)
        #if !os(tvOS)
        defaults.removeObject(forKey: Self.motionCoverCatchUpPendingKey)
        MotionCoverStore.shared.forgetCloudVideos()
        #endif
        LibrarySnapshotSync.shared.resetForAccountChange()
    }
}
