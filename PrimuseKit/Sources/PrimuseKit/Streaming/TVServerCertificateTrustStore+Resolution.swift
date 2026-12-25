#if os(tvOS)
import Foundation

public extension TVServerCertificateTrustStore {
    /// Resolves the pending certificate trust prompt only when its identifier still matches `id`,
    /// preventing stale dismiss/timeout callbacks from accidentally resolving a newer queued prompt.
    func resolveRequest(id: UUID, approved: Bool) {
        guard pendingRequest?.id == id else { return }
        resolvePendingRequest(approved: approved)
    }

    /// Resolves the pending insecure HTTP prompt only when its identifier still matches `id`.
    func resolveInsecureHTTPRequest(id: UUID, approved: Bool) {
        guard pendingInsecureHTTPRequest?.id == id else { return }
        resolvePendingInsecureHTTPRequest(approved: approved)
    }
}
#endif
