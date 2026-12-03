import Foundation
import Testing
@testable import PrimuseKit

@Suite("Playlist display order")
struct PlaylistDisplayOrderTests {
    private func song(_ id: String, title: String, dateAdded: TimeInterval = 0) -> Song {
        Song(
            id: id, title: title, duration: 180, fileFormat: .flac, filePath: "/Music/\(id).flac",
            sourceID: "source", dateAdded: Date(timeIntervalSince1970: dateAdded)
        )
    }

    /// 服务端第一次同步按名字存进「我喜欢」,之后的新红心接在最后:存着的先后是 A、B、C,然后是新喜欢的 Z、Y。
    private var likedMembers: [String] { ["a", "b", "c", "z", "y"] }

    @Test("Liked Songs without a saved choice puts the newest additions first")
    func likedDefaultIsNewestFirst() throws {
        let suiteName = "PlaylistDisplayOrderTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let saved = PlaylistSongSortOrderPreference.load(forPlaylistID: "liked", isLikedSongs: true, from: defaults)
        let order = PlaylistDisplayOrder(saved, isFolderBound: false)
        #expect(order == .added(newestFirst: true))
        #expect(order.memberIDs(likedMembers, pinned: []) == ["y", "z", "c", "b", "a"])
        #expect(PlaylistSongSortOrderPreference.load(forPlaylistID: "other", isLikedSongs: false, from: defaults) == nil)
    }

    @Test("The choice saved on the playlist page is the one read back, per playlist")
    func readsTheSavedChoice() throws {
        let suiteName = "PlaylistDisplayOrderTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(LibrarySongSortOrder.dateAddedOldest.rawValue,
                     forKey: PlaylistSongSortOrderPreference.storageKey(for: "liked", isLikedSongs: true))
        defaults.set(LibrarySongSortOrder.title.rawValue,
                     forKey: PlaylistSongSortOrderPreference.storageKey(for: "mix", isLikedSongs: false))
        #expect(PlaylistSongSortOrderPreference.load(forPlaylistID: "liked", isLikedSongs: true, from: defaults)
            == .dateAddedOldest)
        #expect(PlaylistSongSortOrderPreference.load(forPlaylistID: "mix", isLikedSongs: false, from: defaults) == .title)
        #expect(PlaylistSongSortOrderPreference.load(forPlaylistID: "other", isLikedSongs: false, from: defaults) == nil)

        // 选了「歌单顺序」记的是空串:不能再回到「我喜欢」的默认。
        defaults.set("", forKey: PlaylistSongSortOrderPreference.storageKey(for: "liked", isLikedSongs: true))
        #expect(PlaylistSongSortOrderPreference.load(forPlaylistID: "liked", isLikedSongs: true, from: defaults) == nil)
    }

    @Test("Date added follows membership order, except in folder playlists")
    func dateAddedFollowsMembership() {
        #expect(PlaylistDisplayOrder(.dateAdded, isFolderBound: false) == .added(newestFirst: true))
        #expect(PlaylistDisplayOrder(.dateAddedOldest, isFolderBound: false) == .added(newestFirst: false))
        #expect(PlaylistDisplayOrder(.dateAdded, isFolderBound: true) == .songValues(.dateAdded))
        #expect(PlaylistDisplayOrder(nil, isFolderBound: false) == .playlist)
        #expect(PlaylistDisplayOrder(.artistDescending, isFolderBound: false) == .songValues(.artistDescending))
        #expect(PlaylistDisplayOrder(.title, isFolderBound: false).songSortOrder == .title)
        #expect(PlaylistDisplayOrder(.dateAdded, isFolderBound: false).songSortOrder == nil)
    }

    @Test("Pinned songs stay on top in every order, in pin order")
    func pinnedStayOnTop() {
        let pinned = ["c", "a"]
        #expect(PlaylistDisplayOrder.playlist.memberIDs(likedMembers, pinned: pinned) == ["c", "a", "b", "z", "y"])
        #expect(PlaylistDisplayOrder.added(newestFirst: true).memberIDs(likedMembers, pinned: pinned)
            == ["c", "a", "y", "z", "b"])
        #expect(PlaylistDisplayOrder.added(newestFirst: false).memberIDs(likedMembers, pinned: pinned)
            == ["c", "a", "b", "z", "y"])
        // 置顶了已经不在歌单里的歌:不凭空多出来。
        #expect(PlaylistDisplayOrder.added(newestFirst: true).memberIDs(["a", "b"], pinned: ["gone", "a"]) == ["a", "b"])
    }

    @Test("Members already lifted to pinned-first give the same order as the stored order")
    func pinnedFirstInputIsEquivalent() {
        let pinned = ["z", "b"]
        let lifted = PlaylistPinnedSongsPolicy.pinnedFirst(likedMembers, pinned: pinned) { $0 }
        for order in [PlaylistDisplayOrder.playlist, .added(newestFirst: true), .added(newestFirst: false)] {
            #expect(order.memberIDs(lifted, pinned: pinned) == order.memberIDs(likedMembers, pinned: pinned))
        }
    }

    @Test("Ordering the read songs matches ordering their ids")
    func songsMatchIDs() {
        let songs = likedMembers.map { song($0, title: $0.uppercased()) }
        let pinned = ["b"]
        for order in [PlaylistDisplayOrder.playlist, .added(newestFirst: true), .added(newestFirst: false)] {
            #expect(order.arranged(songs, pinned: pinned).map(\.id) == order.memberIDs(likedMembers, pinned: pinned))
        }
    }

    @Test("Other criteria sort by the songs' values and still keep pins on top")
    func sortsBySongValues() {
        let songs = [
            song("a", title: "Delta", dateAdded: 30),
            song("b", title: "alpha", dateAdded: 10),
            song("c", title: "Charlie", dateAdded: 20),
            song("d", title: "Bravo", dateAdded: 40),
        ]
        #expect(PlaylistDisplayOrder.songValues(.title).arranged(songs, pinned: []).map(\.id) == ["b", "d", "c", "a"])
        #expect(PlaylistDisplayOrder.songValues(.titleDescending).arranged(songs, pinned: ["c"]).map(\.id)
            == ["c", "a", "d", "b"])
        // 文件夹歌单的「添加日期」按入库的日子。
        #expect(PlaylistDisplayOrder(.dateAdded, isFolderBound: true).arranged(songs, pinned: []).map(\.id)
            == ["d", "a", "c", "b"])
        #expect(PlaylistDisplayOrder.songValues(.title).memberIDs(likedMembers, pinned: []) == nil)
    }

    @Test("Play counts sort with the counts given")
    func sortsByPlayCounts() {
        let songs = ["a", "b", "c"].map { song($0, title: $0) }
        let values = SongListSortValues(playCountsBySongID: ["a": 1, "b": 9, "c": 4])
        #expect(PlaylistDisplayOrder.songValues(.playCountDescending).arranged(songs, pinned: [], sortValues: values)
            .map(\.id) == ["b", "c", "a"])
    }
}
