import Foundation
import Testing
@testable import PrimuseKit

@Suite("CarPlay title lyrics presentation")
struct CarTitleLyricsPresentationPolicyTests {
    private let lyrics = [
        LyricLine(id: "first", timestamp: 2, text: "First", isSynchronized: true),
        LyricLine(id: "first-translation", timestamp: 2, text: "First translated", isSynchronized: true),
        LyricLine(id: "second", timestamp: 5, text: "Second", isSynchronized: true),
        LyricLine(id: "third", timestamp: 7.5, text: "Third", isSynchronized: true),
    ]

    private func present(
        at time: TimeInterval,
        lookahead: TimeInterval = 0.4,
        previous: NowPlayingLyricsMetadataPresentation?,
        carTitle: Bool = true
    ) -> NowPlayingLyricsMetadataPresentation {
        CarTitleLyricsPresentationPolicy.presentation(
            canonicalTitle: "Song",
            artistName: "Artist",
            synchronizedLyrics: lyrics,
            playbackTime: time,
            isEnabled: true,
            isLiveStream: false,
            prefersStableTitle: false,
            lookahead: lookahead,
            carTitle: carTitle ? .init(previous: previous) : nil
        )
    }

    @Test("Every line goes into the title and the subtitle stays the plain song and artist")
    func titleFollowsEveryLine() {
        let first = present(at: 2.5, previous: nil)
        let second = present(at: 5.5, previous: first)
        let third = present(at: 8, previous: second)
        #expect([first, second, third].map(\.title) == ["First", "Second", "Third"])
        #expect([first, second, third].allSatisfy { $0.artist == "Song · Artist" })
    }

    @Test("Repeated ticks on the same line publish nothing new")
    func sameLineIsStable() {
        let first = present(at: 2.5, previous: nil)
        #expect(present(at: 3, previous: first) == first)
        #expect(present(at: 4, previous: first) == first)
    }

    @Test("Outside car title mode the result is the lock-screen presentation")
    func matchesLockScreenOutsideCarTitleMode() {
        let plain = present(at: 5.5, previous: nil, carTitle: false)
        let reference = NowPlayingLyricsMetadataPolicy.presentation(
            canonicalTitle: "Song",
            artistName: "Artist",
            synchronizedLyrics: lyrics,
            playbackTime: 5.5,
            isEnabled: true,
            isLiveStream: false,
            lookahead: 0.4
        )
        #expect(plain == reference)
    }

    @Test("A sampled tick just short of a line published ahead of time does not flip the title back")
    func earlyPublishedLineIsHeld() {
        let first = present(at: 2.5, previous: nil)
        // The boundary timer published "second" at 5 - 0.4 = 4.6 on the extrapolated clock.
        let second = present(at: 4.61, previous: first)
        #expect(second.title == "Second")
        // The next engine sample reads a little behind the extrapolation.
        let jittered = present(at: 4.5, previous: second)
        #expect(jittered == second)
    }

    @Test("Seeking back further than the tolerance shows the earlier line again")
    func realBackwardSeekIsFollowed() {
        let first = present(at: 2.5, previous: nil)
        let second = present(at: 5.5, previous: first)
        let back = present(at: 3, previous: second)
        #expect(back.title == "First")
        let toStart = present(at: 0.5, previous: back)
        #expect(toStart.title == "Song")
        #expect(toStart.lyricLineID == nil)
    }

    @Test("Lyrics in the car title publish no item identity at all")
    func carTitleLyricsDropBothIdentifiers() {
        #expect(CarTitleLyricsPresentationPolicy.itemIdentity(songID: "song", sourceID: "nas", carTitleLyrics: true) == nil)
    }

    @Test("Everywhere else the identity is the song id plus a stable non-zero persistent id")
    func otherSurfacesKeepAStableIdentity() throws {
        let identity = try #require(
            CarTitleLyricsPresentationPolicy.itemIdentity(songID: "song", sourceID: "nas", carTitleLyrics: false)
        )
        #expect(identity.externalContentIdentifier == "song")
        #expect(identity.persistentID != 0)
        // Same formula as the identifiers already published by earlier builds.
        #expect(identity.persistentID == StableFNV1a64.hash("nas\u{0}song"))
        #expect(CarTitleLyricsPresentationPolicy.itemIdentity(songID: "song", sourceID: "nas", carTitleLyrics: false) == identity)
        let otherSong = CarTitleLyricsPresentationPolicy.itemIdentity(songID: "other", sourceID: "nas", carTitleLyrics: false)
        let otherSource = CarTitleLyricsPresentationPolicy.itemIdentity(songID: "song", sourceID: "cloud", carTitleLyrics: false)
        #expect(otherSong?.persistentID != identity.persistentID)
        #expect(otherSource?.persistentID != identity.persistentID)
    }
}
