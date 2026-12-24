import Foundation
import Testing
@testable import PrimuseKit

@Suite("Library index maintenance")
struct LibraryIndexMaintenancePolicyTests {
    @Test("latest-only state never starts overlapping work")
    func latestOnlySingleFlight() {
        var state = LatestOnlyLibraryIndexWorkState()

        #expect(state.submit(generation: 1) == .start)
        #expect(state.submit(generation: 2) == .replacePending)
        #expect(state.submit(generation: 3) == .replacePending)
        #expect(state.activeGeneration == 1)
        #expect(state.pendingGeneration == 3)

        #expect(state.complete(generation: 2) == nil)
        #expect(state.activeGeneration == 1)
        #expect(state.complete(generation: 1) == 3)
        #expect(state.activeGeneration == 3)
        #expect(state.pendingGeneration == nil)
        #expect(state.complete(generation: 3) == nil)
        #expect(state.activeGeneration == nil)
    }

    @Test("scan flush window stretches with the cost of the last rebuild")
    func scanFlushWindowFollowsRebuildCost() {
        let base = LibraryIndexMaintenancePolicy.incrementalScanMaintenanceInterval
        #expect(LibraryIndexMaintenancePolicy.incrementalScanMaintenanceInterval(lastRebuildSeconds: 0) == base)
        #expect(LibraryIndexMaintenancePolicy.incrementalScanMaintenanceInterval(lastRebuildSeconds: .nan) == base)
        // A small library rebuilds in well under a second: unchanged 3 s.
        #expect(LibraryIndexMaintenancePolicy.incrementalScanMaintenanceInterval(lastRebuildSeconds: 0.2) == base)
        // Hundreds of thousands of songs: rebuild ≤ about a fifth of the time.
        #expect(LibraryIndexMaintenancePolicy.incrementalScanMaintenanceInterval(lastRebuildSeconds: 4) == 16)
        #expect(
            LibraryIndexMaintenancePolicy.incrementalScanMaintenanceInterval(lastRebuildSeconds: 120)
                == LibraryIndexMaintenancePolicy.maximumDeferredMaintenanceInterval
        )
    }

    @Test("technical metadata does not regroup albums and artists")
    func technicalMetadataDoesNotInvalidateDerivedCollections() {
        let original = song()
        var updated = original
        updated.bitRate = 1_536
        updated.sampleRate = 48_000
        updated.bitDepth = 24

        #expect(!LibraryIndexMaintenancePolicy.derivedCollectionsChanged(
            from: original,
            to: updated
        ))
    }

    @Test("every derived collection and artwork input invalidates caches")
    func derivedInputsInvalidateCaches() {
        let original = song()
        var variants: [Song] = []

        var artist = original
        artist.artistName = "Guest"
        variants.append(artist)

        var sourceArtists = original
        sourceArtists.sourceArtistNames = ["Artist", "Guest"]
        variants.append(sourceArtists)

        var albumArtist = original
        albumArtist.albumArtistName = "Various Artists"
        variants.append(albumArtist)

        var album = original
        album.albumTitle = "Second Album"
        variants.append(album)

        var year = original
        year.year = 2026
        variants.append(year)

        var genre = original
        genre.genre = "Ambient"
        variants.append(genre)

        var duration = original
        duration.duration = 241
        variants.append(duration)

        var source = original
        source.sourceID = "source-b"
        variants.append(source)

        var artwork = original
        artwork.artistArtworkFileName = "artist.jpg"
        variants.append(artwork)

        var cover = original
        cover.coverArtFileName = "cover.jpg"
        variants.append(cover)

        var disc = original
        disc.discNumber = 2
        variants.append(disc)

        var track = original
        track.trackNumber = 9
        variants.append(track)

        var serverAlbum = original
        serverAlbum.serverCatalogAlbum = ServerCatalogAlbumReference(id: "album-1", taggedArtist: "Label")
        variants.append(serverAlbum)

        var edited = original
        edited.userMetadataEditedAt = Date(timeIntervalSince1970: 1)
        variants.append(edited)

        for variant in variants {
            #expect(LibraryIndexMaintenancePolicy.derivedCollectionsChanged(
                from: original,
                to: variant
            ))
        }
    }

    @Test("deferred maintenance has a bounded maximum latency")
    func deferredMaintenanceIsBounded() {
        #expect(LibraryIndexMaintenancePolicy.maximumDeferredMaintenanceInterval == 60)
    }

    @Test("repeated deltas stay bounded by unique changed rows")
    func repeatedDeltasStayIncremental() {
        var state = IncrementalLibrarySearchMutationState()

        for _ in 0..<1_000 {
            state.recordUpserts(["song-a", "song-b"])
        }

        #expect(state.touchedRowCount == 2)
        #expect(state.upsertIDs == ["song-a", "song-b"])
        #expect(state.deletingIDs.isEmpty)
    }

    @Test("latest row operation wins without full reconciliation")
    func latestMutationWins() {
        var state = IncrementalLibrarySearchMutationState()

        state.recordUpserts(["song-a", "song-b"])
        state.recordDeletions(["song-a", "song-c"])
        state.recordUpserts(["song-c"])

        #expect(state.upsertIDs == ["song-b", "song-c"])
        #expect(state.deletingIDs == ["song-a"])
        #expect(state.touchedRowCount == 3)
    }

    @Test("incremental completion never hides a recovery gap")
    func completionRequiresContiguousGeneration() {
        #expect(LibraryIndexMaintenancePolicy.canCompleteIncrementally(
            completedGeneration: 41,
            firstPendingGeneration: 42
        ))
        #expect(!LibraryIndexMaintenancePolicy.canCompleteIncrementally(
            completedGeneration: 41,
            firstPendingGeneration: 43
        ))
        #expect(LibraryIndexMaintenancePolicy.canCompleteIncrementally(
            completedGeneration: .max,
            firstPendingGeneration: 1
        ))
    }

    @Test("a background maintenance timer counts as suspended only when it fires seconds late")
    func suspendedTimerFiresLate() {
        let armed = ContinuousClock.now
        let delay: Duration = .seconds(8)
        func fired(after elapsed: Duration) -> Bool {
            LibraryIndexMaintenancePolicy.timerFiredAfterSuspension(armedAt: armed, delay: delay, now: armed + elapsed)
        }
        // On time, or delayed by a busy main actor.
        #expect(!fired(after: .seconds(8)))
        #expect(!fired(after: .milliseconds(8_400)))
        #expect(!fired(after: delay + LibraryIndexMaintenancePolicy.suspendedTimerLateness))
        // Past the lateness: the process was frozen in between (device run 6 resumed after about 150 s).
        #expect(fired(after: delay + LibraryIndexMaintenancePolicy.suspendedTimerLateness + .milliseconds(1)))
        #expect(fired(after: .seconds(150)))
        // The grace outlasts the scene transition that follows a resume (39 ms on the device).
        #expect(LibraryIndexMaintenancePolicy.suspendedTimerResumeGrace > .milliseconds(500))
    }

    @Test("waiting for an unavailable catalog doubles from 2 s and stays under a minute")
    func catalogUnavailableRetryBacksOff() {
        let delays = (0...8).map { LibraryIndexMaintenancePolicy.catalogUnavailableRetryDelay(afterWaits: $0) }
        #expect(delays == [.seconds(2), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(32),
                           .seconds(60), .seconds(60), .seconds(60)])
        #expect(LibraryIndexMaintenancePolicy.catalogUnavailableRetryDelay(afterWaits: .max) == .seconds(60))
    }

    @Test("A failed read of the whole library waits longer before the next attempt")
    func costlyCatalogReadsRetryLessOften() {
        func delay(_ waits: Int, _ cost: Duration) -> Duration {
            LibraryIndexMaintenancePolicy.catalogUnavailableRetryDelay(afterWaits: waits, lastCost: cost)
        }
        // A read that failed at once keeps the usual pauses.
        let quick = (1...6).map { delay($0, .milliseconds(5)) }
        #expect(quick == [.seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(32), .seconds(60)])
        #expect(delay(3, .zero) == .seconds(8))
        // The feature table of 850,000 songs.
        let costly = (1...3).map { delay($0, .seconds(24)) }
        #expect(costly == [.seconds(48), .seconds(96), .seconds(144)])
        #expect(delay(40, .seconds(24)) == .seconds(300))
        #expect(delay(.max, .seconds(100_000)) == .seconds(300))
    }

    @Test("preparation generations advance by one and wrap past Int.max")
    func preparationGenerationWrapsAtIntMax() {
        #expect(LibraryIndexMaintenancePolicy.nextPreparationGeneration(current: 0) == 1)
        #expect(LibraryIndexMaintenancePolicy.nextPreparationGeneration(current: 41) == 42)
        #expect(LibraryIndexMaintenancePolicy.nextPreparationGeneration(current: .max) == 1)
    }

    @Test("a generation sequence is accepted in order and rejected when one is skipped")
    func generationSequenceCompletesContiguously() {
        var completed = 0
        for _ in 0..<4 {
            let next = LibraryIndexMaintenancePolicy.nextPreparationGeneration(current: completed)
            #expect(LibraryIndexMaintenancePolicy.canCompleteIncrementally(
                completedGeneration: completed,
                firstPendingGeneration: next
            ))
            completed = next
        }
        let skipped = LibraryIndexMaintenancePolicy.nextPreparationGeneration(
            current: LibraryIndexMaintenancePolicy.nextPreparationGeneration(current: completed)
        )
        #expect(!LibraryIndexMaintenancePolicy.canCompleteIncrementally(
            completedGeneration: completed,
            firstPendingGeneration: skipped
        ))
        // The wrapped successor of Int.max is the one generation that may
        // follow a completed Int.max.
        #expect(LibraryIndexMaintenancePolicy.canCompleteIncrementally(
            completedGeneration: .max,
            firstPendingGeneration: LibraryIndexMaintenancePolicy
                .nextPreparationGeneration(current: .max)
        ))
    }

    private func song() -> Song {
        Song(
            id: "song",
            title: "Title",
            albumTitle: "Album",
            artistName: "Artist",
            sourceArtistNames: ["Artist"],
            albumArtistName: "Artist",
            duration: 240,
            fileFormat: .flac,
            filePath: "music/song.flac",
            sourceID: "source-a",
            genre: "Pop",
            year: 2025
        )
    }
}
