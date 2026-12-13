import Foundation
import Testing
@testable import PrimuseKit

struct WrappedSnapshotTests {
    @Test func aPreviousYearSnapshotIsNeverPresentedAsAllTime() throws {
        let legacy = Data(#"{"year":2026,"totalHours":1,"topArtist":"Old","updatedAt":0}"#.utf8)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(WrappedSnapshot.self, from: legacy)
        }
        let current = WrappedSnapshot(totalPlays: 6_201, totalSeconds: 42, topArtist: "Sky", topSong: nil)
        let data = try JSONEncoder().encode(current)
        let loaded = try JSONDecoder().decode(WrappedSnapshot.self, from: data)
        #expect(loaded.totalPlays == 6_201)
        #expect(loaded.totalSeconds == 42)
        #expect(loaded.topArtist == "Sky")
    }
}
