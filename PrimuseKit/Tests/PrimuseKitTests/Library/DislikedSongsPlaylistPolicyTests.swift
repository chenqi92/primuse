import Foundation
import Testing
@testable import PrimuseKit

@Suite("Disliked songs playlist listing")
struct DislikedSongsPlaylistPolicyTests {
    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "DislikedSongsPlaylistPolicyTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        return (defaults, suite)
    }

    @Test func showsByDefaultUntilTurnedOff() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(DislikedSongsPlaylistPolicy.showsInPlaylistList(in: defaults))

        defaults.set(false, forKey: DislikedSongsPlaylistPolicy.showsInPlaylistListKey)
        #expect(!DislikedSongsPlaylistPolicy.showsInPlaylistList(in: defaults))

        defaults.set(true, forKey: DislikedSongsPlaylistPolicy.showsInPlaylistListKey)
        #expect(DislikedSongsPlaylistPolicy.showsInPlaylistList(in: defaults))
    }

    @Test("列表里只把不喜欢的歌压暗带标记,「不喜欢的歌」那张里不标")
    func rowMarkingSkipsTheDislikedList() {
        #expect(DislikedSongsPlaylistPolicy.marksRow(isDisliked: true, listsDislikedSongs: false))
        #expect(!DislikedSongsPlaylistPolicy.marksRow(isDisliked: false, listsDislikedSongs: false))
        #expect(!DislikedSongsPlaylistPolicy.marksRow(isDisliked: true, listsDislikedSongs: true))
        #expect(DislikedSongsPlaylistPolicy.dimmedRowOpacity > 0 && DislikedSongsPlaylistPolicy.dimmedRowOpacity < 1)
    }

    @Test func listedOnlyWithEntriesAndWhenShown() {
        #expect(!DislikedSongsPlaylistPolicy.isListed(entryCount: 0, showsInPlaylistList: true))
        #expect(DislikedSongsPlaylistPolicy.isListed(entryCount: 1, showsInPlaylistList: true))
        #expect(!DislikedSongsPlaylistPolicy.isListed(entryCount: 12, showsInPlaylistList: false))
    }

    @Test func settingTravelsWithSettingsSync() {
        #expect(DislikedSongsPlaylistPolicy.preferenceKeys == [DislikedSongsPlaylistPolicy.showsInPlaylistListKey])
    }
}
