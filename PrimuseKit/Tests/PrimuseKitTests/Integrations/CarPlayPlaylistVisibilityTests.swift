import Foundation
import Testing
@testable import PrimuseKit

struct CarPlayPlaylistVisibilityTests {
    @Test func purgedAndRepeatedPlaylistsDoNotUseCarSlots() {
        let old = Date(timeIntervalSince1970: 10)
        let recent = Date(timeIntervalSince1970: 20)
        let playlists = [
            Playlist(id: "x", name: "Hidden", updatedAt: recent, isPurged: true),
            Playlist(id: "a", name: "Old", updatedAt: old),
            Playlist(id: "a", name: "Morning", updatedAt: recent),
            Playlist(id: "b", name: "Morning", updatedAt: old)
        ]
        let smart = [
            SmartPlaylist(id: "s", name: "Rules", kind: .rules, updatedAt: recent),
            SmartPlaylist(id: "s", name: "AI", kind: .ai, aiConfiguration: AISmartPlaylistConfiguration(), updatedAt: old),
            SmartPlaylist(id: "t", name: "Rain", kind: .rules, updatedAt: old)
        ]
        let result = CarPlayPlaylistListPolicy.arrange(playlists: playlists, smartPlaylists: smart, limit: 4)
        #expect(result.playlists.map(\.id) == ["a", "b"])
        #expect(result.playlists.map(\.name) == ["Morning", "Morning"])
        #expect(result.smartPlaylists.map(\.name) == ["AI", "Rain"])
    }

    @Test func extremeCountsRespectTheSharedLimit() {
        let counts = CarPlayPlaylistListPolicy.budget(playlistCount: .max, smartCount: .max, limit: .max)
        #expect(counts.playlists == Int.max / 2 + 1)
        #expect(counts.smart == Int.max / 2)
        #expect(CarPlayPlaylistListPolicy.budget(playlistCount: .max, smartCount: 1, limit: 7)
            == .init(playlists: 6, smart: 1))
    }
}
