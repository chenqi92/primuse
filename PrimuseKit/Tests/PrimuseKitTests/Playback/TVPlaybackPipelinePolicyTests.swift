import Foundation
import Testing
@testable import PrimuseKit

@Suite("tvOS playback pipeline policies")
struct TVPlaybackPipelinePolicyTests {
    @Test("HTTP service failures retain complete cooldowns before Range validation")
    func serviceFailuresBeforeRanges() throws {
        for status in [401, 403, 429, 500, 503] {
            let response = try #require(HTTPURLResponse(url: URL(string: "https://fixture.invalid/track")!,
                statusCode: status, httpVersion: nil, headerFields: ["Retry-After": "86400"]))
            let failure = try #require(TVHTTPRangeResponsePolicy.httpFailure(for: response))
            #expect(failure.statusCode == status)
            #expect(failure.retryAfter == 86400)
            #expect(failure.body.isEmpty)
        }
        let dated = try #require(HTTPURLResponse(url: URL(string: "https://fixture.invalid/track")!,
            statusCode: 503, httpVersion: nil, headerFields: ["Retry-After": "Tue, 14 Nov 2023 23:13:20 GMT"]))
        #expect(TVHTTPRangeResponsePolicy.httpFailure(for: dated, now: Date(timeIntervalSince1970: 1_700_000_000))?.retryAfter == 3600)
        for status in [200, 206, 416] {
            let response = try #require(HTTPURLResponse(url: dated.url!, statusCode: status, httpVersion: nil, headerFields: nil))
            #expect(TVHTTPRangeResponsePolicy.httpFailure(for: response) == nil)
        }
    }

    @Test("A playback 503 without Retry-After leaves the source open for recovery")
    func playbackServiceFailureDoesNotBlockRecovery() async throws {
        let clock = ControlledClock()
        let registry = RequestQuotaRegistry(timing: clock.timing)
        let quota = try #require(RequestQuota(service: .mediaPlayback,
            url: URL(string: "https://nas.invalid/stream")!, account: .init(stableID: "source")))
        do {
            _ = try await registry.execute(for: quota, operation: { () -> Int in throw HTTPResponseFailure(statusCode: 503) })
            Issue.record("Expected the service failure")
        } catch let failure as HTTPResponseFailure { #expect(failure.statusCode == 503) }
        // Playback recovery re-resolves right away; it has to reach the server again.
        #expect(try await registry.execute(for: quota, operation: { clock.recordStart(); return 1 }) == 1)
        #expect(clock.starts == [0])
        do {
            _ = try await registry.execute(for: quota, operation: { () -> Int in
                throw HTTPResponseFailure(statusCode: 503, retryAfter: 3600)
            })
        } catch {}
        do {
            _ = try await registry.execute(for: quota, operation: { clock.recordStart(); return 2 })
            Issue.record("An explicit Retry-After must still hold the source")
        } catch let failure as HTTPResponseFailure { #expect((failure.retryAfter ?? 0) > 3590) }
        #expect(clock.starts == [0])
    }

    @Test("CUE seeks and progress stay relative to the virtual track")
    func cueTimelineMapping() {
        let segment = TVPlaybackSegment(
            cueStartTime: 61.5,
            cueEndTime: 125,
            storedDuration: 63.5
        )
        #expect(segment.physicalTime(forLogicalTime: 0) == 61.5)
        #expect(segment.physicalTime(forLogicalTime: 10) == 71.5)
        #expect(segment.logicalTime(forPhysicalTime: 70) == 8.5)
        #expect(segment.logicalDuration == 63.5)
        #expect(segment.hasReachedPhysicalEnd(124.98))
    }

    @Test("The final CUE track derives its physical end from stored duration")
    func finalCueTrackDerivesEnd() {
        let segment = TVPlaybackSegment(
            cueStartTime: 180,
            cueEndTime: nil,
            storedDuration: 42
        )
        #expect(segment.physicalEnd == 222)
        #expect(segment.physicalTime(forLogicalTime: 100) == 222)
    }

    @Test("Opus decodes locally, AU remains native, and Subsonic WMA becomes MP3")
    func formatRouting() {
        #expect(TVPlaybackFormatRoutingPolicy.delivery(
            for: .opus,
            isVideo: false,
            serverTranscodesWMA: false
        ) == .decodedTemporaryFile(
            fileExtension: "opus",
            decoder: .sfbAudioEngine,
            inspectWAVAfterDownload: false
        ))
        #expect(TVPlaybackFormatRoutingPolicy.delivery(
            for: .au,
            isVideo: false,
            serverTranscodesWMA: false
        ) == .avPlayer(fileExtension: "au"))
        #expect(TVPlaybackFormatRoutingPolicy.delivery(
            for: .wma,
            isVideo: false,
            serverTranscodesWMA: true
        ) == .avPlayer(fileExtension: "mp3"))
    }

    @Test("Formats SFBAudioEngine cannot decode are handed to FFmpeg")
    func ffmpegRouting() {
        #expect(TVPlaybackFormatRoutingPolicy.delivery(
            for: .wma,
            isVideo: false,
            serverTranscodesWMA: false
        ) == .decodedTemporaryFile(
            fileExtension: "wma",
            decoder: .ffmpeg,
            inspectWAVAfterDownload: false
        ))
        for format in [AudioFormat.dts, .av3a, .ac3, .eac3, .mlp, .truehd, .amr, .atrac, .tak, .qoa, .tta] {
            let delivery = TVPlaybackFormatRoutingPolicy.delivery(
                for: format,
                isVideo: false,
                serverTranscodesWMA: false
            )
            #expect(delivery == .decodedTemporaryFile(
                fileExtension: format.rawValue,
                decoder: .ffmpeg,
                inspectWAVAfterDownload: false
            ))
        }
        for format in [AudioFormat.ape, .dsf, .dff, .ogg, .opus, .wv, .mpc, .shn, .speex] {
            #expect(TVLocalDecoder(format: format) == .sfbAudioEngine)
        }
    }

    @Test("Only decoded formats and raw AAC prefer FFmpeg")
    func ffmpegPreferenceStaysInsideDecodedFormats() {
        for format in AudioFormat.allCases where format.prefersFFmpegDecoder {
            #expect(format.requiresFFmpeg || format == .aac)
        }
        // tvOS plays raw AAC through AVPlayer; the preference only matters
        // once a format is already off the native path.
        #expect(TVPlaybackFormatRoutingPolicy.delivery(
            for: .aac,
            isVideo: false,
            serverTranscodesWMA: false
        ) == .avPlayer(fileExtension: "aac"))
    }

    @Test("DTS-in-WAV never enters native range playback")
    func dtsWAVRouting() {
        #expect(TVPlaybackFormatRoutingPolicy.delivery(
            for: .wav,
            isVideo: false,
            serverTranscodesWMA: false,
            wavProbeOutcome: .dts
        ) == .decodedTemporaryFile(
            fileExtension: "wav",
            decoder: .ffmpeg,
            inspectWAVAfterDownload: false
        ))
        #expect(TVPlaybackFormatRoutingPolicy.delivery(
            for: .wav,
            isVideo: false,
            serverTranscodesWMA: false,
            wavProbeOutcome: .unavailable
        ) == .decodedTemporaryFile(
            fileExtension: "wav",
            decoder: .sfbAudioEngine,
            inspectWAVAfterDownload: true
        ))
        let dtsInWave = TVPlaybackFormatRoutingPolicy.decoderAfterWAVInspection(.dtsInWave)
        let rawDTS = TVPlaybackFormatRoutingPolicy.decoderAfterWAVInspection(.dts)
        let pcmWave = TVPlaybackFormatRoutingPolicy.decoderAfterWAVInspection(.riffWave)
        #expect(dtsInWave == .ffmpeg)
        #expect(rawDTS == .ffmpeg)
        #expect(pcmWave == .sfbAudioEngine)
    }

    @Test("Range responses must match the requested physical window")
    func strictRangeValidation() {
        #expect(TVHTTPRangeResponsePolicy.validate(
            statusCode: 206,
            contentRange: "bytes 100-199/1000",
            contentLength: 100,
            contentEncoding: nil,
            requestedOffset: 100,
            requestedLength: 100,
            isLiveStream: false
        )?.expectedBodyLength == 100)
        #expect(TVHTTPRangeResponsePolicy.validate(
            statusCode: 206,
            contentRange: "bytes 0-99/1000",
            contentLength: 100,
            contentEncoding: nil,
            requestedOffset: 100,
            requestedLength: 100,
            isLiveStream: false
        ) == nil)
        #expect(TVHTTPRangeResponsePolicy.validate(
            statusCode: 200,
            contentRange: nil,
            contentLength: 1000,
            contentEncoding: nil,
            requestedOffset: 0,
            requestedLength: 2,
            isLiveStream: false
        ) == nil)
        #expect(TVHTTPRangeResponsePolicy.validate(
            statusCode: 416,
            contentRange: "bytes */1000",
            contentLength: 0,
            contentEncoding: nil,
            requestedOffset: 1000,
            requestedLength: 100,
            isLiveStream: false
        )?.expectedBodyLength == 0)
    }

    @Test("Live streams accept an unknown-length successful response")
    func liveResponseValidation() {
        #expect(TVHTTPRangeResponsePolicy.validate(
            statusCode: 200,
            contentRange: nil,
            contentLength: nil,
            contentEncoding: nil,
            requestedOffset: 0,
            requestedLength: -1,
            isLiveStream: true
        ) != nil)
    }

    @Test("Temporary downloads preserve a storage reserve")
    func downloadBudget() {
        let available = TVDecodedDownloadStoragePolicy.reservedCapacity + 1_024
        let budget = TVDecodedDownloadStoragePolicy.writableBudget(
            availableCapacity: available
        )
        #expect(budget == 1_024)
        #expect(TVDecodedDownloadStoragePolicy.accepts(
            contentLength: 1_024,
            writableBudget: budget
        ))
        #expect(!TVDecodedDownloadStoragePolicy.accepts(
            contentLength: 1_025,
            writableBudget: budget
        ))
    }

    @Test("Radio headers keep authentication initially and strip all custom tokens cross-origin")
    func radioHeaderBoundary() {
        let custom = [
            "Authorization": "Bearer secret",
            "X-Plex-Token": "secret-2",
            "User-Agent": "RequiredAgent/1",
            "Bad\r\nHeader": "injected",
        ]
        let merged = TVRadioRequestHeaderPolicy.merged(customHeaders: custom)
        #expect(merged["Authorization"] == "Bearer secret")
        #expect(merged["X-Plex-Token"] == "secret-2")
        #expect(merged["User-Agent"] == "RequiredAgent/1")
        #expect(merged["Icy-MetaData"] == "1")
        #expect(merged["Accept-Encoding"] == "identity")
        #expect(!merged.keys.contains("Bad\r\nHeader"))

        var request = URLRequest(url: URL(string: "https://cdn.example/audio")!)
        for (name, value) in merged {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let stripped = TVRadioRequestHeaderPolicy.strippingCustomHeaders(
            from: request,
            customHeaderNames: Array(custom.keys)
        )
        #expect(stripped.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(stripped.value(forHTTPHeaderField: "X-Plex-Token") == nil)
        #expect(stripped.value(forHTTPHeaderField: "Icy-MetaData") == "1")
        #expect(stripped.value(forHTTPHeaderField: "User-Agent") == "Primuse/Radio")
    }

    @Test("Radio redirects preserve credentials only on the approved endpoint")
    func radioRedirectBoundary() throws {
        let custom = [
            "Authorization": "Bearer secret",
            "X-Plex-Token": "secret-2",
        ]
        var original = URLRequest(url: URL(string: "http://radio.example/live.flac")!)
        for (name, value) in TVRadioRequestHeaderPolicy.merged(customHeaders: custom) {
            original.setValue(value, forHTTPHeaderField: name)
        }

        let sameEndpointResponse = try #require(HTTPURLResponse(
            url: original.url!,
            statusCode: 302,
            httpVersion: nil,
            headerFields: ["Location": "/next.flac"]
        ))
        let sameEndpoint = try #require(TVRadioRedirectRequestPolicy.redirectedRequest(
            from: original,
            response: sameEndpointResponse,
            customHeaders: custom
        ))
        #expect(sameEndpoint.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        #expect(sameEndpoint.value(forHTTPHeaderField: "X-Plex-Token") == "secret-2")

        let crossEndpointResponse = try #require(HTTPURLResponse(
            url: original.url!,
            statusCode: 302,
            httpVersion: nil,
            headerFields: ["Location": "https://cdn.example/live.flac"]
        ))
        let crossEndpoint = try #require(TVRadioRedirectRequestPolicy.redirectedRequest(
            from: original,
            response: crossEndpointResponse,
            customHeaders: custom
        ))
        #expect(crossEndpoint.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(crossEndpoint.value(forHTTPHeaderField: "X-Plex-Token") == nil)
        #expect(crossEndpoint.value(forHTTPHeaderField: "Icy-MetaData") == "1")
        #expect(crossEndpoint.value(forHTTPHeaderField: "Accept-Encoding") == "identity")

        let downgradeResponse = try #require(HTTPURLResponse(
            url: URL(string: "https://radio.example:8443/live.flac")!,
            statusCode: 302,
            httpVersion: nil,
            headerFields: ["Location": "http://radio.example:8080/live.flac"]
        ))
        #expect(TVRadioRedirectRequestPolicy.redirectedRequest(
            from: original,
            response: downgradeResponse,
            customHeaders: custom
        ) == nil)
    }

    @Test("Open-ended VOD reads split into bounded Range windows without breaking non-Range or live streams")
    func streamChunkWindowing() {
        let total: Int64 = 5_000_000
        let headerChunk = TVStreamChunkWindowPolicy.initialHeaderChunkBytes
        let streamChunk = TVStreamChunkWindowPolicy.streamingChunkBytes
        #expect(streamChunk == 4 * 1_024 * 1_024)
        #expect(TVStreamChunkWindowPolicy.nextStep(
            cursor: 0, initialOffset: 0, requestedLength: -1,
            knownTotalLength: nil, supportsByteRanges: nil, isInfoRequest: false, isLiveStream: true
        ) == .liveStream)

        #expect(TVStreamChunkWindowPolicy.nextStep(
            cursor: 0, initialOffset: 0, requestedLength: 2,
            knownTotalLength: total, supportsByteRanges: true, isInfoRequest: true, isLiveStream: false
        ) == .singleRequest(offset: 0, length: 2))

        #expect(TVStreamChunkWindowPolicy.nextStep(
            cursor: 0, initialOffset: 0, requestedLength: -1,
            knownTotalLength: nil, supportsByteRanges: nil, isInfoRequest: false, isLiveStream: false
        ) == .singleRequest(offset: 0, length: -1))

        let firstBounded = TVStreamChunkWindowPolicy.nextStep(
            cursor: 0, initialOffset: 0, requestedLength: -1,
            knownTotalLength: total, supportsByteRanges: true, isInfoRequest: false, isLiveStream: false
        )
        #expect(firstBounded == .boundedChunk(offset: 0, length: headerChunk, endExclusive: total))

        let secondBounded = TVStreamChunkWindowPolicy.nextStep(
            cursor: headerChunk, initialOffset: 0, requestedLength: -1,
            knownTotalLength: total, supportsByteRanges: true, isInfoRequest: false, isLiveStream: false
        )
        #expect(secondBounded == .boundedChunk(offset: headerChunk, length: streamChunk, endExclusive: total))

        let tailBounded = TVStreamChunkWindowPolicy.nextStep(
            cursor: 4_500_000, initialOffset: 0, requestedLength: -1,
            knownTotalLength: total, supportsByteRanges: true, isInfoRequest: false, isLiveStream: false
        )
        #expect(tailBounded == .boundedChunk(offset: 4_500_000, length: 500_000, endExclusive: total))

        #expect(TVStreamChunkWindowPolicy.nextStep(
            cursor: total, initialOffset: 0, requestedLength: -1,
            knownTotalLength: total, supportsByteRanges: true, isInfoRequest: false, isLiveStream: false
        ) == nil)
    }

    @Test("Transient chunk retry covers transport stalls, CDN hops, and bounded origin 429/5xx")
    func streamChunkRetry() {
        #expect(TVStreamChunkRetryPolicy.shouldRetry(
            error: URLError(.timedOut), attempt: 0,
            isOffline: false, isCancelled: false, isLiveStream: false
        ))
        #expect(TVStreamChunkRetryPolicy.shouldRetry(
            error: URLError(.networkConnectionLost), attempt: 1,
            isOffline: false, isCancelled: false, isLiveStream: false
        ))
        #expect(TVStreamChunkRetryPolicy.shouldRetry(
            error: URLError(.dnsLookupFailed), attempt: 0,
            isOffline: false, isCancelled: false, isLiveStream: false
        ))
        #expect(TVStreamChunkRetryPolicy.shouldRetry(
            error: TVRedirectedCDNFailure(statusCode: 403), attempt: 0,
            isOffline: false, isCancelled: false, isLiveStream: false
        ))
        #expect(TVStreamChunkRetryPolicy.shouldRetry(
            error: TVRedirectedCDNFailure(statusCode: 503), attempt: 1,
            isOffline: false, isCancelled: false, isLiveStream: false
        ))
        #expect(!TVStreamChunkRetryPolicy.shouldRetry(
            error: TVRedirectedCDNFailure(statusCode: 429), attempt: 0,
            isOffline: false, isCancelled: false, isLiveStream: false
        ))
        #expect(!TVStreamChunkRetryPolicy.shouldRetry(
            error: TVRedirectedCDNFailure(statusCode: 503, retryAfter: 30), attempt: 0,
            isOffline: false, isCancelled: false, isLiveStream: false
        ))
        for status in [429, 500, 502, 503, 504] {
            #expect(TVStreamChunkRetryPolicy.shouldRetry(
                error: HTTPResponseFailure(statusCode: status), attempt: 0,
                isOffline: false, isCancelled: false, isLiveStream: false
            ))
            #expect(TVStreamChunkRetryPolicy.shouldRetry(
                error: HTTPResponseFailure(statusCode: status, retryAfter: 2), attempt: 1,
                isOffline: false, isCancelled: false, isLiveStream: false
            ))
            #expect(!TVStreamChunkRetryPolicy.shouldRetry(
                error: HTTPResponseFailure(statusCode: status), attempt: 2,
                isOffline: false, isCancelled: false, isLiveStream: false
            ))
        }
        #expect(TVStreamChunkRetryPolicy.shouldRetry(
            error: HTTPResponseFailure(statusCode: 403, retryAfter: 1, isRateLimited: true), attempt: 0,
            isOffline: false, isCancelled: false, isLiveStream: false
        ))
        #expect(!TVStreamChunkRetryPolicy.shouldRetry(
            error: HTTPResponseFailure(statusCode: 403, isRateLimited: false), attempt: 0,
            isOffline: false, isCancelled: false, isLiveStream: false
        ))
        #expect(!TVStreamChunkRetryPolicy.shouldRetry(
            error: HTTPResponseFailure(statusCode: 404), attempt: 0,
            isOffline: false, isCancelled: false, isLiveStream: false
        ))
        #expect(!TVStreamChunkRetryPolicy.shouldRetry(
            error: HTTPResponseFailure(statusCode: 503, isRetryable: false), attempt: 0,
            isOffline: false, isCancelled: false, isLiveStream: false
        ))
        #expect(!TVStreamChunkRetryPolicy.shouldRetry(
            error: URLError(.timedOut), attempt: 2,
            isOffline: false, isCancelled: false, isLiveStream: false
        ))
        #expect(!TVStreamChunkRetryPolicy.shouldRetry(
            error: HTTPResponseFailure(statusCode: 503, retryAfter: 10), attempt: 0,
            isOffline: false, isCancelled: false, isLiveStream: false
        ))
        #expect(!TVStreamChunkRetryPolicy.shouldRetry(
            error: URLError(.timedOut), attempt: 0,
            isOffline: true, isCancelled: false, isLiveStream: false
        ))
        #expect(!TVStreamChunkRetryPolicy.shouldRetry(
            error: URLError(.timedOut), attempt: 0,
            isOffline: false, isCancelled: false, isLiveStream: true
        ))
        #expect(TVStreamChunkRetryPolicy.retryDelayMilliseconds(
            forAttempt: 0,
            error: HTTPResponseFailure(statusCode: 429, retryAfter: 2.5)
        ) == 2_500)
        #expect(TVStreamChunkRetryPolicy.retryDelayMilliseconds(
            forAttempt: 0,
            error: HTTPResponseFailure(statusCode: 503)
        ) == 250)
    }

    @Test("Loaded media identity matches CUE tracks on one disc image and excludes ISO/STRM")
    func loadedMediaIdentity() {
        let track1 = Song(
            id: "cue-1", title: "Track 1", duration: 210, fileFormat: .wav,
            filePath: "/Music/Album/CDImage.wav", sourceID: "alist-1",
            fileSize: 581_831_404, cueSheetPath: "/Music/Album/CDImage.cue",
            cueStartTime: 0, cueEndTime: 210
        )
        let track2 = Song(
            id: "cue-2", title: "Track 2", duration: 245, fileFormat: .wav,
            filePath: "/Music/Album/CDImage.wav", sourceID: "alist-1",
            fileSize: 581_831_404, cueSheetPath: "/Music/Album/CDImage.cue",
            cueStartTime: 210, cueEndTime: 455
        )
        #expect(TVLoadedMediaIdentity.key(for: track1) != nil)
        #expect(TVLoadedMediaIdentity.key(for: track1) == TVLoadedMediaIdentity.key(for: track2))
        #expect(TVLoadedMediaIdentity.key(for: track1, isVideo: true) != TVLoadedMediaIdentity.key(for: track2, isVideo: false))

        var sacdTrack = track1
        sacdTrack.fileFormat = .sacdISO
        sacdTrack.sacdTrackNumber = 1
        #expect(TVLoadedMediaIdentity.key(for: sacdTrack) == nil)

        var strmSong = track1
        strmSong.filePath = "/Music/Album/Track.strm"
        #expect(TVLoadedMediaIdentity.key(for: strmSong) == nil)
    }
}
