import Foundation
import PrimuseKit

extension AIRecommendationLibraryView {
    @MainActor
    static func localRecommendations(
        in library: MusicLibrary,
        limit: Int,
        holdTimeout: Duration = .seconds(60)
    ) async -> [MusicDiscoveryResult]? {
        _ = holdTimeout
        await waitForCatalogOpeningIfNeeded(library)
        return await MusicDiscoveryEngine.catalogDailyRecommendations(
            in: library, limit: limit, freshness: .current
        )
    }

    @MainActor
    static func waitForCatalogOpeningIfNeeded(_ library: MusicLibrary, timeout: Duration = .seconds(3)) async {
        if library.launchMayPublishWithoutTheSongModel, !library.isUsable {
            _ = await library.whenUsable(timeout: timeout)
        }
        guard let host = library.catalogHost else { return }
        let deadline = ContinuousClock.now + timeout
        while (!host.revisions.isReadable || host.songLookup() == nil),
              !host.mirror.readsAreFrozen,
              ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
            if Task.isCancelled { return }
        }
    }

    @MainActor
    static func libraryRevisionKey(_ library: MusicLibrary) -> String {
        "catalog-\(MusicDiscoveryEngine.catalogForYouRevision(library))"
    }
}
