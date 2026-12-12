import Foundation
import Testing
@testable import PrimuseKit

@Suite("Playlist visibility")
struct PlaylistVisibilityTests {
    private let morning = Playlist(id: "morning", name: "晨间")
    private let evening = Playlist(id: "evening", name: "傍晚")
    private let loose = Playlist(id: "loose", name: "散着的")
    private let rules = SmartPlaylist(id: "rules", name: "最近收藏")
    private let ai = SmartPlaylist(id: "ai", name: "推荐", kind: .ai)

    private func reference(_ playlist: Playlist) -> String { PlaylistGrouping.reference(id: playlist.id) }
    private func reference(_ smart: SmartPlaylist) -> String { PlaylistGrouping.reference(id: smart.id, smart: true) }

    /// 「通勤」里有晨间、傍晚和规则歌单;「学习」是空的。
    private func makeGrouping() throws -> (grouping: PlaylistGrouping, commute: String, study: String) {
        var grouping = PlaylistGrouping()
        let createdCommute = grouping.create(name: "通勤")
        let commute = try #require(createdCommute)
        let createdStudy = grouping.create(name: "学习")
        let study = try #require(createdStudy)
        grouping.move([reference(morning), reference(evening), reference(rules)], to: commute)
        return (grouping, commute, study)
    }

    @Test func hidingAndUnhidingOnlyTouchesTheGivenReferences() throws {
        let grouping = try makeGrouping().grouping
        var visibility = PlaylistVisibility()
        visibility.hide([reference(loose), reference(ai), ""])
        #expect(visibility.hiddenReferences == [reference(loose), reference(ai)])
        #expect(visibility.isHidden(reference(loose), in: grouping))
        #expect(!visibility.isHidden(reference(morning), in: grouping))
        // 普通歌单和智能歌单同一个 id 是两样东西。
        #expect(!visibility.contains(PlaylistGrouping.reference(id: ai.id)))

        visibility.unhide([reference(loose), "playlist:never-hidden"])
        #expect(visibility.hiddenReferences == [reference(ai)])
        #expect(visibility.visible([morning, loose, evening], grouping: grouping) == [morning, loose, evening])
        #expect(visibility.visible([rules, ai], grouping: grouping) == [rules])
    }

    @Test func hidingAGroupTakesItsPlaylistsAlongAndUnhidingBringsThemBack() throws {
        let (grouping, commute, _) = try makeGrouping()
        var visibility = PlaylistVisibility()
        visibility.hide([PlaylistVisibility.groupReference(id: commute)])
        #expect(visibility.isGroupHidden(commute))
        #expect(visibility.isHidden(reference(morning), in: grouping))
        #expect(visibility.isHidden(reference(rules), in: grouping))
        #expect(!visibility.contains(reference(morning)))
        #expect(visibility.visible([morning, loose, evening], grouping: grouping) == [loose])
        #expect(visibility.visible([rules, ai], grouping: grouping) == [ai])

        visibility.unhide([PlaylistVisibility.groupReference(id: commute)])
        #expect(visibility.isEmpty)
        #expect(visibility.visible([morning, loose, evening], grouping: grouping) == [morning, loose, evening])
    }

    @Test func aPlaylistHiddenOnItsOwnStaysHiddenWhenItsGroupIsUnhidden() throws {
        let (grouping, commute, _) = try makeGrouping()
        var visibility = PlaylistVisibility(hiding: [reference(evening), PlaylistVisibility.groupReference(id: commute)])
        visibility.unhide([PlaylistVisibility.groupReference(id: commute)])
        #expect(visibility.visible([morning, loose, evening], grouping: grouping) == [morning, loose])
    }

    @Test func encodingIsStableAndRoundTrips() throws {
        let visibility = PlaylistVisibility(hiding: ["smart:b", "group:c", "playlist:a", "playlist:a"])
        let encoded = visibility.encoded()
        #expect(encoded == #"["group:c","playlist:a","smart:b"]"#)
        #expect(PlaylistVisibility(hiding: ["playlist:a", "group:c", "smart:b"]).encoded() == encoded)
        #expect(PlaylistVisibility.decode(encoded) == visibility)
        // 什么都没藏时同没设过。
        #expect(PlaylistVisibility().encoded() == "")
        #expect(PlaylistVisibility.decode("").isEmpty)
    }

    @Test func unreadableDataFallsBackToNothingHidden() {
        for raw in ["invalid", "{\"hidden\":[\"playlist:a\"]}", "[1,2]", "null", "[\"playlist:a\""] {
            #expect(PlaylistVisibility.decode(raw).isEmpty, "\(raw)")
        }
    }

    @Test func pruningDropsOnlyGroupsThatNoLongerExist() throws {
        let made = try makeGrouping()
        var grouping = made.grouping
        let commute = made.commute, study = made.study
        var visibility = PlaylistVisibility(hiding: [
            PlaylistVisibility.groupReference(id: commute), PlaylistVisibility.groupReference(id: study),
            "group:dissolved-elsewhere", reference(loose), "playlist:only-on-another-device",
        ])
        grouping.dissolve(id: study)
        visibility.pruneGroups(notIn: grouping)
        #expect(visibility.hiddenReferences == [
            PlaylistVisibility.groupReference(id: commute), reference(loose), "playlist:only-on-another-device",
        ])
    }

    @Test func theMainListLeavesOutHiddenGroupsAndPlaylists() throws {
        let (grouping, commute, study) = try makeGrouping()
        let visibility = PlaylistVisibility(hiding: [reference(evening), reference(ai)])
        let sections = visibility.pageSections(
            playlists: [evening, loose, morning], smartPlaylists: [ai, rules], grouping: grouping, hiddenPage: false
        )
        #expect(sections.groups.map(\.id) == [commute, study])
        #expect(sections.groups.first?.playlists == [morning])
        #expect(sections.groups.first?.smartPlaylists == [rules])
        #expect(sections.playlists == [loose])
        #expect(sections.smartPlaylists.isEmpty)

        let groupHidden = PlaylistVisibility(hiding: [PlaylistVisibility.groupReference(id: commute)])
            .pageSections(playlists: [evening, loose, morning], smartPlaylists: [ai, rules], grouping: grouping, hiddenPage: false)
        #expect(groupHidden.groups.map(\.id) == [study])
        #expect(groupHidden.playlists == [loose])
        #expect(groupHidden.smartPlaylists == [ai])
    }

    @Test func theHiddenPageListsHiddenGroupsAndPlaylistsHiddenOnTheirOwn() throws {
        let (grouping, commute, study) = try makeGrouping()
        let visibility = PlaylistVisibility(hiding: [
            PlaylistVisibility.groupReference(id: commute), reference(evening), reference(loose), reference(ai),
        ])
        let sections = visibility.pageSections(
            playlists: [evening, loose, morning], smartPlaylists: [ai, rules], grouping: grouping, hiddenPage: true
        )
        // 分组里列只因分组藏起来的;本身藏起来的单独列(取消隐藏后回到原处或分组里)。
        #expect(sections.groups.map(\.id) == [commute])
        #expect(sections.groups.first?.playlists == [morning])
        #expect(sections.groups.first?.smartPlaylists == [rules])
        #expect(sections.playlists == [evening, loose])
        #expect(sections.smartPlaylists == [ai])
        #expect(sections.entryCount == 5)
        #expect(!sections.groups.contains { $0.id == study })

        let nothingHidden = PlaylistVisibility().pageSections(
            playlists: [evening, loose, morning], smartPlaylists: [ai, rules], grouping: grouping, hiddenPage: true
        )
        #expect(nothingHidden.isEmpty)
        #expect(nothingHidden.entryCount == 0)
    }

    @Test func anEmptyHiddenGroupStillCountsSoItCanBeFoundAgain() throws {
        let (grouping, _, study) = try makeGrouping()
        let sections = PlaylistVisibility(hiding: [PlaylistVisibility.groupReference(id: study)])
            .pageSections(playlists: [evening, loose, morning], smartPlaylists: [ai, rules], grouping: grouping, hiddenPage: true)
        #expect(sections.groups.map(\.id) == [study])
        #expect(sections.groups.first?.count == 0)
        #expect(sections.entryCount == 1)
    }
}
