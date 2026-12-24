#if os(tvOS)
import Foundation
import Testing
@testable import PrimuseTV
@testable import PrimuseKit

@Suite("TV server search catalog")
struct TVServerSearchTests {
    @Test("TVServerSearchCatalog debounces, filters local songs, isolates errors, and publishes previews")
    @MainActor
    func catalogDebouncesFiltersAndPublishes() async throws {
        let navidrome = MusicSource(id: "tv-s1", name: "Navidrome", type: .navidrome, isEnabled: true)
        let broken = MusicSource(id: "tv-s2", name: "Offline", type: .emby, isEnabled: true)
        let localSong = Song(
            id: "tv-local",
            title: "In Library",
            duration: 180,
            fileFormat: .flac,
            filePath: "/songs/1.flac",
            sourceID: "tv-s1",
            fileSize: 100
        )
        let remoteSong = Song(
            id: "tv-remote",
            title: "Server Only",
            duration: 210,
            fileFormat: .mp3,
            filePath: "/songs/2.mp3",
            sourceID: "tv-s1",
            fileSize: 100
        )

        var publishedPreviewIDs: [String] = []
        let catalog = TVServerSearchCatalog(
            debounce: .milliseconds(25),
            perSourceLimit: 10,
            perSourceTimeout: .seconds(2)
        )

        catalog.search(
            query: "server",
            sources: [navidrome, broken],
            fetcher: { source, _, _ in
                if source.id == "tv-s2" {
                    throw TVScanError.connectFailed
                }
                return [localSong, remoteSong]
            },
            isLocalSongIndexed: { $0.id == "tv-local" },
            onHitsUpdated: { hits in
                publishedPreviewIDs = hits.map(\.song.id)
            }
        )

        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while !catalog.hasCompletedQuery || catalog.isSearching {
            guard clock.now < deadline else {
                Issue.record("Timed out waiting for TVServerSearchCatalog")
                return
            }
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(catalog.hits.map(\.song.id) == ["tv-remote"])
        #expect(publishedPreviewIDs == ["tv-remote"])
    }

    @Test("Hits keep the like the server reported, so the heart in the player starts from it")
    @MainActor
    func hitsKeepServerLike() async throws {
        let source = MusicSource(id: "tv-like", name: "Navidrome", type: .navidrome, isEnabled: true)
        let songs = ["plain", "liked"].map {
            Song(id: $0, title: $0, duration: 180, fileFormat: .flac, filePath: "/songs/\($0).flac", sourceID: source.id, fileSize: 100)
        }
        let catalog = TVServerSearchCatalog(debounce: .zero, perSourceLimit: 10, perSourceTimeout: .seconds(2))
        catalog.searchCatalog(
            query: "lamp",
            sources: [source],
            catalogFetcher: { _, _, _, _ in ServerCatalogSearchPayload(songs: songs, likedOnServer: ["liked"]) },
            isLocalSongIndexed: { _ in false }
        )
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while !catalog.hasCompletedQuery || catalog.isSearching {
            guard clock.now < deadline else {
                Issue.record("Timed out waiting for TVServerSearchCatalog")
                return
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(catalog.hits.map(\.isLikedOnServer) == [false, true])
    }

    @Test("The heart takes what the server says when results arrive; playing from that list later does not undo a newer answer")
    @MainActor
    func likeIsTakenWhenResultsArrive() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TVServerLikes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaults = try #require(UserDefaults(suiteName: directory.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: directory.lastPathComponent) }
        let sources = SourcesStore(storageDirectoryURL: directory)
        let source = MusicSource(name: "Navidrome", type: .navidrome, host: "likes.invalid", username: "reader")
        sources.add(source)
        let library = MusicLibrary(storageDirectory: directory)
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        await library.whenReady()
        let song = Song(id: "\(source.id)-lamp", title: "Lamp", duration: 180, fileFormat: .flac, filePath: "/songs/lamp.flac",
                        sourceID: source.id, fileSize: 100)
        let hit = ServerSearchHit(song: song, sourceName: source.name, sourceType: source.type, isLikedOnServer: true)
        #expect(!store.isLiked(song.id))
        store.registerServerSearchPreviewSongs([hit])
        #expect(store.isLiked(song.id))
        library.searchFavorites.register([song], sources: sources, likedOnServer: [])
        #expect(!store.isLiked(song.id))
        store.playServerSearchHit(hit, in: [hit])
        #expect(!store.isLiked(song.id))
        store.engine.stop()
    }

    @Test("TVSourceRow subtitle omits redundant type name when source keeps default type name")
    @MainActor
    func sourceSubtitleDeduplicatesDefaultTypeName() {
        let drive115 = TVSource(
            id: "s-115",
            name: MusicSourceType.pan115.displayName,
            type: MusicSourceType.pan115.rawValue,
            iconName: MusicSourceType.pan115.iconName,
            host: "",
            status: .connected,
            songs: 0,
            color: .blue,
            availabilityNote: nil,
            playability: .missingCredential,
            canEnterCredential: false,
            supports2FA: false,
            canScan: false,
            initialScanState: .pending
        )
        #expect(TVSourceRow.subtitleText(for: drive115) == PMString("ext.tv.songsCount", 0))

        let customNAS = TVSource(
            id: "s-smb",
            name: "Studio NAS",
            type: MusicSourceType.smb.rawValue,
            iconName: MusicSourceType.smb.iconName,
            host: "nas.local",
            status: .connected,
            songs: 12,
            color: .gray,
            availabilityNote: nil,
            playability: .ok,
            canEnterCredential: true,
            supports2FA: false,
            canScan: true,
            initialScanState: .complete
        )
        #expect(
            TVSourceRow.subtitleText(for: customNAS)
                == PMString("ext.tv.sources.typeSongs", MusicSourceType.smb.displayName, TVFmt.count(12))
        )
    }

    @Test("TVAlbumArtworkSongs maps static grid thumbnails to 480px bucket while preserving hero pixels")
    func thumbnailPixelTargetMatchesGridBucket() {
        #expect(
            TVAlbumArtworkSongs.targetPixels(
                pagePixels: nil,
                role: .staticFirstFrame,
                maxPixels: 584
            ) == SubsonicArtworkPolicy.thumbnailPixels
        )
        #expect(
            TVAlbumArtworkSongs.targetPixels(
                pagePixels: nil,
                role: .animatedHero,
                maxPixels: 520
            ) == 520
        )
        #expect(
            TVAlbumArtworkSongs.targetPixels(
                pagePixels: 360,
                role: .staticFirstFrame,
                maxPixels: 584
            ) == 360
        )
    }
}
#endif
