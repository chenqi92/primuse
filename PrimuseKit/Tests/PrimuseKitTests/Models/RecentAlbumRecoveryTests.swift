import Foundation
import Testing
@testable import PrimuseKit

struct RecentAlbumRecoveryTests {
    @Test func legacyAlbumsSurviveMalformedAndFutureEntriesWithoutRewritingTheSnapshot() throws {
        let suite = "test.recent-albums.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let data = Data(#"""
        [
            {"id":"a","title":"Harbor","artistName":"Pier"},
            null, 5, {}, {"title":"Bad"},
            {"id":"b","title":"Future","artistName":"Bay","listeningSpace":"newCategory"},
            {"id":"a","title":"Older","artistName":"Pier"},
            {"id":"  ","title":"Unknown","artistName":"Pier"},
            {"id":"c","title":"Dawn","artistName":"Tide","songID":"s3","albumID":"m3"}
        ]
        """#.utf8)
        defaults.set(data, forKey: "recentAlbums")
        let recovered = RecentAlbumsStore.load(from: defaults)
        #expect(recovered.map(\.id) == ["a", "c"])
        #expect(recovered.first?.title == "Harbor")
        #expect(recovered.last?.songID == "s3")
        #expect(recovered.last?.albumID == "m3")
        #expect(defaults.data(forKey: "recentAlbums") == data)
    }

    @Test func snapshotIsBoundedEvenWhenWrittenByAnotherVersion() throws {
        let suite = "test.recent-albums.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let entries = (0..<20).map { RecentAlbumEntry(id: "\($0)", title: "Day", artistName: "Tide", coverImageName: nil) }
        defaults.set(try JSONEncoder().encode(entries), forKey: "recentAlbums")
        #expect(RecentAlbumsStore.load(from: defaults) == Array(entries.prefix(8)))
        defaults.set(Data("{}".utf8), forKey: "recentAlbums")
        #expect(RecentAlbumsStore.load(from: defaults).isEmpty)
    }
}
