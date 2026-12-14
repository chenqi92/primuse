import Foundation
import Network
import os
import Testing
@testable import PrimuseKit

@Suite("DLNA receiver discovery")
struct DLNARendererAdvertisementTests {
    @Test func publishesOnlyAReadyListenerAndWithdrawsStaleURLs() {
        var receiver = DLNARendererAdvertisement()
        #expect(receiver.location(host: "192.168.1.2") == nil)
        receiver.listenerReady(port: 49152)
        #expect(receiver.location(host: "192.168.1.2") == "http://192.168.1.2:49152/device.xml")
        receiver.listenerUnavailable(addressInUse: true)
        #expect(receiver.requestedPort == nil)
        #expect(receiver.location(host: "192.168.1.2") == nil)
        receiver.listenerReady(port: 52345)
        #expect(receiver.location(host: "192.168.1.2") == "http://192.168.1.2:52345/device.xml")
        receiver.listenerUnavailable()
        #expect(receiver.location(host: "192.168.1.2") == nil)
    }

    @Test func otherFailuresKeepPreferredPortAndZeroIsNeverAdvertised() {
        var receiver = DLNARendererAdvertisement()
        receiver.listenerUnavailable()
        #expect(receiver.requestedPort == 49152)
        receiver.listenerReady(port: 0)
        #expect(receiver.location(host: "192.168.1.2") == nil)
    }

    @Test func targetedSearchDoesNotReturnUnrelatedServices() {
        let type = "urn:schemas-upnp-org:device:MediaRenderer:1"
        let openHomePlaylist = "urn:av-openhome-org:service:Playlist:1"
        #expect(DLNARendererAdvertisement.responseTypes(searchTarget: type, uuid: "receiver") == [type])
        #expect(DLNARendererAdvertisement.responseTypes(searchTarget: openHomePlaylist, uuid: "receiver") == [openHomePlaylist])
        #expect(DLNARendererAdvertisement.responseTypes(searchTarget: "uuid:receiver", uuid: "receiver") == ["uuid:receiver"])
        #expect(DLNARendererAdvertisement.responseTypes(searchTarget: "ssdp:all", uuid: "receiver").count == 11)
        let xml = DLNARendererAdvertisement.deviceDescriptionXML(friendlyName: "Primuse", deviceUUID: "receiver")
        #expect(xml.contains("/OpenHome/Playlist.xml"))
    }

    @Test(arguments: ["", "urn:schemas-upnp-org:device:MediaRenderer:2", "prefix-ssdp:all", "uuid:another"])
    func unrelatedSearchIsIgnored(target: String) {
        #expect(DLNARendererAdvertisement.responseTypes(searchTarget: target, uuid: "receiver").isEmpty)
    }

    @Test func receiverNamesPreserveUnicodeAndBoundUntrustedInput() {
        #expect(DLNARendererAdvertisement.normalizedName("  客厅 · 音乐 🎵  ", fallback: "Primuse") == "客厅 · 音乐 🎵")
        #expect(DLNARendererAdvertisement.normalizedName(" \n\t ", fallback: "Primuse") == "Primuse")
        #expect(DLNARendererAdvertisement.normalizedName("Living\nRoom", fallback: "Primuse") == "Living Room")
        #expect(DLNARendererAdvertisement.normalizedName(String(repeating: "乐", count: 100), fallback: "Primuse").count == 63)
    }

    @Test func occupiedTCPPortFallsBackToAReachableSystemAssignedPort() throws {
        let occupant = try NWListener(using: .tcp, on: .any)
        defer { occupant.cancel() }
        guard case .ready = try start(occupant) else {
            Issue.record("Could not establish the occupying TCP listener")
            return
        }
        let occupiedPort = try #require(occupant.port)
        var receiver = DLNARendererAdvertisement(preferredPort: occupiedPort.rawValue)
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let blocked = try NWListener(using: parameters, on: occupiedPort)
        defer { blocked.cancel() }
        guard case .failed(.posix(.EADDRINUSE)) = try start(blocked) else {
            Issue.record("Expected an actual address-in-use failure")
            return
        }
        receiver.listenerUnavailable(addressInUse: true)
        #expect(receiver.location(host: "127.0.0.1") == nil)
        let fallback = try NWListener(
            using: .tcp,
            on: receiver.requestedPort.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any
        )
        defer { fallback.cancel() }
        guard case .ready = try start(fallback) else {
            Issue.record("System-assigned listener failed to start")
            return
        }
        let port = try #require(fallback.port)
        #expect(port != occupiedPort)
        receiver.listenerReady(port: port.rawValue)
        let location = try #require(receiver.location(host: "127.0.0.1"))
        #expect(URL(string: location)?.port == Int(port.rawValue))

        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        defer { connection.cancel() }
        let connected = DispatchSemaphore(value: 0)
        connection.stateUpdateHandler = { state in
            if case .ready = state { connected.signal() }
        }
        connection.start(queue: .global())
        #expect(connected.wait(timeout: .now() + 5) == .success)
    }

    private enum ListenerTestError: Error { case timeout }

    private func start(_ listener: NWListener) throws -> NWListener.State {
        let result = OSAllocatedUnfairLock<NWListener.State?>(initialState: nil)
        let completed = DispatchSemaphore(value: 0)
        listener.newConnectionHandler = { $0.cancel() }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed:
                result.withLock { $0 = state }
                completed.signal()
            default: break
            }
        }
        listener.start(queue: .global())
        guard completed.wait(timeout: .now() + 5) == .success,
              let state = result.withLock({ $0 }) else { throw ListenerTestError.timeout }
        return state
    }
}


@Suite("DLNA 接收端状态机与 URI 解析")
struct DLNARendererTransportPolicyTests {
    @Test("曲终保留 currentSong 时汇报 STOPPED 以驱动轮询控制点切下一首")
    func trackEndReportsStoppedWhileMidTrackPauseStaysPaused() {
        let stateAtTrackEnd = DLNARendererTransportPolicy.transportState(
            hasPendingStart: false,
            isLoading: false,
            isPlaying: false,
            hasCurrentSong: true,
            isAtTrackEnd: true
        )
        #expect(stateAtTrackEnd == "STOPPED")
        #expect(
            RemoteRendererTransportPolicy.shouldAdvanceAfterTrackEnd(
                state: RemoteRendererTransportState(reported: stateAtTrackEnd),
                hasObservedPlayback: true,
                lastKnownTime: 283,
                knownDuration: 287
            )
        )

        let stateWhenPaused = DLNARendererTransportPolicy.transportState(
            hasPendingStart: false,
            isLoading: false,
            isPlaying: false,
            hasCurrentSong: true,
            isAtTrackEnd: false
        )
        #expect(stateWhenPaused == "PAUSED_PLAYBACK")
        #expect(
            !RemoteRendererTransportPolicy.shouldAdvanceAfterTrackEnd(
                state: RemoteRendererTransportState(reported: stateWhenPaused),
                hasObservedPlayback: true,
                lastKnownTime: 283,
                knownDuration: 287
            )
        )
    }

    @Test("空 CurrentURI 与自闭合标签识别为清空请求，私有协议仍拒绝以触发 HTTP 降级")
    func emptyAndUnsupportedURIRequests() {
        let emptyPaired = """
        <u:SetAVTransportURI xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
        <InstanceID>0</InstanceID>
        <CurrentURI>   </CurrentURI>
        <CurrentURIMetaData></CurrentURIMetaData>
        </u:SetAVTransportURI>
        """
        #expect(
            DLNARendererTransportPolicy.parseTransportURIRequest(
                uriTag: "CurrentURI",
                metadataTag: "CurrentURIMetaData",
                from: emptyPaired,
                fallbackTitle: "Stream"
            ) == .clear
        )

        let selfClosing = "<u:SetNextAVTransportURI><InstanceID>0</InstanceID><NextURI/></u:SetNextAVTransportURI>"
        #expect(
            DLNARendererTransportPolicy.parseTransportURIRequest(
                uriTag: "NextURI",
                metadataTag: "NextURIMetaData",
                from: selfClosing,
                fallbackTitle: "Stream"
            ) == .clear
        )

        let qplayBody = "<u:SetAVTransportURI><CurrentURI>qplay://track/42</CurrentURI></u:SetAVTransportURI>"
        #expect(
            DLNARendererTransportPolicy.parseTransportURIRequest(
                uriTag: "CurrentURI",
                metadataTag: "CurrentURIMetaData",
                from: qplayBody,
                fallbackTitle: "Stream"
            ) == .invalid(reason: "unsupported scheme 'qplay'")
        )
    }

    @Test("解析 DIDL-Lite 中的标题、歌手、专辑、封面、时长与无扩展名流格式（含外层 CDATA）")
    func parsesRichDIDLLiteMetadataAndCDATA() {
        let didl = """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">
        <item id="1" parentID="0" restricted="1">
        <dc:title>Space Mix &apos;98</dc:title>
        <upnp:artist>Modern Talking</upnp:artist>
        <upnp:album>Back for Good</upnp:album>
        <upnp:albumArtURI>https://y.gtimg.cn/music/photo_new/T002R500x500M000001.jpg</upnp:albumArtURI>
        <res protocolInfo="http-get:*:audio/flac:DLNA.ORG_OP=01" duration="0:04:47.000">https://aqqmusic.tc.qq.com/stream?id=100</res>
        </item>
        </DIDL-Lite>
        """
        let cdataSOAP = """
        <u:SetAVTransportURI xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
        <InstanceID>0</InstanceID>
        <CurrentURI><![CDATA[https://aqqmusic.tc.qq.com/stream?id=100]]></CurrentURI>
        <CurrentURIMetaData><![CDATA[\(didl)]]></CurrentURIMetaData>
        </u:SetAVTransportURI>
        """

        let result = DLNARendererTransportPolicy.parseTransportURIRequest(
            uriTag: "CurrentURI",
            metadataTag: "CurrentURIMetaData",
            from: cdataSOAP,
            fallbackTitle: "Stream"
        )
        guard case .load(let item) = result else {
            Issue.record("Expected .load, got \(result)")
            return
        }
        #expect(item.uri == "https://aqqmusic.tc.qq.com/stream?id=100")
        #expect(item.title == "Space Mix '98")
        #expect(item.artist == "Modern Talking")
        #expect(item.album == "Back for Good")
        #expect(item.artworkURI == "https://y.gtimg.cn/music/photo_new/T002R500x500M000001.jpg")
        #expect(item.duration == 287)
        #expect(item.fileFormat == .flac)
        #expect(!item.metadata.hasPrefix("<![CDATA["))
    }

    @Test("同一控制点在缓冲或播放中重发相同 URI 时保持幂等，暂停或曲终时允许重装")
    func duplicatePrepareIdempotency() {
        let uri = "https://aqqmusic.tc.qq.com/F000000aXkfW07fyXr.flac"
        #expect(
            DLNARendererTransportPolicy.shouldKeepActivePlaybackOnPrepare(
                isSameController: true,
                requestedURI: uri,
                currentPreparedURI: uri,
                hasPendingStart: false,
                isPlayerLoading: false,
                isPlayerPlaying: true,
                isAtTrackEnd: false,
                currentSongFilePath: uri
            )
        )
        #expect(
            !DLNARendererTransportPolicy.shouldKeepActivePlaybackOnPrepare(
                isSameController: true,
                requestedURI: uri,
                currentPreparedURI: uri,
                hasPendingStart: false,
                isPlayerLoading: false,
                isPlayerPlaying: false,
                isAtTrackEnd: true,
                currentSongFilePath: uri
            )
        )
    }

    @Test("DIDL res 属性提取采样率/位深/码率、稳定 SongID 生成与音频规格徽章格式化")
    func parsesResAudioAttributesAndFormatsAudioBadges() {
        let didl = """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/">
        <item id="1"><dc:title>Nocturne</dc:title>
        <res protocolInfo="http-get:*:audio/flac:*" sampleFrequency="96000" bitsPerSample="24" bitrate="345600">http://192.168.1.5:8200/1.flac</res>
        </item></DIDL-Lite>
        """
        let body = "<u:SetAVTransportURI><CurrentURI>http://192.168.1.5:8200/1.flac</CurrentURI><CurrentURIMetaData><![CDATA[\(didl)]]></CurrentURIMetaData></u:SetAVTransportURI>"
        guard case .load(let media) = DLNARendererTransportPolicy.parseTransportURIRequest(
            uriTag: "CurrentURI", metadataTag: "CurrentURIMetaData", from: body, fallbackTitle: "Stream"
        ) else {
            Issue.record("Expected .load")
            return
        }
        #expect(media.sampleRate == 96_000)
        #expect(media.bitDepth == 24)
        #expect(media.bitRateKbps == 2_765)

        let id1 = DLNARendererTransportPolicy.stableSongID(for: media, fallbackTitle: "Stream")
        let id2 = DLNARendererTransportPolicy.stableSongID(for: media, fallbackTitle: "Stream")
        #expect(id1 == id2)
        #expect(id1.hasPrefix("dlna:"))

        #expect(
            DLNARendererTransportPolicy.audioSpecBadgeText(
                format: .flac, audioCodec: .flac, sampleRate: 96_000, bitDepth: 24
            ) == "FLAC · 24-bit / 96 kHz"
        )
        #expect(
            DLNARendererTransportPolicy.audioSpecBadgeText(
                format: .dsf, audioCodec: nil, sampleRate: 2_822_400, bitDepth: 1
            ) == "DSD (DSF) · DSD64"
        )
    }

    @Test("DLNA track-end isolation reports STOPPED under Repeat All while preserving Repeat One and upcoming gapless")
    func trackEndIsolationAndHandoffKeepAlive() {
        #expect(DLNARendererTransportPolicy.trackEndAction(
            hasPrebufferedUpcomingDLNATrack: true,
            repeatMode: .all
        ) == .advanceToPreparedUpcoming)

        #expect(DLNARendererTransportPolicy.trackEndAction(
            hasPrebufferedUpcomingDLNATrack: false,
            repeatMode: .one
        ) == .replayCurrent)

        // Critical regression: local Repeat All must NOT trap DLNA receiver in non-STOPPED state.
        #expect(DLNARendererTransportPolicy.trackEndAction(
            hasPrebufferedUpcomingDLNATrack: false,
            repeatMode: .all
        ) == .stopAndReportToController)

        #expect(DLNARendererTransportPolicy.trackEndAction(
            hasPrebufferedUpcomingDLNATrack: false,
            repeatMode: .off
        ) == .stopAndReportToController)

        #expect(DLNARendererTransportPolicy.shouldMaintainReceiverKeepAlive(
            isRunning: true,
            keepAliveInBackground: false,
            isInTrackEndHandoffGrace: true,
            isPlaying: false,
            isCastingOutward: false
        ))
        #expect(!DLNARendererTransportPolicy.shouldMaintainReceiverKeepAlive(
            isRunning: true,
            keepAliveInBackground: false,
            isInTrackEndHandoffGrace: false,
            isPlaying: false,
            isCastingOutward: false
        ))
    }
}
