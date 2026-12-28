import Foundation
import MusicKit
import PrimuseKit

extension AppleMusicLibraryService {
    struct PlaylistListingResult<Item> {
        let playlists: [Item]
        let unreadableIDs: [String?]
        let isAuthoritative: Bool
    }

    /// Captures non-cancellation playlist fetch errors so already-fetched library
    /// songs are still committed to `MusicLibrary` before reporting partial sync
    /// failure, while `CancellationError` (including account-switch abort) still
    /// cancels immediately.
    static func capturePlaylistSyncOutcome<Snapshot>(
        _ operation: () async throws -> Snapshot
    ) async throws -> (snapshot: Snapshot?, deferredError: Error?) {
        do {
            return (try await operation(), nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            plog("⚠️ Apple Music user playlists fetch failed; committing fetched library songs first: \(error.localizedDescription)")
            return (nil, error)
        }
    }

    /// Resolves macOS user playlists by preferring the cloud user-library API and
    /// falling back to Music.app's local `MusicLibraryRequest` when cloud access
    /// fails (e.g. local-only Music.app library without Apple Music subscription)
    /// or when the song phase already fell back to the local device library.
    static func resolveMacLibraryPlaylists<Item>(
        prefersDeviceLibraryOnly: Bool,
        fetchCloud: () async throws -> CloudLibraryItems<Item>,
        fetchLocal: () async throws -> [Item]
    ) async throws -> PlaylistListingResult<Item> {
        if prefersDeviceLibraryOnly {
            let local = try await fetchLocal()
            return PlaylistListingResult(playlists: local, unreadableIDs: [], isAuthoritative: false)
        }
        do {
            let listed = try await fetchCloud()
            return PlaylistListingResult(
                playlists: listed.items,
                unreadableIDs: listed.unreadableIDs,
                isAuthoritative: true
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            plog("⚠️ Apple Music cloud playlists unavailable (\(error.localizedDescription)); falling back to local Music.app playlists")
            let local = try await fetchLocal()
            return PlaylistListingResult(playlists: local, unreadableIDs: [], isAuthoritative: false)
        }
    }

    func fetchLibraryPlaylists(
        prefersDeviceLibraryOnly: Bool = false
    ) async throws -> PlaylistListingResult<MusicKit.Playlist> {
        #if os(macOS)
        return try await Self.resolveMacLibraryPlaylists(
            prefersDeviceLibraryOnly: prefersDeviceLibraryOnly,
            fetchCloud: { try await self.fetchCloudLibraryItems(endpoint: .playlists) },
            fetchLocal: { try await self.fetchDeviceLibraryPlaylists() }
        )
        #else
        let playlists = try await fetchDeviceLibraryPlaylists()
        return PlaylistListingResult(
            playlists: playlists,
            unreadableIDs: [],
            isAuthoritative: !prefersDeviceLibraryOnly
        )
        #endif
    }

    func fetchDeviceLibraryPlaylists() async throws -> [MusicKit.Playlist] {
        let generation = syncGeneration
        return try await AppleMusicMediaLibraryGate.run {
            try Task.checkCancellation()
            var request = MusicLibraryRequest<MusicKit.Playlist>()
            request.limit = 100
            let response = try await request.response()
            try Task.checkCancellation()
            await self.markSyncProgress(generation: generation)
            var playlists = Array(response.items)
            var currentBatch = response.items
            while currentBatch.hasNextBatch {
                try Task.checkCancellation()
                guard let next = try await currentBatch.nextBatch() else {
                    throw URLError(.cannotParseResponse)
                }
                try Task.checkCancellation()
                playlists.append(contentsOf: next)
                currentBatch = next
                await self.markSyncProgress(generation: generation)
            }
            return Self.uniquedMusicItems(playlists)
        }
    }
}
