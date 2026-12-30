import Foundation
import Testing
@testable import PrimuseKit

@Suite("External progressive stream policy")
struct ExternalProgressiveStreamPolicyTests {
    private static func makeSong(
        id: String = "s1",
        filePath: String = "/songs/123.mp3",
        sourceID: String = "subsonic-1",
        duration: TimeInterval = 221,
        fileSize: Int64 = 8_840_000,
        format: AudioFormat = .mp3,
        isExternal: Bool? = nil,
        serverFilePath: String? = "Artist/Album/01 Track.mp3"
    ) -> Song {
        Song(
            id: id,
            title: "Placeholder Waltz",
            duration: duration,
            fileFormat: format,
            filePath: filePath,
            sourceID: sourceID,
            fileSize: fileSize,
            isExternal: isExternal,
            serverFilePath: serverFilePath
        )
    }

    @Test("OpenSubsonic external flag and bridge track markers bypass HTTP Range and prewarm")
    func detectsExternalAndBridgeSongs() {
        let tracker = ExternalSingleStreamSourceTracker()

        let flaggedExternal = Self.makeSong(
            filePath: "/songs/999.mp3",
            fileSize: 11_162_688,
            isExternal: true,
            serverFilePath: nil
        )
        #expect(ExternalProgressiveStreamPolicy.isBridgeOrExternalSong(flaggedExternal))
        #expect(ExternalProgressiveStreamPolicy.expectedOriginalCacheByteCount(for: flaggedExternal) == 0)
        #expect(ExternalProgressiveStreamPolicy.shouldBypassHTTPRangePlayback(song: flaggedExternal, tracker: tracker))
        #expect(ExternalProgressiveStreamPolicy.shouldSuppressSpeculativeRangePrewarm(song: flaggedExternal, tracker: tracker))

        let prefixedBridge = Self.makeSong(
            filePath: "/songs/tr_1BGPAFjhIWzIKti7PSQb3L.mp3",
            fileSize: 11_162_688,
            isExternal: nil,
            serverFilePath: nil
        )
        #expect(ExternalProgressiveStreamPolicy.isBridgeOrExternalSong(prefixedBridge))
        #expect(ExternalProgressiveStreamPolicy.expectedOriginalCacheByteCount(for: prefixedBridge) == 0)

        let formulaEstimated = Self.makeSong(
            filePath: "/songs/opaque777.mp3",
            duration: 210,
            fileSize: 210 * 40_000 + 2_322_688,
            isExternal: nil,
            serverFilePath: nil
        )
        #expect(ExternalProgressiveStreamPolicy.isBridgeOrExternalSong(formulaEstimated))

        let localSubsonic = Self.makeSong(
            filePath: "/songs/42.flac",
            fileSize: 32_500_000,
            format: .flac,
            isExternal: false,
            serverFilePath: "Music/Harbor Band/Placeholder Waltz.flac"
        )
        #expect(!ExternalProgressiveStreamPolicy.isBridgeOrExternalSong(localSubsonic))
        #expect(ExternalProgressiveStreamPolicy.expectedOriginalCacheByteCount(for: localSubsonic) == 32_500_000)
        #expect(!ExternalProgressiveStreamPolicy.shouldBypassHTTPRangePlayback(song: localSubsonic, tracker: tracker))
        #expect(!ExternalProgressiveStreamPolicy.shouldSuppressSpeculativeRangePrewarm(song: localSubsonic, tracker: tracker))

        #expect(ExternalProgressiveStreamPolicy.isRemoteStreamPath("https://upstream.example/music/1974443814.mp3"))
        #expect(ExternalProgressiveStreamPolicy.isRemoteStreamPath("/library/bridge/song.strm"))
        #expect(!ExternalProgressiveStreamPolicy.isRemoteStreamPath("Music/Harbor Band/Placeholder Waltz.flac"))

        let embyRemoteBridge = Self.makeSong(
            filePath: "/items/1974443814.mp3",
            sourceID: "emby-bridge",
            fileSize: 9_200_000,
            isExternal: ExternalProgressiveStreamPolicy.isRemoteStreamPath("https://upstream.example/music/1974443814.mp3"),
            serverFilePath: "https://upstream.example/music/1974443814.mp3"
        )
        #expect(embyRemoteBridge.serverFilePath == nil)
        #expect(ExternalProgressiveStreamPolicy.isBridgeOrExternalSong(embyRemoteBridge))
        #expect(ExternalProgressiveStreamPolicy.shouldBypassHTTPRangePlayback(song: embyRemoteBridge, tracker: tracker))

        let embyPrefixedBridge = Self.makeSong(
            filePath: "/items/ncm_186016.mp3",
            sourceID: "emby-bridge",
            fileSize: 8_400_000,
            isExternal: nil,
            serverFilePath: nil
        )
        #expect(ExternalProgressiveStreamPolicy.isBridgeOrExternalSong(embyPrefixedBridge))
    }

    @Test("Runtime HTTP 409 conflict switches pathless source tracks to progressive single stream while keeping local files rangeable")
    func runtimeConflictTrackingPreservesHybridLibraryFiles() {
        let tracker = ExternalSingleStreamSourceTracker()
        let pathless = Self.makeSong(id: "b2", filePath: "/songs/opaque2.mp3", isExternal: nil, serverFilePath: nil)
        let realLibrary = Self.makeSong(id: "loc1", filePath: "/songs/loc1.flac", format: .flac, isExternal: false, serverFilePath: "Lib/Track.flac")

        tracker.recordRangeConflict(sourceID: "subsonic-1", songID: "b1", hasServerFilePath: false)

        #expect(ExternalProgressiveStreamPolicy.shouldBypassHTTPRangePlayback(song: pathless, tracker: tracker))
        #expect(!ExternalProgressiveStreamPolicy.shouldBypassHTTPRangePlayback(song: realLibrary, tracker: tracker))
        #expect(ExternalProgressiveStreamPolicy.shouldSuppressSpeculativeRangePrewarm(song: realLibrary, tracker: tracker))
    }

    @Test("Slot-release retry delays apply only to initial HTTP 409 and 503 without Retry-After")
    func transientSlotReleaseRetries() {
        #expect(ExternalProgressiveStreamPolicy.transientSlotReleaseRetryDelay(attempt: 0, statusCode: 409) == 0.45)
        #expect(ExternalProgressiveStreamPolicy.transientSlotReleaseRetryDelay(attempt: 1, statusCode: 503) == 0.95)
        #expect(ExternalProgressiveStreamPolicy.transientSlotReleaseRetryDelay(attempt: 2, statusCode: 409) == nil)
        #expect(ExternalProgressiveStreamPolicy.transientSlotReleaseRetryDelay(attempt: 0, statusCode: 409, explicitRetryAfter: 5) == nil)
        #expect(ExternalProgressiveStreamPolicy.transientSlotReleaseRetryDelay(attempt: 0, statusCode: 404) == nil)
    }

    @Test("Only unknown-size or external Subsonic streams wait for upstream preparation")
    func onDemandStreamEligibility() {
        let policy = ExternalProgressiveStreamPolicy.self
        #expect(policy.isOnDemandSubsonicStream(Self.makeSong(fileSize: 0)))
        #expect(policy.isOnDemandSubsonicStream(Self.makeSong(isExternal: true)))
        #expect(policy.isOnDemandSubsonicStream(Self.makeSong(filePath: "/songs/ext-example.m4a")))
        #expect(!policy.isOnDemandSubsonicStream(Self.makeSong()))
        #expect(!policy.isOnDemandSubsonicStream(Self.makeSong(filePath: "/items/song.mp3", fileSize: 0)))
    }

    @Test("A busy upstream can warm up for five seconds without retrying missing songs or ignoring Retry-After")
    func onDemandOpenRetries() {
        let policy = ExternalProgressiveStreamPolicy.self
        var elapsed: TimeInterval = 0
        for attempt in 0..<3 {
            elapsed += policy.onDemandOpenRetryDelay(attempt: attempt, elapsed: elapsed, statusCode: 503) ?? 0
        }
        #expect(elapsed >= 5 && elapsed <= 10)
        #expect(policy.onDemandOpenRetryDelay(attempt: 3, elapsed: elapsed, statusCode: 503) == nil)
        #expect(policy.onDemandOpenRetryDelay(attempt: 0, elapsed: 1, statusCode: 503, explicitRetryAfter: 5) == 5)
        #expect(policy.onDemandOpenRetryDelay(attempt: 0, elapsed: 6, statusCode: 503, explicitRetryAfter: 5) == nil)
        #expect(policy.onDemandOpenRetryDelay(attempt: 0, elapsed: 10, statusCode: 504) == nil)
        for status in [200, 401, 403, 404, 416, 429] {
            #expect(policy.onDemandOpenRetryDelay(attempt: 0, elapsed: 0, statusCode: status) == nil)
        }
    }

    @Test("Overestimated Content-Length EOF is accepted only when full track duration arrived")
    func overestimatedContentLengthCompletion() {
        #expect(ExternalProgressiveStreamPolicy.isCompleteDespiteOverestimatedContentLength(
            isTruncatedTransferError: true,
            hasProducedAudio: true,
            downloadedAudioBytes: 8_800_000,
            audioBytesPerSecond: 40_000,
            expectedDuration: 221
        ))
        #expect(!ExternalProgressiveStreamPolicy.isCompleteDespiteOverestimatedContentLength(
            isTruncatedTransferError: true,
            hasProducedAudio: true,
            downloadedAudioBytes: 1_200_000,
            audioBytesPerSecond: 40_000,
            expectedDuration: 221
        ))
    }
}
