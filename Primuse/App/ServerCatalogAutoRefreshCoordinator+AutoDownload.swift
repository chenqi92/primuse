import Foundation
import PrimuseKit

extension ServerCatalogAutoRefreshCoordinator {
    /// Builds and attaches the device-local automatic new-song download coordinator
    /// backed by this refresh coordinator's scan and lifecycle callbacks.
    func makeSourceNewSongAutoDownloadCoordinator(
        library: MusicLibrary,
        sourcesStore: SourcesStore,
        sourceManager: SourceManager,
        player: AudioPlayerService
    ) -> SourceNewSongAutoDownloadCoordinator {
        let coordinator = SourceNewSongAutoDownloadCoordinator(
            library: library,
            sourcesStore: sourcesStore,
            sourceManager: sourceManager,
            player: player,
            network: network,
            isAutomaticRefreshEnabled: { [weak self] sourceID in
                self?.isEnabled(for: sourceID) ?? false
            }
        )
        sourceAutoDownload = coordinator
        return coordinator
    }
}
