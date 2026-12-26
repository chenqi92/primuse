import Foundation
import PrimuseKit

extension SourceManager {
    /// Removes `unavailable-<UUID>` cache directories abandoned by earlier app
    /// launches when a source had not yet persisted a stable directory name.
    @discardableResult
    nonisolated static func removeAbandonedSourceCacheNamespaces(
        caches: URL = FileManager.default.primuseDirectoryURL(for: .cachesDirectory),
        temporary: URL = FileManager.default.temporaryDirectory,
        currentNamespace: String = MusicSourceSecurityRevision.unavailableNamespace
    ) -> Int {
        let removed = SourceFileCacheLayout.removeAbandonedNamespaces(
            caches: caches,
            temporary: temporary,
            currentNamespace: currentNamespace
        )
        if removed > 0 {
            plog("🧹 Removed \(removed) abandoned source cache namespace folder(s) from earlier launches")
        }
        return removed
    }
}
