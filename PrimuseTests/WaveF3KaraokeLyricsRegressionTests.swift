import AVFoundation
import CoreML
import Foundation
import PrimuseKit
import SFBAudioEngine
import XCTest
@testable import Primuse

final class WaveF3KaraokeLyricsRegressionTests: XCTestCase {
    // MARK: - 02:P1-4 Multichannel KaraokeModelAudioReader

    func testStandardFloatPCMSupportsMultichannelAndPreservesLayout() throws {
        for channels: AVAudioChannelCount in [1, 2, 3, 4, 5, 6, 7, 8, 10] {
            let format = AVAudioFormat.standardFloatPCM(sampleRate: 48_000, channels: channels)
            XCTAssertNotNil(format, "Expected valid standardFloatPCM format for \(channels) channels")
            XCTAssertEqual(format?.channelCount, channels)
            XCTAssertEqual(format?.commonFormat, .pcmFormatFloat32)
            XCTAssertEqual(format?.isInterleaved, false)
        }
        let customLayout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A))
        let preserved = try XCTUnwrap(
            AVAudioFormat.standardFloatPCM(sampleRate: 48_000, channels: 6, channelLayout: customLayout)
        )
        XCTAssertEqual(preserved.channelLayout?.layoutTag, kAudioChannelLayoutTag_MPEG_5_1_A)
    }

    func testKaraokeModelAudioReaderDecodesMultichannelSFBDecoder() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("multichannel-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }

        let format = try XCTUnwrap(AVAudioFormat.standardFloatPCM(sampleRate: 44_100, channels: 6))
        let frameCount: AVAudioFrameCount = 1_024
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for i in 0..<Int(frameCount) {
            channels[0][i] = 0.2   // L
            channels[1][i] = 0.3   // R
            channels[2][i] = 0.4   // C (mixed at 0.707 into both L and R)
            channels[3][i] = 0.1   // LFE
            channels[4][i] = 0.0   // Ls
            channels[5][i] = 0.0   // Rs
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }

        let input = try SFBAudioEngine.InputSource(for: url)
        try input.open()
        let decoder = try SFBAudioEngine.AudioDecoder(inputSource: input, decoderName: .coreAudio)
        try decoder.open()
        defer { try? decoder.close() }
        XCTAssertEqual(decoder.processingFormat.channelCount, 6)

        let reader = try KaraokeModelAudioReader(decoder: decoder, remaining: AVAudioFramePosition(frameCount), exactLength: false)
        let stereo = try XCTUnwrap(try reader.read(frames: frameCount))
        XCTAssertEqual(stereo.format.channelCount, 2)
        XCTAssertEqual(stereo.frameLength, frameCount)
        let out = try XCTUnwrap(stereo.floatChannelData)
        XCTAssertEqual(out[0][100], 0.2 + 0.4 * 0.707, accuracy: 0.002)
        XCTAssertEqual(out[1][100], 0.3 + 0.4 * 0.707, accuracy: 0.002)
    }

    // MARK: - 02:P1-5 Karaoke Model Update & Replacement Races

    func testLocalPacksRemoveSinglePackLeavesOtherModelIntact() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let demucs = KaraokeVocalModel.assetPackID
        let harmony = KaraokeVocalModel.harmonyAssetPackID
        try Data(repeating: 1, count: 64).write(to: root.appendingPathComponent(demucs))
        try Data(repeating: 2, count: 48).write(to: root.appendingPathComponent(harmony))

        let packs = KaraokeVocalModel.LocalPacks(
            isInstalled: { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) },
            size: { Int64(try Data(contentsOf: root.appendingPathComponent($0)).count) },
            remove: { try FileManager.default.removeItem(at: root.appendingPathComponent($0)) }
        )

        var forgotten: [String] = []
        try await packs.remove(packID: demucs) { forgotten.append($0) }

        XCTAssertEqual(forgotten, [demucs])
        XCTAssertFalse(packs.isInstalled(demucs))
        XCTAssertTrue(packs.isInstalled(harmony))
        let remainingBytes = try await packs.installedBytes()
        XCTAssertEqual(remainingBytes, 48)
    }

    @MainActor
    func testStartModelUpdateCancelsSeparationsAndWaitsForGateAndSeparatorLoad() async throws {
        let service = KaraokeSeparationService.shared
        let previousState = service.modelState
        let previousHasUpdate = service.hasModelUpdate
        let previousReason = service.modelFailureReason
        defer {
            service.downloadTask?.cancel()
            service.downloadTask = nil
            service.separatorLoad = nil
            service.drainingSeparatorLoad = nil
            service.replacesModelOnDownload = false
            service.hasModelUpdate = previousHasUpdate
            service.modelFailureReason = previousReason
            service.modelState = previousState
        }

        service.modelState = .ready
        service.songStates["stale-song"] = .ready
        var jobCancelled = false
        let runningJob = Task<Void, Never> {
            try? await Task.sleep(for: .seconds(10))
            if Task.isCancelled { jobCancelled = true }
        }
        service.jobs["inflight-song"] = runningJob

        let gateID = UUID()
        try await service.preparationGate.acquire(gateID)
        let loadGate = AsyncSignal()
        service.separatorLoad = Task<KaraokeVocalSeparator, Error> {
            await loadGate.wait()
            throw CancellationError()
        }

        let versionBox = LockedOptionalString()
        versionBox.set("v1")
        let downloadStarted = AsyncSignal()
        service.startModelUpdate(
            cacheVersion: { versionBox.get() ?? "v1" },
            isAvailableLocally: { true },
            download: { _ in
                await downloadStarted.signal()
                versionBox.set("v2")
            }
        )

        // Update must have cancelled in-flight separations immediately and wait on preparationGate + separatorLoad.
        for _ in 0..<5 { await Task.yield() }
        XCTAssertTrue(service.jobs.isEmpty)
        XCTAssertTrue(runningJob.isCancelled)
        let startedEarly = await downloadStarted.isSignaled
        XCTAssertFalse(startedEarly, "updateModel must wait for preparationGate before downloading")

        service.preparationGate.release(gateID)
        for _ in 0..<5 { await Task.yield() }
        let startedBeforeDrain = await downloadStarted.isSignaled
        XCTAssertFalse(startedBeforeDrain, "updateModel must wait for active separatorLoad to drain")

        await loadGate.signal()
        await service.downloadTask?.value
        await runningJob.value

        let startedAfterDrain = await downloadStarted.isSignaled
        XCTAssertTrue(startedAfterDrain)
        XCTAssertTrue(jobCancelled)
        XCTAssertEqual(service.modelState, .ready)
        XCTAssertNil(service.songStates["stale-song"], "cacheVersion change must clear stale ready states")
    }

    @MainActor
    func testStartModelDownloadWithReplaceRemovesOnlySelectedPackAndSurvivesFailure() async throws {
        let service = KaraokeSeparationService.shared
        let previousState = service.modelState
        let previousReason = service.modelFailureReason
        defer {
            service.downloadTask?.cancel()
            service.downloadTask = nil
            service.replacesModelOnDownload = false
            service.modelFailureReason = previousReason
            service.modelState = previousState
        }

        service.modelState = .failed
        service.replacesModelOnDownload = true
        let removedCount = LockedCounter()
        service.startModelDownload(
            removeSelectedPack: { removedCount.increment() },
            download: { _ in throw KaraokeSeparationError.modelUnavailable }
        )
        await service.downloadTask?.value

        XCTAssertEqual(removedCount.value, 1)
        XCTAssertFalse(service.replacesModelOnDownload)
        XCTAssertEqual(service.modelState, .failed)
    }

    // MARK: - 02:P1-6 KaraokeSession Playback Guards

    func testKaraokeSessionPlaybackGuardsBlockSpatialSystemAndMedley() {
        XCTAssertTrue(
            KaraokeSession.playbackPassesThroughKaraokeGraph(
                availability: .available,
                supportsKaraokeVocalReduction: true,
                isSpatialAudio: false,
                isSystemMediaPlayback: false,
                isMedley: false
            )
        )
        XCTAssertFalse(
            KaraokeSession.playbackPassesThroughKaraokeGraph(
                availability: .available,
                supportsKaraokeVocalReduction: true,
                isSpatialAudio: true,
                isSystemMediaPlayback: false,
                isMedley: false
            )
        )
        XCTAssertFalse(
            KaraokeSession.playbackPassesThroughKaraokeGraph(
                availability: .available,
                supportsKaraokeVocalReduction: true,
                isSpatialAudio: false,
                isSystemMediaPlayback: true,
                isMedley: false
            )
        )
        XCTAssertFalse(
            KaraokeSession.playbackPassesThroughKaraokeGraph(
                availability: .available,
                supportsKaraokeVocalReduction: true,
                isSpatialAudio: false,
                isSystemMediaPlayback: false,
                isMedley: true
            )
        )
        XCTAssertFalse(
            KaraokeSession.playbackPassesThroughKaraokeGraph(
                availability: .highFidelityOutput,
                supportsKaraokeVocalReduction: true,
                isSpatialAudio: false,
                isSystemMediaPlayback: false,
                isMedley: false
            )
        )
    }

    // MARK: - 02:P1-7 QuickSing Hold Must Not Persist SingAlong or Trigger Download

    @MainActor
    func testQuickSingBeginHoldDoesNotPersistSingAlongOrStartDownload() throws {
        let suite = "QuickSingGuard-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let singAlong = KaraokeSingAlong.shared
        let priorSingAlong = singAlong.isEnabled
        if priorSingAlong { singAlong.setEnabled(false) }
        defer {
            KaraokeQuickSingController.shared.cancel()
            if singAlong.isEnabled != priorSingAlong {
                singAlong.setEnabled(priorSingAlong)
            }
        }

        let settings = PlaybackSettingsStore(defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil))
        settings.outputMode = .effects
        let player = AudioPlayerService(
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(
                url: FileManager.default.temporaryDirectory.appendingPathComponent("qs-\(UUID().uuidString).json")
            ),
            activateAudioSession: { _ in }
        )
        player.currentSong = Song(
            id: UUID().uuidString,
            title: "Quick Sing Track",
            duration: 180,
            fileFormat: .flac,
            filePath: "/fixture.flac",
            sourceID: "local"
        )

        XCTAssertFalse(singAlong.isEnabled)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: KaraokeSingAlong.enabledKey))
        XCTAssertNil(KaraokeSeparationService.shared.downloadTask)

        KaraokeQuickSingController.shared.beginHold(for: player)
        XCTAssertFalse(singAlong.isEnabled, "QuickSing hold must not enable persistent SingAlong")
        XCTAssertFalse(UserDefaults.standard.bool(forKey: KaraokeSingAlong.enabledKey))
        XCTAssertNil(KaraokeSeparationService.shared.downloadTask, "QuickSing hold must not trigger an unconfirmed 80 MB download")

        KaraokeQuickSingController.shared.cancel()
        XCTAssertFalse(singAlong.isEnabled)
        XCTAssertFalse(player.audioEngine.karaokeControl.isActive)
        XCTAssertFalse(player.audioEngine.karaokeControl.capturesVocal)
        XCTAssertEqual(player.audioEngine.karaokeControl.backingGain, 1)
    }

    // MARK: - 02:P1-9 LocalLyricsTranslationService .systemThenLocal

    @MainActor
    func testSystemThenLocalNeverFeedsUntranslatedSourceIntoLocalModelAndHandlesCancellation() async throws {
        let manifestData = Data("""
        {
          "format": 1,
          "version": "test-fa-v1",
          "directions": [
            { "source": "en", "target": "fa", "model": "en-fa.mlmodelc", "vocabulary": "en-fa.spm" },
            { "source": "fa", "target": "en", "model": "fa-en.mlmodelc", "vocabulary": "fa-en.spm" }
          ]
        }
        """.utf8)
        let manifest = try XCTUnwrap(
            LocalLyricTranslationManifest.decode(
                manifestData,
                requiredDirections: LocalLyricsTranslationModel.Pack.persian.directions
            )
        )
        let located = LocalLyricsTranslationModel.Located(manifest: manifest, pack: .persian)

        let receivedByModel = LockedList<String>()
        let service = LocalLyricsTranslationService(
            isSupported: true,
            locatePack: { pack in pack == .persian ? located : nil },
            translateLine: { text, _, _ in
                receivedByModel.append(text)
                return "ترجمه \(text)"
            }
        )

        let uniquePrefix = UUID().uuidString.prefix(8)
        let line0 = "星降る夜の歌 \(uniquePrefix)"
        let line1 = "風の吹く丘 \(uniquePrefix)"
        let line2 = "明日の光 \(uniquePrefix)"
        let group = LyricTranslationGroup(
            id: "ja-group",
            sourceLanguageCode: "ja",
            candidates: [
                .init(id: "0", text: line0, sourceLanguageCode: "ja"),
                .init(id: "1", text: line1, sourceLanguageCode: "ja"),
                .init(id: "2", text: line2, sourceLanguageCode: "ja")
            ]
        )

        let bridge = FakeSystemTranslator(results: [nil, "   ", "Tomorrow's light \(uniquePrefix)"])
        var delivered: [String: String] = [:]
        let outcome = await service.translate(
            groups: [group],
            targetLanguageCode: "fa",
            systemTranslator: bridge,
            isCurrent: { true },
            onTranslation: { id, translated in delivered[id] = translated }
        )

        XCTAssertFalse(outcome.failed)
        XCTAssertEqual(outcome.translatedCount, 1)
        XCTAssertEqual(receivedByModel.values, ["Tomorrow's light \(uniquePrefix)"])
        XCTAssertNil(delivered["0"])
        XCTAssertNil(delivered["1"])
        XCTAssertEqual(delivered["2"], "ترجمه Tomorrow's light \(uniquePrefix)")

        let provider = LyricsTranslationCache.ProviderNamespace.local(modelVersion: "test-fa-v1")
        XCTAssertNil(LyricsTranslationCache.shared.translation(for: line0, sourceLang: "ja", targetLang: "fa", provider: provider))
        XCTAssertNil(LyricsTranslationCache.shared.translation(for: line1, sourceLang: "ja", targetLang: "fa", provider: provider))

        // CancellationError from the local model must not mark outcome.failed = true.
        let cancellingService = LocalLyricsTranslationService(
            isSupported: true,
            locatePack: { pack in pack == .persian ? located : nil },
            translateLine: { _, _, _ in throw CancellationError() }
        )
        let cancelledOutcome = await cancellingService.translate(
            groups: [LyricTranslationGroup(id: "en-group", sourceLanguageCode: "en", candidates: [.init(id: "c0", text: "Cancel me \(uniquePrefix)", sourceLanguageCode: "en")])],
            targetLanguageCode: "fa",
            systemTranslator: nil,
            isCurrent: { true },
            onTranslation: { _, _ in }
        )
        XCTAssertFalse(cancelledOutcome.failed)
    }

    // MARK: - 02:P1-10 (P2) BaiduTranslateClient.waitForTurn() Actor Reentrancy

    func testBaiduTranslateClientSerializesConcurrentRequestsAcrossWaitForTurn() async throws {
        let host = "baidu-qps-\(UUID().uuidString.lowercased()).invalid"
        let recorder = BaiduTimingProtocol.register(host: host)
        defer { BaiduTimingProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BaiduTimingProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let interval = Duration.milliseconds(80)
        let client = BaiduTranslateClient(
            session: session,
            minimumRequestInterval: interval,
            credentialsLoader: { BaiduTranslateAPI.Credentials(appID: "12345678", secretKey: "secret-key") }
        )
        BaiduTimingProtocol.activeHost.set(host)
        defer { BaiduTimingProtocol.activeHost.set(nil) }

        async let first = client.translate(["hello"], sourceLanguageCode: "en", targetLanguageCode: "zh-Hans")
        async let second = client.translate(["world"], sourceLanguageCode: "en", targetLanguageCode: "zh-Hans")
        async let third = client.translate(["music"], sourceLanguageCode: "en", targetLanguageCode: "zh-Hans")
        let results = try await [first, second, third]
        XCTAssertEqual(results.count, 3)

        let timestamps = recorder.timestamps.sorted()
        XCTAssertEqual(timestamps.count, 3)
        for index in 1..<timestamps.count {
            let delta = timestamps[index] - timestamps[index - 1]
            XCTAssertGreaterThanOrEqual(
                delta,
                .milliseconds(65),
                "Concurrent Baidu requests violated reserved minimum interval: \(delta)"
            )
        }
    }

    // MARK: - 02:P2-1 KaraokeSession Recording Temp File Cleanup

    func testKaraokeRecordingCleanupRemovesTempFilesOnMissingTakeAndFailedMixdown() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("karaoke-cleanup-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        // Missing take case: accompaniment exists, voice is nil.
        let orphanAcc = dir.appendingPathComponent("orphan-acc.caf")
        try Data([1, 2, 3]).write(to: orphanAcc)
        KaraokeSession.removeTemporaryRecordingFiles(accompanimentURL: orphanAcc, voiceURL: nil)
        XCTAssertFalse(fm.fileExists(atPath: orphanAcc.path))

        // Failed mixdown case: both raw .caf files must still be removed.
        let accFail = dir.appendingPathComponent("fail-acc.caf")
        let voiceFail = dir.appendingPathComponent("fail-voice.caf")
        try Data([1, 2]).write(to: accFail)
        try Data([3, 4]).write(to: voiceFail)
        let failedResult = await KaraokeSession.mixAndCleanUpRecording(accompanimentURL: accFail, voiceURL: voiceFail) {
            throw CocoaError(.fileWriteUnknown)
        }
        XCTAssertNil(failedResult)
        XCTAssertFalse(fm.fileExists(atPath: accFail.path))
        XCTAssertFalse(fm.fileExists(atPath: voiceFail.path))

        // Successful mixdown case: both raw .caf files removed and destination returned.
        let accOK = dir.appendingPathComponent("ok-acc.caf")
        let voiceOK = dir.appendingPathComponent("ok-voice.caf")
        let dest = dir.appendingPathComponent("mixed.m4a")
        try Data([1]).write(to: accOK)
        try Data([2]).write(to: voiceOK)
        let okResult = await KaraokeSession.mixAndCleanUpRecording(accompanimentURL: accOK, voiceURL: voiceOK) {
            dest
        }
        XCTAssertEqual(okResult, dest)
        XCTAssertFalse(fm.fileExists(atPath: accOK.path))
        XCTAssertFalse(fm.fileExists(atPath: voiceOK.path))
    }

    // MARK: - 02:P2-2 ReplayGain Shared Task Cancellation

    func testReplayGainSharedAnalysisSurvivesFirstWaiterCancellationAndCancelsWhenAllWaitersCancel() async throws {
        let runCounter = LockedCounter()
        let started = AsyncSignal()
        let release = AsyncSignal()
        let expected = ReplayGainLoudnessMeasurement(
            blockEnergies: [0.05],
            peak: 0.8,
            duration: 120
        )

        let service = ReplayGainAnalysisService(
            supportsSong: { _ in true },
            cachedMeasurement: { _, _ in nil },
            storeMeasurement: { _, _, _ in },
            analyzeFile: { _, _ in
                runCounter.increment()
                await started.signal()
                await release.wait()
                try Task.checkCancellation()
                return expected
            }
        )

        let song = Song(
            id: UUID().uuidString,
            title: "Shared RG",
            duration: 120,
            fileFormat: .flac,
            filePath: "/rg.flac",
            sourceID: "test"
        )
        let fileURL = URL(fileURLWithPath: "/tmp/rg.flac")

        let waiterA = Task { try await service.analyze(song, url: fileURL) }
        await started.wait()
        let waiterB = Task { try await service.analyze(song, url: fileURL) }
        let waiterDeadline = Date().addingTimeInterval(2)
        while await service.pendingWaiterCount(for: song) < 2, Date() < waiterDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let joinedCount = await service.pendingWaiterCount(for: song)
        XCTAssertEqual(joinedCount, 2)

        // Cancelling the first waiter must NOT abort the shared job for waiter B.
        waiterA.cancel()
        do {
            _ = try await waiterA.value
            XCTFail("Expected waiter A cancellation")
        } catch is CancellationError {}

        await release.signal()
        let measurementB = try await waiterB.value
        XCTAssertEqual(measurementB, expected)
        XCTAssertEqual(runCounter.value, 1)

        // When ALL waiters cancel, the underlying analysis task must be cancelled.
        let allCancelStarted = AsyncSignal()
        let underlyingCancelled = AsyncSignal()
        let cancelService = ReplayGainAnalysisService(
            supportsSong: { _ in true },
            cachedMeasurement: { _, _ in nil },
            storeMeasurement: { _, _, _ in },
            analyzeFile: { _, _ in
                await allCancelStarted.signal()
                do {
                    try await Task.sleep(for: .seconds(10))
                } catch is CancellationError {
                    await underlyingCancelled.signal()
                    throw CancellationError()
                }
                return expected
            }
        )
        let soloA = Task { try await cancelService.analyze(song, url: fileURL) }
        await allCancelStarted.wait()
        let soloB = Task { try await cancelService.analyze(song, url: fileURL) }
        let cancelDeadline = Date().addingTimeInterval(2)
        while await cancelService.pendingWaiterCount(for: song) < 2, Date() < cancelDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        soloA.cancel()
        soloB.cancel()
        _ = try? await soloA.value
        _ = try? await soloB.value
        await underlyingCancelled.wait()
        let cancelled = await underlyingCancelled.isSignaled
        XCTAssertTrue(cancelled)
        let finalStatus = await cancelService.status(for: song)
        XCTAssertEqual(finalStatus, .unavailable)
    }

    // MARK: - 02:P2-6 LyricsOffsetAutoAligner Snapshot Cleanup & LocalLyricsTranslationEngine.argmax

    @MainActor
    func testLyricsOffsetAutoAlignerDeletesTempSnapshotOnEarlyCancelAndPreservesBorrowedFile() async throws {
        let fm = FileManager.default
        let tempURL = fm.temporaryDirectory.appendingPathComponent("offset-temp-\(UUID().uuidString).caf")
        let borrowedURL = fm.temporaryDirectory.appendingPathComponent("offset-borrowed-\(UUID().uuidString).caf")
        try Data([1, 2, 3]).write(to: tempURL)
        try Data([4, 5, 6]).write(to: borrowedURL)
        defer {
            try? fm.removeItem(at: tempURL)
            try? fm.removeItem(at: borrowedURL)
        }

        let song = Song(id: UUID().uuidString, title: "Offset Track", duration: 120, fileFormat: .flac, filePath: "/t.flac", sourceID: "local")
        let lines = [
            LyricLine(timestamp: 1, text: "First line", isSynchronized: true),
            LyricLine(timestamp: 10, text: "Second line", isSynchronized: true),
            LyricLine(timestamp: 25, text: "Third line", isSynchronized: true),
            LyricLine(timestamp: 45, text: "Fourth line", isSynchronized: true)
        ]

        let loadEntered = AsyncSignal()
        let loadRelease = AsyncSignal()
        let task = Task { @MainActor in
            await LyricsOffsetAutoAligner.align(
                song: song,
                lines: lines,
                hasStem: false,
                loadAudioFile: {
                    await loadEntered.signal()
                    await loadRelease.wait()
                    return KaraokeAudioFile(url: tempURL, removeAfterDecoding: true)
                },
                analyze: { _, _ in
                    XCTFail("Analyze must not run when cancelled right after audio load")
                    return .inconclusive
                }
            )
        }
        await loadEntered.wait()
        task.cancel()
        await loadRelease.signal()
        let outcome = await task.value
        XCTAssertEqual(outcome, .inconclusive)
        XCTAssertFalse(fm.fileExists(atPath: tempURL.path), "Temporary snapshot must be deleted on early cancellation")

        // Borrowed file (`removeAfterDecoding == false`) must remain intact on early cancellation.
        let loadEntered2 = AsyncSignal()
        let loadRelease2 = AsyncSignal()
        let task2 = Task { @MainActor in
            await LyricsOffsetAutoAligner.align(
                song: song,
                lines: lines,
                hasStem: false,
                loadAudioFile: {
                    await loadEntered2.signal()
                    await loadRelease2.wait()
                    return KaraokeAudioFile(url: borrowedURL, removeAfterDecoding: false)
                },
                analyze: { _, _ in .inconclusive }
            )
        }
        await loadEntered2.wait()
        task2.cancel()
        await loadRelease2.signal()
        _ = await task2.value
        XCTAssertTrue(fm.fileExists(atPath: borrowedURL.path), "Borrowed file must not be deleted")
    }

    func testLocalLyricsTranslationArgmaxHandlesFloat32Float16AndOtherTypes() throws {
        let float32 = try MLMultiArray(shape: [4], dataType: .float32)
        for (i, v) in [-2.0, 0.5, 4.25, 1.0].enumerated() { float32[i] = NSNumber(value: v) }
        XCTAssertEqual(LocalLyricsTranslationDirection.argmax(float32), 2)

        let float16 = try MLMultiArray(shape: [4], dataType: .float16)
        for (i, v) in [-1.5, 3.5, 0.25, 2.0].enumerated() { float16[i] = NSNumber(value: v) }
        XCTAssertEqual(LocalLyricsTranslationDirection.argmax(float16), 1)

        let doubleArray = try MLMultiArray(shape: [4], dataType: .double)
        for (i, v) in [-5.0, -2.0, -1.0, 7.5].enumerated() { doubleArray[i] = NSNumber(value: v) }
        XCTAssertEqual(LocalLyricsTranslationDirection.argmax(doubleArray), 3)

        let int32Array = try MLMultiArray(shape: [3], dataType: .int32)
        for (i, v) in [10, 42, 7].enumerated() { int32Array[i] = NSNumber(value: v) }
        XCTAssertEqual(LocalLyricsTranslationDirection.argmax(int32Array), 1)
    }

    // MARK: - 02:P2-9 FloatingLyricsService Routes Apple Music Through LyricsLoader

    #if os(iOS)
    @MainActor
    func testFloatingLyricsLoadLyricsRespectsClearedStateForAppleMusicTrack() async {
        let song = Song(
            id: "am-floating-\(UUID().uuidString)",
            title: "Apple Music Track",
            artistName: "Artist",
            duration: 180,
            fileFormat: .m4a,
            filePath: "am-item-id",
            sourceID: AppleMusicLibraryService.systemSourceID
        )
        let store = MetadataAssetStore.shared
        defer {
            Task { await store.invalidateCaches(forSongIDs: [song.id]) }
        }
        _ = await store.cacheLyrics([LyricLine(timestamp: 1, text: "Should be hidden")], forSongID: song.id, force: true)
        await store.markLyricsCleared(forSongID: song.id)

        let loaded = await FloatingLyricsService.loadLyrics(song)
        XCTAssertTrue(loaded.isEmpty, "FloatingLyricsService must honor LyricsLoader cleared state for Apple Music tracks")
    }
    #endif
}

// MARK: - Local Test Helpers

private actor AsyncSignal {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isSignaled: Bool { signaled }

    func signal() {
        guard !signaled else { return }
        signaled = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    func wait() async {
        if signaled { return }
        await withCheckedContinuation { continuation in
            if signaled {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }

    func increment() {
        lock.lock()
        _value += 1
        lock.unlock()
    }
}

private final class LockedList<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []

    var values: [T] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }

    func append(_ value: T) {
        lock.lock()
        items.append(value)
        lock.unlock()
    }
}

private struct FakeSystemTranslator: LyricsInstalledSystemTranslating {
    let results: [String?]

    func isInstalled(from source: String, to target: String) async -> Bool { true }

    func translate(_ texts: [String], from source: String, to target: String) async throws -> [String?] {
        results
    }
}

private final class BaiduTimingRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _timestamps: [ContinuousClock.Instant] = []

    var timestamps: [ContinuousClock.Instant] {
        lock.lock()
        defer { lock.unlock() }
        return _timestamps
    }

    func record(_ instant: ContinuousClock.Instant) {
        lock.lock()
        _timestamps.append(instant)
        lock.unlock()
    }
}

private final class LockedOptionalString: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    func set(_ newValue: String?) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class BaiduTimingProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var recorders: [String: BaiduTimingRecorder] = [:]
    static let activeHost = LockedOptionalString()

    static func register(host: String) -> BaiduTimingRecorder {
        let recorder = BaiduTimingRecorder()
        lock.lock()
        recorders[host] = recorder
        lock.unlock()
        return recorder
    }

    static func unregister(host: String) {
        lock.lock()
        recorders.removeValue(forKey: host)
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        activeHost.get() != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let host = Self.activeHost.get() {
            Self.lock.lock()
            let recorder = Self.recorders[host]
            Self.lock.unlock()
            recorder?.record(.now)
        }
        let body = Data(#"{"from":"en","to":"zh","trans_result":[{"src":"hello","dst":"你好"}]}"#.utf8)
        let response = HTTPURLResponse(
            url: request.url ?? BaiduTranslateAPI.endpoint,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
