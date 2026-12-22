import Foundation
import Testing
@testable import PrimuseKit

@Suite("Server playlist identity")
struct ServerPlaylistIdentityTests {
    @Test("Playlist ID is derived from the source and the server playlist ID")
    func derivesPlaylistID() {
        let id = ServerPlaylistIdentity.playlistID(sourceID: "src-a", serverPlaylistID: "42")

        #expect(id == "primuse.system.serverPlaylist.src-a.42")
        #expect(ServerPlaylistIdentity.isMirrorPlaylist(id))
        #expect(id.hasPrefix(ServerPlaylistIdentity.playlistIDPrefix(sourceID: "src-a")))
    }

    @Test("Per-source prune prefix never reaches another source's mirrors")
    func prunePrefixIsScopedToOneSource() {
        let mine = ServerPlaylistIdentity.playlistID(sourceID: "src-a", serverPlaylistID: "1")
        let theirs = ServerPlaylistIdentity.playlistID(sourceID: "src-b", serverPlaylistID: "1")
        let prefix = ServerPlaylistIdentity.playlistIDPrefix(sourceID: "src-a")

        #expect(mine.hasPrefix(prefix))
        #expect(!theirs.hasPrefix(prefix))
    }

    /// Without the trailing separator, `src-a` would also match `src-a2`, and one
    /// source's scan would prune the other source's mirrors.
    @Test("Prune prefix ends at a separator so sibling source IDs do not collide")
    func prunePrefixDoesNotMatchLongerSourceIDs() {
        let prefix = ServerPlaylistIdentity.playlistIDPrefix(sourceID: "src-a")
        let sibling = ServerPlaylistIdentity.playlistID(sourceID: "src-a2", serverPlaylistID: "1")

        #expect(prefix.hasSuffix("."))
        #expect(!sibling.hasPrefix(prefix))
    }

    @Test("Server item ID round-trips out of connector-built file paths")
    func recoversServerItemID() {
        #expect(ServerPlaylistIdentity.serverItemID(fromFilePath: "/songs/tr-100.flac") == "tr-100")
        #expect(ServerPlaylistIdentity.serverItemID(fromFilePath: "/items/9f8e7d.mp3") == "9f8e7d")
    }

    /// The catalogue scan and the playlist response do not always agree on the
    /// suffix, which is why matching goes through the item ID instead of the
    /// extension-sensitive `Song.id` hash.
    @Test("Item ID is independent of the reported suffix")
    func itemIDIgnoresSuffix() {
        let withSuffix = ServerPlaylistIdentity.serverItemID(fromFilePath: "/songs/tr-100.flac")
        let otherSuffix = ServerPlaylistIdentity.serverItemID(fromFilePath: "/songs/tr-100.m4a")
        let noSuffix = ServerPlaylistIdentity.serverItemID(fromFilePath: "/songs/tr-100")

        #expect(withSuffix == "tr-100")
        #expect(otherSuffix == "tr-100")
        #expect(noSuffix == "tr-100")
    }

    @Test("An empty path yields no item ID")
    func rejectsEmptyPath() {
        #expect(ServerPlaylistIdentity.serverItemID(fromFilePath: "") == nil)
    }

    /// Documents the actual contract rather than an assumed one: `lastPathComponent`
    /// keeps `/` and strips trailing slashes, so a directory-shaped path still
    /// returns a non-nil string. Callers rely on connectors always emitting
    /// `/songs/<id>.<suffix>` or `/items/<id>.<ext>` with a non-empty id, and the
    /// index is per-source, so a degenerate value cannot cross-wire two servers.
    @Test("Directory-shaped paths return their last component, not nil")
    func directoryShapedPathsAreNotRejected() {
        #expect(ServerPlaylistIdentity.serverItemID(fromFilePath: "/") == "/")
        #expect(ServerPlaylistIdentity.serverItemID(fromFilePath: "/songs/") == "songs")
    }

    /// A dotted ID must not be truncated at its first dot — Plex rating keys and
    /// Jellyfin GUIDs can contain dots.
    @Test("Only the final extension is stripped from a dotted item ID")
    func keepsDotsInsideItemID() {
        #expect(ServerPlaylistIdentity.serverItemID(fromFilePath: "/items/a.b.c.mp3") == "a.b.c")
    }

    @Test("Mirroring matches connector paths and preserves system filename semantics")
    func matchesSystemFilenames() {
        let paths = [
            "/songs/0123456789abcdef0123456789abcdef.flac", "/items/A_9.x-y.M4A", "/songs/item..mp3",
            "/songs/.hidden", "/songs/.hidden.mp3", "/items/name.", "/items/..", "/items/bare",
            "/items/a%2Fb.aac", "/songs/曲目 1.flac", "/目录/cafe\u{301}.ogg", "/items/sub.dir/track/",
            "/songs/track.mp3?format=flac", "track.part.mp3", "/", ""
        ]
        for path in paths {
            let component = (path as NSString).lastPathComponent
            let stem = (component as NSString).deletingPathExtension
            #expect(ServerPlaylistIdentity.serverItemID(fromFilePath: path) == (stem.isEmpty ? nil : stem))
        }
    }

    @Test("A failed detail fetch keeps the existing mirror while omitted IDs are pruned")
    func failedDetailsRemainInTheAuthoritativeKeepSet() {
        let keepIDs = ServerPlaylistReconciliationPolicy.mirrorIDsToKeep(
            sourceID: "src-a",
            synchronizedServerPlaylistIDs: ["fresh"],
            failedServerPlaylistIDs: ["temporarily-unavailable"]
        )

        #expect(keepIDs == Set([
            ServerPlaylistIdentity.playlistID(
                sourceID: "src-a",
                serverPlaylistID: "fresh"
            ),
            ServerPlaylistIdentity.playlistID(
                sourceID: "src-a",
                serverPlaylistID: "temporarily-unavailable"
            )
        ]))
        #expect(!keepIDs.contains(ServerPlaylistIdentity.playlistID(
            sourceID: "src-a",
            serverPlaylistID: "deleted-on-server"
        )))
    }

    @Test("The item index only holds IDs a playlist references, first hit winning")
    func itemIndexKeepsOnlyWantedIDs() {
        let candidates: [(filePath: String, songID: String)] = [
            (filePath: "/songs/tr-1.flac", songID: "song-1"),
            (filePath: "/songs/tr-2.flac", songID: "song-2"),
            (filePath: "/songs/tr-1.m4a", songID: "song-1-duplicate"),
            (filePath: "/songs/tr-3.mp3", songID: "song-3"),
        ]

        let index = ServerPlaylistIdentity.itemIndex(wanting: ["tr-1", "tr-3", "missing"], candidates: candidates)

        #expect(index == ["tr-1": "song-1", "tr-3": "song-3"])
    }

    @Test("No wanted IDs means no walk over the source at all")
    func itemIndexSkipsTheWalkWithoutPlaylists() {
        var visited = 0
        let candidates = (0..<1_000).lazy.map { offset -> (filePath: String, songID: String) in
            visited += 1
            return (filePath: "/songs/tr-\(offset).flac", songID: "song-\(offset)")
        }

        #expect(ServerPlaylistIdentity.itemIndex(wanting: [], candidates: candidates).isEmpty)
        #expect(visited == 0)
    }

    @Test("The walk stops once every wanted ID has its first match")
    func itemIndexStopsWhenComplete() {
        var visited = 0
        let candidates = (0..<1_000).lazy.map { offset -> (filePath: String, songID: String) in
            visited += 1
            return (filePath: "/songs/tr-\(offset).flac", songID: "song-\(offset)")
        }

        let index = ServerPlaylistIdentity.itemIndex(wanting: ["tr-2", "tr-4"], candidates: candidates)

        #expect(index == ["tr-2": "song-2", "tr-4": "song-4"])
        #expect(visited == 5)
    }
}

@Suite("Server favorite writeback policy")
struct ServerFavoriteWritebackPolicyTests {
    @Test("Only explicitly supported sources can write favorites")
    func supportsOnlyExplicitFavoriteSources() {
        #expect(ServerFavoriteWritebackPolicy.supports(.emby))
        // Jellyfin forked from Emby and kept the same user-favorite endpoints.
        #expect(ServerFavoriteWritebackPolicy.supports(.jellyfin))
        // Plex has no boolean favorite; a track rating of 10 carries the same
        // meaning and is what the Plex clients themselves write.
        #expect(ServerFavoriteWritebackPolicy.supports(.plex))
        #expect(ServerFavoriteWritebackPolicy.supports(.navidrome))
        #expect(ServerFavoriteWritebackPolicy.supports(.subsonic))
        #expect(ServerFavoriteWritebackPolicy.supports(.zspace))
        #expect(ServerFavoriteWritebackPolicy.supports(.songloft))
        #expect(ServerFavoriteWritebackPolicy.supports(.fnMusic))

        let supported: Set<MusicSourceType> = [
            .emby, .jellyfin, .plex, .navidrome, .subsonic, .zspace, .songloft, .fnMusic,
        ]
        for sourceType in MusicSourceType.allCases where !supported.contains(sourceType) {
            #expect(!ServerFavoriteWritebackPolicy.supports(sourceType))
        }
    }

    @Test("Song IDs are recovered only from connector-owned song paths")
    func extractsStrictSongIDs() {
        #expect(ServerFavoriteWritebackPolicy.songID(
            fromConnectorPath: "/fnmusic/tracks/track.a.flac", sourceType: .fnMusic
        ) == "track.a")
        #expect(ServerFavoriteWritebackPolicy.songID(
            fromConnectorPath: "/songs/navidrome-song.flac",
            sourceType: .navidrome
        ) == "navidrome-song")
        #expect(ServerFavoriteWritebackPolicy.songID(
            fromConnectorPath: "/songs/a.b.c.m4a",
            sourceType: .subsonic
        ) == "a.b.c")
        #expect(ServerFavoriteWritebackPolicy.songID(
            fromConnectorPath: "/items/emby-item.mp3",
            sourceType: .emby
        ) == "emby-item")
        #expect(ServerFavoriteWritebackPolicy.songID(
            fromConnectorPath: "/items/jellyfin-item.flac",
            sourceType: .jellyfin
        ) == "jellyfin-item")
        // Plex stores the ratingKey in the same slot; /:/rate takes that value.
        #expect(ServerFavoriteWritebackPolicy.songID(
            fromConnectorPath: "/items/48291.mp3",
            sourceType: .plex
        ) == "48291")
    }

    @Test("Malformed, mismatched and unsupported paths are rejected before mutation")
    func rejectsUnsafeMutationIDs() {
        let rejected: [(String, MusicSourceType)] = [
            ("/fnmusic/tracks/nested/song.flac", .fnMusic),
            ("/fnmusic/tracks/", .fnMusic),
            ("/songs/song.flac", .fnMusic),
            ("", .navidrome),
            ("/", .navidrome),
            ("/songs/", .navidrome),
            ("songs/song.mp3", .navidrome),
            ("/songs/nested/song.mp3", .navidrome),
            ("/albums/album-id.mp3", .navidrome),
            ("/items/emby-item.mp3", .navidrome),
            ("/songs/navidrome-song.mp3", .emby),
            ("/songs/airsonic-song.mp3", .airsonic),
            ("/songs/gonic-song.mp3", .gonic),
            ("/songs/.mp3", .subsonic),
        ]

        for (path, sourceType) in rejected {
            #expect(ServerFavoriteWritebackPolicy.songID(
                fromConnectorPath: path,
                sourceType: sourceType
            ) == nil)
        }
    }

    /// 飞牛的 id 要和收藏、歌单清单读出来的那份一样(去首尾空白),写回后的回读确认才对得上(#330)。
    @Test("fnMusic song IDs take the catalog form")
    func fnMusicSongIDsTakeTheCatalogForm() {
        #expect(ServerFavoriteWritebackPolicy.songID(
            fromConnectorPath: "/fnmusic/tracks/\u{3000}c7895dec.flac", sourceType: .fnMusic
        ) == "c7895dec")
        #expect(ServerFavoriteWritebackPolicy.songID(
            fromConnectorPath: "/fnmusic/tracks/c7895dec\u{00A0}.flac", sourceType: .fnMusic
        ) == "c7895dec")
        #expect(ServerPlaylistWritebackPolicy.songID(
            fromConnectorPath: "/fnmusic/tracks/ c7895dec.flac", sourceType: .fnMusic
        ) == "c7895dec")
        #expect(ServerFavoriteWritebackPolicy.songID(
            fromConnectorPath: "/fnmusic/tracks/\u{3000}.flac", sourceType: .fnMusic
        ) == nil)
    }
}

@Suite("Source-owned artwork identity")
struct SourceOwnedArtworkReferenceTests {
    @Test("Source and connector reference round-trip without exposing URL syntax")
    func roundTrips() throws {
        let encoded = try #require(SourceOwnedArtworkReference.make(
            sourceID: "server/上海",
            reference: "subsonic-artist/ar+1/2",
            cacheDiscriminator: "revision-2"
        ))

        #expect(!encoded.contains("://"))
        #expect(SourceOwnedArtworkReference.resolve(encoded) == .init(
            sourceID: "server/上海",
            reference: "subsonic-artist/ar+1/2",
            cacheDiscriminator: "revision-2"
        ))

        let legacy = try #require(SourceOwnedArtworkReference.make(
            sourceID: "server",
            reference: "artist/legacy"
        ))
        #expect(SourceOwnedArtworkReference.resolve(legacy) == .init(
            sourceID: "server",
            reference: "artist/legacy"
        ))
    }

    @Test("Malformed and empty references are rejected")
    func rejectsInvalidReferences() {
        #expect(SourceOwnedArtworkReference.make(sourceID: "", reference: "art") == nil)
        #expect(SourceOwnedArtworkReference.make(sourceID: "source", reference: "") == nil)
        #expect(SourceOwnedArtworkReference.resolve("https://example.com/art.jpg") == nil)
        #expect(SourceOwnedArtworkReference.resolve("primuse-source-artwork:not-base64") == nil)
    }
}

@Suite("Mirror playlist identity")
struct MirrorPlaylistIdentityTests {
    @Test("Both mirror families are recognized")
    func recognizesEveryMirrorFamily() {
        #expect(MirrorPlaylistIdentity.isMirrorPlaylist(AppleMusicLibraryIdentity.systemPlaylistID))
        #expect(MirrorPlaylistIdentity.isMirrorPlaylist(
            AppleMusicLibraryIdentity.userPlaylistIDPrefix + "p.abc"
        ))
        #expect(MirrorPlaylistIdentity.isMirrorPlaylist(
            ServerPlaylistIdentity.playlistID(sourceID: "src-a", serverPlaylistID: "42")
        ))
    }

    /// This predicate gates destructive UI and CloudKit exclusion, so a
    /// user-created playlist must never be classified as a mirror.
    ///
    /// The liked-songs ID is spelled out because `MusicLibrary` lives in the app
    /// target and is not visible here; it is a system playlist but not a mirror,
    /// so callers gate it separately.
    @Test("User and liked playlists are not mirrors")
    func leavesUserPlaylistsEditable() {
        #expect(!MirrorPlaylistIdentity.isMirrorPlaylist("A1B2C3"))
        #expect(!MirrorPlaylistIdentity.isMirrorPlaylist("primuse.system.liked"))
    }
}

@Suite("Server playlist writeback")
struct ServerPlaylistWritebackPolicyTests {
    @Test("Only sources with an append call can add to server playlists")
    func supportsAppendingSources() {
        let appending: [MusicSourceType] = [
            .subsonic, .navidrome, .airsonic, .gonic, .emby, .jellyfin, .plex, .songloft, .synologyAudioStation, .fnMusic,
            .daoliyu,
        ]
        for type in appending {
            #expect(ServerPlaylistWritebackPolicy.supports(type))
        }
        for type in [MusicSourceType.tingReader, .audiobookshelf, .smb, .webdav] {
            #expect(!ServerPlaylistWritebackPolicy.supports(type))
        }
    }

    @Test("Only sources with a confirmed create call can make a new server playlist")
    func supportsCreatingSources() {
        for type in [MusicSourceType.subsonic, .navidrome, .airsonic, .gonic, .emby, .jellyfin, .songloft, .synologyAudioStation] {
            #expect(ServerPlaylistWritebackPolicy.supportsCreating(type))
            #expect(ServerPlaylistWritebackPolicy.supports(type))
        }
        // 这几家只能往已有的歌单里加。
        for type in [MusicSourceType.plex, .fnMusic, .daoliyu, .tingReader, .smb] {
            #expect(!ServerPlaylistWritebackPolicy.supportsCreating(type))
        }
    }

    @Test("Server playlist ID is recovered only from the song's own source")
    func recoversServerPlaylistIDForOwnSource() {
        let mine = ServerPlaylistIdentity.playlistID(sourceID: "src-a", serverPlaylistID: "pl.7")
        let sibling = ServerPlaylistIdentity.playlistID(sourceID: "src-a2", serverPlaylistID: "9")

        #expect(ServerPlaylistWritebackPolicy.serverPlaylistID(fromMirrorPlaylistID: mine, sourceID: "src-a") == "pl.7")
        #expect(ServerPlaylistWritebackPolicy.serverPlaylistID(fromMirrorPlaylistID: mine, sourceID: "src-b") == nil)
        #expect(ServerPlaylistWritebackPolicy.serverPlaylistID(fromMirrorPlaylistID: sibling, sourceID: "src-a") == nil)
        #expect(ServerPlaylistWritebackPolicy.serverPlaylistID(fromMirrorPlaylistID: "A1B2C3", sourceID: "src-a") == nil)
    }

    @Test("The starred pseudo playlist is never an append target")
    func rejectsStarredPseudoPlaylist() {
        let starred = ServerPlaylistIdentity.playlistID(
            sourceID: "src-a",
            serverPlaylistID: ServerPlaylistWritebackPolicy.starredPseudoPlaylistID
        )
        #expect(ServerPlaylistWritebackPolicy.serverPlaylistID(fromMirrorPlaylistID: starred, sourceID: "src-a") == nil)
    }

    @Test("Song IDs come from Subsonic connector paths for every family member")
    func extractsSongIDs() {
        #expect(ServerPlaylistWritebackPolicy.songID(fromConnectorPath: "/songs/abc123.flac", sourceType: .gonic) == "abc123")
        #expect(ServerPlaylistWritebackPolicy.songID(fromConnectorPath: "/songs/abc123.flac", sourceType: .navidrome) == "abc123")
        #expect(ServerPlaylistWritebackPolicy.songID(fromConnectorPath: "/items/abc123.flac", sourceType: .navidrome) == nil)
        #expect(ServerPlaylistWritebackPolicy.songID(fromConnectorPath: "/songs/abc123.flac", sourceType: .emby) == nil)
    }

    @Test("Song IDs come from media-server item paths for Emby, Jellyfin and Plex")
    func extractsMediaServerSongIDs() {
        #expect(ServerPlaylistWritebackPolicy.songID(fromConnectorPath: "/items/48213.flac", sourceType: .emby) == "48213")
        #expect(ServerPlaylistWritebackPolicy.songID(
            fromConnectorPath: "/items/0f8e2c1d9a7b4c3e8d6f5a4b3c2d1e0f.m4a",
            sourceType: .jellyfin
        ) == "0f8e2c1d9a7b4c3e8d6f5a4b3c2d1e0f")
        #expect(ServerPlaylistWritebackPolicy.songID(fromConnectorPath: "/items/48213.flac", sourceType: .plex) == "48213")
        #expect(ServerPlaylistWritebackPolicy.songID(fromConnectorPath: "/items/a/b.flac", sourceType: .emby) == nil)
    }

    @Test("Song IDs come from each source's own track paths for Songloft, Audio Station, fnMusic and DaoLiYu")
    func extractsSongloftAndAudioStationSongIDs() {
        #expect(ServerPlaylistWritebackPolicy.songID(fromConnectorPath: "/daoliyu/tracks/trk_9.flac", sourceType: .daoliyu) == "trk_9")
        #expect(ServerPlaylistWritebackPolicy.songID(fromConnectorPath: "/songs/trk_9.flac", sourceType: .daoliyu) == nil)
        #expect(ServerPlaylistWritebackPolicy.songID(
            fromConnectorPath: "/fnmusic/tracks/track_ab12.flac",
            sourceType: .fnMusic
        ) == "track_ab12")
        #expect(ServerPlaylistWritebackPolicy.songID(fromConnectorPath: "/songloft/songs/42.flac", sourceType: .songloft) == "42")
        #expect(ServerPlaylistWritebackPolicy.songID(fromConnectorPath: "/songs/42.flac", sourceType: .songloft) == nil)
        #expect(ServerPlaylistWritebackPolicy.songID(
            fromConnectorPath: "/songs/music_6908.flac",
            sourceType: .synologyAudioStation
        ) == "music_6908")
        #expect(ServerPlaylistWritebackPolicy.songID(
            fromConnectorPath: "/songs/abc123.flac",
            sourceType: .synologyAudioStation
        ) == nil)
    }
}
