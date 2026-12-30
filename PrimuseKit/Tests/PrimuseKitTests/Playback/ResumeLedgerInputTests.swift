import Foundation
import Testing
@testable import PrimuseKit

@MainActor
struct ResumeLedgerInputTests {
    @Test func brokenSamplesDoNotPoisonOtherPlaylistsOrAdvanceRevision() throws {
        let name = "ResumeLedgerInputTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let ledger = PlaylistResumeLedger(defaults: defaults)
        let date = Date(timeIntervalSinceReferenceDate: 125)
        let original = PlaylistResumePoint(playlistID: "first", songID: "a", position: 70, duration: 180, updatedAt: date)
        ledger.save(original)
        for invalid in [Double.nan, .infinity, -.infinity] {
            ledger.save(.init(playlistID: "first", songID: "b", position: invalid))
            ledger.save(.init(playlistID: "second", songID: "c", updatedAt: Date(timeIntervalSinceReferenceDate: invalid)))
        }
        ledger.save(.init(playlistID: "\n ", songID: "d"))
        ledger.save(.init(playlistID: "first", songID: " \t"))
        #expect(ledger.revision == 1)
        #expect(ledger.recent(limit: 5) == [original])
        ledger.save(.init(playlistID: "second", songID: "c", position: -1, duration: .infinity, updatedAt: date))
        ledger.save(.init(playlistID: "third", songID: "d", position: 58, duration: 90, updatedAt: date))
        ledger.save(.init(playlistID: "third", songID: "d", position: 0, duration: 90, updatedAt: date))
        #expect(ledger.revision == 3)
        let restored = PlaylistResumeLedger(defaults: defaults)
        #expect(restored.recent(limit: 5).map(\.playlistID) == ["first", "second", "third"])
        #expect(restored.point(for: "first") == original)
        #expect(restored.point(for: "second")?.position == 0)
        #expect(restored.point(for: "second")?.duration == 0)
        #expect(restored.point(for: "third")?.position == 0)
    }
}
