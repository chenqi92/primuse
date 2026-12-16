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

        #expect(RadioReconnectPolicy.backoffDelaySeconds(attempt: 1) == 1)
        #expect(RadioReconnectPolicy.backoffDelaySeconds(attempt: 2) == 2)
        #expect(RadioReconnectPolicy.backoffDelaySeconds(attempt: 3) == 4)
        #expect(RadioReconnectPolicy.backoffDelaySeconds(attempt: 4) == 8)
        #expect(RadioReconnectPolicy.backoffDelaySeconds(attempt: 5) == 15)
        #expect(RadioReconnectPolicy.backoffDelaySeconds(attempt: 9) == 15)
        #expect(RadioReconnectPolicy.backoffDelaySeconds(attempt: 5, immediate: true) == 0)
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

    @Test func transportRoutingPreservesNativeDefaultAndRoutesNonHLSToDecodedPipelineWhenEnabled() throws {
        let mp3URL = try #require(URL(string: "https://radio.example.com/news.mp3"))
        let aacURL = try #require(URL(string: "https://radio.example.com/talk.aac"))
        let flacURL = try #require(URL(string: "https://radio.example.com/hifi.flac"))
        let oggURL = try #require(URL(string: "https://radio.example.com/stream.ogg"))
        let opusURL = try #require(URL(string: "https://radio.example.com/stream.opus"))
        let hlsURL = try #require(URL(string: "https://radio.example.com/live.m3u8"))

        #expect(RadioTransportRoutingPolicy.prefersDecodedTransport(
            stationFormat: .mp3, resolvedURL: mp3URL, voiceEnhancementActive: false, outputAllowsEffects: true
        ) == false)
        #expect(RadioTransportRoutingPolicy.prefersDecodedTransport(
            stationFormat: .aac, resolvedURL: aacURL, voiceEnhancementActive: false, outputAllowsEffects: true
        ) == false)
        #expect(RadioTransportRoutingPolicy.prefersDecodedTransport(
            stationFormat: .mp3, resolvedURL: mp3URL, voiceEnhancementActive: true, outputAllowsEffects: true
        ) == true)
        #expect(RadioTransportRoutingPolicy.prefersDecodedTransport(
            stationFormat: .mp3, resolvedURL: mp3URL, voiceEnhancementActive: true, outputAllowsEffects: false
        ) == false)
        #expect(RadioTransportRoutingPolicy.prefersDecodedTransport(
            stationFormat: .flac, resolvedURL: flacURL, voiceEnhancementActive: false, outputAllowsEffects: false
        ) == true)
        #expect(RadioTransportRoutingPolicy.prefersDecodedTransport(
            stationFormat: .automatic, resolvedURL: oggURL, voiceEnhancementActive: false, outputAllowsEffects: false
        ) == true)
        #expect(RadioTransportRoutingPolicy.prefersDecodedTransport(
            stationFormat: .automatic, resolvedURL: opusURL, voiceEnhancementActive: false, outputAllowsEffects: false
        ) == true)
        #expect(RadioTransportRoutingPolicy.prefersDecodedTransport(
            stationFormat: .hls, resolvedURL: hlsURL, voiceEnhancementActive: true, outputAllowsEffects: true
        ) == false)

        #expect(RadioTransportRoutingPolicy.supportsVoiceEnhancement(
            stationFormat: .aac, resolvedURL: aacURL, activeFormat: .aac, outputAllowsEffects: true
        ) == true)
        #expect(RadioTransportRoutingPolicy.supportsVoiceEnhancement(
            stationFormat: .aac, resolvedURL: aacURL, activeFormat: .aac, outputAllowsEffects: false
        ) == false)
        #expect(RadioTransportRoutingPolicy.supportsVoiceEnhancement(
            stationFormat: .hls, resolvedURL: hlsURL, activeFormat: .hls, outputAllowsEffects: true
        ) == false)
        #expect(RadioTransportRoutingPolicy.supportsVoiceEnhancement(
            stationFormat: .automatic, resolvedURL: hlsURL, activeFormat: .automatic, outputAllowsEffects: true
        ) == false)
    }

    @Test func radioTunesUsesInBandMetadataForDirectAndWrappedStreams() throws {
        func decodes(_ url: URL, _ format: RadioStreamFormat = .automatic) -> Bool {
            RadioTransportRoutingPolicy.prefersDecodedTransport(
                stationFormat: format, resolvedURL: url, voiceEnhancementActive: false, outputAllowsEffects: false
            )
        }
        let stream = "http://prem1.radiotunes.com:80/90sdance?EXAMPLE_ONLY"
        let direct = try #require(URL(string: stream))
        let unwrapped = try #require(RadioImportParser.firstStreamURL(
            inWrapper: "[playlist]\nFile1=\(stream)\nTitle1=90s Dance\nNumberOfEntries=1"
        ))
        #expect(unwrapped == stream)
        #expect(decodes(direct))
        #expect(decodes(direct, .aac))
        let resolved = try #require(URL(string: unwrapped))
        let alternate = try #require(URL(string: "https://PREM2.RADIOTUNES.COM./live.mp3"))
        #expect(decodes(resolved, .mp3))
        #expect(decodes(alternate))
        #expect(!decodes(direct, .hls))
        for other in [
            "https://prem1.radiotunes.com/live.m3u8?EXAMPLE_ONLY",
            "https://notradiotunes.com/90sdance",
            "https://radiotunes.com.example.org/90sdance",
            "https://ice2.somafm.com/groovesalad-128-mp3",
        ] {
            let url = try #require(URL(string: other))
            #expect(!decodes(url))
        }
    }

    @Test func stallWatchdogAndNetworkRecoveryReconnectPolicy() {
        #expect(RadioStallWatchdogPolicy.stallTimeoutSeconds >= 10)
        #expect(RadioStallWatchdogPolicy.shouldTriggerImmediateReconnectOnNetworkReachability(
            isLiveRadio: true,
            isNetworkReachable: true,
            playbackIntended: true,
            awaitingInterruptionEnd: false,
            hasPendingReconnect: true,
            isPlaying: false
        ))
        #expect(!RadioStallWatchdogPolicy.shouldTriggerImmediateReconnectOnNetworkReachability(
            isLiveRadio: true,
            isNetworkReachable: false,
            playbackIntended: true,
            awaitingInterruptionEnd: false,
            hasPendingReconnect: true,
            isPlaying: false
        ))
        #expect(!RadioStallWatchdogPolicy.shouldTriggerImmediateReconnectOnNetworkReachability(
            isLiveRadio: true,
            isNetworkReachable: true,
            playbackIntended: true,
            awaitingInterruptionEnd: false,
            hasPendingReconnect: false,
            isPlaying: true
        ))
        #expect(!RadioStallWatchdogPolicy.shouldTriggerImmediateReconnectOnNetworkReachability(
            isLiveRadio: false,
            isNetworkReachable: true,
            playbackIntended: true,
            awaitingInterruptionEnd: false,
            hasPendingReconnect: true,
            isPlaying: false
        ))
    }

    @Test @MainActor func radioStationsShareUnifiedVoiceBoostPreferencesAndPolicy() throws {
        let suiteName = "primuse.radio.voice-enhance.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let scopeA = RadioStation.audioEffectsScopeID(forStationID: "station-a")
        let scopeB = RadioStation.audioEffectsScopeID(forStationID: "station-b")
        #expect(scopeA == "radio:station-a")
        #expect(RadioStation.audioEffectsScopeID(forStationID: "") == "")

        let prefs = SpokenWordAudioEffectsPreferences(defaults: defaults)
        #expect(SpokenWordAudioEffectsPolicy.effectiveVoiceBoost(
            space: .radio,
            override: prefs.override(forScopeID: scopeA),
            globalSpokenWordEnabled: true
        ) == false)

        prefs.setVoiceBoostEnabled(true, forScopeID: scopeA)
        #expect(SpokenWordAudioEffectsPolicy.effectiveVoiceBoost(
            space: .radio,
            override: prefs.override(forScopeID: scopeA),
            globalSpokenWordEnabled: false
        ) == true)
        #expect(SpokenWordAudioEffectsPolicy.effectiveVoiceBoost(
            space: .radio,
            override: prefs.override(forScopeID: scopeB),
            globalSpokenWordEnabled: true
        ) == false)

        let reloaded = SpokenWordAudioEffectsPreferences(defaults: defaults)
        #expect(reloaded.override(forScopeID: scopeA)?.voiceBoostEnabled == true)
        #expect(reloaded.override(forScopeID: scopeB) == nil)

        reloaded.clear(forScopeIDs: [scopeA, scopeB])
        #expect(reloaded.override(forScopeID: scopeA) == nil)
        #expect(defaults.data(forKey: SpokenWordAudioEffectsPreferences.storageKey) == nil)
    }
}
