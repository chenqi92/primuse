import Foundation
import Testing
@testable import PrimuseKit

/// 首页「我的歌单」放哪些、叫什么(MSG-202):怎么存、怎么排、列不出来的怎么留。
@Suite("Home playlist selection")
struct HomePlaylistSelectionTests {
    private let morning = Playlist(id: "morning", name: "Morning Jazz")
    private let evening = Playlist(id: "evening", name: "Evening Synth")
    private let onServer = Playlist(
        id: ServerPlaylistIdentity.playlistID(sourceID: "nas", serverPlaylistID: "7"), name: "From Server"
    )
    private let rules = SmartPlaylist(id: "rules", name: "Fresh Picks")
    private let ai = SmartPlaylist(id: "ai", name: "Rainy Day", kind: .ai)

    private func reference(_ playlist: Playlist) -> String { PlaylistGrouping.reference(id: playlist.id) }
    private func reference(_ smart: SmartPlaylist) -> String { PlaylistGrouping.reference(id: smart.id, smart: true) }

    @Test("没设过时放全部,存档是空的")
    func defaultsToEverything() {
        let untouched = HomePlaylistSelection()
        #expect(untouched.scope == .all)
        #expect(untouched.references.isEmpty)
        #expect(untouched.encoded() == "")
        #expect(HomePlaylistSelection.decode("") == untouched)
        for key in HomePlaylistSelection.preferenceKeys {
            #expect(!key.contains("."), "a dotted key makes @AppStorage watch every defaults write")
        }
        #expect(Set(HomePlaylistSelection.preferenceKeys).count == 2)
    }

    @Test("存取往返,同样的内容编出同样的字符串")
    func roundTripIsStable() {
        let selection = HomePlaylistSelection(
            scope: .chosen, references: [reference(evening), reference(rules), reference(onServer)]
        )
        let encoded = selection.encoded()
        #expect(HomePlaylistSelection.decode(encoded) == selection)
        #expect(HomePlaylistSelection.decode(encoded).encoded() == encoded)
        // 只换了「放哪些」、一个都没选:也是一种设置,不能存成没设过。
        let none = HomePlaylistSelection(scope: .chosen)
        #expect(!none.encoded().isEmpty)
        #expect(HomePlaylistSelection.decode(none.encoded()) == none)
    }

    @Test("坏的存档当没设过,更新的版本写的认得多少留多少")
    func unreadableAndNewerData() {
        for raw in ["not json", "[1,2]", "null", #"{"references":"playlist:a"}"#, #"{"scope":"chosen""#] {
            #expect(HomePlaylistSelection.decode(raw) == HomePlaylistSelection(), "\(raw)")
        }
        let newer = HomePlaylistSelection.decode(
            #"{"scope":"recent","references":["playlist:a","","folder:b","playlist:a"],"later":true}"#
        )
        #expect(newer.scope == .all)
        #expect(newer.references == ["playlist:a", "folder:b"])
    }

    @Test("换回全部时选中的还记着")
    func switchingBackToEverythingKeepsTheChoice() {
        var selection = HomePlaylistSelection(scope: .chosen, references: [reference(evening), reference(morning)])
        selection.scope = .all
        var restored = HomePlaylistSelection.decode(selection.encoded())
        #expect(restored.scope == .all)
        restored.scope = .chosen
        #expect(restored.references == [reference(evening), reference(morning)])
    }

    @Test("新选的接在后面,再点一次是取消,整组选上不挪已经选过的")
    func addingTogglingAndRemoving() {
        var selection = HomePlaylistSelection(scope: .chosen)
        selection.toggle("playlist:b")
        selection.toggle("playlist:a")
        #expect(selection.references == ["playlist:b", "playlist:a"])
        selection.add(["playlist:c", "playlist:a", "playlist:d", "playlist:c", ""])
        #expect(selection.references == ["playlist:b", "playlist:a", "playlist:c", "playlist:d"])
        selection.toggle("playlist:b")
        #expect(!selection.contains("playlist:b"))
        selection.remove(["playlist:d", "playlist:never-chosen"])
        #expect(selection.references == ["playlist:a", "playlist:c"])
    }

    @Test("按选中的先后放,歌单页怎么排都不影响;智能歌单也能放")
    func showsInTheChosenOrder() {
        let selection = HomePlaylistSelection(
            scope: .chosen, references: [reference(onServer), reference(ai), reference(morning)]
        )
        let expected: [HomePlaylistEntry] = [.playlist(onServer), .smart(ai), .playlist(morning)]
        #expect(selection.resolve(playlists: [morning, evening, onServer], smartPlaylists: [rules, ai]) == expected)
        #expect(selection.resolve(playlists: [onServer, evening, morning], smartPlaylists: [ai, rules]) == expected)
        #expect(expected.map(\.name) == ["From Server", "Rainy Day", "Morning Jazz"])
    }

    @Test("普通歌单和智能歌单同一个 id 是两样东西")
    func sameIdentifierInBothKinds() {
        let ordinary = Playlist(id: "same", name: "Ordinary")
        let smart = SmartPlaylist(id: "same", name: "Smart")
        let selection = HomePlaylistSelection(scope: .chosen, references: ["smart:same"])
        #expect(selection.resolve(playlists: [ordinary], smartPlaylists: [smart]) == [.smart(smart)])
        #expect(selection.resolve(playlists: [ordinary], smartPlaylists: []).isEmpty)
    }

    @Test("藏起来、删掉、源停用了的不放,也不从选择里丢掉,回来以后还在原来的位置")
    func missingPlaylistsComeBackInPlace() {
        let selection = HomePlaylistSelection(
            scope: .chosen, references: [reference(morning), reference(onServer), reference(evening)]
        )
        #expect(selection.resolve(playlists: [evening, morning], smartPlaylists: []) == [.playlist(morning), .playlist(evening)])
        #expect(selection.resolve(playlists: [], smartPlaylists: []).isEmpty)
        #expect(selection.references.count == 3)
        #expect(selection.resolve(playlists: [evening, onServer, morning], smartPlaylists: []) == [
            .playlist(morning), .playlist(onServer), .playlist(evening),
        ])

        // 藏起来的歌单不在传进来的那份里(同歌单页的主列表);取消隐藏又回来。
        var visibility = PlaylistVisibility(hiding: [reference(morning)])
        let grouping = PlaylistGrouping()
        let all = [morning, evening]
        #expect(selection.resolve(playlists: visibility.visible(all, grouping: grouping), smartPlaylists: []) == [.playlist(evening)])
        visibility.unhide([reference(morning)])
        #expect(selection.resolve(playlists: visibility.visible(all, grouping: grouping), smartPlaylists: []).count == 2)
    }

    @Test("拖动只换列出来的,列不出来的留在原位")
    func movingKeepsUnlistedPlaylistsInPlace() {
        var selection = HomePlaylistSelection(
            scope: .chosen, references: ["playlist:a", "playlist:off", "playlist:b", "playlist:c", "smart:gone"]
        )
        let listed = ["playlist:a", "playlist:b", "playlist:c"]
        selection.move(listed: listed, fromOffsets: IndexSet(integer: 2), toOffset: 0)
        #expect(selection.references == ["playlist:c", "playlist:off", "playlist:a", "playlist:b", "smart:gone"])
        selection.move(listed: ["playlist:c", "playlist:a", "playlist:b"], fromOffsets: IndexSet(integer: 0), toOffset: 3)
        #expect(selection.references == ["playlist:a", "playlist:off", "playlist:b", "playlist:c", "smart:gone"])
        // 面板开着时别处改过:下标越界、已经取消的引用都不会弄丢别的。
        selection.move(listed: ["playlist:a", "playlist:removed"], fromOffsets: IndexSet(integer: 5), toOffset: 0)
        #expect(selection.references == ["playlist:a", "playlist:off", "playlist:b", "playlist:c", "smart:gone"])
    }

    @Test("列不出来的问过才拿掉:只拿掉问到的那几个里仍然列不出来的,其余的先后不变")
    func forgettingDropsOnlyWhatWasAskedAndIsStillMissing() {
        var selection = HomePlaylistSelection(
            scope: .chosen, references: ["playlist:a", "playlist:off", "smart:gone", "playlist:b"]
        )
        #expect(selection.missing(from: ["playlist:b", "playlist:a", "playlist:never-chosen"]) == ["playlist:off", "smart:gone"])
        #expect(selection.missing(from: selection.references).isEmpty)
        let asked = selection.missing(from: ["playlist:a", "playlist:b"])

        // 问着的时候音乐源重新启用,一张回来了;别的设备又选了一张,这里还列不出来。
        selection.add(["playlist:elsewhere"])
        let listed = ["playlist:a", "playlist:off", "playlist:b"]
        selection.forget(asked, listed: listed)
        #expect(selection.references == ["playlist:a", "playlist:off", "playlist:b", "playlist:elsewhere"])
        #expect(selection.missing(from: listed) == ["playlist:elsewhere"])
        #expect(selection.scope == .chosen)
    }

    @Test("标题去掉两头空白,太长截断,空的用原来的")
    func titleFallsBackWhenBlank() {
        #expect(HomePlaylistSelection.title("") == nil)
        #expect(HomePlaylistSelection.title(" \n ") == nil)
        #expect(HomePlaylistSelection.title("  Commute ") == "Commute")
        let long = String(repeating: "长", count: 60)
        #expect(HomePlaylistSelection.title(long)?.count == HomePlaylistSelection.maximumTitleLength)
    }
}
