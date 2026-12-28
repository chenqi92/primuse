import Foundation
import PrimuseKit
import Testing
@testable import Primuse

@Suite("Playlist record rack & carousel customization")
struct PlaylistRecordRackTests {
    private func makeSongs(count: Int) -> [Song] {
        (0..<count).map { idx in
            Song(
                id: "song-\(idx)",
                title: "Track \(idx)",
                albumTitle: "Album",
                artistName: "Artist",
                duration: 180,
                fileFormat: .flac,
                filePath: "/music/\(idx).flac",
                sourceID: "src-1"
            )
        }
    }

    @Test("Keeps all songs when playlist fits inside record rack window")
    func slicesSmallPlaylistCompletely() {
        let songs = makeSongs(count: 12)
        let window = PlaylistRecordRackWindow.slice(songs: songs, currentSongID: "song-7", limit: 300)
        #expect(window.songs.count == 12)
        #expect(window.windowOffset == 0)
        #expect(window.totalCount == 12)
        #expect(window.initialIndex == 7)
    }

    @Test("Centers bounded record rack window around currently playing track for oversized playlists")
    func boundsOversizedPlaylistAroundCurrentTrack() {
        let songs = makeSongs(count: 1000)
        let window = PlaylistRecordRackWindow.slice(songs: songs, currentSongID: "song-620", limit: 300)
        #expect(window.songs.count == 300)
        #expect(window.totalCount == 1000)
        #expect(window.windowOffset == 470)
        #expect(window.initialIndex == 150)
        #expect(window.songs[window.initialIndex].id == "song-620")
    }

    @Test("Carousel configuration supports keeping queue panel while removing explore")
    func carouselCustomizationSupportsQueueWithoutExplore() {
        var config = NowPlayingCarouselConfiguration.default
        config.remove(.explore)
        #expect(!config.leading.contains(.explore))
        #expect(!config.trailing.contains(.explore))
        #expect(config.trailing.contains(.upNext))
    }
}
