import AVFoundation
import XCTest
import PrimuseKit
@testable import Primuse

final class OfflineAudioCompactorTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OfflineAudioCompactorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testLosslessSourceBecomesSmallerAACWithTheSameLength() async throws {
        let wav = try OfflineAudioFixture.writeWAV(
            to: directory.appendingPathComponent("hires.wav"),
            seconds: 12,
            sampleRate: 96_000,
            channels: 2
        )
        let originalSize = try OfflineAudioFixture.byteCount(of: wav)

        let output = try await OfflineAudioCompactor.encode(
            original: wav,
            originalByteCount: originalSize,
            targetKbps: 192,
            expectedDuration: 12
        )
        defer { try? FileManager.default.removeItem(at: output.url) }

        XCTAssertEqual(output.url.pathExtension, "m4a")
        XCTAssertLessThan(output.byteCount, originalSize / 4)
        XCTAssertEqual(output.encodedBitRate, 192_000)
        XCTAssertEqual(output.record, OfflineCompactArtifactRecord(originalByteCount: originalSize, bitRateKbps: 192))
        let encoded = try AVAudioFile(forReading: output.url)
        XCTAssertEqual(encoded.fileFormat.sampleRate, 48_000)
        XCTAssertEqual(encoded.fileFormat.channelCount, 2)
        XCTAssertEqual(Double(encoded.length) / encoded.fileFormat.sampleRate, 12, accuracy: 0.05)
    }

    func testMP3AndOpusCopiesDecodeCompletelyAndKeepTheirFormatInDownloads() async throws {
        let wav = try OfflineAudioFixture.writeWAV(
            to: directory.appendingPathComponent("source.wav"), seconds: 4, sampleRate: 96_000, channels: 2
        )
        let originalSize = try OfflineAudioFixture.byteCount(of: wav)
        let store = OfflineDownloadFileStore(
            directory: directory.appendingPathComponent("Downloads"),
            indexURL: directory.appendingPathComponent("download-index.json")
        )
        for format in [StreamTranscodeFormat.mp3, .opus] {
            for bitrate in [128, 192, 320] {
                let output = try await OfflineAudioCompactor.encode(
                    original: wav, originalByteCount: originalSize, targetKbps: bitrate,
                    format: format, expectedDuration: 4
                )
                defer { try? FileManager.default.removeItem(at: output.url) }
                XCTAssertEqual(output.url.pathExtension, format.offlineFileExtension)
                XCTAssertEqual(output.record.format, format)
                XCTAssertEqual(output.encodedBitRate, min(bitrate, format == .opus ? 256 : 320) * 1000)
                XCTAssertLessThan(output.byteCount, originalSize / 4)
                let key = "source/\(format.rawValue)-\(bitrate).wav"
                let alias = OfflineCompactArtifact.url(forCanonical: directory.appendingPathComponent(key))
                try OfflineCompactArtifact.install(staging: output.url, at: alias, record: output.record)
                let stored = try store.publish(alias, for: key, kind: .compact)
                XCTAssertEqual(stored.pathExtension, format.offlineFileExtension)
                try store.setDisplayName("Track", for: key)
                let named = try XCTUnwrap(store.fileURL(for: key, kind: .compact))
                XCTAssertEqual(named.pathExtension, format.offlineFileExtension)
                XCTAssertTrue(named.lastPathComponent.contains(format.displayName))
                XCTAssertEqual(OfflineCompactArtifact.readRecord(at: named), output.record)
                XCTAssertTrue(OfflineCompactArtifact.isCompactURL(named))
                let decoder = await FileFormatRouter.decoder(for: named)
                let info = try await decoder.fileInfo(for: named)
                XCTAssertEqual(info.duration, 4, accuracy: 0.15)
                XCTAssertEqual(info.channelCount, 2)
                let pcm = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
                var frames: Int64 = 0
                for try await buffer in decoder.decode(from: named, outputFormat: pcm) {
                    frames += Int64(buffer.frameLength)
                }
                XCTAssertEqual(Double(frames) / 48_000, 4, accuracy: 0.15)
            }
        }
        XCTAssertEqual(try OfflineAudioFixture.byteCount(of: wav), originalSize)
    }

    func testMonoSourceFallsBackToABitRateTheEncoderAccepts() async throws {
        let wav = try OfflineAudioFixture.writeWAV(
            to: directory.appendingPathComponent("mono.wav"),
            seconds: 6,
            sampleRate: 44_100,
            channels: 1
        )
        let output = try await OfflineAudioCompactor.encode(
            original: wav,
            originalByteCount: try OfflineAudioFixture.byteCount(of: wav),
            targetKbps: 320,
            expectedDuration: 6
        )
        defer { try? FileManager.default.removeItem(at: output.url) }

        XCTAssertEqual(output.encodedBitRate, 160_000)
        let encoded = try AVAudioFile(forReading: output.url)
        XCTAssertEqual(encoded.fileFormat.channelCount, 1)
        XCTAssertEqual(encoded.fileFormat.sampleRate, 44_100)
    }

    func testMonoSourceKeepsItsPitchAndLengthAsMP3() async throws {
        let wav = try OfflineAudioFixture.writeWAV(
            to: directory.appendingPathComponent("mono-mp3.wav"), seconds: 6, sampleRate: 44_100, channels: 1
        )
        let output = try await OfflineAudioCompactor.encode(
            original: wav, originalByteCount: try OfflineAudioFixture.byteCount(of: wav),
            targetKbps: 320, format: .mp3, expectedDuration: 6
        )
        defer { try? FileManager.default.removeItem(at: output.url) }
        XCTAssertEqual(output.encodedBitRate, 160_000)

        let decoder = await FileFormatRouter.decoder(for: output.url)
        let info = try await decoder.fileInfo(for: output.url)
        XCTAssertEqual(info.channelCount, 1)
        XCTAssertEqual(info.duration, 6, accuracy: 0.15)
        let pcm = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        var samples: [Float] = []
        for try await buffer in decoder.decode(from: output.url, outputFormat: pcm) {
            let data = try XCTUnwrap(buffer.floatChannelData)
            samples.append(contentsOf: UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
        }
        XCTAssertGreaterThan(samples.count, 5 * 44_100)
        // The fixture is a 440 Hz tone at 0.4: a copy read at twice the speed moves it to 880 Hz, and the
        // part read past the end of each buffer is noise or silence.
        for second in 1..<5 {
            let part = samples[(second * 44_100)..<((second + 1) * 44_100)]
            XCTAssertEqual(amplitude(of: 440, in: part), 0.4, accuracy: 0.05, "second \(second)")
            XCTAssertLessThan(amplitude(of: 880, in: part), 0.05, "second \(second)")
        }
    }

    /// Amplitude of one frequency in 44.1 kHz samples.
    private func amplitude(of frequency: Double, in samples: ArraySlice<Float>) -> Double {
        var real = 0.0
        var imaginary = 0.0
        for (index, sample) in samples.enumerated() {
            let phase = 2 * Double.pi * frequency * Double(index) / 44_100
            real += Double(sample) * cos(phase)
            imaginary += Double(sample) * sin(phase)
        }
        return 2 * (real * real + imaginary * imaginary).squareRoot() / Double(samples.count)
    }

    func testInstalledCopyCarriesItsRecordAndIsRejectedOnceTheSourceChanges() throws {
        let staging = directory.appendingPathComponent("staging.m4a")
        try Data(repeating: 3, count: 4_096).write(to: staging)
        let destination = directory.appendingPathComponent("song.flac.compact.m4a")
        let record = OfflineCompactArtifactRecord(originalByteCount: 40_000_000, bitRateKbps: 128)

        try OfflineCompactArtifact.install(staging: staging, at: destination, record: record)

        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        XCTAssertEqual(OfflineCompactArtifact.readRecord(at: destination), record)
        XCTAssertTrue(OfflineCompactArtifact.isCompactURL(destination))
        XCTAssertTrue(OfflineCompactArtifact.isUsable(
            at: destination,
            expectedOriginalByteCount: 40_000_000,
            preservesExisting: false
        ))
        XCTAssertFalse(OfflineCompactArtifact.isUsable(
            at: destination,
            expectedOriginalByteCount: 60_000_000,
            preservesExisting: false
        ))
        XCTAssertTrue(OfflineCompactArtifact.isUsable(
            at: destination,
            expectedOriginalByteCount: 60_000_000,
            preservesExisting: true
        ))
    }

    func testCopyWithoutRecordIsNeverUsable() throws {
        let destination = directory.appendingPathComponent("orphan.flac.compact.m4a")
        try Data(repeating: 3, count: 4_096).write(to: destination)
        XCTAssertNil(OfflineCompactArtifact.readRecord(at: destination))
        XCTAssertFalse(OfflineCompactArtifact.isUsable(
            at: destination,
            expectedOriginalByteCount: 0,
            preservesExisting: false
        ))
    }
}

/// 走真实的离线下载链路: 原文件已在缓存里, 再点一次缓存时按设置转成副本。
@MainActor
final class OfflineDownloadQualityIntegrationTests: XCTestCase {
    func testCachingAgainConvertsPinnedOriginalIntoCompactCopy() async throws {
        let restore = setOfflineQuality(.kbps128)
        defer { restore() }
        let fixture = try await makeFixture(seconds: 8)
        defer { fixture.manager.deleteLocalCaches(for: [fixture.song]) }

        let result = await fixture.manager.downloadForOfflineBatch(songs: [fixture.song])

        XCTAssertEqual(result.completedCount, 1)
        let compact = OfflineCompactArtifact.url(forCanonical: fixture.canonical)
        XCTAssertTrue(FileManager.default.fileExists(atPath: compact.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.canonical.path))
        XCTAssertNil(fixture.manager.cachedURL(for: fixture.song))
        let download = try XCTUnwrap(AudioCacheManager.shared.downloadStore.fileURL(for: fixture.path, kind: .compact))
        XCTAssertEqual(fixture.manager.cachedPlaybackURL(for: fixture.song)?.standardizedFileURL,
                       download.standardizedFileURL)
        XCTAssertTrue(OfflineCompactArtifact.isCompactURL(download))
        XCTAssertTrue(fixture.manager.hasUsableCachedAudioForPlayback(fixture.song))
        XCTAssertEqual(fixture.manager.offlineAudioSnapshot(for: fixture.song).state, .pinned)
        let pinned = await AudioCacheManager.shared.isPinned(path: fixture.path)
        XCTAssertTrue(pinned)
        let downloaded = await fixture.manager.downloadedSongIDs(in: [fixture.song])
        XCTAssertEqual(downloaded, [fixture.song.id])

        // 服务器上换成了另一个文件: 副本不再代表这首歌。
        var replaced = fixture.song
        replaced.fileSize = fixture.song.fileSize * 2
        XCTAssertNil(fixture.manager.cachedPlaybackURL(for: replaced))
        XCTAssertTrue(FileManager.default.fileExists(atPath: download.path), "A source revision must not silently delete the user's retained file")
    }

    func testSelectedOfflineFormatIsUsedForServerAndFolderSources() async throws {
        for sourceType in [MusicSourceType.navidrome, .webdav, .smb, .local] {
            for format in [StreamTranscodeFormat.mp3, .opus] {
                let restore = setOfflineQuality(.kbps128, format: format)
                defer { restore() }
                let fixture = try await makeFixture(seconds: 2, sourceType: sourceType)
                defer { fixture.manager.deleteLocalCaches(for: [fixture.song]) }
                let result = await fixture.manager.downloadForOfflineBatch(songs: [fixture.song])
                XCTAssertEqual(result.completedCount, 1, "\(sourceType) / \(format)")
                let playback = try XCTUnwrap(fixture.manager.cachedPlaybackURL(for: fixture.song))
                XCTAssertEqual(playback.pathExtension, format.offlineFileExtension)
                XCTAssertEqual(OfflineCompactArtifact.readRecord(at: playback)?.format, format)
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.canonical.path))
            }
        }
    }

    func testOriginalQualityKeepsTheDownloadedFile() async throws {
        let restore = setOfflineQuality(.original)
        defer { restore() }
        let fixture = try await makeFixture(seconds: 4)
        defer { fixture.manager.deleteLocalCaches(for: [fixture.song]) }

        let result = await fixture.manager.downloadForOfflineBatch(songs: [fixture.song])

        XCTAssertEqual(result.completedCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.canonical.path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: OfflineCompactArtifact.url(forCanonical: fixture.canonical).path
        ))
    }

    func testRemovingTheDownloadDeletesTheCompactCopy() async throws {
        let restore = setOfflineQuality(.kbps192)
        defer { restore() }
        let fixture = try await makeFixture(seconds: 4)
        _ = await fixture.manager.downloadForOfflineBatch(songs: [fixture.song])
        let compact = OfflineCompactArtifact.url(forCanonical: fixture.canonical)
        XCTAssertTrue(FileManager.default.fileExists(atPath: compact.path))

        fixture.manager.removeOfflineDownload(song: fixture.song)

        XCTAssertFalse(FileManager.default.fileExists(atPath: compact.path))
        XCTAssertNil(fixture.manager.cachedPlaybackURL(for: fixture.song))
        XCTAssertFalse(fixture.manager.offlineAudioSnapshot(for: fixture.song).isDownloaded)
    }

    func testConvertingCachedSongsShrinksPinnedOriginalsInPlace() async throws {
        let restore = setOfflineQuality(.kbps128)
        defer { restore() }
        let fixture = try await makeFixture(seconds: 6)
        defer { fixture.manager.deleteLocalCaches(for: [fixture.song]) }

        fixture.manager.startOfflineCompactionSweep()
        XCTAssertNotNil(fixture.manager.offlineCompactionSweepProgress)
        let deadline = Date().addingTimeInterval(30)
        while fixture.manager.offlineCompactionSweepProgress != nil {
            guard Date() < deadline else { return XCTFail("conversion did not finish") }
            try await Task.sleep(for: .milliseconds(50))
        }

        let result = try XCTUnwrap(fixture.manager.lastOfflineCompactionSweepResult)
        XCTAssertEqual(result.total, 1)
        XCTAssertEqual(result.completed, 1)
        XCTAssertEqual(result.convertedCount, 1)
        XCTAssertGreaterThan(result.savedBytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.canonical.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: OfflineCompactArtifact.url(forCanonical: fixture.canonical).path
        ))
    }

    /// 改宿主 App 的偏好, 返回还原用的闭包。
    private func setOfflineQuality(_ quality: StreamQualityPreference, format: StreamTranscodeFormat = .aac) -> () -> Void {
        let saved = UserDefaults.standard.data(forKey: PlaybackSettings.defaultsKey)
        var settings = PlaybackSettings.load()
        settings.offlineDownloadQuality = quality
        settings.offlineDownloadFormat = format
        settings.save()
        return {
            if let saved {
                UserDefaults.standard.set(saved, forKey: PlaybackSettings.defaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: PlaybackSettings.defaultsKey)
            }
        }
    }

    private func makeFixture(seconds: Double, sourceType: MusicSourceType = .navidrome) async throws -> (
        manager: SourceManager,
        song: Song,
        canonical: URL,
        path: String
    ) {
        let source = MusicSource(id: UUID().uuidString, name: "Compact fixture", type: sourceType)
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("compact-fixture-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: staging) }
        try OfflineAudioFixture.writeWAV(to: staging, seconds: seconds, sampleRate: 44_100, channels: 2)
        let size = try OfflineAudioFixture.byteCount(of: staging)
        let song = Song(
            id: UUID().uuidString,
            title: "Compact fixture",
            duration: seconds,
            fileFormat: .wav,
            filePath: "/songs/fixture.wav",
            sourceID: source.id,
            fileSize: size
        )
        let manager = SourceManager(sourcesProvider: { [source] }, songsProvider: { [song] })
        let deadline = Date().addingTimeInterval(3)
        while !(await manager.prepareAutomaticOfflineDownload(song: song, forceRedownload: false)) {
            guard Date() < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(20))
        }
        let canonical = manager.cacheURL(for: song)
        try FileManager.default.copyItem(at: staging, to: canonical)
        let path = source.id + "/" + canonical.lastPathComponent
        await AudioCacheManager.shared.markDownloaded(path: path, byteCount: size, pinned: true)
        return (manager, song, canonical, path)
    }
}

enum OfflineAudioFixture {
    /// 16 bit PCM WAV, 两个声道各是一段正弦加一点噪声, 编码器压不到零。
    @discardableResult
    static func writeWAV(
        to url: URL,
        seconds: Double,
        sampleRate: Double,
        channels: AVAudioChannelCount
    ) throws -> URL {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        defer { file.close() }
        let format = file.processingFormat
        let total = Int(seconds * sampleRate)
        var written = 0
        var generator = SystemRandomNumberGenerator()
        while written < total {
            let count = min(8_192, total - written)
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(count)
            ), let data = buffer.floatChannelData else {
                throw URLError(.cannotCreateFile)
            }
            buffer.frameLength = AVAudioFrameCount(count)
            for channel in 0..<Int(format.channelCount) {
                let frequency = Float(440 + 110 * channel)
                for frame in 0..<count {
                    let t = Float(written + frame) / Float(sampleRate)
                    let noise = Float.random(in: -0.05...0.05, using: &generator)
                    data[channel][frame] = 0.4 * sinf(2 * .pi * frequency * t) + noise
                }
            }
            try file.write(from: buffer)
            written += count
        }
        return url
    }

    static func byteCount(of url: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }
}
