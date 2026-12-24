import Foundation
import Testing
@testable import PrimuseKit

@Suite("Spotlight index ledger")
struct SpotlightIndexLedgerTests {
    private let state = Data("state".utf8)
    private let manifest = SpotlightIndexManifest(
        schemaVersion: 3, signaturesByIdentifier: ["song:a": "1", "song:b": "2", "album:x": "3", "playlist:p": "4"]
    )

    private func inputs(_ settings: String = "s", _ catalog: String = "c1") -> SpotlightIndexInputs {
        SpotlightIndexInputs(settings: settings, catalog: catalog, priority: "p")
    }

    @Test("Later writes stand over the manifest: changed, removed and unconfirmed items")
    func contents() {
        var ledger = SpotlightIndexLedger(clientState: state, playlists: ["playlist:p": "4", "playlist:q": "5"])
        #expect(ledger.contents(on: manifest) == manifest.signaturesByIdentifier)
        ledger.note(["song:a", "song:b", "song:c", "album:x"], contents: ["song:a": "1b", "song:c": "", "album:x": "3~text"])
        #expect(ledger.contents(on: manifest) == ["song:a": "1b", "song:c": "", "album:x": "3~text", "playlist:p": "4"])
        ledger.note(["song:b", "song:c"], contents: ["song:b": "2"])
        #expect(ledger.contents(on: manifest) == ["song:a": "1b", "song:b": "2", "album:x": "3~text", "playlist:p": "4"])

        ledger.note(["playlist:p", "playlist:r"], contents: ["playlist:r": "6"])
        #expect(ledger.playlistContents == ["playlist:q": "5", "playlist:r": "6"])
    }

    @Test("An interrupted write keeps the feed position only while the settings are the same")
    func interruption() {
        let cursor = LibraryCatalogChangeCursor(epoch: "e", seq: 7)
        let done = SpotlightIndexLedger(clientState: state, inputs: inputs(), cursor: cursor, songsReadAt: 50)
        var sameSettings = done
        sameSettings.beginWriting(settings: "s")
        #expect(sameSettings.inputs != done.inputs)
        #expect(sameSettings.inputs?.settings == "s")
        #expect(sameSettings.cursor == cursor)
        var otherSettings = done
        otherSettings.beginWriting(settings: "covers off")
        #expect(otherSettings.inputs == nil)

        sameSettings.note(["song:a"], contents: ["song:a": "9"])
        let next = SpotlightIndexLedger(
            clientState: state, inputs: inputs("s", "c2"), cursor: LibraryCatalogChangeCursor(epoch: "e", seq: 9),
            songsReadAt: 60, checkedAt: 70, playlists: ["playlist:p": "4"]
        )
        sameSettings.finish(as: next)
        #expect(sameSettings.inputs == next.inputs)
        #expect(sameSettings.cursor?.seq == 9)
        #expect(sameSettings.songsReadAt == 60 && sameSettings.checkedAt == 70)
        #expect(sameSettings.playlists == next.playlists)
        #expect(sameSettings.contents(on: manifest)["song:a"] == "9")
        // 清单整份重写过:零星的账从头记,别的照旧。
        let restarted = sameSettings.restarted(clientState: Data("new".utf8))
        #expect(restarted.laterWrites.isEmpty)
        #expect(restarted.inputs == next.inputs && restarted.cursor == next.cursor && restarted.clientState == Data("new".utf8))
    }

    @Test("Everything is read again after a day, and when the clock went back")
    func reread() {
        let ledger = SpotlightIndexLedger(clientState: state, songsReadAt: 1_000)
        #expect(!ledger.owesReview(now: 1_000))
        #expect(!ledger.owesReview(now: 1_000 + SpotlightIndexLedger.reviewInterval - 1))
        #expect(ledger.owesReview(now: 1_000 + SpotlightIndexLedger.reviewInterval))
        #expect(ledger.owesReview(now: 999))
    }

    @Test("Small indexes are checked against the system once a week, large ones are not")
    func check() {
        let ledger = SpotlightIndexLedger(clientState: state, checkedAt: 1_000)
        let week = 1_000 + SpotlightIndexLedger.checkInterval
        #expect(!ledger.owesCheck(itemCount: 10, now: week - 1))
        #expect(ledger.owesCheck(itemCount: SpotlightIndexLedger.maximumCheckedItems, now: week))
        #expect(!ledger.owesCheck(itemCount: SpotlightIndexLedger.maximumCheckedItems + 1, now: week))
        #expect(ledger.owesCheck(itemCount: 10, now: 999))
    }

    @Test("A full ledger asks for the manifest to be written again")
    func room() {
        var ledger = SpotlightIndexLedger(clientState: state)
        ledger.note((0..<SpotlightIndexLedger.maximumLaterWrites - 1).map { "song:\($0)" }, contents: [:])
        #expect(ledger.hasRoom(for: 1))
        #expect(!ledger.hasRoom(for: 2))
    }

    @Test("It survives a relaunch; a damaged or missing file is no ledger")
    func storage() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(SpotlightIndexLedger.load(from: url) == nil)
        var ledger = SpotlightIndexLedger(
            clientState: state, inputs: inputs(), cursor: LibraryCatalogChangeCursor(epoch: "e", seq: 7), songsReadAt: 5, playlists: ["playlist:p": "4"]
        )
        ledger.note(["song:a", "song:b"], contents: ["song:a": ""])
        try ledger.save(to: url)
        #expect(SpotlightIndexLedger.load(from: url) == ledger)
        try Data("damaged".utf8).write(to: url)
        #expect(SpotlightIndexLedger.load(from: url) == nil)
    }

    @Test("Losses are what the record says is written but the system does not have; they wait on disk")
    func losses() throws {
        let record = ["song:same": "1", "song:gone": "2", "song:old": "3b", "song:unwritten": "", "song:text": "5~text"]
        let found = ["song:same": "1", "song:old": "3", "song:text": "5~text", "song:unknown": "9"]
        let losses = SpotlightIndexLosses.between(record: record, found: found)
        #expect(losses == ["song:gone", "song:old"])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("losses-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(SpotlightIndexLosses.load(from: url).isEmpty)
        try SpotlightIndexLosses.save(losses, to: url)
        #expect(SpotlightIndexLosses.load(from: url) == losses)
        try SpotlightIndexLosses.save([], to: url)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        try SpotlightIndexLosses.save([], to: url)
    }

    @Test("A system request marks the named items, or all of them, as not written")
    func recovery() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("journal-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let journal = SpotlightIndexRecoveryJournal(url: url)
        var contents = manifest.signaturesByIdentifier
        try journal.record(identifiers: ["song:a", "song:unknown", "foreign"]).markUnconfirmed(in: &contents) { $0.hasPrefix("song:") }
        #expect(contents == ["song:a": "", "song:unknown": "", "song:b": "2", "album:x": "3", "playlist:p": "4"])
        contents = manifest.signaturesByIdentifier
        try journal.record(identifiers: nil).markUnconfirmed(in: &contents) { _ in true }
        #expect(contents == ["song:a": "", "song:b": "", "album:x": "", "playlist:p": ""])
    }

    @Test("Only different items are written; items no longer wanted are removed")
    func difference() {
        var difference = SpotlightIndexDifference(contents: [
            "song:same": "1", "song:kept": "2", "song:unconfirmed": "", "song:text": "4~text", "song:changed": "5", "song:gone": "6",
        ])
        let kept = ["song:kept", "song:unconfirmed", "song:text", "song:new"].filter { difference.keep($0) }
        #expect(kept == ["song:kept"])
        let wanted = [("song:text", "4"), ("song:same", "1"), ("song:changed", "5b"), ("song:new", "7"), ("song:unconfirmed", "3")]
        let written = wanted.filter { difference.want(SpotlightIndexRecord(identifier: $0.0, signature: $0.1)) }.map(\.0)
        #expect(written == ["song:text", "song:changed", "song:new", "song:unconfirmed"])
        #expect(difference.changed.map(\.identifier) == written)
        #expect(difference.removed == ["song:gone"])
        #expect(difference.total == 6)
    }
}
