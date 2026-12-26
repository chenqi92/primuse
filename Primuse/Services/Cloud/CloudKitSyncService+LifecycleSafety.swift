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
    ///
    /// - Parameter confirmed: false when the engine reported a sign-out while the account is still there
    ///   (`handleAccountChange` asks again). What this device queued while sync wasn't running is then kept for
    ///   the next start: the full upload that follows repeats every save, but not a deletion.
    func resetStateForAccountChange(confirmed: Bool) {
        pendingUserLyricsMerges.removeAll()
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Self.rememberedFailedSavesKey)
        defaults.removeObject(forKey: Self.seededRecordTypesKey)
        if confirmed {
            defaults.removeObject(forKey: Self.deferredRecordChangesKey)
            #if !os(tvOS)
            defaults.removeObject(forKey: Self.motionCoverCatchUpPendingKey)
            MotionCoverStore.shared.forgetCloudVideos()
            #endif
        }
        LibrarySnapshotSync.shared.resetForAccountChange()
    }

    /// Whether an uploaded cover that can't be read is worth waiting for: only when its file is there and the system
    /// refuses to open it (the device hasn't been unlocked since it restarted). A file that is gone or damaged
    /// doesn't come back by waiting, and a change that waits for good would leave the queue non-empty, so
    /// `drainEnginesBeforeCatchUp` could never let a catch-up run again.
    nonisolated static func coverFileIsLockedForNow(
        contentID: String?, in directory: URL = MetadataAssetStore.shared.customArtworkDirectoryURL
    ) -> Bool {
        guard let contentID, LibraryArtworkContentIDPolicy.isValid(contentID) else { return false }
        do {
            _ = try Data(contentsOf: directory.appendingPathComponent("\(contentID).jpg"), options: .mappedIfSafe)
            return false
        } catch {
            return (error as? CocoaError)?.code == .fileReadNoPermission
        }
    }
}
