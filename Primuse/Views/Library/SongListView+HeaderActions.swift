import Foundation
import PrimuseKit

enum SongListHeaderSongs {
    static let catalogBatchSize = 1_000

    #if DEBUG
    nonisolated(unsafe) static var catalogRefusesForTesting = false
    #endif

    @MainActor
    static func resolveVisibleSongs(
        ids: [String],
        playableOnly: Bool,
        in library: MusicLibrary,
        holdTimeout: Duration = .seconds(60)
    ) async -> [Song]? {
        guard !ids.isEmpty else { return [] }
        if library.launchMayPublishWithoutTheSongModel, !library.isUsable {
            _ = await library.whenUsable(timeout: holdTimeout)
        }
        return await resolveFromCatalog(ids: ids, playableOnly: playableOnly, library: library)
    }

    @MainActor
    private static func resolveFromCatalog(
        ids: [String],
        playableOnly: Bool,
        library: MusicLibrary
    ) async -> [Song]? {
        #if DEBUG
        if catalogRefusesForTesting { return nil }
        #endif
        guard let catalog = await library.continuationCatalogOutsideTheModel() else { return nil }
        let batchSize = catalogBatchSize
        let fetched = await Task.detached(priority: .userInitiated) {
            Result {
                try catalog.readingOneVersion { read -> [Song]? in
                    let unique = Array(Set(ids))
                    var byID: [String: Song] = [:]
                    byID.reserveCapacity(unique.count)
                    var start = 0
                    while start < unique.count {
                        guard !Task.isCancelled else { return nil }
                        let end = min(unique.count, start + batchSize)
                        let chunk = Array(unique[start..<end])
                        let resolved = try read.queueWindowSongs(ids: chunk, playableOnly: playableOnly)
                        for (id, song) in resolved where byID[id] == nil {
                            byID[id] = song
                        }
                        start = end
                    }
                    return ids.compactMap { byID[$0] }
                }.value
            }
        }.value
        switch fetched {
        case .success(let songs?):
            let disabled = library.disabledPlaybackSourceIDs
            return songs.compactMap { song in
                guard !disabled.contains(song.sourceID), !playableOnly || song.isPlayable else { return nil }
                return library.admittedOutsideTheModel(song)
            }
        case .success(nil):
            return nil
        case .failure(let error):
            plog("📚 songs header batch: catalog read failed (\(error))")
            return nil
        }
    }
}
