import Foundation
import Testing
@testable import PrimuseKit

@Suite("Where a song radio picks up once it is ready")
struct SongRadioStartTests {
    private func place(
        seedWasCurrent: Bool = true, queueWasReplaced: Bool = false,
        seedIsCurrent: Bool = true, queueRanOut: Bool = false, staysPut: Bool = false
    ) -> SongRadioPlacement {
        .decide(
            seedWasCurrent: seedWasCurrent, queueWasReplaced: queueWasReplaced,
            seedIsCurrent: seedIsCurrent, queueRanOut: queueRanOut, staysPut: staysPut
        )
    }

    @Test("The seed goes on while it is still playing, and is started when it was not")
    func startsFromTheSeed() {
        #expect(place() == .fromSeed)
        #expect(place(seedWasCurrent: false, seedIsCurrent: false) == .fromSeed)
        // Another song of the old queue may end while a radio from a list row is being made.
        #expect(place(seedWasCurrent: false, seedIsCurrent: false, queueRanOut: true) == .fromSeed)
    }

    @Test("A seed that ended while the server was working is not played again")
    func continuesAfterTheSeedEnded() {
        #expect(place(seedIsCurrent: false) == .afterCurrentSong)
        #expect(place(queueRanOut: true) == .fromFirstRecommendation)
        #expect(place(seedIsCurrent: false, queueRanOut: true) == .fromFirstRecommendation)
    }

    @Test("Whatever the listener chose in the meantime wins")
    func yieldsToANewerChoice() {
        for seedWasCurrent in [true, false] {
            #expect(place(seedWasCurrent: seedWasCurrent, queueWasReplaced: true) == .superseded)
            #expect(place(seedWasCurrent: seedWasCurrent, queueWasReplaced: true, staysPut: true) == .superseded)
        }
    }

    @Test("Where the listener stopped, the song stays and the radio lines up behind it")
    func staysWhereTheListenerStopped() {
        #expect(place(staysPut: true) == .fromSeed)
        // "Stop after this song" leaves the next one standing.
        #expect(place(seedIsCurrent: false, staysPut: true) == .afterCurrentSong)
        // Started from a list row while something else was playing: the seed has not been heard yet.
        #expect(place(seedWasCurrent: false, seedIsCurrent: false, staysPut: true) == .behindCurrentSong)
        #expect(place(seedWasCurrent: false, staysPut: true) == .fromSeed)
        // The song it was to stop after has ended. That is not a queue that ran out.
        #expect(place(queueRanOut: true, staysPut: true) == .fromSeed)
        #expect(place(seedIsCurrent: false, queueRanOut: true, staysPut: true) == .afterCurrentSong)
        #expect(place(seedWasCurrent: false, seedIsCurrent: false, queueRanOut: true, staysPut: true) == .behindCurrentSong)
    }

    @Test("Siri gives up early and leaves the request running; a person can wait")
    func waits() {
        #expect(SongRadioWaits.listener.total == nil)
        #expect(!SongRadioWaits.listener.leavesRequestRunning)
        #expect((SongRadioWaits.siri.total ?? .infinity) < 6)
        #expect(SongRadioWaits.siri.leavesRequestRunning)
        #expect(SlowAnswerPolicy.similarSongs.answerLimit > 30)
        #expect(SlowAnswerPolicy.similarSongs.answerLimit < 60)
    }

    @Test("Late songs take the stand-ins' places; everything else stays where it was")
    func lateSongsTakeTheStandInsPlaces() {
        func fill(_ queue: [String], _ arrivals: [String], at index: Int = 0) -> [String] {
            SongRadioReplacement.filling(queue, with: arrivals, at: index) { $0.hasPrefix("local") }
        }
        // The listener's own song is third before and after.
        #expect(fill(["now", "local1", "mine", "local2", "local3"], ["s1", "s2", "s3"]) == ["now", "s1", "mine", "s2", "s3"])
        // More songs than places: the rest follow the last place taken.
        #expect(fill(["now", "local1", "mine", "local2", "end"], ["s1", "s2", "s3", "s4"])
            == ["now", "s1", "mine", "s2", "s3", "s4", "end"])
        // Fewer: the places left over go.
        #expect(fill(["now", "local1", "mine", "local2", "local3"], ["s1"]) == ["now", "s1", "mine"])
        // Nothing to replace: they go in where they were told to.
        #expect(fill(["now", "mine"], ["s1", "s2"], at: 1) == ["now", "s1", "s2", "mine"])
        #expect(fill(["now", "mine"], ["s1"], at: 9) == ["now", "mine", "s1"])
        #expect(fill([], ["s1"]) == ["s1"])
        #expect(fill(["now", "local1"], []) == ["now"])
    }

    @Test("The run id stays in memory and follows the queue, but is never written")
    func runIDIsNotPersisted() throws {
        let run = UUID()
        let snapshot = SongRadioSnapshot(source: .serverFirst, origins: [1: .server, 2: .local], run: run)
        #expect(snapshot.remapped([1: 0, 2: 1]) == SongRadioSnapshot(
            source: .serverFirst, origins: [0: .server, 1: .local], run: run
        ))
        let data = try JSONEncoder().encode(snapshot)
        #expect(!String(decoding: data, as: UTF8.self).contains(run.uuidString))
        let restored = try JSONDecoder().decode(SongRadioSnapshot.self, from: data)
        #expect(restored == SongRadioSnapshot(source: .serverFirst, origins: snapshot.origins))
        let context = SongRadioContext(source: .serverOnly, origins: ["a": .server], run: run)
        let decoded = try JSONDecoder().decode(SongRadioContext.self, from: JSONEncoder().encode(context))
        #expect(decoded.run == nil)
        #expect(decoded.origins == context.origins)
    }
}
