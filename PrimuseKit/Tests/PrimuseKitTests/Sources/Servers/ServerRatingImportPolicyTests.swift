import Foundation
import Testing
@testable import PrimuseKit

@Suite("Server rating import")
struct ServerRatingImportPolicyTests {
    @Test("A rating changed in another client is adopted once a baseline exists")
    func adoptsServerChangesAgainstBaseline() {
        #expect(ServerRatingImportPolicy.decision(observed: 5, baseline: 3, local: 3, hasPendingLocalEdit: false) == .adopt)
        #expect(ServerRatingImportPolicy.decision(observed: 0, baseline: 4, local: 4, hasPendingLocalEdit: false) == .adopt)
    }

    @Test("Unchanged server values and pending local edits keep the local rating")
    func keepsLocalWhenServerUnchanged() {
        #expect(ServerRatingImportPolicy.decision(observed: 3, baseline: 3, local: 5, hasPendingLocalEdit: false) == .keep)
        #expect(ServerRatingImportPolicy.decision(observed: 2, baseline: 3, local: 5, hasPendingLocalEdit: true) == .keep)
        #expect(ServerRatingImportPolicy.decision(observed: 4, baseline: 4, local: 4, hasPendingLocalEdit: false) == .keep)
    }

    @Test("Without a baseline only unrated local songs take the server value")
    func firstSyncFillsOnlyUnrated() {
        #expect(ServerRatingImportPolicy.decision(observed: 4, baseline: nil, local: 0, hasPendingLocalEdit: false) == .adopt)
        #expect(ServerRatingImportPolicy.decision(observed: 4, baseline: nil, local: 2, hasPendingLocalEdit: false) == .keep)
        #expect(ServerRatingImportPolicy.decision(observed: 0, baseline: nil, local: 2, hasPendingLocalEdit: false) == .keep)
        #expect(ServerRatingImportPolicy.decision(observed: 3, baseline: nil, local: 3, hasPendingLocalEdit: false) == .recordBaseline)
        #expect(ServerRatingImportPolicy.decision(observed: 0, baseline: nil, local: 0, hasPendingLocalEdit: false) == .recordBaseline)
    }
}

@Suite("Server rating outbox")
@MainActor
struct ServerRatingOutboxTests {
    private struct Record: ServerRatingOutboxEntry, Equatable {
        let target: Int
        var version: TimeInterval
        var rating: Int?
        var pending: Bool = false
        var baseline: Int? = nil
        var blockedByConflict = false
    }

    private struct Legacy: Encodable {
        let migratedExistingRatings: Bool
        let entries: [Record]
    }

    @Test("Repeated edits and a clear keep a 30,000-rating snapshot untouched and survive immediate relaunch")
    func largeOutboxRapidEdits() throws {
        let suite = "rating-outbox-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "ratings"
        let seed = Legacy(migratedExistingRatings: true, entries: (0..<30_000).map {
            Record(target: $0, version: 1, rating: 3, baseline: 3)
        })
        let original = try JSONEncoder().encode(seed)
        defaults.set(original, forKey: key)
        let outbox = ServerRatingOutbox<Record>(defaults: defaults, key: key)
        var entries = outbox.load().entries
        let target = 29_999
        for edit in 1...100 {
            let rating: Int? = edit == 100 ? nil : edit % 5 + 1
            entries[target] = Record(target: target, version: Double(edit + 1), rating: rating, pending: true, baseline: 3)
            outbox.save(entries, migratedExistingRatings: true, changed: target)
        }
        let domain = try #require(defaults.persistentDomain(forName: suite))
        let extraBytes = domain.filter { $0.key != key }.values.compactMap { ($0 as? Data)?.count }.reduce(0, +)
        #expect(extraBytes > 0 && extraBytes < 1024)
        #expect(defaults.data(forKey: key) == original)
        let restarted = ServerRatingOutbox<Record>(defaults: defaults, key: key)
        let restored = restarted.load()
        #expect(restored.migratedExistingRatings)
        #expect(restored.entries == entries)
        entries[target]?.pending = false
        entries[target]?.baseline = 0
        restarted.save(entries, migratedExistingRatings: true, changed: target)
        #expect(ServerRatingOutbox<Record>(defaults: defaults, key: key).load().entries == entries)
    }

    @Test("Edits across multiple pages keep confirmations, conflicts, and route replacements isolated")
    func multiplePagesAndRebinding() throws {
        let suite = "rating-routes-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "ratings"
        let store = ServerRatingOutbox<Record>(defaults: defaults, key: key)
        var entries: [Int: Record] = [:]
        for id in 0..<80 {
            entries[id] = Record(target: id, version: 1, rating: 4, pending: true)
            store.save(entries, migratedExistingRatings: false, changed: id)
        }
        let next = ServerRatingOutbox<Record>(defaults: defaults, key: key)
        let restored = next.load()
        #expect(restored.entries == entries)
        #expect(!restored.migratedExistingRatings)
        for id in [79, 0, 55, 17, 40] {
            entries[id]?.blockedByConflict = id == 55
            entries[id]?.pending = id == 55
            entries[id]?.baseline = 4
            next.save(entries, migratedExistingRatings: false, changed: id)
        }
        #expect(ServerRatingOutbox<Record>(defaults: defaults, key: key).load().entries == entries)
        let before = try #require(defaults.persistentDomain(forName: suite))
        entries[55] = nil
        entries[95] = Record(target: 95, version: 1, rating: 4, pending: true)
        next.save(entries, migratedExistingRatings: true)
        // 模拟更换线路的新存档已经落盘，旧页尚未来得及清理就退出。
        for (name, data) in before where name != key { defaults.set(data, forKey: name) }
        let rebound = ServerRatingOutbox<Record>(defaults: defaults, key: key).load()
        #expect(rebound.entries == entries)
        #expect(rebound.migratedExistingRatings)
    }
}
