import Foundation
import Testing
@testable import PrimuseKit

@Suite("Now-playing artist links")
struct ArtistLinkResolutionPolicyTests {
    @Test("Names the library already knows are kept as they are")
    func knownNamesWin() {
        let library: Set<String> = ["vale & sol", "陈试声"]
        let links = ArtistLinkResolutionPolicy.linkCandidates(for: ["Vale & Sol", "陈试声"]) {
            library.contains($0.lowercased())
        }
        #expect(links == ["Vale & Sol", "陈试声"])
    }

    @Test("Unknown combined credits fall back to their pieces")
    func combinedCreditsSplit() {
        let library: Set<String> = ["sean tester", "lara", "paper satellites", "téstora", "王样例"]
        let resolves: (String) -> Bool = { library.contains($0.lowercased()) }
        #expect(ArtistLinkResolutionPolicy.linkCandidates(for: ["Sean Tester feat. Lara"], resolves: resolves)
            == ["Sean Tester", "Lara"])
        #expect(ArtistLinkResolutionPolicy.linkCandidates(for: ["Paper Satellites FT. Téstora"], resolves: resolves)
            == ["Paper Satellites", "Téstora"])
        #expect(ArtistLinkResolutionPolicy.linkCandidates(for: ["王样例，赵示英"], resolves: resolves) == ["王样例"])
        #expect(ArtistLinkResolutionPolicy.linkCandidates(for: ["Nobody & Nothing"], resolves: resolves).isEmpty)
    }

    @Test("Duplicates collapse by artist identity")
    func duplicatesCollapse() {
        let links = ArtistLinkResolutionPolicy.linkCandidates(for: ["Testora", "testora", "TESTORA x Testora"]) { _ in true }
        #expect(links == ["Testora", "TESTORA x Testora"])
        #expect(ArtistLinkResolutionPolicy.fallbackPieces(of: "A x B × C, D & E") == ["A", "B", "C", "D", "E"])
    }
}

@Suite("Placeholder artist credits")
struct PlaceholderArtistPolicyTests {
    @Test("Compilation and unknown credits are not an artist")
    func placeholdersAreRecognised() {
        for name in [
            "群星", " 羣星 ", "华语群星", "欧美群星", "Various Artists", "VARIOUS  ARTISTS", "V.A.", "va",
            "ＶＡＲＩＯＵＳ ＡＲＴＩＳＴＳ", "Unknown Artist", "未知艺术家", "多位藝人", "Varios Artistas", "Разные исполнители",
        ] {
            #expect(PlaceholderArtistPolicy.isPlaceholder(name), "\(name)")
        }
    }

    @Test("Real artists are kept, including names that merely contain the words")
    func realArtistsAreKept() {
        for name in ["陈试声", "群星闪耀合唱团", "Various Lanterns", "Vanessa", "VAXT", "Unknown Paper Orchestra", "王样例", "", "  "] {
            #expect(!PlaceholderArtistPolicy.isPlaceholder(name), "\(name)")
        }
    }
}
