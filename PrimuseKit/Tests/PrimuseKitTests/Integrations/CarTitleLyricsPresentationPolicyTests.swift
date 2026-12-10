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
    private let marker = CarTitleLyricsPresentationPolicy.lineChangeMarker

    private func present(
        at time: TimeInterval,
        lookahead: TimeInterval = 0.4,
        previous: NowPlayingLyricsMetadataPresentation?,
        marks: Bool = true,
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
            carTitle: carTitle ? .init(previous: previous, marksLineChanges: marks) : nil
        )
    }

    @Test("Every line change in the title also changes the subtitle while CarPlay is connected")
    func subtitleChangesWithEveryLine() {
        let first = present(at: 2.5, previous: nil)
        let second = present(at: 5.5, previous: first)
        let third = present(at: 8, previous: second)
        #expect(first.title == "First")
        #expect(second.title == "Second")
        #expect(third.title == "Third")
        #expect(first.artist != second.artist)
        #expect(second.artist != third.artist)
        #expect([first, second, third].allSatisfy {
            $0.artist.replacingOccurrences(of: marker, with: "") == "Song · Artist"
        })
    }

    @Test("Repeated ticks on the same line publish nothing new")
    func sameLineIsStable() {
        let first = present(at: 2.5, previous: nil)
        #expect(present(at: 3, previous: first) == first)
        #expect(present(at: 4, previous: first) == first)
    }

    @Test("Without CarPlay or outside title mode the subtitle is left as it is")
    func noMarkerOutsideCarPlay() {
        let first = present(at: 2.5, previous: nil, marks: false)
        let second = present(at: 5.5, previous: first, marks: false)
        #expect(first.artist == "Song · Artist")
        #expect(second.artist == "Song · Artist")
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
}
