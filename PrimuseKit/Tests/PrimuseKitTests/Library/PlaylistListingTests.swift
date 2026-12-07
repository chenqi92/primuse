import Foundation
import Testing
@testable import PrimuseKit

@Suite("Playlist listing memo")
struct PlaylistListingTests {
    private static let excluded: Set<String> = ["primuse.system.disliked"]

    private func filter(
        hidden: Set<String> = [], hidesAppleMusic: Bool = false, excluded: Set<String> = PlaylistListingTests.excluded
    ) -> PlaylistListingFilter {
        PlaylistListingFilter(hiddenBySource: hidden, hidesAppleMusicMirrors: hidesAppleMusic, excludedIDs: excluded)
    }

    private func serverID(_ source: String, _ remote: String) -> String {
        ServerPlaylistIdentity.playlistIDPrefix + "\(source).\(remote)"
    }

    private func suppression(_ playlistID: String) -> (String, MirrorPlaylistSuppression) {
        let key = MirrorPlaylistSuppressionPolicy.key(forPlaylistID: playlistID)!
        let value = MirrorPlaylistSuppression(
            key: key, playlistID: playlistID, displayName: playlistID, hiddenAt: Date(timeIntervalSince1970: 1)
        )
        return (value.id, value)
    }

    private func ids(_ playlists: [Playlist]) -> Set<String> {
        Set(playlists.map(\.id))
    }

    /// 改之前 `MusicLibrary.playlists` 的筛法(按拼好的键查字典),用来对照。
    private func legacyListed(
        _ playlists: [Playlist], suppressions: [String: MirrorPlaylistSuppression], filter: PlaylistListingFilter
    ) -> [Playlist] {
        playlists.filter { playlist in
            guard !playlist.isDeleted else { return false }
            guard !filter.excludedIDs.contains(playlist.id) else { return false }
            if let key = MirrorPlaylistSuppressionPolicy.key(forPlaylistID: playlist.id),
               suppressions["\(key.sourceID)\u{1F}\(key.remotePlaylistID)"] != nil {
                return false
            }
            guard !filter.hiddenBySource.contains(playlist.id) else { return false }
            return !filter.hidesAppleMusicMirrors || !AppleMusicLibraryIdentity.isMirrorPlaylist(playlist.id)
        }
    }

    /// 普通歌单、服务器镜像、Apple Music 镜像、删掉的、记录用的混在一起。
    private func makePlaylists(_ count: Int) -> [Playlist] {
        (0..<count).map { index in
            switch index % 5 {
            case 0: return Playlist(id: "user-\(index)", name: "User \(index)")
            case 1: return Playlist(id: serverID("src\(index % 3)", "r\(index)"), name: "Server \(index)")
            case 2: return Playlist(id: AppleMusicLibraryIdentity.userPlaylistIDPrefix + "am\(index)", name: "AM \(index)")
            case 3: return Playlist(id: "gone-\(index)", name: "Gone \(index)", isDeleted: true)
            default: return Playlist(id: index == 4 ? "primuse.system.disliked" : "user-\(index)", name: "Other \(index)")
            }
        }
    }

    @Test func repeatedReadsWithUnchangedInputsFilterOnce() {
        let all = makePlaylists(50)
        let suppressions = Dictionary(uniqueKeysWithValues: [suppression(all[1].id)])
        var memo = PlaylistListingMemo()
        let first = memo.listed(all, suppressions: suppressions, filter: filter())
        for _ in 0..<40 {
            let again = memo.listed(all, suppressions: suppressions, filter: filter())
            #expect(again == first)
        }
        #expect(memo.computeCount == 1)
        #expect(first == legacyListed(all, suppressions: suppressions, filter: filter()))
        #expect(!ids(first).contains(all[1].id))
    }

    @Test func sameContentInAFreshArrayDoesNotRefilter() {
        let all = makePlaylists(20)
        var memo = PlaylistListingMemo()
        _ = memo.listed(all, suppressions: [:], filter: filter())
        var copy = all
        copy.append(Playlist(id: "tmp", name: "tmp"))
        copy.removeLast()
        _ = memo.listed(copy, suppressions: [:], filter: filter())
        _ = memo.listed(copy, suppressions: [:], filter: filter())
        #expect(memo.computeCount == 1)
    }

    @Test func playlistChangesRefilterAndShowTheNewValues() {
        var all = makePlaylists(20)
        var memo = PlaylistListingMemo()
        _ = memo.listed(all, suppressions: [:], filter: filter())

        all[0].name = "Renamed"
        let renamed = memo.listed(all, suppressions: [:], filter: filter())
        #expect(memo.computeCount == 2)
        #expect(renamed.first?.name == "Renamed")

        all[0].isDeleted = true
        let deleted = memo.listed(all, suppressions: [:], filter: filter())
        #expect(memo.computeCount == 3)
        #expect(!ids(deleted).contains(all[0].id))

        all.insert(Playlist(id: "new", name: "New"), at: 0)
        let inserted = memo.listed(all, suppressions: [:], filter: filter())
        #expect(memo.computeCount == 4)
        #expect(inserted.first?.id == "new")
    }

    @Test func hidingAndRestoringAMirrorRefilters() {
        let all = makePlaylists(20)
        let mirrorID = all[6].id
        var memo = PlaylistListingMemo()
        let before = memo.listed(all, suppressions: [:], filter: filter())
        #expect(ids(before).contains(mirrorID))

        let hidden = Dictionary(uniqueKeysWithValues: [suppression(mirrorID)])
        let afterHide = memo.listed(all, suppressions: hidden, filter: filter())
        #expect(memo.computeCount == 2)
        #expect(!ids(afterHide).contains(mirrorID))

        let afterRestore = memo.listed(all, suppressions: [:], filter: filter())
        #expect(memo.computeCount == 3)
        #expect(afterRestore == before)
    }

    @Test func eachFilterConditionRefilters() {
        let all = makePlaylists(20)
        var memo = PlaylistListingMemo()
        _ = memo.listed(all, suppressions: [:], filter: filter())

        let bySource = memo.listed(all, suppressions: [:], filter: filter(hidden: [all[0].id]))
        #expect(memo.computeCount == 2)
        #expect(!ids(bySource).contains(all[0].id))

        let noAppleMusic = memo.listed(all, suppressions: [:], filter: filter(hidden: [all[0].id], hidesAppleMusic: true))
        #expect(memo.computeCount == 3)
        let appleMusicMirrors = noAppleMusic.filter { AppleMusicLibraryIdentity.isMirrorPlaylist($0.id) }
        #expect(appleMusicMirrors.isEmpty)

        let noExclusions = memo.listed(all, suppressions: [:], filter: filter(hidden: [all[0].id], hidesAppleMusic: true, excluded: []))
        #expect(memo.computeCount == 4)
        #expect(ids(noExclusions).contains("primuse.system.disliked"))
    }

    @Test func matchesTheLegacyFilterInOrder() {
        let all = makePlaylists(200)
        let mirrors = stride(from: 1, to: 200, by: 7).map { all[$0].id }
            .filter { MirrorPlaylistSuppressionPolicy.key(forPlaylistID: $0) != nil }
        let suppressions = Dictionary(uniqueKeysWithValues: mirrors.map { suppression($0) })
        for condition in [filter(), filter(hidden: [all[5].id, all[10].id]), filter(hidesAppleMusic: true)] {
            var memo = PlaylistListingMemo()
            let listed = memo.listed(all, suppressions: suppressions, filter: condition)
            #expect(listed == legacyListed(all, suppressions: suppressions, filter: condition))
        }
    }

    /// 微基准:一次资料库首页重画约问 30 遍歌单列表,连画 20 次。只比较筛的那一步,不代表界面上的延迟。
    @Test func repeatedReadsCostMeasurement() {
        let all = makePlaylists(2_000)
        let suppressions = Dictionary(uniqueKeysWithValues: stride(from: 1, to: 2_000, by: 5).prefix(100).map { suppression(all[$0].id) })
        let reads = 30 * 20
        let clock = ContinuousClock()
        var legacyCount = 0
        let legacy = clock.measure {
            for _ in 0..<reads { legacyCount &+= legacyListed(all, suppressions: suppressions, filter: filter()).count }
        }
        var memo = PlaylistListingMemo()
        var memoCount = 0
        let memoized = clock.measure {
            for _ in 0..<reads { memoCount &+= memo.listed(all, suppressions: suppressions, filter: filter()).count }
        }
        print("📏 playlist listing: \(reads) reads of 2,000 playlists — legacy filter=\(legacy) (\(reads) filters), "
            + "memo=\(memoized) (\(memo.computeCount) filter)")
        #expect(legacyCount == memoCount)
        #expect(memo.computeCount == 1)
    }
}
