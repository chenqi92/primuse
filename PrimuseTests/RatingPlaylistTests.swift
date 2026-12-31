import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 按评分收歌的歌单:命中的歌跟着打分变,换过账号的旧评分不算,车机上的列表也跟着重算。
@MainActor
final class RatingPlaylistTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("RatingPlaylist-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeLibrary() async -> MusicLibrary {
        let library = MusicLibrary(storageDirectory: directory)
        let songs = (1...6).map { index in
            Song(id: "s-\(index)", title: "Harbour \(index)", albumTitle: "Paper Boats", artistName: "The Placeholders",
                 fileFormat: .flac, filePath: "/Boats/\(index).flac", sourceID: "source")
        }
        library.addSongs(songs, affectedSourceIDs: ["source"])
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        return library
    }

    private func rate(_ stars: Int?, _ id: String, in library: MusicLibrary) {
        library.updateLibraryReview(for: .song(id), rating: stars, comment: "")
    }

    private func matched(_ smart: SmartPlaylist, in library: MusicLibrary) async -> Set<String>? {
        await SmartPlaylistEngine.matchedSongIDsReportingFailure(smart, in: library, history: .shared).map(Set.init)
    }

    func testAnUpdatingPlaylistFollowsTheRatings() async throws {
        let library = await makeLibrary()
        let smart = try XCTUnwrap(SmartPlaylistRatingPolicy.smartPlaylist(name: "Keepers", selection: [4, 5]))
        library.saveSmartPlaylist(smart)
        var ids = await matched(smart, in: library)
        XCTAssertEqual(ids, [], "Nothing is rated yet")

        rate(5, "s-1", in: library)
        rate(4, "s-2", in: library)
        rate(2, "s-3", in: library)
        ids = await matched(smart, in: library)
        XCTAssertEqual(ids, ["s-1", "s-2"])

        rate(4, "s-3", in: library)
        rate(1, "s-1", in: library)
        rate(nil, "s-2", in: library)
        ids = await matched(smart, in: library)
        XCTAssertEqual(ids, ["s-3"])
    }

    func testPlaylistsWithoutRatingRulesAreNotRecomputedByRatings() async throws {
        let library = await makeLibrary()
        let plain = SmartPlaylist(name: "All", rules: [SmartPlaylistRule(field: .title, op: .contains, value: "Harbour")])
        let rated = try XCTUnwrap(SmartPlaylistRatingPolicy.smartPlaylist(name: "Low", selection: [1, 2, 3]))
        let plainToken = SmartPlaylistEngine.matchToken(for: plain, in: library, history: .shared)
        let ratedToken = SmartPlaylistEngine.matchToken(for: rated, in: library, history: .shared)
        rate(3, "s-1", in: library)
        XCTAssertEqual(SmartPlaylistEngine.matchToken(for: plain, in: library, history: .shared), plainToken)
        XCTAssertNotEqual(SmartPlaylistEngine.matchToken(for: rated, in: library, history: .shared), ratedToken)
    }

    func testRatingsFromAnAccountTheSourceNoLongerUsesDoNotCount() async throws {
        let library = await makeLibrary()
        var account = "first"
        library.serverRatingTargetProvider = {
            ServerSongRatingTarget(sourceID: $0.sourceID, itemID: $0.filePath, accountFingerprint: account)
        }
        rate(5, "s-1", in: library)
        rate(5, "s-2", in: library)
        XCTAssertEqual(Set(SongRatingIndex.starsForCurrentAccounts(in: library).keys), ["s-1", "s-2"])

        account = "second"
        rate(5, "s-3", in: library)
        XCTAssertEqual(Set(SongRatingIndex.starsForCurrentAccounts(in: library).keys), ["s-3"])
        XCTAssertNil(library.libraryReview(for: .song("s-1"))?.rating, "The song page shows no stars either")
    }

    func testTheCarListFollowsTheRatings() async throws {
        let library = await makeLibrary()
        let smart = try XCTUnwrap(SmartPlaylistRatingPolicy.smartPlaylist(name: "Ones", selection: [1]))
        library.saveSmartPlaylist(smart)
        rate(1, "s-4", in: library)
        let lists = CarPlayCatalogLists()
        let before = await answer(["s-4"]) { lists.smartPlaylistSongs(smart.id, in: library) }
        XCTAssertTrue(before)
        rate(1, "s-5", in: library)
        let after = await answer(["s-4", "s-5"]) { lists.smartPlaylistSongs(smart.id, in: library) }
        XCTAssertTrue(after)
    }

    /// 列表在后台算:先给「还没有」或上一份,算好之后再问才是新的那份。
    private func answer(_ expected: Set<String>, _ read: () -> [Song]?) async -> Bool {
        for _ in 0..<300 {
            if let songs = read(), Set(songs.map(\.id)) == expected { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}
