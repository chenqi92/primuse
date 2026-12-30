import Foundation
import Network
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class DLNAOpenHomeAndPrebufferTests: XCTestCase {
    private func listen(
        _ accept: @escaping @Sendable (NWConnection) -> Void
    ) async throws -> (NWListener, URL) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = accept
        listener.start(queue: .global())
        for _ in 0..<300 {
            if let port = listener.port, port.rawValue != 0 {
                return (listener, try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)")))
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        listener.cancel()
        throw URLError(.timedOut)
    }

    private func makeHiResWAVData(sampleRate: UInt32 = 96_000, bitDepth: UInt16 = 24, seconds: Int = 1) -> Data {
        let channels: UInt16 = 2
        let bytesPerSample = UInt32(bitDepth / 8)
        let blockAlign = channels * UInt16(bytesPerSample)
        let byteRate = sampleRate * UInt32(blockAlign)
        let pcmSize = Int(byteRate) * seconds
        var data = Data("RIFF".utf8)
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        appendLE(UInt32(36 + pcmSize))
        data.append(Data("WAVEfmt ".utf8))
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitDepth)
        data.append(Data("data".utf8))
        appendLE(UInt32(pcmSize))
        data.append(Data(repeating: 0, count: pcmSize))
        return data
    }

    private func postSOAP(
        baseURL: URL,
        path: String,
        serviceType: String,
        action: String,
        innerXML: String = "",
        session: URLSession
    ) async throws -> (Int, String) {
        var req = URLRequest(url: baseURL.appendingPathComponent(path), timeoutInterval: 5)
        req.httpMethod = "POST"
        req.setValue("\"\(serviceType)#\(action)\"", forHTTPHeaderField: "SOAPAction")
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        let envelope = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
        <s:Body>
        <u:\(action) xmlns:u="\(serviceType)">\(innerXML)</u:\(action)>
        </s:Body>
        </s:Envelope>
        """
        req.httpBody = Data(envelope.utf8)
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        return (code, String(data: data, encoding: .utf8) ?? "")
    }

    func testAVTransportPollingAcrossTrackEndAndSelectionOfNextURI() async throws {
        let player = AudioPlayerService(activateAudioSession: { _ in })
        let renderer = DLNARendererService(player: player)
        let (listener, baseURL) = try await listen { connection in
            Task { @MainActor in renderer.handleHTTPConnection(connection) }
        }
        let session = URLSession(configuration: .ephemeral)
        defer { listener.cancel(); session.invalidateAndCancel() }
        func query(_ action: String, _ arguments: String = "") async throws -> String {
            let (code, body) = try await postSOAP(
                baseURL: baseURL, path: "control/AVTransport",
                serviceType: "urn:schemas-upnp-org:service:AVTransport:1", action: action,
                innerXML: "<InstanceID>0</InstanceID>" + arguments, session: session
            )
            XCTAssertEqual(code, 200)
            return body
        }
        let first = baseURL.appendingPathComponent("one.flac")
        let next = baseURL.appendingPathComponent("two.flac")
        _ = try await query("SetAVTransportURI", "<CurrentURI>\(first)</CurrentURI><CurrentURIMetaData/>")
        let item = try XCTUnwrap(renderer.currentTransportItem)
        let song = renderer.makeDLNASong(from: item, fileSize: 0)
        player.currentSong = song
        player.queueEntries = [QueueEntry(song: song)]
        player.currentIndex = 0
        player.duration = 240.9
        player.currentTime = 232
        let paused = try await query("GetPositionInfo")
        XCTAssertTrue(paused.contains("<RelTime>00:03:52</RelTime>"))
        player.registerPlayIntent()
        player.isPlaying = true
        let ticket = player.beginAutomaticAdvanceTransport(itemID: song.id, reason: "receiver")
        await player.handleTrackEnd(advanceTicket: ticket, trigger: "final-buffer", transportIsActive: true)
        let state = try await query("GetTransportInfo")
        XCTAssertTrue(state.contains("<CurrentTransportState>STOPPED</CurrentTransportState>"))
        for _ in 0..<2 {
            let end = try await query("GetPositionInfo")
            XCTAssertTrue(end.contains("<TrackDuration>00:04:00</TrackDuration>"))
            XCTAssertTrue(end.contains("<RelTime>00:04:00</RelTime>"))
            XCTAssertTrue(end.contains("<AbsTime>00:04:00</AbsTime>"))
            XCTAssertTrue(end.contains("<TrackURI>\(first)</TrackURI>"))
        }
        XCTAssertEqual(player.currentTime, 0)
        player.duration = 0
        renderer.currentTransportItem?.duration = 211
        let fallback = try await query("GetPositionInfo")
        XCTAssertTrue(fallback.contains("<RelTime>00:03:31</RelTime>"))
        _ = try await query("SetAVTransportURI", "<CurrentURI>\(next)</CurrentURI><CurrentURIMetaData/>")
        let ready = try await query("GetPositionInfo")
        XCTAssertTrue(ready.contains("<TrackURI>\(next)</TrackURI>"))
        XCTAssertTrue(ready.contains("<RelTime>00:00:00</RelTime>"))
    }

    func testAVTransportDoesNotReportCompletionForStopsOrUnrelatedMedia() throws {
        let player = AudioPlayerService(activateAudioSession: { _ in })
        let renderer = DLNARendererService(player: player)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1/one.mp3"))
        let item = DLNARendererService.TransportItem(uri: url.absoluteString, metadata: "", title: "One", artist: nil, url: url)
        renderer.currentTransportItem = item
        player.currentSong = renderer.makeDLNASong(from: item, fileSize: 0)
        player.duration = 182
        player.stopAtTrackEnd(asAsked: true)
        XCTAssertEqual(renderer.reportedPosition(duration: 182), 0)
        player.stopAtTrackEnd()
        XCTAssertEqual(renderer.reportedPosition(duration: 0), 0)
        player.isLoading = true
        XCTAssertEqual(renderer.reportedPosition(duration: 182), 0)
        player.isLoading = false
        player.currentSong = Song(id: "two", title: "Two", fileFormat: .mp3, filePath: "http://127.0.0.1/two.mp3", sourceID: "dlna")
        XCTAssertEqual(renderer.reportedPosition(duration: 182), 0)
        player.currentSong = Song(id: "local", title: "Local", fileFormat: .mp3, filePath: url.absoluteString, sourceID: "local")
        XCTAssertEqual(renderer.reportedPosition(duration: 182), 0)
    }

    func testGENARestrictsFallbackAddressesToSubscriberAndPreservesOrder() {
        let callbacks = DLNARendererService.GENASubscription.callbackURLs(
            header: "<http://127.0.0.1:1111/a><http://127.0.0.2/b><http://user@127.0.0.1/x>" +
                "<http://127.0.0.1:1111/a><https://127.0.0.1/y><http://127.0.0.1:2222/c>",
            peer: "127.0.0.1"
        )
        XCTAssertEqual(callbacks.map(\.absoluteString), ["http://127.0.0.1:1111/a", "http://127.0.0.1:2222/c"])
    }

    func testGENAUsesAdvertisedBackupButNeverFollowsRedirect() async throws {
        let destination = try LocalCloudServer(response: .init(status: 200))
        defer { destination.stop() }
        let url = try await destination.start()
        let redirect = try LocalCloudServer(response: .init(status: 307, headers: ["Location": url.absoluteString]))
        defer { redirect.stop() }
        let redirectURL = try await redirect.start()
        let unavailable = try LocalCloudServer(response: .init(status: 503))
        defer { unavailable.stop() }
        let unavailableURL = try await unavailable.start()
        let sub = DLNARendererService.GENASubscription(
            sid: "uuid:fixture", service: "AVTransport",
            callbacks: [unavailableURL, redirectURL], expiresAt: Date().addingTimeInterval(60)
        )
        var results: [String] = []
        sub.notify(body: "<state/>", atEnd: true) { detail, _ in results.append(detail) }
        defer { withExtendedLifetime(sub) {} }
        try await waitUntil { results.count == 2 }
        XCTAssertTrue(results[0].contains("seq=0 end=true attempt=1 http=503"))
        XCTAssertTrue(results[1].contains("seq=0 end=true attempt=2 http=307"))
        XCTAssertEqual(destination.requestCount, 0)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw URLError(.timedOut)
    }

    @MainActor private final class EventReceiver {
        var requests: [String] = []
        var held: NWConnection?

        func accept(_ connection: NWConnection, buffer: Data = Data()) {
            if buffer.isEmpty { connection.start(queue: .main) }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, error in
                guard let data, error == nil else { connection.cancel(); return }
                Task { @MainActor in
                    let received = buffer + data
                    let raw = String(decoding: received, as: UTF8.self)
                    guard raw.contains("</e:propertyset>") else {
                        if done || received.count > 65536 { connection.cancel(); return }
                        self.accept(connection, buffer: received)
                        return
                    }
                    self.requests.append(raw)
                    switch self.requests.count {
                    case 1: self.held = connection
                    case 2: self.respond(connection, status: 503)
                    case 3: self.respond(connection, status: 200)
                    default: self.respond(connection, status: 412)
                    }
                }
            }
        }

        func respond(_ connection: NWConnection, status: Int) {
            let bytes = Data("HTTP/1.1 \(status) Fixture\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8)
            connection.send(content: bytes, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    func testGENAOrdersEventsRetriesTrackEndAndRetiresRejectedSubscription() async throws {
        let player = AudioPlayerService(activateAudioSession: { _ in })
        let renderer = DLNARendererService(player: player)
        let (listener, baseURL) = try await listen { connection in
            Task { @MainActor in renderer.handleHTTPConnection(connection) }
        }
        defer { listener.cancel() }
        let events = EventReceiver()
        let (callback, callbackURL) = try await listen { connection in
            Task { @MainActor in events.accept(connection) }
        }
        defer { events.held?.cancel(); callback.cancel() }
        let media = baseURL.appendingPathComponent("one.flac")
        let item = DLNARendererService.TransportItem(uri: media.absoluteString, metadata: "", title: "One", artist: nil, url: media)
        renderer.currentTransportItem = item
        player.currentSong = renderer.makeDLNASong(from: item, fileSize: 0)
        player.duration = 240
        player.isPlaying = true
        let url = baseURL.appendingPathComponent("event/AVTransport")
        var request = URLRequest(url: url, timeoutInterval: 3)
        request.httpMethod = "SUBSCRIBE"
        request.setValue("upnp:event", forHTTPHeaderField: "NT")
        request.setValue("<\(callbackURL)/events>", forHTTPHeaderField: "CALLBACK")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(for: request)
        let sid = try XCTUnwrap((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "SID"))
        try await waitUntil { events.held != nil }
        player.isPlaying = false
        renderer.notifyAllSubscribers()
        player.stopAtTrackEnd()
        renderer.notifyAllSubscribers()
        renderer.notifyAllSubscribers()
        events.respond(try XCTUnwrap(events.held), status: 200)
        try await waitUntil { renderer.recentEvents.contains { $0.detail.contains("attempt=2 http=200") } }
        XCTAssertEqual(events.requests.count, 3)
        let first = try XCTUnwrap(events.requests.first)
        XCTAssertTrue(first.hasPrefix("NOTIFY /events HTTP/1.1"))
        XCTAssertEqual(renderer.headerValue("sid", in: first), sid)
        XCTAssertEqual(renderer.headerValue("seq", in: first), "0")
        XCTAssertTrue(first.contains("TransportState val=&quot;PLAYING&quot;"))
        for event in events.requests.dropFirst() {
            XCTAssertEqual(renderer.headerValue("seq", in: event), "1")
            XCTAssertEqual(renderer.headerValue("sid", in: event), sid)
            XCTAssertTrue(event.contains("TransportState val=&quot;STOPPED&quot;"))
        }
        XCTAssertTrue(renderer.recentEvents.contains { $0.detail.contains("end=true attempt=1 http=503") })
        renderer.notifyAllSubscribers()
        player.isAtTrackEnd = false
        renderer.notifyAllSubscribers()
        try await waitUntil { renderer.recentEvents.contains { $0.detail.contains("http=412") } }
        XCTAssertEqual(events.requests.count, 4)
        var renew = URLRequest(url: url, timeoutInterval: 3)
        renew.httpMethod = "SUBSCRIBE"
        renew.setValue(sid, forHTTPHeaderField: "SID")
        let (_, expired) = try await session.data(for: renew)
        XCTAssertEqual((expired as? HTTPURLResponse)?.statusCode, 412)
    }

    func testOpenHomeServicesSCPDPlaylistSOAPAndGENAEvents() async throws {
        let player = AudioPlayerService(activateAudioSession: { _ in })
        let renderer = DLNARendererService(player: player)
        let (listener, baseURL) = try await listen { conn in
            Task { @MainActor in renderer.handleHTTPConnection(conn) }
        }
        defer {
            listener.cancel()
            DLNARendererPrebufferStore.shared.clearAll()
        }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // 1. Verify device.xml and all 5 OpenHome SCPDs
        let (devData, devResp) = try await session.data(from: baseURL.appendingPathComponent("device.xml"))
        XCTAssertEqual((devResp as? HTTPURLResponse)?.statusCode, 200)
        let devXML = try XCTUnwrap(String(data: devData, encoding: .utf8))
        XCTAssertTrue(devXML.contains("urn:av-openhome-org:service:Playlist:1"))
        XCTAssertTrue(devXML.contains("/OpenHome/Playlist.xml"))

        for scpd in ["Product", "Playlist", "Time", "Info", "Volume"] {
            let (_, r) = try await session.data(from: baseURL.appendingPathComponent("OpenHome/\(scpd).xml"))
            XCTAssertEqual((r as? HTTPURLResponse)?.statusCode, 200, "Missing OpenHome/\(scpd).xml")
        }

        // 2. Product:1 Attributes & SourceXml
        let (prodCode, prodBody) = try await postSOAP(
            baseURL: baseURL,
            path: "control/OpenHome/Product",
            serviceType: DLNAOpenHomeProtocol.productType,
            action: "Attributes",
            session: session
        )
        XCTAssertEqual(prodCode, 200)
        XCTAssertTrue(prodBody.contains("<Value>Info Time Volume</Value>"))

        // 3. Playlist:1 Insert two Hi-Res tracks, verify IdArray and ReadList
        let didl1 = """
        &lt;DIDL-Lite xmlns=&quot;urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/&quot; xmlns:dc=&quot;http://purl.org/dc/elements/1.1/&quot; xmlns:upnp=&quot;urn:schemas-upnp-org:metadata-1-0/upnp/&quot;&gt;&lt;item id=&quot;1&quot;&gt;&lt;dc:title&gt;Prelude&lt;/dc:title&gt;&lt;upnp:artist&gt;J. S. Muster&lt;/upnp:artist&gt;&lt;res protocolInfo=&quot;http-get:*:audio/flac:*&quot; sampleFrequency=&quot;96000&quot; bitsPerSample=&quot;24&quot; duration=&quot;0:03:12&quot;&gt;http://127.0.0.1:59999/1.flac&lt;/res&gt;&lt;/item&gt;&lt;/DIDL-Lite&gt;
        """
        let (ins1Code, ins1Body) = try await postSOAP(
            baseURL: baseURL,
            path: "control/OpenHome/Playlist",
            serviceType: DLNAOpenHomeProtocol.playlistType,
            action: "Insert",
            innerXML: "<AfterId>0</AfterId><Uri>http://127.0.0.1:59999/1.flac</Uri><Metadata>\(didl1)</Metadata>",
            session: session
        )
        XCTAssertEqual(ins1Code, 200)
        XCTAssertTrue(ins1Body.contains("<NewId>1</NewId>"))

        let (ins2Code, ins2Body) = try await postSOAP(
            baseURL: baseURL,
            path: "control/OpenHome/Playlist",
            serviceType: DLNAOpenHomeProtocol.playlistType,
            action: "Insert",
            innerXML: "<AfterId>1</AfterId><Uri>http://127.0.0.1:59999/2.flac</Uri><Metadata></Metadata>",
            session: session
        )
        XCTAssertEqual(ins2Code, 200)
        XCTAssertTrue(ins2Body.contains("<NewId>2</NewId>"))
        XCTAssertEqual(renderer.openHomeQueueCount, 2)

        let (arrCode, arrBody) = try await postSOAP(
            baseURL: baseURL,
            path: "control/OpenHome/Playlist",
            serviceType: DLNAOpenHomeProtocol.playlistType,
            action: "IdArray",
            session: session
        )
        XCTAssertEqual(arrCode, 200)
        let expectedBase64 = Data([0, 0, 0, 1, 0, 0, 0, 2]).base64EncodedString()
        XCTAssertTrue(arrBody.contains("<Array>\(expectedBase64)</Array>"))

        let (readListCode, readListBody) = try await postSOAP(
            baseURL: baseURL,
            path: "control/OpenHome/Playlist",
            serviceType: DLNAOpenHomeProtocol.playlistType,
            action: "ReadList",
            innerXML: "<IdList>1 2</IdList>",
            session: session
        )
        XCTAssertEqual(readListCode, 200)
        XCTAssertTrue(readListBody.contains("Prelude"))

        // 4. Info:1 Details reflects 24-bit / 96 kHz lossless FLAC
        let (detCode, detBody) = try await postSOAP(
            baseURL: baseURL,
            path: "control/OpenHome/Info",
            serviceType: DLNAOpenHomeProtocol.infoType,
            action: "Details",
            session: session
        )
        XCTAssertEqual(detCode, 200)
        XCTAssertTrue(detBody.contains("<SampleRate>96000</SampleRate>"))
        XCTAssertTrue(detBody.contains("<BitDepth>24</BitDepth>"))
        XCTAssertTrue(detBody.contains("<Lossless>true</Lossless>"))
        XCTAssertTrue(detBody.contains("<CodecName>FLAC</CodecName>"))

        // 5. GENA flat propertyset events for OpenHome services
        let ohPlaylistEvent = try XCTUnwrap(renderer.makeEventBody(for: "OHPlaylist"))
        XCTAssertTrue(ohPlaylistEvent.contains("<IdArray>\(expectedBase64)</IdArray>"))
        XCTAssertTrue(ohPlaylistEvent.contains("<TransportState>Stopped</TransportState>"))

        let ohInfoEvent = try XCTUnwrap(renderer.makeEventBody(for: "OHInfo"))
        XCTAssertTrue(ohInfoEvent.contains("<SampleRate>96000</SampleRate>"))

        // 6. DeleteAll clears queue and stops any lingering UPnP DLNA stream while leaving local playback safe
        player.currentSong = Song(
            id: "dlna:legacy-upnp",
            title: "Legacy UPnP",
            fileFormat: .wav,
            filePath: "http://127.0.0.1:59999/legacy.wav",
            sourceID: "dlna"
        )
        let (delCode, _) = try await postSOAP(
            baseURL: baseURL,
            path: "control/OpenHome/Playlist",
            serviceType: DLNAOpenHomeProtocol.playlistType,
            action: "DeleteAll",
            session: session
        )
        XCTAssertEqual(delCode, 200)
        XCTAssertEqual(renderer.openHomeQueueCount, 0)
        XCTAssertNil(player.currentSong)
    }

    func testPrebufferStoreProbes24Bit96kHzWAVAndSyncsUpcomingGaplessQueue() async throws {
        let wavBytes = makeHiResWAVData(sampleRate: 96_000, bitDepth: 24, seconds: 1)
        let (mediaServer, mediaBaseURL) = try await listen { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                let reqText = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let isRange = reqText.localizedCaseInsensitiveContains("Range: bytes=0-")
                let slice: Data
                let header: String
                if isRange {
                    let end = min(wavBytes.count, 65_536) - 1
                    slice = wavBytes.prefix(end + 1)
                    header = "HTTP/1.1 206 Partial Content\r\nContent-Type: audio/wav\r\nAccept-Ranges: bytes\r\nContent-Range: bytes 0-\(end)/\(wavBytes.count)\r\nContent-Length: \(slice.count)\r\nConnection: close\r\n\r\n"
                } else {
                    slice = wavBytes
                    header = "HTTP/1.1 200 OK\r\nContent-Type: audio/wav\r\nContent-Length: \(slice.count)\r\nConnection: close\r\n\r\n"
                }
                connection.send(content: Data(header.utf8) + slice, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
        defer {
            mediaServer.cancel()
            DLNARendererPrebufferStore.shared.clearAll()
        }

        let trackURL = mediaBaseURL.appendingPathComponent("hires.wav")
        let trustDomain = try XCTUnwrap(TrustedHTTPTransport.trustTarget(for: trackURL))
        SSLTrustStore.shared.allowInsecureHTTP(domain: trustDomain)
        defer { SSLTrustStore.shared.disallowInsecureHTTP(domain: trustDomain) }

        let store = DLNARendererPrebufferStore.shared
        let probe = try await store.probeMedia(url: trackURL)
        XCTAssertTrue(probe.supportsRange)
        XCTAssertEqual(probe.fileSize, Int64(wavBytes.count))
        XCTAssertEqual(probe.audioInfo?.format, .wav)
        XCTAssertEqual(probe.audioInfo?.sampleRate, 96_000)
        XCTAssertEqual(probe.audioInfo?.bitDepth, 24)

        let item = DLNARendererMediaItem(
            uri: trackURL.absoluteString,
            url: trackURL,
            metadata: "",
            title: "Hi-Res Test",
            artist: "Test Artist"
        )
        let rawPrebuffered = try await store.prebufferCompleteFile(for: item)
        let prebuffered = try XCTUnwrap(rawPrebuffered)
        XCTAssertTrue(FileManager.default.fileExists(atPath: prebuffered.fileURL.path))
        XCTAssertEqual(store.localFileURL(forURI: item.uri), prebuffered.fileURL)

        let player = AudioPlayerService(activateAudioSession: { _ in })
        let currentMedia = DLNARendererMediaItem(
            uri: "http://127.0.0.1/current.wav",
            url: URL(string: "http://127.0.0.1/current.wav")!,
            metadata: "",
            title: "Current"
        )
        let currentSong = Song(
            id: DLNARendererTransportPolicy.stableSongID(for: currentMedia, fallbackTitle: "Stream"),
            title: "Current",
            fileFormat: .wav,
            filePath: "http://127.0.0.1/current.wav",
            sourceID: "dlna"
        )
        let upcomingSong = Song(
            id: DLNARendererTransportPolicy.stableSongID(for: item, fallbackTitle: "Stream"),
            title: item.title,
            fileFormat: .wav,
            filePath: item.uri,
            sourceID: "dlna",
            sampleRate: 96_000,
            bitDepth: 24
        )
        player.currentSong = currentSong
        player.queueEntries = [QueueEntry(song: currentSong)]
        player.currentIndex = 0
        player.syncDLNARendererUpcomingQueue([upcomingSong])
        XCTAssertEqual(player.queue.map(\.id), [currentSong.id, upcomingSong.id])
        let resolved = try await player.resolvedURL(for: upcomingSong)
        XCTAssertEqual(resolved, prebuffered.fileURL)

        player.applyDLNAResolvedArtwork("cover-ref.jpg", toSongID: currentSong.id)
        XCTAssertEqual(player.currentSong?.coverArtFileName, "cover-ref.jpg")
        XCTAssertEqual(player.queue.first?.coverArtFileName, "cover-ref.jpg")

        store.clearAll()
        XCTAssertNil(store.localFileURL(forURI: item.uri))
    }

    func testDLNAReceiverTrebleRollOffIsolatesLocalPlaybackAndExposesSignalPath() {
        let suiteName = "primuse.tests.dlna.rolloff.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let player = AudioPlayerService(activateAudioSession: { _ in })
        let renderer = DLNARendererService(player: player)
        let dlnaSong = Song(
            id: "dlna:test96k",
            title: "Prelude",
            fileFormat: .flac,
            filePath: "http://127.0.0.1:49199/prelude.flac",
            sourceID: "dlna",
            sampleRate: 96_000,
            bitDepth: 24,
            audioCodec: .flac
        )
        player.currentSong = dlnaSong
        player.applyDLNAReceiverTrebleRollOff(.gentle, defaults: defaults)
        XCTAssertEqual(player.audioEngine.directTrebleRollOff, .gentle)
        XCTAssertEqual(player.equalizerService.dlnaTrebleRollOff, .gentle)

        let path = player.makeDLNAReceiverSignalPathSnapshot(
            transportProtocol: renderer.activeProtocolBadge,
            fallbackMedia: nil,
            defaults: defaults
        )
        XCTAssertEqual(path.transportProtocol, "UPnP")
        XCTAssertEqual(path.sourceSpecText, "FLAC · 24-bit / 96 kHz")
        XCTAssertTrue(path.isSourceLossless)

        // Switching to a local non-DLNA song clears active engine roll-off while preserving user preference
        let localSong = Song(
            id: "local:1",
            title: "Local Track",
            fileFormat: .flac,
            filePath: "/Music/local.flac",
            sourceID: "local"
        )
        player.currentSong = localSong
        player.syncDLNAReceiverToneFilter(forDLNA: false, defaults: defaults)
        XCTAssertEqual(player.audioEngine.directTrebleRollOff, .off)
        XCTAssertEqual(player.equalizerService.dlnaTrebleRollOff, .off)
        XCTAssertEqual(AudioPlayerService.persistedDLNAReceiverTrebleRollOff(defaults: defaults), .gentle)
    }
}
