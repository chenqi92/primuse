import Foundation
import Testing
@testable import PrimuseKit

@Suite("Keep a playlist in sync with a server playlist")
struct PlaylistServerLinkTests {
    private typealias Reconcile = ServerPlaylistMirrorReconciliation
    private let date = Date(timeIntervalSince1970: 1_800_000_000)

    private func link(_ playlistID: String = "local", server: String = "srv-1", mode: PlaylistServerLink.Mode = .mirror,
                      updatedAt: Date? = nil, removed: Bool = false) -> PlaylistServerLink {
        PlaylistServerLink(
            playlistID: playlistID, sourceID: "navidrome", serverPlaylistID: server, serverPlaylistName: "不喜欢 · Primuse",
            mode: mode, createdByPrimuse: true, updatedAt: updatedAt ?? date, isRemoved: removed
        )
    }

    // MARK: - 对齐

    @Test func mirrorAddsWhatIsMissingAndRemovesWhatIsExtra() throws {
        let plan = try #require(Reconcile.plan(local: ["a", "b", "c"], server: ["b", "x", "a"], mode: .mirror))
        #expect(plan.toAdd == ["c"])
        #expect(plan.toRemove == ["x"])
    }

    @Test func duplicatesAreNeitherAddedTwiceNorMistakenForExtras() throws {
        // 本地同一首出现两次、服务器上已经有一份:不再加;服务器上重复的那首本地有,也不删。
        let plan = try #require(Reconcile.plan(local: ["a", "b", "a", "c", "c"], server: ["a", "a", "z", "z"], mode: .mirror))
        #expect(plan.toAdd == ["b", "c"])
        #expect(plan.toRemove == ["z"])
        // 另一台设备刚好已经加过这几首:什么也不做。
        let settled = try #require(Reconcile.plan(local: ["a", "b"], server: ["b", "a", "a"], mode: .mirror))
        #expect(settled.isEmpty)
    }

    @Test func unreadableServerMembersMeanDoingNothing() {
        #expect(Reconcile.plan(local: ["a"], server: nil, mode: .mirror) == nil)
        #expect(Reconcile.plan(local: [], server: nil, mode: .appendOnly) == nil)
    }

    @Test func appendOnlyNeverRemoves() throws {
        let plan = try #require(Reconcile.plan(local: ["a", "b"], server: ["x", "a"], mode: .appendOnly))
        #expect(plan.toAdd == ["b"])
        #expect(plan.toRemove.isEmpty)
        let empty = try #require(Reconcile.plan(local: [], server: ["x", "y"], mode: .appendOnly))
        #expect(empty.isEmpty)
    }

    @Test func additionsFollowTheLocalOrderAndRemovalsTheServerOrder() throws {
        let plan = try #require(Reconcile.plan(local: ["d", "b", "e", "a"], server: ["q", "a", "p", "b", "o"], mode: .mirror))
        #expect(plan.toAdd == ["d", "e"])
        #expect(plan.toRemove == ["q", "p", "o"])
    }

    @Test func incompleteLocalMembersOnlyAdd() throws {
        let plan = try #require(Reconcile.plan(local: ["a"], server: ["a", "x"], mode: .mirror, localIsComplete: false))
        #expect(plan.toAdd.isEmpty)
        #expect(plan.toRemove.isEmpty, "members this device has not matched yet may be the extras")
    }

    @Test func emptyLocalMirrorClearsTheServerPlaylist() throws {
        let plan = try #require(Reconcile.plan(local: [], server: ["a", "b"], mode: .mirror))
        #expect(plan.toRemove == ["a", "b"])
    }

    // MARK: - 模式与入口

    @Test func defaultModeAndDowngrade() {
        #expect(PlaylistServerLinkPolicy.defaultMode(createdNewPlaylist: true, supportsRemoving: true) == .mirror)
        #expect(PlaylistServerLinkPolicy.defaultMode(createdNewPlaylist: false, supportsRemoving: true) == nil)
        #expect(PlaylistServerLinkPolicy.defaultMode(createdNewPlaylist: true, supportsRemoving: false) == .appendOnly)
        #expect(PlaylistServerLinkPolicy.defaultMode(createdNewPlaylist: false, supportsRemoving: false) == .appendOnly)
        #expect(PlaylistServerLinkPolicy.effectiveMode(.mirror, supportsRemoving: false) == .appendOnly)
        #expect(PlaylistServerLinkPolicy.effectiveMode(.mirror, supportsRemoving: true) == .mirror)
        #expect(PlaylistServerLinkPolicy.effectiveMode(.appendOnly, supportsRemoving: true) == .appendOnly)
    }

    @Test func onlyRemovingServersSupportMirroring() {
        #expect(ServerPlaylistWritebackPolicy.supportsRemoving(.navidrome))
        #expect(ServerPlaylistWritebackPolicy.supportsRemoving(.subsonic))
        #expect(!ServerPlaylistWritebackPolicy.supportsRemoving(.jellyfin))
        #expect(!ServerPlaylistWritebackPolicy.supportsRemoving(.plex))
    }

    @Test func eligiblePlaylists() {
        func eligible(_ id: String, manual: Bool = true) -> Bool {
            PlaylistServerLinkPolicy.isEligible(
                playlistID: id, allowsManualSongMembership: manual,
                likedPlaylistID: "primuse.system.liked", dislikedPlaylistID: "primuse.system.disliked"
            )
        }
        #expect(eligible("my-playlist"))
        #expect(eligible("primuse.system.disliked"))
        #expect(!eligible("primuse.system.liked"))
        #expect(!eligible(ServerPlaylistIdentity.playlistID(sourceID: "s", serverPlaylistID: "p")))
        #expect(!eligible(AppleMusicLibraryIdentity.systemPlaylistID))
        #expect(!eligible("folder-bound", manual: false))
    }

    // MARK: - 存储与合并

    @Test func documentMergesByLatestChangeAndRemovalSticks() throws {
        let older = PlaylistServerLinkDocument(links: [link(mode: .mirror, updatedAt: date)])
        let newer = PlaylistServerLinkDocument(links: [link(mode: .appendOnly, updatedAt: date.addingTimeInterval(10))])
        #expect(PlaylistServerLinkDocument.merged(older, newer, now: date).activeLinks.first?.mode == .appendOnly)
        #expect(PlaylistServerLinkDocument.merged(newer, older, now: date).activeLinks.first?.mode == .appendOnly)

        let removed = newer.removing(linkID: link().id, at: date.addingTimeInterval(20))
        #expect(removed.activeLinks.isEmpty)
        // 别的设备那份旧的不能把解除了的关联带回来。
        #expect(PlaylistServerLinkDocument.merged(removed, older, now: date).activeLinks.isEmpty)
        // 一样晚时解除的赢。
        let tie = PlaylistServerLinkDocument(links: [link(updatedAt: date, removed: true)])
        #expect(PlaylistServerLinkDocument.merged(older, tie, now: date).activeLinks.isEmpty)
        // 之后重新关联同一个服务端歌单:更晚的那份让它重新开着。
        let relinked = try #require(removed.upserting(link(updatedAt: date.addingTimeInterval(30))))
        #expect(relinked.activeLinks.count == 1)
    }

    @Test func removalRecordsExpireAndTheDocumentIsCapped() throws {
        let removed = PlaylistServerLinkDocument(links: [link(updatedAt: date, removed: true)])
        #expect(removed.pruned(now: date.addingTimeInterval(PlaylistServerLinkDocument.removedRetention + 1)).links.isEmpty)
        #expect(removed.pruned(now: date.addingTimeInterval(60)).links.count == 1)

        var document = PlaylistServerLinkDocument()
        for index in 0..<PlaylistServerLinkDocument.maximumActiveLinks {
            document = try #require(document.upserting(link("p\(index)", updatedAt: date.addingTimeInterval(Double(index)))))
        }
        #expect(!document.canAddLink)
        #expect(document.upserting(link("one-more", updatedAt: date.addingTimeInterval(100))) == nil)
        // 改已有的那条照样可以。
        #expect(document.upserting(link("p0", mode: .appendOnly, updatedAt: date.addingTimeInterval(100))) != nil)
        #expect(document.links.count <= PlaylistServerLinkDocument.maximumEntries)
    }

    @Test func documentRoundTripsAndSkipsLinksItCannotRead() throws {
        let document = PlaylistServerLinkDocument(links: [link(), link("other", server: "srv-2", mode: .appendOnly)])
        let decoded = try #require(PlaylistServerLinkDocument.decode(document.encoded()))
        #expect(decoded == document)

        let json = Data("""
        {"version":1,"links":[
          {"playlistID":"a","sourceID":"s","serverPlaylistID":"p","mode":"mirror","updatedAt":"2027-01-15T08:00:00Z"},
          {"sourceID":"missing-playlist-id"},
          {"playlistID":"b","sourceID":"s","serverPlaylistID":"q","mode":"someFutureMode","futureField":1}
        ]}
        """.utf8)
        let lenient = try #require(PlaylistServerLinkDocument.decode(json))
        #expect(lenient.links.map(\.playlistID) == ["a", "b"])
        #expect(lenient.links.last?.mode == .appendOnly, "an unknown mode never deletes")
        #expect(PlaylistServerLinkDocument.decode(Data("garbage".utf8)) == nil)
    }

    @Test func statusKeepsTheLastSuccessAndClearsFailuresOnSuccess() {
        let failed = PlaylistServerLinkStatus().succeeded(at: date, added: 2, removed: 1)
            .failed(at: date.addingTimeInterval(5), reason: "offline")
        #expect(failed.isFailing)
        #expect(failed.lastSyncedAt == date)
        let recovered = failed.succeeded(at: date.addingTimeInterval(10), added: 0, removed: 0)
        #expect(!recovered.isFailing)
        #expect(recovered.lastFailureAt == nil)
        #expect(recovered.lastSyncedAt == date.addingTimeInterval(10))
    }
}
