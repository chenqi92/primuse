import Foundation
import Testing
@testable import PrimuseKit

/// 同一个专辑名下的合唱署名并给谁:查索引找出来的,要和逐个比对的一样;杂烩专辑名下几千首合唱也很快算完。
struct AlbumArtistDuetTests {
    private static let foldsOnly: ArtistNameConfiguration = {
        var configuration = ArtistNameConfiguration.defaultValue
        configuration.mergesCollaborativeAlbums = false
        return configuration
    }()

    private func tracks(_ credits: [String]) -> [AlbumArtistInferencePolicy.Track] {
        credits.enumerated().map { index, credit in
            .init(id: "\(index)", sourceID: "server", directory: nil, albumTitle: "[Unknown Album]", albumArtistName: nil, trackArtistName: credit)
        }
    }

    /// 规则照着写一遍:里面套着别的署名的才并,只有一个套不出别的署名的合适才并。
    private func pairwise(_ credits: [String]) -> [String: String] {
        let artists = Dictionary(credits.map { ($0, Set($0.components(separatedBy: " & "))) }, uniquingKeysWith: { first, _ in first })
        func inside(_ credit: String) -> [String] {
            artists.keys.filter { artists[$0]!.count < artists[credit]!.count && artists[$0]!.isSubset(of: artists[credit]!) }
        }
        var result: [String: String] = [:]
        for (index, credit) in credits.enumerated() {
            let fitting = inside(credit).filter { inside($0).isEmpty }
            if fitting.count == 1 { result["\(index)"] = fitting[0] }
        }
        return result
    }

    @Test func theIndexAgreesWithComparingEveryPair() {
        var folded = 0
        for round in 0..<400 {
            let pool = ["Ada", "Ben", "Cleo", "Dov", "Eli", "Fay"].prefix(2 + round % 5)
            let credits = (0..<Int.random(in: 2...16)).map { _ in
                pool.shuffled().prefix(Int.random(in: 1...3)).joined(separator: " & ")
            }
            let expected = pairwise(credits)
            #expect(AlbumArtistInferencePolicy.inferredAlbumArtists(for: tracks(credits), configuration: Self.foldsOnly) == expected, "\(credits)")
            folded += expected.count
        }
        #expect(folded > 100)
    }

    @Test func thousandsOfDuetsUnderOneTitleAreSettledQuickly() {
        let credits = ["Star"] + (0..<6_000).map { $0.isMultiple(of: 2) ? "Star & Guest \($0)" : "Guest \($0) & Singer \($0)" }
        let started = ContinuousClock.now
        let inferred = AlbumArtistInferencePolicy.inferredAlbumArtists(for: tracks(credits), configuration: Self.foldsOnly)
        #expect(inferred.count == 3_000)
        #expect(Set(inferred.values) == ["Star"])
        #expect(AlbumArtistInferencePolicy.unconfirmedAlbumArtistTrackIDs(for: tracks(credits)).count == credits.count)
        // 两两比对要一亿多次比较,调试版里是几分钟。
        #expect(started.duration(to: .now) < .seconds(30))
    }
}
