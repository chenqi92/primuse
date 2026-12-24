import Foundation
import Testing
@testable import PrimuseKit

@Suite("投放渲染器传输状态")
struct RemoteRendererTransportPolicyTests {
    @Test("规范状态按原样解析")
    func parsesSpecifiedStates() {
        #expect(RemoteRendererTransportState(reported: "PLAYING") == .playing)
        #expect(RemoteRendererTransportState(reported: "STOPPED") == .stopped)
        #expect(RemoteRendererTransportState(reported: "PAUSED_PLAYBACK") == .paused)
        #expect(RemoteRendererTransportState(reported: "TRANSITIONING") == .transitioning)
        #expect(RemoteRendererTransportState(reported: "NO_MEDIA_PRESENT") == .noMediaPresent)
    }

    @Test("大小写、空白与简写都能认出来")
    func toleratesFirmwareSpelling() {
        #expect(RemoteRendererTransportState(reported: " playing\n") == .playing)
        #expect(RemoteRendererTransportState(reported: "Paused") == .paused)
        #expect(RemoteRendererTransportState(reported: "paused_playback") == .paused)
        #expect(RemoteRendererTransportState(reported: nil) == .unknown)
        #expect(RemoteRendererTransportState(reported: "") == .unknown)
        #expect(RemoteRendererTransportState(reported: "CUSTOM_STATE") == .unknown)
    }

    @Test("只有已经停住的设备可以直接装新曲目")
    func onlyStoppedRenderersSkipStop() {
        #expect(!RemoteRendererTransportPolicy.requiresStopBeforeLoading(.stopped))
        #expect(!RemoteRendererTransportPolicy.requiresStopBeforeLoading(.noMediaPresent))
        #expect(RemoteRendererTransportPolicy.requiresStopBeforeLoading(.playing))
        #expect(RemoteRendererTransportPolicy.requiresStopBeforeLoading(.paused))
        #expect(RemoteRendererTransportPolicy.requiresStopBeforeLoading(.transitioning))
    }

    @Test("状态不明时宁可多发一条 Stop")
    func unknownStateStopsFirst() {
        #expect(RemoteRendererTransportPolicy.requiresStopBeforeLoading(.unknown))
    }

    @Test("缓冲中仍算在播, 状态不认识就不动界面")
    func transitioningCountsAsPlaying() {
        #expect(RemoteRendererTransportPolicy.isRenderingAudio(.playing) == true)
        #expect(RemoteRendererTransportPolicy.isRenderingAudio(.transitioning) == true)
        #expect(RemoteRendererTransportPolicy.isRenderingAudio(.paused) == false)
        #expect(RemoteRendererTransportPolicy.isRenderingAudio(.stopped) == false)
        #expect(RemoteRendererTransportPolicy.isRenderingAudio(.noMediaPresent) == false)
        #expect(RemoteRendererTransportPolicy.isRenderingAudio(.unknown) == nil)
    }

    @Test("停在曲末算播完, 接下一首")
    func stopAtEndAdvances() {
        #expect(RemoteRendererTransportPolicy.shouldAdvanceAfterTrackEnd(
            state: .stopped,
            hasObservedPlayback: true,
            lastKnownTime: 208,
            knownDuration: 210
        ))
        #expect(RemoteRendererTransportPolicy.shouldAdvanceAfterTrackEnd(
            state: .noMediaPresent,
            hasObservedPlayback: true,
            lastKnownTime: 210,
            knownDuration: 210
        ))
    }

    @Test("停在中间是用户或设备停的, 不接下一首")
    func stopMidTrackKeepsQueue() {
        #expect(!RemoteRendererTransportPolicy.shouldAdvanceAfterTrackEnd(
            state: .stopped,
            hasObservedPlayback: true,
            lastKnownTime: 40,
            knownDuration: 210
        ))
    }

    @Test("没看到它播过就不算播完")
    func neverPlayedDoesNotAdvance() {
        // 刚 SetAVTransportURI 还没起播时设备就回 STOPPED, 不能当成曲末。
        #expect(!RemoteRendererTransportPolicy.shouldAdvanceAfterTrackEnd(
            state: .stopped,
            hasObservedPlayback: false,
            lastKnownTime: 0,
            knownDuration: 210
        ))
    }

    @Test("还在播 / 暂停的设备不触发切歌")
    func activeTransportDoesNotAdvance() {
        for state: RemoteRendererTransportState in [.playing, .paused, .transitioning, .unknown] {
            #expect(!RemoteRendererTransportPolicy.shouldAdvanceAfterTrackEnd(
                state: state,
                hasObservedPlayback: true,
                lastKnownTime: 210,
                knownDuration: 210
            ))
        }
    }

    @Test("时长不可信时不猜曲末")
    func unusableDurationDoesNotAdvance() {
        #expect(!RemoteRendererTransportPolicy.shouldAdvanceAfterTrackEnd(
            state: .stopped,
            hasObservedPlayback: true,
            lastKnownTime: 100,
            knownDuration: 0
        ))
        #expect(!RemoteRendererTransportPolicy.shouldAdvanceAfterTrackEnd(
            state: .stopped,
            hasObservedPlayback: true,
            lastKnownTime: 100,
            knownDuration: .nan
        ))
        #expect(!RemoteRendererTransportPolicy.shouldAdvanceAfterTrackEnd(
            state: .stopped,
            hasObservedPlayback: true,
            lastKnownTime: .infinity,
            knownDuration: 210
        ))
    }

    @Test("回读到同一条 URI 就算装上了")
    func matchingURICountsAsLoaded() {
        let uri = "http://192.168.1.7:49160/ab12cd34/Track.mp3"
        #expect(RemoteRendererTransportPolicy.didLoadRequestedURI(reported: uri, requested: uri))
        #expect(RemoteRendererTransportPolicy.didLoadRequestedURI(
            reported: "HTTP://192.168.1.7:49160/ab12cd34/Track.mp3/",
            requested: uri
        ))
        #expect(RemoteRendererTransportPolicy.didLoadRequestedURI(
            reported: "http://192.168.1.7:49160/ab12cd34/%E6%AD%8C.mp3",
            requested: "http://192.168.1.7:49160/ab12cd34/歌.mp3"
        ))
    }

    @Test("回读到上一首的 URI 说明设备没换曲")
    func staleURIMeansNotLoaded() {
        #expect(!RemoteRendererTransportPolicy.didLoadRequestedURI(
            reported: "http://192.168.1.7:49160/0000aaaa/Previous.mp3",
            requested: "http://192.168.1.7:49160/ab12cd34/Track.mp3"
        ))
    }

    @Test("读不到 CurrentURI 不下失败结论")
    func unreadableURIIsNotAFailure() {
        let uri = "http://192.168.1.7:49160/ab12cd34/Track.mp3"
        #expect(RemoteRendererTransportPolicy.didLoadRequestedURI(reported: nil, requested: uri))
        #expect(RemoteRendererTransportPolicy.didLoadRequestedURI(reported: "", requested: uri))
        #expect(RemoteRendererTransportPolicy.didLoadRequestedURI(reported: "   ", requested: uri))
    }

    @Test("TrackURI 切到预装 URI 时判定为无缝自动切歌")
    func detectsGaplessAdvanceToPreloadedTrack() {
        let current = "http://192.168.1.7:49160/aaa/Track1.dsf"
        let next = "http://192.168.1.7:49160/bbb/Track2.dsf"
        #expect(RemoteRendererTransportPolicy.didAdvanceToPreloadedTrack(
            reportedTrackURI: next, currentURI: current, preloadedNextURI: next
        ))
        #expect(!RemoteRendererTransportPolicy.didAdvanceToPreloadedTrack(
            reportedTrackURI: current, currentURI: current, preloadedNextURI: next
        ))
        // 单曲循环两首 URI 相同时不误触发。
        #expect(!RemoteRendererTransportPolicy.didAdvanceToPreloadedTrack(
            reportedTrackURI: current, currentURI: current, preloadedNextURI: current
        ))
        #expect(!RemoteRendererTransportPolicy.didAdvanceToPreloadedTrack(
            reportedTrackURI: nil, currentURI: current, preloadedNextURI: next
        ))
    }

    @Test("CUE 分轨到达物理终点时触发切歌")
    func advancesAtCueEndBoundary() {
        #expect(RemoteRendererTransportPolicy.shouldAdvanceAtCueBoundary(
            physicalTime: 245.6, cueEndTime: 246.0, hasObservedPlayback: true
        ))
        #expect(!RemoteRendererTransportPolicy.shouldAdvanceAtCueBoundary(
            physicalTime: 180.0, cueEndTime: 246.0, hasObservedPlayback: true
        ))
        #expect(!RemoteRendererTransportPolicy.shouldAdvanceAtCueBoundary(
            physicalTime: 246.0, cueEndTime: 246.0, hasObservedPlayback: false
        ))
    }

    @Test("本地供流或仍有待播曲目时维持投屏后台保活")
    func maintainsKeepAliveWhileServingOrAdvancing() {
        #expect(RemoteRendererTransportPolicy.shouldMaintainCastingKeepAlive(
            isCasting: true, isPlaying: false, servesLocalMedia: true, hasUpcomingTrack: false
        ))
        #expect(RemoteRendererTransportPolicy.shouldMaintainCastingKeepAlive(
            isCasting: true, isPlaying: true, servesLocalMedia: false, hasUpcomingTrack: true
        ))
        #expect(!RemoteRendererTransportPolicy.shouldMaintainCastingKeepAlive(
            isCasting: true, isPlaying: false, servesLocalMedia: false, hasUpcomingTrack: true
        ))
        #expect(!RemoteRendererTransportPolicy.shouldMaintainCastingKeepAlive(
            isCasting: false, isPlaying: true, servesLocalMedia: true, hasUpcomingTrack: true
        ))
    }
}

@Suite("DLNA 投送协议与 DSD512 能力协商")
struct DLNACastingProtocolTests {
    @Test("按渲染器 GetProtocolInfo 精准协商 DSF 与 DFF 的 DSD MIME")
    func negotiatesDSDMIMEFromSinkProtocolInfo() {
        let soapWithAudioDSF = """
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
        <s:Body>
        <u:GetProtocolInfoResponse xmlns:u="urn:schemas-upnp-org:service:ConnectionManager:1">
        <Source></Source>
        <Sink>http-get:*:audio/flac:*,http-get:*:audio/dsf:*,http-get:*:audio/dff:*</Sink>
        </u:GetProtocolInfoResponse>
        </s:Body>
        </s:Envelope>
        """
        let sinks = DLNAProtocolInfoParser.parseSinkProtocolInfo(fromSOAPResponse: soapWithAudioDSF)
        #expect(DLNAMediaMIME.supportsNativeDSD(sinkProtocolInfo: sinks))
        #expect(DLNAMediaMIME.negotiatedMIMEType(forExtension: "dsf", sinkProtocolInfo: sinks) == "audio/dsf")
        #expect(DLNAMediaMIME.negotiatedMIMEType(forExtension: "dff", sinkProtocolInfo: sinks) == "audio/dff")

        let genericDSDSinks = ["http-get:*:audio/wav:*", "http-get:*:audio/x-dsd:*"]
        #expect(DLNAMediaMIME.supportsNativeDSD(sinkProtocolInfo: genericDSDSinks))
        #expect(DLNAMediaMIME.negotiatedMIMEType(forExtension: "dsf", sinkProtocolInfo: genericDSDSinks) == "audio/x-dsd")
        #expect(DLNAMediaMIME.negotiatedMIMEType(forExtension: "dff", sinkProtocolInfo: genericDSDSinks) == "audio/x-dsd")

        let pcmOnlySinks = ["http-get:*:audio/flac:*", "http-get:*:audio/wav:*"]
        #expect(!DLNAMediaMIME.supportsNativeDSD(sinkProtocolInfo: pcmOnlySinks))
        #expect(DLNAMediaMIME.negotiatedMIMEType(forExtension: "dsf", sinkProtocolInfo: pcmOnlySinks) == "audio/x-dsf")
        #expect(DLNAMediaMIME.negotiatedMIMEType(forExtension: "dff", sinkProtocolInfo: pcmOnlySinks) == "audio/x-dff")
    }

    @Test("DSD512 歌曲生成完整 DIDL-Lite（含 1-bit、22.5792 MHz、字节率、大于 4GB 尺寸与封面）")
    func buildsRichDIDLLiteForDSD512Track() {
        let sizeOver4GB: Int64 = 4_515_840_000
        let song = Song(
            id: "dsd512-1",
            title: "Symphony No. 9 & Finale",
            albumTitle: "DSD512 Master",
            artistName: "Berlin <Philharmonic>",
            duration: 800.25,
            fileFormat: .dsf,
            filePath: "/Music/Symphony9.dsf",
            sourceID: "smb-nas",
            fileSize: sizeOver4GB,
            sampleRate: 22_579_200,
            bitDepth: 1
        )
        let meta = DLNACastTrackMetadata.from(
            song: song,
            uri: "http://192.168.1.50:49160/abcd1234/Symphony.dsf",
            fileExtension: "dsf",
            sinkProtocolInfo: ["http-get:*:audio/x-dsf:*"],
            actualFileSize: sizeOver4GB,
            artworkURI: "http://192.168.1.50:49160/art0001/cover.jpg"
        )
        #expect(meta.isDSD)
        #expect(meta.mimeType == "audio/x-dsf")
        #expect(meta.bitDepth == 1)
        #expect(meta.byteRate == 5_644_800)

        let didl = DLNADIDLLiteBuilder.build(meta)
        #expect(didl.contains("<dc:title>Symphony No. 9 &amp; Finale</dc:title>"))
        #expect(didl.contains("<upnp:artist>Berlin &lt;Philharmonic&gt;</upnp:artist>"))
        #expect(didl.contains("<upnp:album>DSD512 Master</upnp:album>"))
        #expect(didl.contains("<upnp:albumArtURI>http://192.168.1.50:49160/art0001/cover.jpg</upnp:albumArtURI>"))
        #expect(didl.contains("protocolInfo=\"http-get:*:audio/x-dsf:DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000\""))
        #expect(didl.contains("size=\"4515840000\""))
        #expect(didl.contains("duration=\"0:13:20.250\""))
        #expect(didl.contains("sampleFrequency=\"22579200\""))
        #expect(didl.contains("bitsPerSample=\"1\""))
        #expect(didl.contains("nrAudioChannels=\"2\""))
        #expect(didl.contains("bitrate=\"5644800\""))
    }

    @Test("64 位 HTTP Range 解析正确支持超过 4 GB 的 DSD512 文件")
    func parses64BitByteRangesAbove4GB() {
        let total: Int64 = 5_000_000_000
        #expect(
            DLNAByteRange.parse("bytes=4294967296-4295229439", totalSize: total)
                == DLNAByteRange(start: 4_294_967_296, end: 4_295_229_439)
        )
        #expect(
            DLNAByteRange.parse("bytes=4500000000-", totalSize: total)
                == DLNAByteRange(start: 4_500_000_000, end: 4_999_999_999)
        )
        #expect(
            DLNAByteRange.parse("bytes=-65536", totalSize: total)
                == DLNAByteRange(start: total - 65_536, end: total - 1)
        )
        #expect(DLNAByteRange.parse("bytes=5000000000-", totalSize: total) == nil)
        #expect(DLNAByteRange.parse("bytes=100-50", totalSize: total) == nil)
        #expect(DLNAByteRange.parse("bytes=0-10,20-30", totalSize: total) == nil)
    }

    @Test("远端投送路由：局域网明文原文件直连，SMB/网盘/HTTPS 走实时 Range 代理")
    func routesRemoteSourcesForSourcePassthrough() throws {
        let lanHTTP = try #require(URL(string: "http://192.168.1.10:4533/rest/stream?id=1&format=raw"))
        let lanHTTPS = try #require(URL(string: "https://192.168.1.10:4533/rest/stream?id=1&format=raw"))
        let publicHTTP = try #require(URL(string: "http://music.example.com/track.dsf"))

        #expect(
            DLNACastDeliveryPolicy.route(
                directHTTPURL: lanHTTP, isTranscoded: false, usesAlternateTLSIdentity: false,
                supportsRangeStreaming: true, fileSize: 1_800_000_000,
                isDiscImageTrack: false, isStreamDescriptor: false
            ) == .directHTTP(lanHTTP)
        )
        // HTTPS 或转码或 SMB（无直链）一律改走本机实时 Range 代理，既保源码又免整首 2GB 落盘。
        #expect(
            DLNACastDeliveryPolicy.route(
                directHTTPURL: lanHTTPS, isTranscoded: false, usesAlternateTLSIdentity: false,
                supportsRangeStreaming: true, fileSize: 1_800_000_000,
                isDiscImageTrack: false, isStreamDescriptor: false
            ) == .proxyRangeStream
        )
        #expect(
            DLNACastDeliveryPolicy.route(
                directHTTPURL: lanHTTP, isTranscoded: true, usesAlternateTLSIdentity: false,
                supportsRangeStreaming: true, fileSize: 1_800_000_000,
                isDiscImageTrack: false, isStreamDescriptor: false
            ) == .proxyRangeStream
        )
        #expect(
            DLNACastDeliveryPolicy.route(
                directHTTPURL: nil, isTranscoded: false, usesAlternateTLSIdentity: false,
                supportsRangeStreaming: true, fileSize: 2_000_000_000,
                isDiscImageTrack: false, isStreamDescriptor: false
            ) == .proxyRangeStream
        )
        #expect(
            DLNACastDeliveryPolicy.route(
                directHTTPURL: publicHTTP, isTranscoded: false, usesAlternateTLSIdentity: false,
                supportsRangeStreaming: true, fileSize: 100_000_000,
                isDiscImageTrack: false, isStreamDescriptor: false
            ) == .proxyRangeStream
        )
        // SACD ISO 与 fileSize 未知的源回退到标准解析路径。
        #expect(
            DLNACastDeliveryPolicy.route(
                directHTTPURL: nil, isTranscoded: false, usesAlternateTLSIdentity: false,
                supportsRangeStreaming: true, fileSize: 2_000_000_000,
                isDiscImageTrack: true, isStreamDescriptor: false
            ) == .fallbackResolvedURL
        )
    }

    @Test("网址末尾不是音频格式时按歌曲自己的格式报给渲染器")
    func resourceExtensionIgnoresEndpointSuffixes() throws {
        // Subsonic / Navidrome 的原文件流以 `.view` 结尾，群晖一类以 `.cgi` 结尾。
        let subsonic = try #require(URL(string: "http://192.168.1.10:4533/rest/stream.view?id=1&format=raw"))
        let cgi = try #require(URL(string: "http://192.168.1.10:5000/webapi/AudioStation/stream.cgi?id=1"))
        #expect(DLNAMediaMIME.resourceExtension(for: subsonic, sourcePath: "Blue/01.flac", fileFormat: .flac) == "flac")
        #expect(DLNAMediaMIME.resourceExtension(for: subsonic, sourcePath: "song-1", fileFormat: .mp3) == "mp3")
        #expect(DLNAMediaMIME.resourceExtension(for: cgi, sourcePath: "music_1", fileFormat: .wav) == "wav")
        #expect(DLNAMediaMIME.resourceExtension(for: nil, sourcePath: "/Books/Chapter 1.m4b", fileFormat: .m4a) == "m4a")

        let song = Song(
            id: "navidrome-1", title: "Harbour", artistName: "Faye", duration: 200,
            fileFormat: .flac, filePath: "Blue/01.flac", sourceID: "navidrome"
        )
        let meta = DLNACastTrackMetadata.from(
            song: song, uri: subsonic.absoluteString,
            fileExtension: DLNAMediaMIME.resourceExtension(
                for: subsonic, sourcePath: song.filePath, fileFormat: song.fileFormat
            ),
            sinkProtocolInfo: ["http-get:*:audio/x-flac:*", "http-get:*:audio/mpeg:*"]
        )
        #expect(meta.mimeType == "audio/x-flac")
        #expect(DLNADIDLLiteBuilder.build(meta).contains("protocolInfo=\"http-get:*:audio/x-flac:"))
    }

    @Test("网址自己写明格式时仍以网址为准，转码流按转码后的格式报")
    func resourceExtensionKeepsTheDeliveredFormat() throws {
        let file = try #require(URL(string: "http://192.168.1.10:8200/MediaItems/22.dsf"))
        #expect(DLNAMediaMIME.resourceExtension(for: file, sourcePath: "22.flac", fileFormat: .flac) == "dsf")
        let transcoded = try #require(URL(string: "http://192.168.1.10:4533/rest/stream.view?id=1&format=mp3"))
        #expect(DLNAMediaMIME.resourceExtension(
            for: transcoded, isTranscoded: true, sourcePath: "Blue/01.flac", fileFormat: .flac
        ) == "mp3")
    }

    @Test("XML 标签提取兼容命名空间前缀与实体反转义")
    func extractsNamespacedAndEscapedTags() {
        let soap = """
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
        <s:Body>
        <u:GetPositionInfoResponse xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
        <TrackURI>http://192.168.1.2:49160/tok/A&amp;B.dsf</TrackURI>
        <RelTime>00:05:12</RelTime>
        <TrackDuration>00:10:00</TrackDuration>
        </u:GetPositionInfoResponse>
        </s:Body>
        </s:Envelope>
        """
        #expect(DLNADIDLLiteBuilder.extractTag("TrackURI", from: soap) == "http://192.168.1.2:49160/tok/A&B.dsf")
        #expect(DLNADIDLLiteBuilder.parseTime(DLNADIDLLiteBuilder.extractTag("RelTime", from: soap) ?? "") == 312)
        #expect(DLNADIDLLiteBuilder.extractTag("dc:title", from: "&lt;dc:title&gt;Moon &amp; Sun&lt;/dc:title&gt;") == "Moon & Sun")
    }

    @Test("控制端发来的非数字、无穷大和离谱大的跳转时间一律不认，格式化也不越界")
    func rejectsNonFiniteSeekTimes() {
        for value in [Double.nan, .infinity, -.infinity, 1e30, 1e8] {
            #expect(DLNADIDLLiteBuilder.seekTime(value) == nil)
        }
        #expect(DLNADIDLLiteBuilder.seekTime(312.5) == 312.5)
        #expect(DLNADIDLLiteBuilder.seekTime(-10) == -10)
        #expect(DLNADIDLLiteBuilder.parseTime("NaN:NaN:NaN") == 0)
        #expect(DLNADIDLLiteBuilder.parseTime("inf") == 0)
        #expect(DLNADIDLLiteBuilder.formatSeekTime(1e30) == "00:00:00")
        #expect(DLNADIDLLiteBuilder.formatDuration(1e30) == "0:00:00.000")
        #expect(DLNADIDLLiteBuilder.formatDuration(3_725.5) == "1:02:05.500")
    }

    @Test("会话租约同时固定当前与预装曲目的音频及封面令牌")
    func sessionStatePinsCurrentAndPreloadedTokens() {
        var session = DLNACastingSessionState()
        session.activeMediaToken = "media-1"
        session.activeArtworkToken = "art-1"
        session.activeUsesLocalServer = true
        let nextSong = Song(
            id: "s2", title: "Next", artistName: "Artist",
            fileFormat: .dsf, filePath: "/Next.dsf", sourceID: "local"
        )
        session.preloadedNext = .init(
            song: nextSong, uri: "http://192.168.1.2:49160/media-2/Next.dsf",
            mediaToken: "media-2", artworkToken: "art-2", usesLocalServer: true
        )
        #expect(session.pinnedMediaTokens == ["media-1", "art-1", "media-2", "art-2"])
        #expect(session.servesLocalMedia)
        session.reset()
        #expect(session.pinnedMediaTokens.isEmpty)
        #expect(!session.servesLocalMedia)
    }
}
