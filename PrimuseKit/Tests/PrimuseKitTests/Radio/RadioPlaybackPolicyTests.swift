import Foundation
import Testing
@testable import PrimuseKit

@Suite("RadioPlaybackPolicy")
struct RadioPlaybackPolicyTests {
    @Test func reconnectPolicyAcceptsTransientNetworkErrorsAndRejectsPermanentOnes() {
        #expect(RadioReconnectPolicy.shouldReconnect(error: URLError(.timedOut)) == true)
        #expect(RadioReconnectPolicy.shouldReconnect(error: URLError(.networkConnectionLost)) == true)
        #expect(RadioReconnectPolicy.shouldReconnect(error: URLError(.notConnectedToInternet)) == true)
        #expect(RadioReconnectPolicy.shouldReconnect(error: URLError(.cannotConnectToHost)) == true)
        #expect(RadioReconnectPolicy.shouldReconnect(error: URLError(.dnsLookupFailed)) == true)

        let wrapped = NSError(
            domain: "AVFoundationErrorDomain",
            code: -11800,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)]
        )
        #expect(RadioReconnectPolicy.shouldReconnect(error: wrapped) == true)

        #expect(RadioReconnectPolicy.shouldReconnect(error: URLError(.badURL)) == false)
        #expect(RadioReconnectPolicy.shouldReconnect(error: URLError(.serverCertificateUntrusted)) == false)
        #expect(RadioReconnectPolicy.shouldReconnect(error: NSError(domain: "OtherDomain", code: -1001)) == false)
        #expect(RadioReconnectPolicy.shouldReconnect(error: nil) == false)
    }

    @Test func streamCharacteristicsPreserveMetadataOnlyWhenURLIsUnchanged() throws {
        let originalURL = try #require(URL(string: "https://radio.example.com/stream.mp3"))
        let flacURL = try #require(URL(string: "https://radio.example.com/lossless.flac"))
        let unknownURL = try #require(URL(string: "https://radio.example.com/live"))
        let existing = RadioStation(
            name: "Demo FM",
            streamURL: originalURL.absoluteString,
            streamFormat: .aac,
            bitRate: 192_000
        )

        let unchanged = RadioStationStreamCharacteristicsPolicy.resolve(
            streamURL: originalURL,
            previousStation: existing
        )
        #expect(unchanged.streamFormat == .aac)
        #expect(unchanged.bitRate == 192_000)

        let changedToFlac = RadioStationStreamCharacteristicsPolicy.resolve(
            streamURL: flacURL,
            previousStation: existing
        )
        #expect(changedToFlac.streamFormat == .flac)
        #expect(changedToFlac.bitRate == nil)

        let changedToUnknown = RadioStationStreamCharacteristicsPolicy.resolve(
            streamURL: unknownURL,
            previousStation: existing
        )
        #expect(changedToUnknown.streamFormat == .automatic)
        #expect(changedToUnknown.bitRate == nil)

        let created = RadioStationStreamCharacteristicsPolicy.resolve(
            streamURL: flacURL,
            previousStation: nil
        )
        #expect(created.streamFormat == .flac)
        #expect(created.bitRate == nil)
    }

    @Test func liveMetadataArtworkClearsWhenTrackChangesWithoutNewArtwork() {
        let trackA = RadioStreamTitle(rawText: "Artist A - Song A", artist: "Artist A", title: "Song A")
        let trackB = RadioStreamTitle(rawText: "Artist B - Song B", artist: "Artist B", title: "Song B")

        let sameTrackRepeat = RadioLiveMetadata(title: trackA, artworkURL: nil, homepageURL: nil)
        #expect(
            RadioLiveMetadataPolicy.resolvedArtworkURL(
                incoming: sameTrackRepeat,
                previousTitle: trackA,
                previousArtworkURL: "https://img.example.com/a.jpg"
            ) == "https://img.example.com/a.jpg"
        )

        let newTrackNoArt = RadioLiveMetadata(title: trackB, artworkURL: nil, homepageURL: nil)
        #expect(
            RadioLiveMetadataPolicy.resolvedArtworkURL(
                incoming: newTrackNoArt,
                previousTitle: trackA,
                previousArtworkURL: "https://img.example.com/a.jpg"
            ) == nil
        )

        let newTrackWithArt = RadioLiveMetadata(title: trackB, artworkURL: "https://img.example.com/b.jpg", homepageURL: nil)
        #expect(
            RadioLiveMetadataPolicy.resolvedArtworkURL(
                incoming: newTrackWithArt,
                previousTitle: trackA,
                previousArtworkURL: "https://img.example.com/a.jpg"
            ) == "https://img.example.com/b.jpg"
        )

        let homepageOnly = RadioLiveMetadata(title: nil, artworkURL: nil, homepageURL: "https://radio.example.com")
        #expect(
            RadioLiveMetadataPolicy.resolvedArtworkURL(
                incoming: homepageOnly,
                previousTitle: trackA,
                previousArtworkURL: "https://img.example.com/a.jpg"
            ) == "https://img.example.com/a.jpg"
        )
    }
}
