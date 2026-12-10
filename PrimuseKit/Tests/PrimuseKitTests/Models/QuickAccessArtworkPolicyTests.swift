import Foundation
import Testing
@testable import PrimuseKit

@Suite("Quick access cover selection")
struct QuickAccessArtworkPolicyTests {
    @Test("Collages try later tracks after missing artwork and skip resolved duplicates")
    func failuresAndDuplicates() async {
        let songs = [song("missing", cover: "shared"), song("a", cover: "shared"),
                     song("duplicate", cover: "shared"), song("b", cover: "b"),
                     song("c", cover: "c"), song("d", cover: "d"), song("unused", cover: "e")]
        var attempts: [String] = []
        let result = await QuickAccessArtworkPolicy.resolveCollage(plan: orderedPlan(songs), songs: songs) { candidate in
            attempts.append(candidate.songID!)
            return candidate.songID == "missing" ? nil : candidate.songID
        }
        #expect(result == ["a", "b", "c", "d"])
        #expect(attempts == ["missing", "a", "b", "c", "d"])
    }

    @Test("The same relative artwork reference in different sources remains distinct")
    func sourceScopedReferences() async {
        let songs = [song("a", cover: "cover.jpg", source: "one"),
                     song("b", cover: "cover.jpg", source: "two")]
        let result = await QuickAccessArtworkPolicy.resolveCollage(plan: orderedPlan(songs), songs: songs) { $0.songID }
        #expect(result == ["a", "b"])
    }

    @Test("Embedded artwork is attempted even without a cover reference")
    func embeddedArtworkAndEmptyCollections() async {
        let songs = [song("embedded", cover: nil)]
        let result = await QuickAccessArtworkPolicy.resolveCollage(plan: orderedPlan(songs), songs: songs) { $0.songID }
        #expect(result == ["embedded"])
        let empty: [String] = await QuickAccessArtworkPolicy.resolveCollage(plan: orderedPlan([]), songs: []) { _ in
            Issue.record("An empty collection must not start artwork loading")
            return nil
        }
        #expect(empty.isEmpty)
    }

    @Test("Unavailable sources do not trigger unbounded artwork requests")
    func boundedFailures() async {
        let songs = (0..<100).map { song("\($0)", cover: "\($0).jpg") }
        var attempts = 0
        let result: [String] = await QuickAccessArtworkPolicy.resolveCollage(plan: orderedPlan(songs), songs: songs) { _ in
            attempts += 1
            return nil
        }
        #expect(result.isEmpty)
        #expect(attempts == 24)
    }

    @Test("Selection remains stable when membership is reordered and refreshes for new artwork")
    func stablePlan() {
        let songs = [song("a", cover: "a.jpg"), song("b", cover: nil)]
        let initial = QuickAccessArtworkPolicy.makePlan(itemID: "liked", songs: songs)
        #expect(initial == QuickAccessArtworkPolicy.makePlan(itemID: "liked", songs: songs.reversed()))
        var updated = songs
        updated[1].coverArtFileName = "b.jpg"
        #expect(initial.signature != QuickAccessArtworkPolicy.makePlan(itemID: "liked", songs: updated).signature)
    }

    @Test("Single albums, single-album artists, manual overrides, and sub-four collections skip collages")
    func collageEligibility() {
        #expect(!QuickAccessArtworkPolicy.usesCollage(style: .square, isSingleAlbum: false, artistAlbumCount: 8, songCount: 80))
        #expect(!QuickAccessArtworkPolicy.usesCollage(style: .circle, isSingleAlbum: false, artistAlbumCount: 8, songCount: 80))
        #expect(!QuickAccessArtworkPolicy.usesCollage(style: .automatic, isSingleAlbum: false, artistAlbumCount: 8, songCount: 80))
        #expect(!QuickAccessArtworkPolicy.usesCollage(style: .collage, isSingleAlbum: true, songCount: 12))
        #expect(!QuickAccessArtworkPolicy.usesCollage(style: .collage, isSingleAlbum: false, hasManualArtworkOverride: true, artistAlbumCount: 8, songCount: 80))
        #expect(!QuickAccessArtworkPolicy.usesCollage(style: .collage, isSingleAlbum: false, artistAlbumCount: 1, songCount: 12))
        #expect(!QuickAccessArtworkPolicy.usesCollage(style: .collage, isSingleAlbum: false, artistAlbumCount: 2, songCount: 3))
        #expect(QuickAccessArtworkPolicy.usesCollage(style: .collage, isSingleAlbum: false, artistAlbumCount: 2, songCount: 4))
        #expect(QuickAccessArtworkPolicy.usesCollage(style: .collage, isSingleAlbum: false, songCount: 4))
    }

    @Test("Collages only render when four distinct covers are available without repetition")
    func distinctThresholdAndPotentialCheck() {
        #expect(!QuickAccessArtworkPolicy.displaysCollage([String]()))
        #expect(!QuickAccessArtworkPolicy.displaysCollage(["a"]))
        #expect(!QuickAccessArtworkPolicy.displaysCollage(["a", "b", "c"]))
        #expect(QuickAccessArtworkPolicy.displaysCollage(["a", "b", "c", "d"]))

        let sameAlbumSongs = (0..<12).map { song("t\($0)", cover: "shared.jpg") }
        let sameAlbumPlan = QuickAccessArtworkPolicy.makePlan(itemID: "playlist:one", songs: sameAlbumSongs)
        #expect(!QuickAccessArtworkPolicy.hasPotentialCollage(plan: sameAlbumPlan, songs: sameAlbumSongs))

        let threeCovers = ["a.jpg", "b.jpg", "c.jpg", "a.jpg", "b.jpg"].enumerated().map {
            song("s\($0.offset)", cover: $0.element)
        }
        let threePlan = QuickAccessArtworkPolicy.makePlan(itemID: "playlist:three", songs: threeCovers)
        #expect(!QuickAccessArtworkPolicy.hasPotentialCollage(plan: threePlan, songs: threeCovers))

        let fourCovers = ["a.jpg", "b.jpg", "c.jpg", "d.jpg"].enumerated().map {
            song("f\($0.offset)", cover: $0.element)
        }
        let fourPlan = QuickAccessArtworkPolicy.makePlan(itemID: "artist:four", songs: fourCovers)
        #expect(QuickAccessArtworkPolicy.hasPotentialCollage(plan: fourPlan, songs: fourCovers))
    }

    @Test("Strided candidate sampling spans large discographies deterministically without duplicates")
    func stridedSampling() {
        #expect(QuickAccessArtworkPolicy.sampledIndices(count: 0, limit: 128).isEmpty)
        #expect(QuickAccessArtworkPolicy.sampledIndices(count: 5, limit: 128) == [0, 1, 2, 3, 4])
        #expect(QuickAccessArtworkPolicy.sampledIndices(count: 10, limit: 1) == [0])

        let sampled = QuickAccessArtworkPolicy.sampledIndices(count: 2_400, limit: 128)
        #expect(sampled.count == 128)
        #expect(sampled.first == 0)
        #expect(sampled.last == 2_399)
        for pair in zip(sampled, sampled.dropFirst()) {
            #expect(pair.0 < pair.1)
        }
    }

    private func orderedPlan(_ songs: [Song]) -> PlaylistArtworkResolutionPlan {
        PlaylistArtworkResolutionPlan(signature: "test", candidates: songs.map {
            PlaylistArtworkCandidate(kind: .song, id: $0.id, songID: $0.id, artworkReference: $0.coverArtFileName)
        })
    }

    private func song(_ id: String, cover: String?, source: String = "source") -> Song {
        Song(id: id, title: id, fileFormat: .mp3, filePath: "/Music/\(id).mp3", sourceID: source, coverArtFileName: cover)
    }
}
