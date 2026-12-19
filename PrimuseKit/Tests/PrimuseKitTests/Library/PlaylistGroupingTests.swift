import Foundation
import Testing
@testable import PrimuseKit

@Suite("Playlist grouping")
struct PlaylistGroupingTests {
    @Test func roundTripPreservesUnloadedPlaylistsAndKinds() throws {
        var grouping = PlaylistGrouping()
        let created = grouping.create(name: "  通勤  ")
        let commute = try #require(created)
        let ordinary = PlaylistGrouping.reference(id: "same")
        let smart = PlaylistGrouping.reference(id: "same", smart: true)
        grouping.move([ordinary, "playlist:not-loaded-on-this-device"], to: commute)
        let restored = PlaylistGrouping.decode(grouping.encoded())
        #expect(restored == grouping)
        #expect(restored.groups.first?.name == "通勤")
        #expect(restored.groupID(for: ordinary) == commute)
        #expect(restored.groupID(for: smart) == nil)
        #expect(restored.groupID(for: "playlist:not-loaded-on-this-device") == commute)
    }

    @Test func movingReplacesOneGroupAndDissolvingKeepsOtherGroups() throws {
        var grouping = PlaylistGrouping()
        let createdFirst = grouping.create(name: "通勤")
        let first = try #require(createdFirst)
        let createdSecond = grouping.create(name: "学习")
        let second = try #require(createdSecond)
        grouping.move(["a", "b"], to: first)
        grouping.move(["a"], to: second)
        grouping.move(["b"], to: "missing-group")
        #expect(grouping.groupID(for: "a") == second)
        #expect(grouping.groupID(for: "b") == first)
        grouping.dissolve(id: first)
        #expect(grouping.groupID(for: "a") == second)
        #expect(grouping.groupID(for: "b") == nil)
        #expect(grouping.groups.map(\.id) == [second])
        grouping.move(["a"], to: nil)
        #expect(grouping.memberships.isEmpty)
    }

    @Test func reorderVisibleGroupsPreservesOtherSlotsAndLatestAssignments() throws {
        var grouping = PlaylistGrouping()
        for name in ["早晨", "隐藏", "待删除", "傍晚"] { grouping.create(name: name) }
        let ids = grouping.groups.map(\.id)
        let draft = [ids[3], ids[2], ids[0]]
        grouping.move(["smart:evening", "playlist:unloaded"], to: ids[3])
        grouping.dissolve(id: ids[2])
        grouping.rename(id: ids[3], name: "夜晚")
        grouping.create(name: "新增")
        grouping.move(["playlist:new"], to: ids[0])
        let memberships = grouping.memberships

        grouping.reorderGroups(draft)

        let restored = PlaylistGrouping.decode(grouping.encoded())
        #expect(restored.groups.map(\.name) == ["夜晚", "隐藏", "早晨", "新增"])
        #expect(restored.memberships == memberships)
        #expect(restored.groupID(for: "smart:evening") == restored.groups.first?.id)
        #expect(restored.groupID(for: "playlist:new") == ids[0])
    }

    @Test func namesAreValidatedWithoutLosingAssignments() throws {
        var grouping = PlaylistGrouping()
        let created = grouping.create(name: "Focus")
        let id = try #require(created)
        let duplicate = grouping.create(name: " focus ")
        let empty = grouping.create(name: " \n ")
        #expect(duplicate == nil)
        #expect(empty == nil)
        grouping.move(["a"], to: id)
        grouping.rename(id: id, name: " Study ")
        #expect(grouping.groups.first?.name == "Study")
        #expect(grouping.groupID(for: "a") == id)
        grouping.rename(id: id, name: " ")
        #expect(grouping.groups.first?.name == "Study")
        #expect(PlaylistGrouping.decode("invalid").groups.isEmpty)
    }

    @Test func playbackCombinesOnlyGroupMembersInListOrderWithoutRepeatingSongs() throws {
        var grouping = PlaylistGrouping()
        let created = grouping.create(name: "通勤")
        let id = try #require(created)
        let morning = Playlist(id: "morning", name: "晨间")
        let evening = Playlist(id: "evening", name: "傍晚")
        let rules = SmartPlaylist(id: "rules", name: "最近收藏")
        let ai = SmartPlaylist(id: "ai", name: "推荐", kind: .ai)
        grouping.move([PlaylistGrouping.reference(id: evening.id),
                       PlaylistGrouping.reference(id: morning.id),
                       PlaylistGrouping.reference(id: ai.id, smart: true),
                       PlaylistGrouping.reference(id: rules.id, smart: true),
                       PlaylistGrouping.reference(id: "unloaded")], to: id)

        var resolvedPlaylists: [String] = []
        var resolvedSmartPlaylists: [String] = []
        let queue = grouping.playbackSongIDs(
            for: id,
            playlists: [Playlist(id: rules.id, name: "其他"), morning, evening],
            smartPlaylists: [rules, SmartPlaylist(id: morning.id, name: "其他"), ai],
            songIDsForPlaylist: { playlist in
                resolvedPlaylists.append(playlist.id)
                return playlist.id == morning.id ? ["b", "a"] : ["a", "c"]
            },
            songIDsForSmartPlaylist: { smart in
                resolvedSmartPlaylists.append(smart.id)
                return smart.id == rules.id ? ["d", "c"] : ["a", "e"]
            }
        )
        #expect(resolvedPlaylists == [morning.id, evening.id])
        #expect(resolvedSmartPlaylists == [rules.id, ai.id])
        #expect(queue == ["b", "a", "c", "d", "e"])
    }

    @Test func groupWithOnlyUnloadedOrEmptyPlaylistsHasNoPlaybackQueue() throws {
        var grouping = PlaylistGrouping()
        let created = grouping.create(name: "通勤")
        let id = try #require(created)
        let empty = Playlist(id: "empty", name: "新歌单")
        grouping.move([PlaylistGrouping.reference(id: empty.id),
                       PlaylistGrouping.reference(id: "unloaded", smart: true)], to: id)
        let queue = grouping.playbackSongIDs(
            for: id, playlists: [empty], smartPlaylists: [],
            songIDsForPlaylist: { _ in [] }, songIDsForSmartPlaylist: { _ in ["outside"] }
        )
        #expect(queue.isEmpty)
    }
}
