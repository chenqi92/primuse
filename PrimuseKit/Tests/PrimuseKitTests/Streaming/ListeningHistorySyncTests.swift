import Foundation
import Testing
@testable import PrimuseKit

@Suite("Listening history archive")
struct ListeningHistorySyncTests {
    private struct Play: ListeningHistorySyncEvent, Equatable {
        let id: String
        let playedAt: Date
        var title = "青苔覆盖的小径"
    }

    private let january = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01 00:00 UTC

    @Test("The live tail stays on the legacy singleton until it fills, rolls over or is displaced")
    func liveTail() throws {
        let play = Play(id: "src/song-1", playedAt: january)
        let nextMonth = january.addingTimeInterval(31 * 86_400)
        let open = try ListeningHistorySync.pages(pending: [play], tail: [play], clearedAt: nil, now: january)
        #expect(open.isEmpty)
        let displaced = try ListeningHistorySync.pages(pending: [play], tail: [], clearedAt: nil, now: january)
        let closed = try ListeningHistorySync.pages(pending: [play], tail: [play], clearedAt: nil, now: nextMonth)
        #expect(displaced.first?.entries == [play])
        #expect(closed.first?.id == displaced.first?.id)

        let full = (0..<ListeningHistorySync.tailLimit).map { Play(id: "song-\($0)", playedAt: january) }
        let sealed = try ListeningHistorySync.pages(pending: full, tail: full, clearedAt: nil, now: january)
        #expect(sealed.first?.entries == full)
    }

    @Test("UTC month boundaries, replayed IDs and clears survive a round trip")
    func monthBoundaries() throws {
        let first = Play(id: "source-A/曲目#1", playedAt: january.addingTimeInterval(0.25))
        let second = Play(id: "source-B/曲目#1", playedAt: first.playedAt)
        let before = Play(id: "earlier", playedAt: january.addingTimeInterval(-0.25))
        let dropped = Play(id: "obsolete", playedAt: january.addingTimeInterval(-1))
        let pending = [first, second, first, before, dropped]
        let pages = try ListeningHistorySync.pages(pending: pending, tail: [], clearedAt: before.playedAt, now: january)
        #expect(pages.count == 2)
        let newer = try #require(pages.first)
        let older = try #require(pages.last)
        #expect(newer.id.contains(".202501."))
        #expect(older.id.contains(".202412."))
        #expect(!newer.id.contains("source-A"))
        #expect(newer.entries == [first, second])
        #expect(older.entries == [before])
        let received = try ListeningHistorySync.decode(newer.payload, id: newer.id, clearedAt: nil, as: Play.self)
        #expect(received == [first, second])
        let replay = try ListeningHistorySync.pages(pending: received, tail: [], clearedAt: nil, now: january)
        #expect(replay.first?.id == newer.id)
        #expect(throws: ListeningHistorySync.Failure.self) {
            try ListeningHistorySync.decode(newer.payload, id: older.id, clearedAt: nil, as: Play.self)
        }
    }

    @Test("Legacy decoders ignore archive envelopes and empty records require a covering clear")
    func tombstones() throws {
        let first = Play(id: "one", playedAt: january)
        let pages = try ListeningHistorySync.pages(pending: [first], tail: [], clearedAt: nil, now: january)
        let page = try #require(pages.first)
        let raw = try (page.payload as NSData).decompressed(using: .zlib) as Data
        #expect((try? JSONDecoder().decode([Play].self, from: raw)) == nil)
        let cutoff = january.addingTimeInterval(1)
        #expect(!ListeningHistorySync.isObsolete(page.id, clearedAt: january))
        #expect(ListeningHistorySync.isObsolete(page.id, clearedAt: cutoff))
        #expect(!ListeningHistorySync.isObsolete(ListeningHistorySync.singleton, clearedAt: cutoff))
        let empty = try ListeningHistorySync.encode([Play]())
        #expect(throws: ListeningHistorySync.Failure.self) {
            try ListeningHistorySync.decode(empty, id: page.id, clearedAt: january, as: Play.self)
        }
        let deleted = try ListeningHistorySync.decode(empty, id: page.id, clearedAt: cutoff, as: Play.self)
        #expect(deleted.isEmpty)
    }

    @Test("Backfill drains beyond five thousand events in bounded batches without skipping a play")
    func backfill() throws {
        let all = (0..<5_123).map {
            Play(id: "event-\($0)", playedAt: january.addingTimeInterval(Double(-$0)))
        }
        var pending = all[...]
        var restored: [Play] = []
        while !pending.isEmpty {
            let pages = try ListeningHistorySync.pages(pending: Array(pending), tail: [], clearedAt: nil, now: january)
            try #require(!pages.isEmpty)
            #expect(pages.count <= ListeningHistorySync.batchLimit)
            for page in pages {
                #expect(page.entries.count <= ListeningHistorySync.pageLimit)
                restored += try ListeningHistorySync.decode(page.payload, id: page.id, clearedAt: nil, as: Play.self)
                pending = pending.dropFirst(page.entries.count)
            }
        }
        #expect(restored == all)
    }

    @Test("An oversized batch is split before upload and an indivisible event is never silently dropped")
    func byteLimit() throws {
        let plays = (0..<4).map {
            Play(id: "event-\($0)", playedAt: january, title: String(repeating: "track-\($0)", count: 50))
        }
        let limit = try plays.map { try ListeningHistorySync.encode([$0]).count }.max() ?? 0
        let pages = try ListeningHistorySync.pages(pending: plays, tail: [], clearedAt: nil, now: january, byteLimit: limit)
        #expect(pages.count > 1)
        #expect(pages.flatMap(\.entries) == plays)
        #expect(pages.allSatisfy { $0.payload.count <= limit })
        #expect(throws: ListeningHistorySync.Failure.self) {
            try ListeningHistorySync.pages(pending: plays, tail: [], clearedAt: nil, now: january, byteLimit: 1)
        }
    }
}
