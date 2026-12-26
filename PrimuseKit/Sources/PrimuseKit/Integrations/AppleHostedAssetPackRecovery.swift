import Foundation

/// Recovers corrupt or partial Apple-hosted Background Assets packs before re-downloading.
///
/// When `backgroundassetsd` still considers a pack available locally even though required manifest
/// or model files are missing or damaged, `ensureLocalAvailability(requireLatestVersion: false)`
/// returns immediately and leaves download retries stuck forever. Removing the broken local pack
/// first allows a clean re-download.
public enum AppleHostedAssetPackRecovery {
    public static func downloadOrRecover<Located: Sendable>(
        locate: @Sendable () -> Located?,
        isAvailableLocally: @Sendable () -> Bool,
        removeLocalPack: @Sendable () async throws -> Void,
        ensureLocalAvailability: @Sendable (_ requireLatestVersion: Bool) async throws -> Void,
        unavailableError: @Sendable () -> any Error
    ) async throws -> Located {
        if let located = locate() { return located }
        var removedCorruptPack = false
        if isAvailableLocally() {
            removedCorruptPack = true
            try? await removeLocalPack()
        }
        try await ensureLocalAvailability(removedCorruptPack)
        if let located = locate() { return located }
        if isAvailableLocally() {
            try? await removeLocalPack()
        }
        throw unavailableError()
    }
}
