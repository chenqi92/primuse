import Foundation
import PrimuseKit

enum SongDiscoveryLibraryRows: Sendable {
    case memory([Song])
    case catalog(LibraryCatalog)

    #if DEBUG
    nonisolated(unsafe) static var catalogRefusesForTesting = false
    nonisolated(unsafe) static var catalogStreamFailsForTesting = false
    #endif

    @MainActor
    static func current(
        _ library: MusicLibrary,
        holdingWhenTheCatalogCannotAnswer: Bool,
        holdTimeout: Duration = .seconds(60)
    ) async -> SongDiscoveryLibraryRows? {
        _ = holdingWhenTheCatalogCannotAnswer
        _ = holdTimeout
        await AIRecommendationLibraryView.waitForCatalogOpeningIfNeeded(library)
        #if DEBUG
        let refuses = catalogRefusesForTesting
        #else
        let refuses = false
        #endif
        if !refuses, let catalog = await library.continuationCatalogOutsideTheModel() {
            return .catalog(catalog)
        }
        return nil
    }

    func forEach(
        isCancelled: () -> Bool = { false },
        _ body: (_ id: String, _ title: String, _ artistName: String?, _ genre: String?, _ year: Int?) -> Void
    ) -> Bool {
        switch self {
        case .memory(let songs):
            for song in songs {
                if isCancelled() { return false }
                body(song.id, song.title, song.artistName, song.genre, song.year)
            }
            return true
        case .catalog(let catalog):
            #if DEBUG
            if Self.catalogStreamFailsForTesting { return false }
            #endif
            return (try? catalog.forEachVisibleMusicTasteFields(isCancelled: isCancelled, body)) ?? false
        }
    }
}
