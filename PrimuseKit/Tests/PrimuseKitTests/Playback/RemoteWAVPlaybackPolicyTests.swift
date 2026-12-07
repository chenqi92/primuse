import Testing
@testable import PrimuseKit

@Suite("Remote WAV playback safety policy")
struct RemoteWAVPlaybackPolicyTests {
    @Test("DTS carrier and unavailable probes require a complete file")
    func routesUnsafeWAVOutcomesToCompleteFile() {
        #expect(RemoteWAVPlaybackPolicy.requiresCompleteFile(
            persistedFormat: .wav,
            probeOutcome: .dts
        ))
        #expect(RemoteWAVPlaybackPolicy.requiresCompleteFile(
            persistedFormat: .wav,
            probeOutcome: .unavailable
        ))
    }

    @Test("Confirmed PCM WAV keeps range streaming")
    func keepsConfirmedPCMWAVOnRangePath() {
        #expect(!RemoteWAVPlaybackPolicy.requiresCompleteFile(
            persistedFormat: .wav,
            probeOutcome: .pcm
        ))
    }

    @Test("The WAV-specific probe cannot reroute other formats")
    func leavesOtherFormatsAlone() {
        #expect(!RemoteWAVPlaybackPolicy.requiresCompleteFile(
            persistedFormat: .flac,
            probeOutcome: .dts
        ))
    }

    @Test("WAV probe cache retains definite outcomes with LRU eviction and ignores unavailable")
    func probeCacheStoresDefiniteOutcomesOnly() {
        let cache = RemoteWAVProbeCache(capacity: 2)
        let header = WAVEHeaderParser.AudioInfo(
            duration: 210, sampleRate: 44_100, bitRateKbps: 1_411, bitDepth: 16, channelCount: 2
        )
        cache.store(.init(outcome: .unavailable, header: header), for: "unavailable")
        #expect(cache.entry(for: "unavailable") == nil)

        cache.store(.init(outcome: .pcm, header: header), for: "disc-a")
        cache.store(.init(outcome: .dts), for: "disc-b")
        // Touch disc-a so disc-b becomes the oldest entry.
        #expect(cache.entry(for: "disc-a") == .init(outcome: .pcm, header: header))

        cache.store(.init(outcome: .pcm), for: "disc-c")
        #expect(cache.entry(for: "disc-b") == nil)
        #expect(cache.entry(for: "disc-a")?.outcome == .pcm)
        #expect(cache.entry(for: "disc-c")?.outcome == .pcm)
    }
}
