import Foundation
import Testing
@testable import PrimuseKit

@Suite("Spoken-word sync merge")
struct SpokenWordSyncPolicyTests {
    private typealias Policy = SpokenWordSyncPolicy
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    private func position(_ p: TimeInterval, _ stamp: Date) -> SpokenWordSyncRegister<SpokenWordSyncPosition> {
        SpokenWordSyncRegister(value: SpokenWordSyncPosition(position: p, duration: 3600), stamp: stamp)
    }

    private func bookmark(_ id: UUID, song: String = "s1", position: TimeInterval = 10, title: String = "a", created: Date) -> SpokenWordBookmark {
        SpokenWordBookmark(id: id, songID: song, position: position, title: title, createdAt: created)
    }

    // MARK: Registers

    @Test func newerPositionWins() {
        let a = SpokenWordSyncState(positions: ["s1": position(100, at(10))])
        let b = SpokenWordSyncState(positions: ["s1": position(200, at(20))])
        #expect(Policy.merge(a, b).positions["s1"]?.value?.position == 200)
        #expect(Policy.merge(b, a).positions["s1"]?.value?.position == 200)
    }

    @Test func positionsFromBothSidesAreKept() {
        let a = SpokenWordSyncState(positions: ["s1": position(100, at(10))])
        let b = SpokenWordSyncState(positions: ["s2": position(200, at(20))])
        let merged = Policy.merge(a, b)
        #expect(merged.positions.count == 2)
    }

    @Test func clearedPositionTombstoneBeatsOlderValue() {
        let local = SpokenWordSyncState(positions: ["s1": .init(value: nil, stamp: at(30))])
        let remote = SpokenWordSyncState(positions: ["s1": position(500, at(20))])
        #expect(Policy.merge(local, remote).positions["s1"]?.value == nil)
        // …but a later listen elsewhere revives it.
        let later = SpokenWordSyncState(positions: ["s1": position(600, at(40))])
        #expect(Policy.merge(local, later).positions["s1"]?.value?.position == 600)
    }

    @Test func finishedNewestWinsAndUnfinishedTombstoneSticks() {
        let finished = SpokenWordSyncState(finished: ["s1": .init(value: true, stamp: at(10))])
        let unfinished = SpokenWordSyncState(finished: ["s1": .init(value: nil, stamp: at(20))])
        #expect(Policy.merge(finished, unfinished).finished["s1"]?.value == nil)
        #expect(Policy.merge(unfinished, finished).finished["s1"]?.value == nil)
    }

    @Test func finishingDropsAnOlderPosition() {
        let a = SpokenWordSyncState(positions: ["s1": position(100, at(10))])
        let b = SpokenWordSyncState(finished: ["s1": .init(value: true, stamp: at(20))])
        let merged = Policy.merge(a, b)
        #expect(merged.finished["s1"]?.value == true)
        #expect(merged.positions["s1"]?.value == nil)
        #expect(merged.positions["s1"]?.stamp == at(20))
    }

    @Test func listeningAgainKeepsAFinishedItemFinishedWithItsReplayPosition() {
        let a = SpokenWordSyncState(positions: ["s1": position(100, at(30))])
        let b = SpokenWordSyncState(finished: ["s1": .init(value: true, stamp: at(20))])
        let merged = Policy.merge(a, b)
        #expect(merged.positions["s1"]?.value?.position == 100)
        #expect(merged.finished["s1"]?.value == true)
        // Through the store's records and back, the pair survives.
        let records = Policy.records(from: merged)
        #expect(Policy.state(from: records) == merged)
    }

    @Test func replayPositionsTravelApartFromOrdinaryOnes() throws {
        let state = SpokenWordSyncState(
            positions: ["replay": position(100, at(30)), "plain": position(50, at(30))],
            finished: ["replay": .init(value: true, stamp: at(20))]
        )
        let data = try #require(Policy.encode(state))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        // A version that predates replays reads only `p`; the replay is not there
        // to look like the finished item being reopened.
        let ordinary = try #require(object["p"] as? [String: Any])
        let replays = try #require(object["rp"] as? [String: Any])
        #expect(ordinary.keys.sorted() == ["plain"])
        #expect(replays.keys.sorted() == ["replay"])
        #expect(Policy.decode(data) == state)
    }

    @Test func podcastCorrectionsTravelAsSpokenWordPlusAMark() throws {
        let records = SpokenWordLocalRecords(
            overrides: ["s1": "spokenWord"],
            podcastSongIDs: ["s1"],
            ledger: SpokenWordSyncLedger(overrideChangedAt: ["s1": at(10)], podcastMarkChangedAt: ["s1": at(10)])
        )
        let state = Policy.state(from: records)
        // A version without podcasts reads the kind alone: spoken word, never music.
        #expect(state.overrides["s1"]?.value == "spokenWord")
        #expect(state.podcastMarks["s1"]?.value == true)
        #expect(Policy.records(from: state) == records)

        let cleared = SpokenWordLocalRecords(
            overrides: ["s1": "spokenWord"],
            ledger: SpokenWordSyncLedger(overrideChangedAt: ["s1": at(20)], podcastMarkChangedAt: ["s1": at(20)])
        )
        let merged = Policy.merge(state, Policy.state(from: cleared))
        #expect(merged.podcastMarks["s1"]?.value == nil)
        #expect(!Policy.records(from: merged).podcastSongIDs.contains("s1"))

        let data = try #require(Policy.encode(state))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["pk"] != nil)
        #expect(Policy.decode(data) == state)
    }

    @Test func archivedBooksTravelAndComeBackOut() throws {
        let archived = SpokenWordSyncState(archived: ["book": .init(value: true, stamp: at(10))])
        let restored = SpokenWordSyncState(archived: ["book": .init(value: nil, stamp: at(20))])
        #expect(Policy.merge(archived, restored).archived["book"]?.value == nil)
        #expect(Policy.merge(restored, archived).archived["book"]?.value == nil)

        let records = Policy.records(from: archived)
        #expect(records.archivedAt["book"] == at(10))
        #expect(Policy.state(from: records) == archived)
        let back = Policy.records(from: restored)
        #expect(back.ledger.unarchivedAt["book"] == at(20))
        #expect(Policy.state(from: back) == restored)

        let data = try #require(Policy.encode(archived))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["a"] != nil)
        #expect(Policy.decode(data) == archived)
    }

    @Test func aCapThatDropsAFinishedMarkDropsItsReplayPositionToo() {
        var finished: [String: SpokenWordSyncRegister<Bool>] = [:]
        for index in 0...Policy.maximumFinished {
            finished["s\(index)"] = .init(value: true, stamp: at(TimeInterval(100 + index)))
        }
        // The oldest mark is the one the cap drops; its replay is recent.
        finished["s0"] = .init(value: true, stamp: at(1))
        let state = SpokenWordSyncState(positions: ["s0": position(100, at(5_000))], finished: finished)
        let local = Policy.retained(state, now: at(6_000))
        #expect(local.finished["s0"]?.value == true)
        #expect(local.positions["s0"] == state.positions["s0"])
        let upload = Policy.pruned(state, now: at(6_000))
        #expect(upload.finished["s0"] == nil)
        #expect(upload.positions["s0"] == nil)
        #expect(Policy.merge(local, upload) == local)
    }

    @Test func tieBreakIsCommutative() {
        let a = SpokenWordSyncState(rates: ["book": .init(value: 1.5, stamp: at(5))])
        let b = SpokenWordSyncState(rates: ["book": .init(value: 1.25, stamp: at(5))])
        #expect(Policy.merge(a, b) == Policy.merge(b, a))
        let c = SpokenWordSyncState(rates: ["book": .init(value: nil, stamp: at(5))])
        #expect(Policy.merge(a, c).rates["book"]?.value == nil)
        #expect(Policy.merge(c, a).rates["book"]?.value == nil)
    }

    @Test func mergeIsIdempotentAndAssociative() {
        let id = UUID()
        let a = SpokenWordSyncState(
            positions: ["s1": position(100, at(10)), "s2": position(5, at(3))],
            overrides: ["s9": .init(value: "music", stamp: at(1))],
            bookmarks: [id.uuidString: .init(value: bookmark(id, created: at(2)), stamp: at(2))]
        )
        let b = SpokenWordSyncState(
            positions: ["s1": position(200, at(20))],
            finished: ["s2": .init(value: true, stamp: at(4))],
            rates: ["book": .init(value: 1.5, stamp: at(6))]
        )
        let c = SpokenWordSyncState(
            overrides: ["s9": .init(value: nil, stamp: at(7))],
            bookmarks: [id.uuidString: .init(value: nil, stamp: at(8))]
        )
        let ab = Policy.merge(a, b)
        #expect(Policy.merge(ab, ab) == ab)
        #expect(Policy.merge(Policy.merge(a, b), c) == Policy.merge(a, Policy.merge(b, c)))
        #expect(Policy.merge(Policy.merge(a, b), c) == Policy.merge(Policy.merge(c, a), b))
    }

    // MARK: Bookmarks

    @Test func bookmarksUnionByID() {
        let one = UUID(), two = UUID()
        let a = SpokenWordSyncState(bookmarks: [one.uuidString: .init(value: bookmark(one, created: at(1)), stamp: at(1))])
        let b = SpokenWordSyncState(bookmarks: [two.uuidString: .init(value: bookmark(two, position: 50, created: at(2)), stamp: at(2))])
        let merged = Policy.merge(a, b)
        #expect(merged.bookmarks.count == 2)
        let records = Policy.records(from: merged)
        #expect(records.bookmarks["s1"]?.map(\.id) == [one, two])
    }

    @Test func deletedBookmarkDoesNotComeBack() {
        let id = UUID()
        let live = SpokenWordSyncState(bookmarks: [id.uuidString: .init(value: bookmark(id, created: at(1)), stamp: at(1))])
        let deleted = SpokenWordSyncState(bookmarks: [id.uuidString: .init(value: nil, stamp: at(9))])
        let merged = Policy.merge(live, deleted)
        #expect(merged.bookmarks[id.uuidString]?.value == nil)
        #expect(Policy.records(from: merged).bookmarks.isEmpty)
        #expect(Policy.records(from: merged).ledger.bookmarkDeletedAt[id.uuidString] == at(9))
    }

    @Test func renamedBookmarkNewestWins() {
        let id = UUID()
        let original = bookmark(id, title: "old", created: at(1))
        var renamed = original
        renamed.title = "new"
        let a = SpokenWordSyncState(bookmarks: [id.uuidString: .init(value: original, stamp: at(1))])
        let b = SpokenWordSyncState(bookmarks: [id.uuidString: .init(value: renamed, stamp: at(5))])
        #expect(Policy.merge(a, b).bookmarks[id.uuidString]?.value?.title == "new")
    }

    // MARK: Local records

    @Test func recordsRoundTripThroughState() {
        let id = UUID()
        var records = SpokenWordLocalRecords(
            positions: ["s1": .init(position: 42, duration: 100, updatedAt: at(10))],
            finishedAt: ["s2": at(11)],
            bookmarks: ["s1": [bookmark(id, created: at(3))]],
            overrides: ["s3": "spokenWord"],
            bookRates: ["book:x": 1.5]
        )
        records.ledger.positionClearedAt["s4"] = at(12)
        records.ledger.unfinishedAt["s5"] = at(13)
        records.ledger.overrideChangedAt["s3"] = at(14)
        records.ledger.overrideChangedAt["s6"] = at(15)
        records.ledger.rateChangedAt["book:x"] = at(16)
        records.ledger.bookmarkDeletedAt["gone"] = at(17)

        let state = Policy.state(from: records)
        #expect(state.overrides["s6"]?.value == nil)
        #expect(state.overrides["s6"]?.stamp == at(15))
        let back = Policy.records(from: state)
        #expect(back == records)
    }

    @Test func legacyOverrideWithoutStampLosesToAnyChange() {
        let legacy = Policy.state(from: SpokenWordLocalRecords(overrides: ["s1": "spokenWord"]))
        #expect(legacy.overrides["s1"]?.stamp == .distantPast)
        let changed = SpokenWordSyncState(overrides: ["s1": .init(value: nil, stamp: at(1))])
        #expect(Policy.records(from: Policy.merge(legacy, changed)).overrides["s1"] == nil)
    }

    @Test func staleLedgerTombstoneDoesNotHideANewerValue() {
        var records = SpokenWordLocalRecords(positions: ["s1": .init(position: 5, duration: 100, updatedAt: at(20))])
        records.ledger.positionClearedAt["s1"] = at(10)
        #expect(Policy.state(from: records).positions["s1"]?.value?.position == 5)
    }

    // MARK: Kind corrections forgotten on another device

    /// A device that dropped corrections for songs it had not scanned yet kept
    /// their stamps, which read back as removals at the very same instant.
    private func forgetfulDevice(_ songID: String, stampedAt stamp: Date) -> SpokenWordSyncState {
        var records = SpokenWordLocalRecords()
        records.ledger.overrideChangedAt[songID] = stamp
        return Policy.state(from: records)
    }

    @Test func aForgottenCorrectionDoesNotWipeItEverywhere() {
        let marked = SpokenWordSyncState(overrides: ["s1": .init(value: "spokenWord", stamp: at(10))])
        let forgetful = forgetfulDevice("s1", stampedAt: at(10))
        #expect(forgetful.overrides["s1"]?.value == nil)

        for merged in [Policy.merge(forgetful, marked), Policy.merge(marked, forgetful)] {
            #expect(merged.overrides["s1"]?.value == "spokenWord")
            #expect(merged.overrides["s1"]?.stamp == at(10).addingTimeInterval(Policy.overrideTieRestoreDelay))
            #expect(Policy.records(from: merged).overrides["s1"] == "spokenWord")
        }
        #expect(Policy.merge(forgetful, marked) == Policy.merge(marked, forgetful))
    }

    @Test func theRestoredCorrectionWinsOnDevicesThatBreakTiesTheOldWay() {
        let restored = Policy.merge(
            forgetfulDevice("s1", stampedAt: at(10)),
            SpokenWordSyncState(overrides: ["s1": .init(value: "spokenWord", stamp: at(10))])
        )
        let oldRemoval = SpokenWordSyncRegister<String>(value: nil, stamp: at(10))
        #expect(Policy.winner(oldRemoval, restored.overrides["s1"]!).value == "spokenWord")
        // Meeting the old removal again settles nothing new: no creeping stamp.
        let again = Policy.merge(restored, SpokenWordSyncState(overrides: ["s1": oldRemoval]))
        #expect(again == restored)
        #expect(Policy.merge(restored, restored) == restored)
    }

    @Test func aLaterRemovalOfACorrectionStillWins() {
        let marked = SpokenWordSyncState(overrides: ["s1": .init(value: "spokenWord", stamp: at(10))])
        let cleared = SpokenWordSyncState(overrides: ["s1": .init(value: nil, stamp: at(11))])
        #expect(Policy.merge(marked, cleared).overrides["s1"]?.value == nil)
        #expect(Policy.merge(cleared, marked).overrides["s1"]?.value == nil)
    }

    @Test func otherRegistersStillLetARemovalWinATie() {
        let rate = SpokenWordSyncState(rates: ["book": .init(value: 1.5, stamp: at(5))])
        let cleared = SpokenWordSyncState(rates: ["book": .init(value: nil, stamp: at(5))])
        #expect(Policy.merge(rate, cleared).rates["book"]?.value == nil)
    }

    @Test func aDeviceKeepsEveryCorrectionWhileTheUploadStaysCapped() {
        var overrides: [String: SpokenWordSyncRegister<String>] = [:]
        for index in 0..<(Policy.maximumOverrides + 50) {
            overrides["s\(index)"] = .init(value: "spokenWord", stamp: at(TimeInterval(index)))
        }
        let state = SpokenWordSyncState(overrides: overrides)
        #expect(Policy.retained(state, now: at(0)).overrides.count == Policy.maximumOverrides + 50)
        #expect(Policy.pruned(state, now: at(0)).overrides.count == Policy.maximumOverrides)
    }

    @Test func keptStateStillDropsExpiredTombstonesAndBoundsPositions() {
        let now = at(Policy.tombstoneLifetime + 100)
        var positions: [String: SpokenWordSyncRegister<SpokenWordSyncPosition>] = [:]
        for index in 0..<(Policy.maximumPositions + 5) {
            positions["p\(index)"] = position(1, at(Policy.tombstoneLifetime + TimeInterval(index)))
        }
        let state = SpokenWordSyncState(
            positions: positions,
            overrides: [
                "old-tomb": .init(value: nil, stamp: at(0)),
                "old-live": .init(value: "spokenWord", stamp: at(0)),
            ]
        )
        let kept = Policy.retained(state, now: now)
        #expect(kept.overrides["old-tomb"] == nil)
        #expect(kept.overrides["old-live"]?.value == "spokenWord")
        #expect(kept.positions.count == Policy.maximumPositions)
    }

    // MARK: Pruning and upload

    @Test func libraryChoicesSurviveSyncCleanupWhileSongCorrectionsStillExpire() throws {
        func key(_ id: String) -> String {
            SpokenWordFolderTag.overrideKey(sourceID: "abs", path: SpokenWordFolderTag.libraryPath(libraryID: id))
        }
        let book = key("manual-book")
        let follow = key("follow-source")
        let old = at(10)
        let state = Policy.state(from: SpokenWordLocalRecords(
            overrides: [book: "spokenWord", "episode": "spokenWord"],
            ledger: SpokenWordSyncLedger(
                overrideChangedAt: [book: old, follow: old, "removed": old],
                podcastMarkChangedAt: [book: old, follow: old, "episode": old]
            )
        ))
        let later = at(Policy.tombstoneLifetime + 100)
        let encoded = try #require(Policy.encode(Policy.pruned(state, now: later)))
        let upload = try #require(Policy.decode(encoded))
        for snapshot in [Policy.retained(state, now: later), upload] {
            let records = Policy.records(from: snapshot)
            #expect(records.overrides[book] == "spokenWord")
            #expect(records.ledger.podcastMarkChangedAt == [book: old])
            #expect(!records.podcastSongIDs.contains(book))
            #expect(records.overrides[follow] == nil)
            #expect(records.ledger.overrideChangedAt[follow] == old)
            #expect(records.ledger.overrideChangedAt["removed"] == nil)
        }
    }

    @Test func pruningDropsExpiredTombstonesOnly() {
        let now = at(Policy.tombstoneLifetime + 100)
        let state = SpokenWordSyncState(
            positions: [
                "old-tomb": .init(value: nil, stamp: at(0)),
                "just-expired": .init(value: nil, stamp: at(99.999)),
                "at-cutoff": .init(value: nil, stamp: at(100)),
                "old-live": position(1, at(0)),
                "new-tomb": .init(value: nil, stamp: at(Policy.tombstoneLifetime + 50)),
            ]
        )
        for kept in [Policy.pruned(state, now: now), Policy.retained(state, now: now)] {
            #expect(kept.positions["old-tomb"] == nil)
            #expect(kept.positions["just-expired"] == nil)
            #expect(kept.positions["at-cutoff"]?.isTombstone == true)
            #expect(kept.positions["old-live"] != nil)
            #expect(kept.positions["new-tomb"] != nil)
        }
    }

    @Test func pruningCapsByRecency() {
        var positions: [String: SpokenWordSyncRegister<SpokenWordSyncPosition>] = [:]
        for index in 0..<(Policy.maximumPositions + 20) {
            positions["s\(index)"] = position(1, at(TimeInterval(index)))
        }
        let pruned = Policy.pruned(SpokenWordSyncState(positions: positions), now: at(0))
        #expect(pruned.positions.count == Policy.maximumPositions)
        #expect(pruned.positions["s0"] == nil)
        #expect(pruned.positions["s\(Policy.maximumPositions + 19)"] != nil)
    }

    @Test func uploadFitsBudgetDroppingTombstonesThenOldest() throws {
        var state = SpokenWordSyncState()
        for index in 0..<400 {
            state.positions[String(repeating: "a", count: 40) + "\(index)"] = position(Double(index), at(TimeInterval(index)))
        }
        for index in 0..<100 {
            state.finished["t\(index)"] = .init(value: nil, stamp: at(1000 + TimeInterval(index)))
        }
        let budget = 20_000
        let upload = Policy.uploadState(state, byteBudget: budget)
        let size = try #require(Policy.encode(upload)?.count)
        #expect(size <= budget)
        #expect(upload.finished.isEmpty)
        #expect(upload.positions[String(repeating: "a", count: 40) + "399"] != nil)
        #expect(upload.positions[String(repeating: "a", count: 40) + "0"] == nil)
        // Deterministic: the same state always yields the same document.
        #expect(Policy.uploadState(state, byteBudget: budget) == upload)
        // A state that fits is untouched.
        #expect(Policy.uploadState(upload, byteBudget: budget) == upload)
    }

    @Test func realisticFullStateFitsDefaultBudget() throws {
        // 1000 positions with 64-character ids, the worst case the store allows.
        var state = SpokenWordSyncState()
        for index in 0..<Policy.maximumPositions {
            let id = String(format: "%064d", index)
            state.positions[id] = position(Double(index) * 13.7, at(TimeInterval(index)))
        }
        let size = try #require(Policy.encode(state)?.count)
        #expect(size < Policy.uploadByteBudget)
    }

    @Test func encodingRoundTripsAndOmitsEmptySections() throws {
        let state = SpokenWordSyncState(rates: ["b": .init(value: 1.25, stamp: at(1))])
        let data = try #require(Policy.encode(state))
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("\"p\""))
        #expect(Policy.decode(data) == state)
        #expect(Policy.decode(Data("{}".utf8)) == .empty)
        #expect(Policy.decode(Data("garbage".utf8)) == nil)
        #expect(Policy.decode(nil) == nil)
    }

    @Test func ledgerDecodesFromPartialJSON() throws {
        let data = Data(#"{"unfinishedAt":{"s1":1}}"#.utf8)
        let ledger = try JSONDecoder().decode(SpokenWordSyncLedger.self, from: data)
        #expect(ledger.unfinishedAt["s1"] == Date(timeIntervalSinceReferenceDate: 1))
        #expect(ledger.positionClearedAt.isEmpty)
    }
}

@Suite("Spoken-word book playback")
struct SpokenWordBookPlaybackPolicyTests {
    @Test func bookIDMatchesGrouping() {
        let items = [
            SpokenWordBookItem(id: "1", title: "Ch 1", albumTitle: "Book", albumArtist: "Author", duration: 10),
            SpokenWordBookItem(id: "2", title: "Ch 2", albumTitle: "Book", albumArtist: "Author", duration: 10),
            SpokenWordBookItem(id: "3", title: "Lone", duration: 10),
        ]
        let books = SpokenWordBookGrouping.books(from: items)
        for book in books {
            for item in book.items {
                #expect(SpokenWordBookGrouping.bookID(for: item) == book.id)
            }
        }
    }

    @Test func bookRateFallsBackToGlobal() {
        #expect(SpokenWordPlaybackRatePolicy.bookRate(stored: nil, globalSpokenWordRate: 1.25) == 1.25)
        #expect(SpokenWordPlaybackRatePolicy.bookRate(stored: 1.75, globalSpokenWordRate: 1.25) == 1.75)
        #expect(SpokenWordPlaybackRatePolicy.bookRate(stored: 9, globalSpokenWordRate: 1) == 3)
        #expect(SpokenWordPlaybackRatePolicy.bookRate(stored: .nan, globalSpokenWordRate: 1.5) == 1.5)
    }

    @Test func storedBookRateIsNilWhenEqualToGlobal() {
        #expect(SpokenWordPlaybackRatePolicy.storedBookRate(for: 1.25, globalSpokenWordRate: 1.25) == nil)
        #expect(SpokenWordPlaybackRatePolicy.storedBookRate(for: 1.5, globalSpokenWordRate: 1.25) == 1.5)
        #expect(SpokenWordPlaybackRatePolicy.storedBookRate(for: 5, globalSpokenWordRate: 1) == 3)
    }

    @Test func adjacentItems() {
        let ids = ["a", "b", "c"]
        #expect(SpokenWordBookNavigationPolicy.adjacentItemID(from: "b", offset: 1, in: ids) == "c")
        #expect(SpokenWordBookNavigationPolicy.adjacentItemID(from: "b", offset: -1, in: ids) == "a")
        #expect(SpokenWordBookNavigationPolicy.adjacentItemID(from: "c", offset: 1, in: ids) == nil)
        #expect(SpokenWordBookNavigationPolicy.adjacentItemID(from: "a", offset: -1, in: ids) == nil)
        #expect(SpokenWordBookNavigationPolicy.adjacentItemID(from: "x", offset: 1, in: ids) == nil)
    }
}
