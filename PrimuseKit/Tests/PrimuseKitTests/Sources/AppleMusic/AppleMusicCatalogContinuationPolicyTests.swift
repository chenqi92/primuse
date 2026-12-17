import Foundation
import Testing
@testable import PrimuseKit

@Suite("Apple Music catalog continuation")
struct AppleMusicCatalogContinuationPolicyTests {
    private typealias Policy = AppleMusicCatalogContinuationPolicy
    private typealias Candidate = AppleMusicCatalogContinuationPolicy.Candidate

    @Test("Album editorial notes require one exact artist and edition")
    func albumEditionMatching() {
        let albums = [Candidate(id: "1", title: "Paper Skies", artist: "Paper Lantern"),
                      Candidate(id: "2", title: "Paper Skies (Deluxe)", artist: "Paper Lantern"),
                      Candidate(id: "3", title: "Paper Skies", artist: "Paper Lantern & Friends")]
        #expect(Policy.uniqueAlbumMatchIndex(title: "Paper Skies", artist: "Paper Lantern", in: albums) == 0)
        #expect(Policy.uniqueAlbumMatchIndex(title: "Paper Skies (Deluxe)", artist: "Paper Lantern", in: albums) == 1)
        #expect(Policy.uniqueAlbumMatchIndex(title: "Paper Skies (Live)", artist: "Paper Lantern", in: albums) == nil)
        #expect(Policy.uniqueAlbumMatchIndex(title: "Paper Skies", artist: "Paper Lantern", in: [albums[0], albums[0]]) == nil)
    }

    @Test("Song keys ignore case, width, accents and version notes")
    func songKeysIgnoreDecoration() {
        #expect(Policy.songKey(title: "Café (Remastered 2011)", artist: "TÉSTORA")
            == Policy.songKey(title: "cafe", artist: "Testora"))
        #expect(Policy.titleKey("某首歌（Live）") == Policy.titleKey("某首歌"))
        #expect(Policy.titleKey("【MV】晚风") == Policy.titleKey("晚风"))
    }

    @Test("A title made only of brackets keeps its text")
    func bracketOnlyTitleKeepsText() {
        #expect(Policy.titleKey("(Intro)") == "intro")
    }

    @Test("A Last.fm track matches the catalog result with the same title and artist")
    func matchesTitleAndArtist() {
        let results = [
            Candidate(id: "1", title: "Hello", artist: "Kieran Vale"),
            Candidate(id: "2", title: "Hello", artist: "Testora"),
        ]
        #expect(Policy.matchIndex(title: "Hello", artist: "Testora", in: results) == 1)
    }

    @Test("A featured or joint credit still matches the lead artist")
    func jointCreditMatches() {
        let results = [Candidate(id: "1", title: "Paper Tide", artist: "Nora Sample & Mira Sol")]
        #expect(Policy.matchIndex(title: "Paper Tide", artist: "Nora Sample", in: results) == 0)
    }

    @Test("A result by another artist is never taken as the match")
    func otherArtistDoesNotMatch() {
        let results = [Candidate(id: "1", title: "Hello", artist: "Kieran Vale")]
        #expect(Policy.matchIndex(title: "Hello", artist: "Testora", in: results) == nil)
    }

    @Test("A different title is never taken as the match")
    func otherTitleDoesNotMatch() {
        let results = [Candidate(id: "1", title: "Placeholder Waltz", artist: "Testora")]
        #expect(Policy.matchIndex(title: "Hello", artist: "Testora", in: results) == nil)
    }

    @Test("Last.fm matches come first, then artists' top songs in turns")
    func similarTracksThenRoundRobin() {
        let picked = Policy.assemble(
            similarTracks: [Candidate(id: "s1", title: "One", artist: "X")],
            artistTopSongs: [
                [Candidate(id: "a1", title: "A1", artist: "A"), Candidate(id: "a2", title: "A2", artist: "A")],
                [Candidate(id: "b1", title: "B1", artist: "B")],
            ],
            isExcluded: { _ in false }
        )
        #expect(picked.map(\.id) == ["s1", "a1", "b1", "a2"])
    }

    @Test("Excluded songs and repeats of the same song are skipped")
    func skipsExcludedAndRepeats() {
        let picked = Policy.assemble(
            similarTracks: [
                Candidate(id: "s1", title: "One", artist: "X"),
                Candidate(id: "s2", title: "One (Live)", artist: "x"),
                Candidate(id: "s3", title: "Two", artist: "Y"),
            ],
            artistTopSongs: [[Candidate(id: "s3", title: "Two", artist: "Y")]],
            isExcluded: { $0.id == "s1" }
        )
        // s2 is another version of the excluded s1; s3 appears twice and is kept once.
        #expect(picked.map(\.id) == ["s3"])
    }

    @Test("One artist never fills more than the per-artist limit")
    func perArtistLimit() {
        let songs = (1...6).map { Candidate(id: "a\($0)", title: "A\($0)", artist: "A") }
        let picked = Policy.assemble(
            similarTracks: songs,
            artistTopSongs: [],
            isExcluded: { _ in false },
            perArtistLimit: 3
        )
        #expect(picked.count == 3)
    }

    @Test("A batch stops at its limit")
    func stopsAtLimit() {
        let lists = (0..<5).map { artist in
            (0..<5).map { Candidate(id: "\(artist)-\($0)", title: "T\(artist)\($0)", artist: "Artist \(artist)") }
        }
        let picked = Policy.assemble(similarTracks: [], artistTopSongs: lists, isExcluded: { _ in false }, limit: 7)
        #expect(picked.count == 7)
        #expect(picked.prefix(5).map(\.id) == ["0-0", "1-0", "2-0", "3-0", "4-0"])
    }

    @Test("An artist photo needs exactly one catalog artist with the same name")
    func artistPhotoMatchIsExactAndUnique() {
        #expect(Policy.uniqueArtistMatchIndex(name: "Téstora", in: ["Sample's Child", "TESTORA"]) == 1)
        #expect(Policy.uniqueArtistMatchIndex(name: "陈试声", in: ["陈试声 & 费拟清", "陈试声"]) == 1)
        // 名字只是包含关系的不是同一位艺人。
        #expect(Policy.uniqueArtistMatchIndex(name: "Sean", in: ["Sean Tester", "Sean-T"]) == nil)
        #expect(Policy.uniqueArtistMatchIndex(name: "林", in: ["林小测"]) == nil)
        // 同名的不止一位时分不清是谁。
        #expect(Policy.uniqueArtistMatchIndex(name: "Anna", in: ["Anna", "ANNA"]) == nil)
        #expect(Policy.uniqueArtistMatchIndex(name: "  ", in: [""]) == nil)
    }
}
