import Foundation
import Testing
@testable import PrimuseKit

struct SpotlightIndexRecoveryTests {
    private func withJournal(_ work: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try work(directory.appendingPathComponent("requests.json"))
    }

    @Test("Requests survive restart and merge without losing identifiers")
    func durableRequests() throws {
        try withJournal { url in
            let journal = SpotlightIndexRecoveryJournal(url: url)
            try journal.record(identifiers: ["song:a"])
            let restarted = SpotlightIndexRecoveryJournal(url: url)
            #expect(restarted.request?.identifiers == ["song:a"])
            try restarted.record(identifiers: ["album:b"])
            #expect(restarted.request?.identifiers == ["song:a", "album:b"])
            try restarted.record(identifiers: nil)
            try restarted.record(identifiers: ["song:c"])
            #expect(SpotlightIndexRecoveryJournal(url: url).request?.allItems == true)
        }
    }

    @Test("An older run cannot clear a request received while it was running")
    func overlappingRequest() throws {
        try withJournal { url in
            let journal = SpotlightIndexRecoveryJournal(url: url)
            let old = try journal.record(identifiers: ["song:a"])
            let newer = try journal.record(identifiers: ["song:b"])
            #expect(try journal.complete(revision: old.revision) == false)
            #expect(SpotlightIndexRecoveryJournal(url: url).request == newer)
            #expect(try journal.complete(revision: newer.revision))
            #expect(SpotlightIndexRecoveryJournal(url: url).request == nil)
        }
    }

    private func prepare(
        _ records: [SpotlightIndexRecord], stored: SpotlightIndexManifest?, found: [String: String]?,
        request: SpotlightIndexRecoveryRequest?, force: Bool = false, hints: Set<String> = []
    ) -> (SpotlightIndexPlan, SpotlightIndexCheckpoint) {
        let (previous, plan) = SpotlightIndexPlanner.synchronizationPlan(
            currentRecords: records, storedManifest: stored, schemaVersion: 3, forceFullRebuild: force,
            found: found, rewriteHints: hints, recovery: request, isManagedIdentifier: { $0.hasPrefix("song:") }
        )
        return (plan, SpotlightIndexCheckpoint(plan: plan, previousManifest: previous))
    }

    @Test("Short background windows advance through identical items even after a relaunch")
    func fullRecoveryAdvancesAcrossRestarts() throws {
        try withJournal { url in
            let request = try SpotlightIndexRecoveryJournal(url: url).record(identifiers: nil)
            let records = (0..<250).map { SpotlightIndexRecord(identifier: "song:\($0)", signature: "v") }
            let found = Dictionary(uniqueKeysWithValues: records.map { ($0.identifier, $0.signature) })
            var stored = SpotlightIndexManifest(schemaVersion: 3, signaturesByIdentifier: found)
            let encoder = JSONEncoder()
            for offset in [0, 100, 200] {
                let restarted = SpotlightIndexRecoveryJournal(url: url)
                let (plan, initial) = prepare(records, stored: stored, found: found, request: restarted.request)
                #expect(!plan.requiresFullRebuild)
                #expect(plan.identifiersToUpsert == records.dropFirst(offset).map(\.identifier))
                var checkpoint = initial
                checkpoint.confirmIndexed(Dictionary(uniqueKeysWithValues: plan.identifiersToUpsert.prefix(100).map { ($0, "v") }))
                stored = try JSONDecoder().decode(SpotlightIndexManifest.self, from: encoder.encode(checkpoint.manifest))
                #expect(stored.recoveryRevision == request.revision)
            }
            #expect(prepare(records, stored: stored, found: found, request: request).0.isEmpty)
            let journal = SpotlightIndexRecoveryJournal(url: url)
            let newer = try journal.record(identifiers: nil)
            #expect(try journal.complete(revision: request.revision) == false)
            #expect(prepare(records, stored: stored, found: found, request: newer).0.identifiersToUpsert.count == 250)
        }
    }

    @Test("Only a committed version for this request survives an interruption")
    func recoveryChecksBothCheckpointAndQuery() throws {
        let data = Data(#"{"schemaVersion":3,"signaturesByIdentifier":{"song:a":"1","song:b":"2","song:c":"3"}}"#.utf8)
        let legacy = try JSONDecoder().decode(SpotlightIndexManifest.self, from: data)
        let request = SpotlightIndexRecoveryRequest(revision: UUID(), allItems: false, identifiers: ["song:a", "song:b"])
        var records = ["a", "b", "c"].enumerated().map {
            SpotlightIndexRecord(identifier: "song:" + $0.element, signature: String($0.offset + 1))
        }
        let found = legacy.signaturesByIdentifier
        let (first, initial) = prepare(records, stored: legacy, found: found, request: request)
        #expect(first.identifiersToUpsert == ["song:a", "song:b"])
        var checkpoint = initial
        checkpoint.confirmIndexed(["song:a": "1"])
        let stored = checkpoint.manifest
        let both = ["song:a", "song:b"]
        #expect(prepare(records, stored: stored, found: nil, request: request).0.identifiersToUpsert == ["song:b"])
        #expect(prepare(records, stored: stored, found: nil, request: request, hints: ["song:a"]).0.identifiersToUpsert == both)
        for version: String? in [nil, "stale"] {
            var actual = found
            actual["song:a"] = version
            #expect(prepare(records, stored: stored, found: actual, request: request).0.identifiersToUpsert == both)
        }
        records[0] = .init(identifier: "song:a", signature: "changed")
        records.append(.init(identifier: "song:d", signature: "new"))
        #expect(prepare(records, stored: stored, found: found, request: request).0.identifiersToUpsert == both + ["song:d"])
        let (rebuild, reset) = prepare(records, stored: stored, found: found, request: request, force: true)
        #expect(rebuild.requiresFullRebuild && rebuild.identifiersToUpsert.count == 4)
        #expect(reset.manifest.signaturesByIdentifier == ["song:a": "", "song:b": "", "song:c": "", "song:d": ""])
    }

    @Test("A committed text-only item resumes at its cover unless the content or system request changed")
    func recoveryKeepsPendingThumbnail() {
        let request = SpotlightIndexRecoveryRequest(revision: UUID(), allItems: true, identifiers: [])
        let records = [SpotlightIndexRecord(identifier: "song:a", signature: "v")]
        var checkpoint = prepare(records, stored: nil, found: [:], request: request).1
        checkpoint.confirmIndexed(["song:a": "v~text"])
        let stored = checkpoint.manifest
        let (resumed, pending) = prepare(records, stored: stored, found: stored.signaturesByIdentifier, request: request)
        #expect(resumed.identifiersToUpsert == ["song:a"])
        #expect(pending.needsOnlyThumbnail(for: "song:a"))
        #expect(pending.manifest == stored)
        let newer = SpotlightIndexRecoveryRequest(revision: UUID(), allItems: true, identifiers: [])
        #expect(!prepare(records, stored: stored, found: stored.signaturesByIdentifier, request: newer).1.needsOnlyThumbnail(for: "song:a"))
        let changed = [SpotlightIndexRecord(identifier: "song:a", signature: "new")]
        #expect(!prepare(changed, stored: stored, found: nil, request: request).1.needsOnlyThumbnail(for: "song:a"))
        #expect(!prepare(records, stored: stored, found: [:], request: request).1.needsOnlyThumbnail(for: "song:a"))
        var finished = pending
        finished.confirmIndexed(["song:a": "v"])
        #expect(finished.manifest == resumed.nextManifest)
    }

    @Test("Only pending or still visible managed deletions repeat for a single request")
    func recoveryRetainsUnverifiedDeletions() {
        let request = SpotlightIndexRecoveryRequest(revision: UUID(), allItems: true, identifiers: ["song:a", "other:b"])
        let empty = SpotlightIndexManifest(schemaVersion: 3, signaturesByIdentifier: [:])
        let found = ["song:c": "old", "other:d": "old"]
        let (plan, initial) = prepare([], stored: empty, found: found, request: request)
        #expect(plan.identifiersToDelete == ["song:a", "song:c"])
        var checkpoint = initial
        checkpoint.confirmDeleted(["song:a"])
        #expect(prepare([], stored: checkpoint.manifest, found: [:], request: request).0.identifiersToDelete == ["song:c"])
        checkpoint.confirmDeleted(["song:c"])
        #expect(prepare([], stored: checkpoint.manifest, found: found, request: request).0.identifiersToDelete == ["song:c"])
        #expect(prepare([], stored: checkpoint.manifest, found: [:], request: request).0.isEmpty)
    }

    @Test("Failed persistence throws and does not publish an undurable request")
    func failedPersistence() throws {
        try withJournal { url in
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let blocker = url.deletingLastPathComponent().appendingPathComponent("file")
            try Data().write(to: blocker)
            let journal = SpotlightIndexRecoveryJournal(url: blocker.appendingPathComponent("requests.json"))
            #expect(throws: (any Error).self) { try journal.record(identifiers: ["song:a"]) }
            #expect(journal.request == nil)
        }
    }

    @Test("Unreadable recovery state conservatively reindexes all items")
    func unreadableState() throws {
        try withJournal { url in
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("broken".utf8).write(to: url)
            let journal = SpotlightIndexRecoveryJournal(url: url)
            #expect(journal.recoveredUnreadableState)
            #expect(journal.request?.allItems == true)
            #expect(try journal.complete(revision: #require(journal.request).revision))
            #expect(SpotlightIndexRecoveryJournal(url: url).request == nil)
        }
    }
}
