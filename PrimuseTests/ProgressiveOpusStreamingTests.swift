import AVFoundation
import Foundation
import Network
import PrimuseKit
import SFBAudioEngine
import XCTest
@testable import Primuse

final class ProgressiveOpusStreamingTests: XCTestCase {

    private func makeFixtureDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("primuse-opus-stream-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// 生成真实多页 Ogg Opus 转码样本(48 kHz 双声道正弦波)，模拟 Subsonic / Navidrome `format=opus` 输出。
    private static func encodedOggOpus(
        seconds: Double, bitRateKbps: Int = 160, amplitude: Double = 0.2
    ) throws -> (bytes: Data, frames48kHz: Int) {
        let sampleRate = 48_000.0
        let totalFrames = Int((seconds * sampleRate).rounded())
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fixture-\(UUID().uuidString).opus")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let encoder = try SFBAudioEngine.AudioEncoder(url: tempURL, encoderName: .oggOpus)
        encoder.settings = [.opusBitrate: bitRateKbps]
        let pcmFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        try encoder.setSourceFormat(pcmFormat)
        try encoder.openReturningError()

        let chunkCapacity = 4_096
        var generated = 0
        while generated < totalFrames {
            let count = min(chunkCapacity, totalFrames - generated)
            let buffer = try XCTUnwrap(
                AVAudioPCMBuffer(pcmFormat: encoder.processingFormat, frameCapacity: AVAudioFrameCount(count))
            )
            buffer.frameLength = AVAudioFrameCount(count)
            if let channels = buffer.floatChannelData {
                for index in 0..<count {
                    let phase = 2.0 * Double.pi * 440.0 * Double(generated + index) / sampleRate
                    let sample = Float(sin(phase) * amplitude)
                    for channel in 0..<Int(encoder.processingFormat.channelCount) {
                        channels[channel][index] = sample
                    }
                }
            }
            try encoder.encode(from: buffer)
            generated += count
        }
        try encoder.finish()
        try encoder.close()
        return (try Data(contentsOf: tempURL), totalFrames)
    }

    func testLocalOpusCancelledAsSoonAsItOpensProducesNoAudio() async throws {
        let directory = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("superseded.opus")
        try Self.encodedOggOpus(seconds: 1).bytes.write(to: file)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let stream = NativeAudioDecoder().decode(
            from: file, outputFormat: format, dsdMode: .pcm, onResolveSourceLength: nil,
            onLocalDecoderOpened: { close in close() }
        )
        do {
            for try await _ in stream { XCTFail("A superseded track delivered audio") }
            XCTFail("Closing before the first read should cancel decoding")
        } catch is CancellationError {}
    }

    func testLocalOpusSwitchDuringDirectReadAndResamplingKeepsNextTrackIntact() async throws {
        let directory = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (opus, frames) = try Self.encodedOggOpus(seconds: 4)
        let file = directory.appendingPathComponent("playing.opus")
        try opus.write(to: file)
        let probe = try SFBAudioEngine.AudioDecoder(url: file)
        try probe.open()
        let direct = probe.processingFormat
        try probe.close()
        let resampled = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let decoder = NativeAudioDecoder()
        for format in [direct, resampled] {
            let (handlers, opened) = AsyncStream<@Sendable () -> Void>.makeStream()
            var track = decoder.decode(
                from: file, outputFormat: format, dsdMode: .pcm, onResolveSourceLength: nil,
                onLocalDecoderOpened: { close in
                    opened.yield(close)
                    opened.finish()
                }
            ).makeAsyncIterator()
            let first = try await track.next()
            XCTAssertGreaterThan(try XCTUnwrap(first).frameLength, 0)
            var callbacks = handlers.makeAsyncIterator()
            let handler = await callbacks.next()
            let close = try XCTUnwrap(handler)
            close()

            // Drain queued buffers so a producer waiting on backpressure resumes after close.
            do {
                while try await track.next() != nil {}
                XCTFail("Switching tracks should cancel the old decoder")
            } catch is CancellationError {}

            var next = decoder.decode(from: file, outputFormat: direct).makeAsyncIterator()
            let nextBuffer = try await next.next()
            var decoded = Int(try XCTUnwrap(nextBuffer).frameLength)
            close()
            while let buffer = try await next.next() { decoded += Int(buffer.frameLength) }
            XCTAssertEqual(decoded, frames, accuracy: 64)
        }
    }

    @MainActor
    func testPauseResumeNextAndPreviousDuringOpusPlayback() async throws {
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "opus-transport-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.prewarmQueueCount = 0
        settings.gaplessEnabled = false
        settings.crossfadeEnabled = false
        settings.skipLeadingSilenceEnabled = false
        settings.skipTrailingSilenceEnabled = false
        let player = AudioPlayerService(
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: root.appendingPathComponent("session.json")),
            mediaRemote: TestMediaRemoteClient()
        )
        defer { player.stop() }
        let data = try Self.encodedOggOpus(seconds: 12, amplitude: 0).bytes
        let songs = try ["First", "Second"].map { title in
            let file = root.appendingPathComponent(title + ".opus")
            try data.write(to: file)
            return Song(id: UUID().uuidString, title: title, duration: 12, fileFormat: .opus,
                        filePath: file.path, sourceID: suite)
        }
        func waitForPlayback(_ song: Song) async throws {
            let deadline = ContinuousClock.now + .seconds(8)
            while ContinuousClock.now < deadline {
                if player.currentSong?.id == song.id, player.isPlaying,
                   player.audioEngine.isActuallyPlaying, player.currentTime > 0.1 { return }
                if player.lastPlaybackError != nil { break }
                try await Task.sleep(for: .milliseconds(40))
            }
            XCTFail(player.lastPlaybackError ?? "Playback did not start for " + song.title)
            throw CancellationError()
        }
        player.setQueue(songs)
        player.shuffleEnabled = false
        await player.play(song: songs[0])
        try await waitForPlayback(songs[0])
        player.togglePlayPause()
        XCTAssertFalse(player.isPlaying)
        player.togglePlayPause()
        try await waitForPlayback(songs[0])
        let advanced = await player.next()
        XCTAssertTrue(advanced)
        try await waitForPlayback(songs[1])
        let returned = await player.previous(restartsCurrentFirst: false)
        XCTAssertTrue(returned)
        try await waitForPlayback(songs[0])
    }

    func testOnDemandStreamWaitsForFirstAudioBytesWithoutReopening() async throws {
        let (opus, frames) = try Self.encodedOggOpus(seconds: 2)
        let server = try ProgressiveOpusHTTPServer(
            status: 200, headers: ["Content-Type": "audio/ogg"], head: Data(), tail: opus
        )
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent("rest/stream.view")
        let release = Task {
            while server.requestCount == 0 { try await Task.sleep(for: .milliseconds(20)) }
            try await Task.sleep(for: .milliseconds(5_200))
            server.releaseTail()
        }
        defer { release.cancel() }
        let output = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        var decoded = 0
        for try await buffer in StreamingDownloadDecoder().decode(
            from: url, outputFormat: output, fileExtension: "opus",
            allowsProgressiveDecoding: true, isOnDemandStream: true, expectedDuration: 2
        ) {
            decoded += Int(buffer.frameLength)
        }
        XCTAssertEqual(decoded, frames, accuracy: 64)
        XCTAssertEqual(server.requestCount, 1)
    }

    func testOnDemandStreamRetriesBusyOriginBeforeProgressiveAndCompleteDownload() async throws {
        let (opus, frames) = try Self.encodedOggOpus(seconds: 2)
        let output = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        for progressive in [false, true] {
            let server = try ProgressiveOpusHTTPServer(
                status: 200, headers: ["Content-Type": "audio/ogg"],
                head: opus.prefix(8_192), tail: opus.dropFirst(8_192), firstStatus: 503
            )
            defer { server.stop() }
            server.releaseTail()
            let url = try await server.start().appendingPathComponent("rest/stream.view")
            let control = StreamingDownloadSessionControl()
            var decoded = 0
            for try await buffer in StreamingDownloadDecoder().decode(
                from: url, outputFormat: output, fileExtension: "opus",
                maximumDownloadBytes: opus.count, sessionControl: control,
                allowsProgressiveDecoding: progressive, isOnDemandStream: true, expectedDuration: 2
            ) {
                decoded += Int(buffer.frameLength)
            }
            await control.waitForTermination()
            XCTAssertEqual(decoded, frames, accuracy: 64)
            XCTAssertEqual(server.requestCount, 2)
        }
    }

    func testProgressiveOpusStartsBeforeTranscodeEndsAndMatchesExactDuration() async throws {
        let (opus, expected48kFrames) = try Self.encodedOggOpus(seconds: 12, bitRateKbps: 160)
        let headLength = min(opus.count - 4_096, max(48 * 1_024, opus.count / 2))
        let server = try ProgressiveOpusHTTPServer(
            status: 200,
            headers: ["Content-Type": "audio/ogg"],
            head: opus.prefix(headLength),
            tail: opus.dropFirst(headLength)
        )
        defer { server.stop() }

        let url = try await server.start()
            .appendingPathComponent("rest/stream.view")
        let directory = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cacheURL = directory.appendingPathComponent("track-320.opus")
        let outputFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let control = StreamingDownloadSessionControl()
        var iterator = StreamingDownloadDecoder().decode(
            from: url,
            outputFormat: outputFormat,
            cacheFileURL: cacheURL,
            fileExtension: "opus",
            sessionControl: control,
            removesDestinationOnDecodeFailure: true,
            allowsProgressiveDecoding: true,
            expectedDuration: 12
        ).makeAsyncIterator()

        let first = try await iterator.next()
        let firstBuffer = try XCTUnwrap(first)
        XCTAssertFalse(server.tailSent, "Opus transcode must start playing before the server finishes the whole track")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path), "Partial Opus file must not enter transcode cache")
        XCTAssertEqual(firstBuffer.format.sampleRate, 48_000)
        XCTAssertEqual(firstBuffer.format.channelCount, 2)

        server.releaseTail()
        var totalFrames = Int(firstBuffer.frameLength)
        var maxPeak: Float = 0
        let inspectPeak = { (buffer: AVAudioPCMBuffer) in
            guard let ch0 = buffer.floatChannelData?[0] else { return }
            for i in 0..<Int(buffer.frameLength) {
                maxPeak = max(maxPeak, abs(ch0[i]))
            }
        }
        inspectPeak(firstBuffer)
        while let buffer = try await iterator.next() {
            totalFrames += Int(buffer.frameLength)
            inspectPeak(buffer)
        }
        await control.waitForTermination()

        XCTAssertEqual(totalFrames, expected48kFrames, accuracy: 64)
        XCTAssertGreaterThan(maxPeak, 0.1)
        XCTAssertEqual(try Data(contentsOf: cacheURL), opus)
        XCTAssertEqual(server.requestCount, 1)
    }

    func testProgressiveOpusResamplesTo44100HzAndPlaysReceivedPrefixBeforeBreakOff() async throws {
        let (opus, _) = try Self.encodedOggOpus(seconds: 12, bitRateKbps: 160)
        let headLength = min(opus.count - 4_096, max(48 * 1_024, opus.count / 2))
        let server = try ProgressiveOpusHTTPServer(
            status: 200,
            headers: ["Content-Type": "audio/opus"],
            head: opus.prefix(headLength),
            tail: opus.dropFirst(headLength)
        )
        defer { server.stop() }

        let url = try await server.start().appendingPathComponent("rest/stream.view")
        let directory = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cacheURL = directory.appendingPathComponent("partial.opus")
        let outputFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let control = StreamingDownloadSessionControl()
        var iterator = StreamingDownloadDecoder().decode(
            from: url,
            outputFormat: outputFormat,
            cacheFileURL: cacheURL,
            fileExtension: "opus",
            sessionControl: control,
            removesDestinationOnDecodeFailure: true,
            allowsProgressiveDecoding: true,
            expectedDuration: 12
        ).makeAsyncIterator()

        let first = try await iterator.next()
        let firstBuffer = try XCTUnwrap(first)
        XCTAssertEqual(firstBuffer.format.sampleRate, 44_100)
        var frames = Int(firstBuffer.frameLength)
        server.abortTail()

        var failed = false
        do {
            while let buffer = try await iterator.next() {
                frames += Int(buffer.frameLength)
            }
        } catch {
            failed = true
        }
        await control.waitForTermination()
        XCTAssertTrue(failed, "Interrupted Opus transcode must report failure after draining received pages")
        XCTAssertGreaterThan(frames, 44_100 * 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))
    }

    func testProgressiveOpusRejectsHTTP200JSONErrorBodyWithoutCaching() async throws {
        let errorJSON = Data("{\"subsonic-response\":{\"status\":\"failed\",\"error\":{\"code\":70}}}".utf8)
        let server = try ProgressiveOpusHTTPServer(
            status: 200,
            headers: ["Content-Type": "application/json"],
            head: errorJSON,
            tail: Data()
        )
        server.releaseTail()
        defer { server.stop() }

        let url = try await server.start().appendingPathComponent("rest/stream.view")
        let directory = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cacheURL = directory.appendingPathComponent("bad.opus")
        let outputFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let control = StreamingDownloadSessionControl()

        do {
            for try await _ in StreamingDownloadDecoder().decode(
                from: url,
                outputFormat: outputFormat,
                cacheFileURL: cacheURL,
                fileExtension: "opus",
                sessionControl: control,
                removesDestinationOnDecodeFailure: true,
                allowsProgressiveDecoding: true,
                expectedDuration: 12
            ) {
                XCTFail("JSON error body must never produce PCM")
            }
            XCTFail("Expected transcoded payload rejection")
        } catch {
            // Expected rejection
        }
        await control.waitForTermination()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))
    }

    func testProgressiveDecoderRejectsLinearPCMPayloadWithoutCrashingAndFallsBackToWholeFileDecode() async throws {
        // REQ-272 regression: WAV/LinearPCM bytes served under a `.mp3` stream URL previously passed
        // an uncompressed `AVAudioFormat` to `AVAudioCompressedBuffer`, throwing an uncaught ObjC
        // `NSInvalidArgumentException` (`SIGABRT`). Verify both direct frame decoder rejection and
        // `StreamingDownloadDecoder` whole-file fallback.
        let sampleRate: UInt32 = 44_100
        let channels: UInt16 = 2
        let frameCount = Int(sampleRate) // 1.0 s
        let dataBytes = UInt32(frameCount * Int(channels) * 2)
        var wav = Data()
        func appendU32(_ v: UInt32) { var le = v.littleEndian; wav.append(Data(bytes: &le, count: 4)) }
        func appendU16(_ v: UInt16) { var le = v.littleEndian; wav.append(Data(bytes: &le, count: 2)) }
        wav.append(contentsOf: "RIFF".utf8)
        appendU32(36 + dataBytes)
        wav.append(contentsOf: "WAVEfmt ".utf8)
        appendU32(16)
        appendU16(1) // Linear PCM
        appendU16(channels)
        appendU32(sampleRate)
        appendU32(sampleRate * UInt32(channels) * 2)
        appendU16(channels * 2)
        appendU16(16)
        wav.append(contentsOf: "data".utf8)
        appendU32(dataBytes)
        var samples = [Int16](repeating: 0, count: frameCount * Int(channels))
        for frame in 0..<frameCount {
            let s = Int16(sin(2.0 * Double.pi * 440.0 * Double(frame) / Double(sampleRate)) * 6_000.0)
            samples[frame * 2] = s
            samples[frame * 2 + 1] = s
        }
        samples.withUnsafeBytes { wav.append(contentsOf: $0) }

        let pcmFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        XCTAssertFalse(
            ProgressiveAudioFrameDecoder.supportsCompressedPacketBuffer(pcmFormat.streamDescription.pointee, format: pcmFormat),
            "Linear PCM format must never be passed to AVAudioCompressedBuffer"
        )

        let frameDecoder = try ProgressiveAudioFrameDecoder(outputFormat: pcmFormat, fileExtension: "mp3")
        XCTAssertThrowsError(try frameDecoder.decode(wav))

        let split = wav.count / 2
        let server = try ProgressiveOpusHTTPServer(
            status: 200,
            headers: ["Content-Type": "audio/mpeg"],
            head: wav.prefix(split),
            tail: wav.dropFirst(split)
        )
        defer { server.stop() }
        server.releaseTail()

        let url = try await server.start().appendingPathComponent("disguised.mp3")
        let directory = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cacheURL = directory.appendingPathComponent("disguised.mp3")
        let control = StreamingDownloadSessionControl()
        var totalDecodedFrames: AVAudioFrameCount = 0
        for try await buffer in StreamingDownloadDecoder().decode(
            from: url,
            outputFormat: pcmFormat,
            cacheFileURL: cacheURL,
            fileExtension: "mp3",
            sessionControl: control,
            allowsProgressiveDecoding: true
        ) {
            totalDecodedFrames += buffer.frameLength
        }
        await control.waitForTermination()
        XCTAssertEqual(Int(totalDecodedFrames), frameCount, accuracy: 512)
    }

    /// 切歌可能抢在请求发出之前。没有守卫时会拿已作废的会话建任务, 抛出的 Objective-C 异常直接结束测试进程。
    func testSkippingBeforeTheRequestOpensEndsAsCancellationInsteadOfUsingTheClosedSession() async throws {
        let server = try ProgressiveOpusHTTPServer(status: 200, headers: ["Content-Type": "audio/ogg"], head: Data(), tail: Data())
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent("rest/stream.view")
        let directory = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))

        for progressive in [true, false] {
            let control = StreamingDownloadSessionControl()
            control.cancel()
            do {
                for try await _ in StreamingDownloadDecoder().decode(
                    from: url,
                    outputFormat: outputFormat,
                    cacheFileURL: directory.appendingPathComponent("skipped.opus"),
                    fileExtension: "opus",
                    sessionControl: control,
                    allowsProgressiveDecoding: progressive
                ) { XCTFail("A skipped track must not produce audio") }
                XCTFail("A skipped track must end as a cancellation")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
            await control.waitForTermination()
        }

        let control = StreamingDownloadSessionControl()
        control.cancel()
        do {
            _ = try await StreamingDownloadDecoder.materializeCompleteFile(
                from: url,
                to: directory.appendingPathComponent("prefetched.opus"),
                maximumDownloadBytes: nil,
                sourceID: nil,
                streamEpoch: nil,
                control: control
            )
            XCTFail("A dropped prefetch must end as a cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(server.requestCount, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }
}

private final class ProgressiveOpusHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ProgressiveOpusHTTPServer")
    private let lock = NSLock()
    private let status: Int
    private let firstStatus: Int?
    private let headers: [String: String]
    private let head: Data
    private let tail: Data
    private var connections: [NWConnection] = []
    private var waiting: [NWConnection] = []
    private var released = false
    private var aborted = false
    private var requests = 0
    private var sentTail = false

    var requestCount: Int { lock.withLock { requests } }
    var tailSent: Bool { lock.withLock { sentTail } }

    init(status: Int, headers: [String: String], head: Data, tail: Data, firstStatus: Int? = nil) throws {
        self.status = status
        self.firstStatus = firstStatus
        self.headers = headers
        self.head = head
        self.tail = tail
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.lock.withLock { self.connections.append(connection) }
            connection.start(queue: self.queue)
            self.receiveRequest(connection, buffered: Data())
        }
    }

    func start() async throws -> URL {
        listener.start(queue: queue)
        for _ in 0..<500 {
            if let port = listener.port, port.rawValue != 0 {
                return URL(string: "http://127.0.0.1:\(port.rawValue)/")!
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw URLError(.timedOut)
    }

    func stop() {
        listener.cancel()
        lock.withLock { connections }.forEach { $0.cancel() }
    }

    func releaseTail() {
        let ready: [NWConnection] = lock.withLock {
            released = true
            defer { waiting.removeAll() }
            return waiting
        }
        ready.forEach(sendTail)
    }

    func abortTail() {
        let ready: [NWConnection] = lock.withLock {
            aborted = true
            defer { waiting.removeAll() }
            return waiting
        }
        ready.forEach { $0.forceCancel() }
    }

    private func receiveRequest(_ connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self, error == nil else { connection.cancel(); return }
            var input = buffered
            input.append(data ?? Data())
            guard input.range(of: Data("\r\n\r\n".utf8)) != nil else {
                if complete || input.count >= 65_536 { connection.cancel() }
                else { self.receiveRequest(connection, buffered: input) }
                return
            }
            self.lock.withLock { self.requests += 1 }
            self.respond(connection)
        }
    }

    private func respond(_ connection: NWConnection) {
        let status = requestCount == 1 ? (firstStatus ?? self.status) : self.status
        let succeeds = (200...299).contains(status)
        var text = "HTTP/1.1 \(status) Fixture\r\nConnection: close\r\n"
        text += succeeds ? "Transfer-Encoding: chunked\r\n" : "Content-Length: 0\r\n"
        for (key, value) in headers { text += "\(key): \(value)\r\n" }
        var output = Data((text + "\r\n").utf8)
        guard succeeds else {
            connection.send(content: output, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        output.append(Self.chunked(head))
        connection.send(content: output, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            enum Next { case wait, sendTail, abort }
            let next: Next = self.lock.withLock {
                if self.aborted { return .abort }
                if self.released { return .sendTail }
                self.waiting.append(connection)
                return .wait
            }
            switch next {
            case .wait: break
            case .sendTail: self.sendTail(connection)
            case .abort: connection.forceCancel()
            }
        })
    }

    private func sendTail(_ connection: NWConnection) {
        lock.withLock { sentTail = true }
        var output = Self.chunked(tail)
        output.append(Data("0\r\n\r\n".utf8))
        connection.send(content: output, completion: .contentProcessed { _ in connection.cancel() })
    }

    private static func chunked(_ data: Data) -> Data {
        var output = Data()
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = min(offset + 16 * 1_024, data.endIndex)
            output.append(Data(String(end - offset, radix: 16).utf8))
            output.append(Data("\r\n".utf8))
            output.append(data[offset..<end])
            output.append(Data("\r\n".utf8))
            offset = end
        }
        return output
    }
}
