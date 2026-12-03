import Foundation
import Testing
@testable import PrimuseKit

@Suite("Saved song transitions")
struct SavedSongTransitionTests {
    typealias Policy = SavedSongTransitionPolicy

    private func song(_ id: String, title: String? = nil, artist: String = "Quiet Band", duration: TimeInterval = 200) -> SavedTransitionSong {
        SavedTransitionSong(id: id, title: title ?? "Song \(id)", artist: artist, duration: duration)
    }

    private func record(
        _ from: SavedTransitionSong,
        _ to: SavedTransitionSong,
        _ transition: SavedSongTransition? = SavedSongTransition(blendStart: 180, blendLength: 8),
        at seconds: TimeInterval = 1_000
    ) -> SavedSongTransitionRecord {
        SavedSongTransitionRecord(from: from, to: to, transition: transition, updatedAt: Date(timeIntervalSince1970: seconds))
    }

    private func state(_ records: [SavedSongTransitionRecord]) -> SavedSongTransitionState {
        var state = SavedSongTransitionState()
        for record in records { state.records[record.pair] = record }
        return state
    }

    // MARK: Sanitizing and clamping

    @Test("Saving keeps times finite and non-negative and the length between the shortest and longest blend")
    func sanitizing() {
        let wild = SavedSongTransition(blendStart: -3, incomingStart: .nan, blendLength: 90, curve: .linear)
        let clean = Policy.sanitized(wild)
        #expect(clean.blendStart == 0)
        #expect(clean.incomingStart == 0)
        #expect(clean.blendLength == Policy.longestBlend)
        #expect(clean.curve == .linear)
        #expect(Policy.sanitized(SavedSongTransition(blendStart: 10, blendLength: 0)).blendLength == Policy.shortestBlend)
        #expect(Policy.sanitized(SavedSongTransition(blendStart: 10, blendLength: -.infinity)).blendLength == Policy.shortestBlend)
    }

    @Test("A transition that fits both songs is used as saved, with nothing reported clamped")
    func fitsUnchanged() throws {
        let saved = SavedSongTransition(blendStart: 180, incomingStart: 12, blendLength: 8, curve: .fadeInOnly)
        let applied = try #require(Policy.applied(saved, outgoing: .init(end: 200), incoming: .init(end: 240)))
        #expect(applied.transition == saved)
        #expect(applied.clampedFields.isEmpty)
    }

    @Test("A shorter file pulls the blend back inside song A and the next song's start back inside song B")
    func clampsToTheActualLengths() throws {
        // Saved on a device where A ran 200 s and B 240 s; here A is 185 s and B 30 s.
        let saved = SavedSongTransition(blendStart: 190, incomingStart: 28, blendLength: 8)
        let applied = try #require(Policy.applied(saved, outgoing: .init(end: 185), incoming: .init(end: 30)))
        #expect(applied.transition.blendLength == 8)
        #expect(applied.transition.blendStart == 177, "The blend ends at A's end, never past it.")
        #expect(applied.transition.incomingStart == 22, "B still has a whole blend's worth after its start.")
        #expect(applied.clampedFields == ["blend start", "next song start"])
    }

    @Test("The blend is never longer than either song; songs too short for any blend get none")
    func lengthClamps() throws {
        let saved = SavedSongTransition(blendStart: 0, blendLength: 20)
        let applied = try #require(Policy.applied(saved, outgoing: .init(end: 6), incoming: .init(end: 300)))
        #expect(applied.transition.blendLength == 6)
        #expect(applied.transition.blendStart == 0)
        #expect(applied.clampedFields == ["length"])
        let shortNext = try #require(Policy.applied(saved, outgoing: .init(end: 300), incoming: .init(end: 4)))
        #expect(shortNext.transition.blendLength == 4)
        #expect(Policy.applied(saved, outgoing: .init(end: 0.3), incoming: .init(end: 300)) == nil)
        #expect(Policy.applied(saved, outgoing: .init(end: 0), incoming: .init(end: 300)) == nil, "Unknown length")
        #expect(Policy.applied(saved, outgoing: .init(end: 300), incoming: .init(end: .nan)) == nil)
    }

    @Test("Playback ranges bound both ends: the blend stays inside A's range, B never opens before its range")
    func playbackRanges() throws {
        let saved = SavedSongTransition(blendStart: 10, incomingStart: 0, blendLength: 4)
        let applied = try #require(Policy.applied(
            saved,
            outgoing: .init(start: 30, end: 150),
            incoming: .init(start: 20, end: 120)
        ))
        #expect(applied.transition.blendStart == 30)
        #expect(applied.transition.incomingStart == 20)
        #expect(applied.clampedFields == ["blend start", "next song start"])
    }

    @Test("Negative and non-finite saved values are clamped at use time and reported")
    func negativeValuesAtUseTime() throws {
        let saved = SavedSongTransition(blendStart: -5, incomingStart: -1, blendLength: 3)
        let applied = try #require(Policy.applied(saved, outgoing: .init(end: 100), incoming: .init(end: 100)))
        #expect(applied.transition.blendStart == 0)
        #expect(applied.transition.incomingStart == 0)
        #expect(applied.clampedFields.contains("blend start"))
    }

    // MARK: Mapping

    @Test("A saved transition maps onto the adaptive plan the player already runs")
    func mapsToTheBoundaryPlan() throws {
        let saved = SavedSongTransition(blendStart: 170.5, incomingStart: 12, blendLength: 6, curve: .fadeOutOnly)
        let boundary = try #require(Policy.applied(saved, outgoing: .init(end: 200), incoming: .init(end: 240)))
            .boundaryTransition()
        #expect(boundary.plan.triggerTime == 170.5)
        #expect(boundary.plan.overlap == 6)
        #expect(boundary.plan.playableEndpoint == 176.5, "A stops where the blend ends, even with music left.")
        #expect(boundary.plan.curves == TransitionCurvePair(outgoing: .equalPowerOut, incoming: .equalPowerInWithin(fraction: 0.15)))
        #expect(boundary.plan.minimumRamp == 0.5)
        #expect(boundary.incomingStart == 12)
        #expect(boundary.reason.hasPrefix("saved"))
        #expect(!boundary.reason.contains("clamped"))

        let short = try #require(Policy.applied(
            SavedSongTransition(blendStart: 10, blendLength: 0.5), outgoing: .init(end: 100), incoming: .init(end: 100)
        )).boundaryTransition()
        #expect(short.plan.minimumRamp == 0.5)
        let clamped = try #require(Policy.applied(
            SavedSongTransition(blendStart: 99, blendLength: 4), outgoing: .init(end: 100), incoming: .init(end: 100)
        )).boundaryTransition()
        #expect(clamped.reason.contains("clamped blend start"))
    }

    @Test("Every curve choice is built from the transition curves and never cuts a song mid-song at full level")
    func curves() {
        #expect(SavedTransitionCurve.smooth.curves == .equalPower)
        #expect(SavedTransitionCurve.linear.curves == TransitionCurvePair(outgoing: .linearOut, incoming: .linearIn))
        #expect(SavedTransitionCurve.fadeInOnly.curves
            == TransitionCurvePair(outgoing: .equalPowerOutLate(fraction: 0.15), incoming: .equalPowerIn))
        #expect(SavedTransitionCurve.allCases.count == 4)
        for curve in SavedTransitionCurve.allCases {
            // A 在混合终点(歌曲中间)收到 0,B 在混合起点(可能是歌曲中间)从 0 起。
            #expect(abs(curve.curves.outgoing.gain(at: 1)) < 1e-12, "\(curve) ends A at silence")
            #expect(abs(curve.curves.incoming.gain(at: 0)) < 1e-12, "\(curve) starts B from silence")
        }
        let late = TransitionCurve.equalPowerOutLate(fraction: 0.15)
        #expect(late.gain(at: 0) == 1)
        #expect(late.gain(at: 0.85) == 1, "A keeps its level until the last 15%")
        #expect(late.gain(at: 0.925) > 0.6 && late.gain(at: 0.925) < 0.8)
        #expect(late.gain(at: 1) < 1e-12)
    }

    // MARK: Storage

    @Test("One record per ordered pair; the same song can lead into several others")
    func onePerOrderedPair() {
        let a = song("a"), b = song("b"), c = song("c")
        var saved = state([record(a, b), record(a, c), record(b, a)])
        #expect(saved.records.count == 3)
        // Saving A → B again replaces it.
        let replacement = record(a, b, SavedSongTransition(blendStart: 150, blendLength: 4), at: 2_000)
        saved.records[replacement.pair] = replacement
        #expect(saved.records.count == 3)
        #expect(saved.records[SavedTransitionPair(from: "a", to: "b")]?.transition?.blendStart == 150)
    }

    @Test("The document round-trips, survives an unknown curve and drops only the records it cannot read")
    func encoding() throws {
        let original = state([
            record(song("a"), song("b"), SavedSongTransition(blendStart: 180, incomingStart: 3, blendLength: 8, curve: .linear)),
            record(song("a"), song("c"), nil, at: 500),
        ])
        let data = try #require(Policy.encode(original))
        #expect(Policy.decode(data) == original)
        #expect(Policy.encode(original) == data, "Same bytes every time: ordered by id.")

        let future = """
        {"r":[{"f":{"i":"a","t":"A","a":"","d":200},"t":{"i":"b","t":"B","a":"","d":200},\
        "x":{"s":10,"i":0,"l":4,"c":"swirl"},"u":100},{"f":"broken"}]}
        """
        let decoded = try #require(Policy.decode(Data(future.utf8)))
        #expect(decoded.records.count == 1)
        #expect(decoded.records.values.first?.transition?.curve == .smooth)
        #expect(Policy.decode(Data()) == nil)
        #expect(Policy.decode(Data("not json".utf8)) == nil)
    }

    @Test("Last writer wins per pair; on a tie a saved transition beats a deletion")
    func merging() {
        let a = song("a"), b = song("b")
        let older = record(a, b, SavedSongTransition(blendStart: 100, blendLength: 4), at: 100)
        let newer = record(a, b, SavedSongTransition(blendStart: 120, blendLength: 4), at: 200)
        let deletedLater = record(a, b, nil, at: 300)
        #expect(Policy.merge(state([older]), state([newer])).records[older.pair] == newer)
        #expect(Policy.merge(state([newer]), state([older])).records[older.pair] == newer)
        #expect(Policy.merge(state([newer]), state([deletedLater])).records[older.pair]?.transition == nil)
        let tieDeleted = record(a, b, nil, at: 200)
        #expect(Policy.merge(state([tieDeleted]), state([newer])).records[older.pair] == newer)
        #expect(Policy.merge(state([newer]), state([tieDeleted])).records[older.pair] == newer)
        // Two different edits in the same instant settle the same way on every device.
        let rival = record(a, b, SavedSongTransition(blendStart: 90, blendLength: 4), at: 200)
        #expect(Policy.merge(state([rival]), state([newer])) == Policy.merge(state([newer]), state([rival])))
        // Pairs only one side knows are kept.
        let other = record(b, a, at: 50)
        #expect(Policy.merge(state([newer]), state([other])).records.count == 2)
    }

    @Test("Deletions expire; the store is capped, dropping the oldest deletions first, then the oldest transitions")
    func retentionAndCap() {
        let now = Date(timeIntervalSince1970: Policy.tombstoneLifetime + 10_000)
        let fresh = record(song("a"), song("b"), nil, at: now.timeIntervalSince1970 - 60)
        let stale = record(song("a"), song("c"), nil, at: 10)
        let live = record(song("a"), song("d"), at: 5)
        let kept = Policy.retained(state([fresh, stale, live]), now: now)
        #expect(Set(kept.records.keys) == [fresh.pair, live.pair])

        var many: [SavedSongTransitionRecord] = []
        for index in 0..<(Policy.capacity + 3) {
            many.append(record(song("from-\(index)"), song("to-\(index)"), at: TimeInterval(1_000 + index)))
        }
        many.append(record(song("x"), song("y"), nil, at: 5_000))
        let capped = Policy.capped(state(many))
        #expect(capped.records.count == Policy.capacity)
        #expect(capped.records[SavedTransitionPair(from: "x", to: "y")] == nil, "Deletions go first.")
        #expect(capped.records[SavedTransitionPair(from: "from-0", to: "to-0")] == nil)
        #expect(capped.records[SavedTransitionPair(from: "from-1", to: "to-1")] == nil)
        #expect(capped.records[SavedTransitionPair(from: "from-2", to: "to-2")] == nil)
        #expect(capped.records[SavedTransitionPair(from: "from-3", to: "to-3")] != nil)
        #expect(Policy.capped(state([live])) == state([live]))
    }

    @Test("Three hundred pairs with long ids fit the upload budget; a full store is trimmed oldest first, the device keeps all")
    func uploadBudget() throws {
        func pairs(_ count: Int) -> SavedSongTransitionState {
            var list: [SavedSongTransitionRecord] = []
            for index in 0..<count {
                // 72-character ids, longer than hashed song ids.
                let fromID = UUID().uuidString + UUID().uuidString
                let toID = UUID().uuidString + UUID().uuidString
                let from = song(fromID, title: "A fairly long song title number \(index)", artist: "Some Artist")
                let to = song(toID, title: "Another fairly long title \(index)", artist: "Other Artist")
                list.append(record(from, to, SavedSongTransition(blendStart: 181.25, incomingStart: 12.5, blendLength: 8.5),
                                   at: TimeInterval(index)))
            }
            return state(list)
        }
        let typical = pairs(300)
        let typicalBytes = try #require(Policy.encode(typical)).count
        #expect(typicalBytes <= Policy.uploadByteBudget)
        #expect(Policy.uploadState(typical) == typical)

        let full = pairs(Policy.capacity)
        let trimmed = Policy.uploadState(full)
        let trimmedBytes = try #require(Policy.encode(trimmed)).count
        #expect(trimmedBytes <= Policy.uploadByteBudget)
        #expect(trimmed.records.count > 250)
        let oldestKept = try #require(trimmed.records.values.map(\.updatedAt).min())
        let newestDropped = try #require(full.records.values.filter { trimmed.records[$0.pair] == nil }.map(\.updatedAt).max())
        #expect(newestDropped < oldestKept)
        #expect(full.records.count == Policy.capacity, "Only the upload is trimmed.")
    }

    // MARK: Matching across devices

    @Test("The same pair under another device's ids is found by title, artist and length; the newer record wins")
    func twinLookup() {
        let here = (from: song("local-a", title: "Harbor"), to: song("local-b", title: "Lights"))
        let there = record(song("remote-a", title: "Harbor"), song("remote-b", title: "Lights"), at: 100)
        let key = Policy.matchKey(from: there.from, to: there.to)
        #expect(key == Policy.matchKey(from: here.from, to: here.to))
        let records = [there.pair: there]
        let found = Policy.resolvedRecord(from: here.from, to: here.to, records: records, twinPairs: [there.pair])
        #expect(found == there)

        // A different length is another recording: not the same pair.
        let longer = song("local-a", title: "Harbor", duration: 260)
        #expect(Policy.resolvedRecord(from: longer, to: here.to, records: records, twinPairs: [there.pair]) == nil)
        // An unknown length does not veto.
        let unknown = song("local-a", title: "Harbor", duration: 0)
        #expect(Policy.resolvedRecord(from: unknown, to: here.to, records: records, twinPairs: [there.pair]) == there)

        // This device's own record wins when it is newer, and loses when it is older.
        let mineNewer = record(here.from, here.to, SavedSongTransition(blendStart: 50, blendLength: 3), at: 200)
        var both = records
        both[mineNewer.pair] = mineNewer
        #expect(Policy.resolvedRecord(from: here.from, to: here.to, records: both, twinPairs: [there.pair, mineNewer.pair]) == mineNewer)
        let mineOlder = record(here.from, here.to, nil, at: 50)
        both[mineOlder.pair] = mineOlder
        #expect(Policy.resolvedRecord(from: here.from, to: here.to, records: both, twinPairs: [there.pair, mineOlder.pair]) == there)

        // The reverse order is another pair.
        #expect(Policy.resolvedRecord(from: here.to, to: here.from, records: records, twinPairs: []) == nil)
    }

    @Test("The settings list shows each pair once, newest first, and hides pairs whose newest record is a deletion")
    func listing() {
        let first = record(song("a1", title: "Harbor"), song("b1", title: "Lights"), at: 100)
        let twinNewer = record(song("a2", title: "Harbor"), song("b2", title: "Lights"),
                               SavedSongTransition(blendStart: 60, blendLength: 2), at: 300)
        let other = record(song("c"), song("d"), at: 200)
        let deleted = record(song("e"), song("f"), nil, at: 400)
        let deletedTwin = record(song("e2", title: "Song e"), song("f2", title: "Song f"), at: 150)
        let listed = Policy.listed(state([first, twinNewer, other, deleted, deletedTwin]))
        #expect(listed.map(\.pair) == [twinNewer.pair, other.pair])
        #expect(Set(Policy.samePairs(as: twinNewer, in: state([first, twinNewer, other]))) == [first.pair, twinNewer.pair])
    }
}
