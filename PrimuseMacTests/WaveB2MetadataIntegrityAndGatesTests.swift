import AppKit
import AVFoundation
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

final class WaveB2MetadataIntegrityAndGatesTests: XCTestCase, @unchecked Sendable {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WaveB2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - 02:P0-3: Streaming M4A Atom Repair via EmbeddedMetadataWriter

    func test02P0_3_M4AWriteAndVerifyStreamsRepairWithoutTempLeaks() async throws {
        let url = try makeAACFixture()
        let tags = EmbeddedMetadataEdits.Tags(
            title: "Wave B2 Track",
            artist: "Primuse Artist",
            albumTitle: "Streaming Album",
            genre: "Electronic",
            year: 2025,
            trackNumber: 2,
            discNumber: 1
        )
        let saved = try await EmbeddedMetadataWriter.writeAndVerify(
            EmbeddedMetadataEdits(tags: tags, coverData: nil, lyrics: .keep),
            to: url
        )
        XCTAssertEqual(saved.title, "Wave B2 Track")
        XCTAssertEqual(saved.albumTitle, "Streaming Album")

        let remainingRewrites = try M4AMetadataAtomRepair.rewrites(inFileAt: url)
        XCTAssertTrue(remainingRewrites?.isEmpty ?? true, "Repaired M4A should have no leftover invalid atoms")

        let dirContents = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertFalse(
            dirContents.contains(where: { $0.contains(".primuse-m4a-repair-") || $0.contains(".primuse-tag-backup-") }),
            "No repair or backup temp files should remain after a clean write: \(dirContents)"
        )
    }

    // MARK: - 02:P0-4: EmbeddedWriteBackup & EmbeddedLyricsFieldWriter Rollback / Preservation

    func test02P0_4_BackupRestoresOnPostOpenErrorAndPreservesBackupWhenRestoreFails() async throws {
        // Part A: EmbeddedWriteBackup.protecting restores original bytes even after partial truncation.
        let target = tempDir.appendingPathComponent("restore-target.flac")
        let originalBytes = Data((0..<8192).map { UInt8(($0 * 13 + 5) & 0xFF) })
        try originalBytes.write(to: target)

        struct SimulatedWriteFailure: Error {}
        do {
            let _: Void = try await EmbeddedWriteBackup.protecting(target) {
                try Data("CORRUPTED-PARTIAL-WRITE".utf8).write(to: target)
                throw SimulatedWriteFailure()
            }
            XCTFail("Expected simulated error to propagate")
        } catch is SimulatedWriteFailure {}

        XCTAssertEqual(try Data(contentsOf: target), originalBytes, "Target file must be restored bit-for-bit")
        let leftoversA = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertFalse(leftoversA.contains(where: { $0.contains(".primuse-tag-backup-") }))

        // Part B: If restore fails (read-only target inside read-only directory), backup MUST be preserved on disk.
        let lockedDir = tempDir.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        let lockedFile = lockedDir.appendingPathComponent("audio.flac")
        let backupFile = tempDir.appendingPathComponent("preserved-backup.flac")
        try Data("TAMPERED".utf8).write(to: lockedFile)
        try originalBytes.write(to: backupFile)

        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: lockedFile.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lockedDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: lockedFile.path)
        }

        let restored = EmbeddedWriteBackup.restore(lockedFile, from: backupFile)
        XCTAssertFalse(restored, "Restore into read-only file inside read-only dir must fail")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: backupFile.path),
            "Backup file must NOT be deleted when restore fails"
        )
        XCTAssertEqual(try Data(contentsOf: backupFile), originalBytes)
    }

    // MARK: - 02:P1-1: Bounded FLAC Metadata Header Scan & Streaming Non-VORBIS Blocks

    func test02P1_1_FLACLayoutRejectsOversizedRegionAndPreservesLargePictureWhileEditingLyrics() async throws {
        // Part A: Oversized / out-of-bounds FLAC metadata block length is rejected without reading unbounded data.
        let badURL = tempDir.appendingPathComponent("bad-header.flac")
        var bad = Data("fLaC".utf8)
        // STREAMINFO (34 bytes)
        bad.append(contentsOf: [0x00, 0x00, 0x00, 34])
        bad.append(Data(count: 34))
        // Claim a 12 MiB VORBIS_COMMENT in a 200-byte file
        bad.append(contentsOf: [0x84, 0xC0, 0x00, 0x00])
        bad.append(Data(count: 100))
        try bad.write(to: badURL)

        let badHandle = try FileHandle(forReadingFrom: badURL)
        defer { try? badHandle.close() }
        let badLayout = try EmbeddedLyricsFieldWriter.flacMetadataLayout(badHandle)
        XCTAssertNil(badLayout, "Metadata block claiming bytes beyond fileSize must be rejected")

        // Also reject valid-length chain exceeding custom cap.
        let goodURL = tempDir.appendingPathComponent("with-picture.flac")
        let pictureBytes: [UInt8] = (0..<(128 * 1024)).map { i in UInt8((i * 29 + 11) & 0xFF) }
        let picturePayload = Data(pictureBytes)
        let audioBytes: [UInt8] = (0..<(64 * 1024)).map { i in UInt8((i * 7 + 3) & 0xFF) }
        let audioPayload = Data(audioBytes)
        let oldLyrics = "[00:01.00]Original Line\n[00:02.00]Second Line"
        let newLyrics = "[00:01.00]Edited Line\n[00:02.00]Streaming Safe"
        let flacData = makeSyntheticFLAC(
            comments: ["TITLE=Flac Song", "LYRICS=\(oldLyrics)"],
            picturePayload: picturePayload,
            audioPayload: audioPayload
        )
        try flacData.write(to: goodURL)

        let goodHandle = try FileHandle(forReadingFrom: goodURL)
        defer { try? goodHandle.close() }
        XCTAssertNil(
            try EmbeddedLyricsFieldWriter.flacMetadataLayout(goodHandle, maximumRegionBytes: 64 * 1024),
            "Metadata region exceeding maximumRegionBytes ceiling must be rejected"
        )
        let validLayout = try XCTUnwrap(try EmbeddedLyricsFieldWriter.flacMetadataLayout(goodHandle))
        XCTAssertLessThan(validLayout.vorbisPayloadLength, 1024)

        // Part B: Editing lyrics streams surrounding PICTURE block and audio frames intact.
        let report = try await EmbeddedLyricsFieldWriter.apply(
            .replace(text: newLyrics, anchor: oldLyrics),
            to: goodURL,
            fileExtension: "flac"
        )
        guard case .done = report else {
            return XCTFail("Expected .done report, got \(report)")
        }

        let reread = await FileMetadataReader.read(from: try Data(contentsOf: goodURL, options: .mappedIfSafe), fileExtension: "flac")
        XCTAssertEqual(reread.lyricsText, newLyrics)

        let updatedBytes = try Data(contentsOf: goodURL)
        XCTAssertTrue(updatedBytes.range(of: picturePayload) != nil, "128 KiB PICTURE payload must be preserved bit-for-bit")
        XCTAssertTrue(updatedBytes.hasSuffix(audioPayload), "FLAC audio payload must be preserved bit-for-bit")
    }

    // MARK: - 02:P1-3: ID3v2.3 TXXX:MOOD Compliance & Post-Write Cover Verification

    func test02P1_3_ID3v23WritesTXXXMoodAndID3v24WritesTMOO() throws {
        // ID3v2.3 ASCII & non-ASCII mood must emit TXXX:MOOD, never illegal TMOO.
        let id3v23 = makeID3Tag(version: 3, frames: [
            ("TIT2", Data([0x00]) + Data("Old Title".utf8)),
        ])
        for moodValue in ["Calm", "温柔夜色"] {
            var ext = EmbeddedMetadataEdits.ExtendedTagEdits()
            ext.mood = .set(moodValue)
            let updated = try XCTUnwrap(
                EmbeddedMetadataWriter.applyingExtendedEdits(ext, originalSnapshot: id3v23, to: id3v23, fileExtension: "mp3")
            )
            let items = try OrderedTagContainer.items(in: updated, format: .mp3)
            XCTAssertFalse(items.contains(where: { $0.key == "TMOO" }), "ID3v2.3 must never emit TMOO")
            let txxx = items.filter { $0.key == "TXXX" }
            XCTAssertEqual(txxx.count, 1)
            let parsed = EmbeddedTagMetadataParser.parse(head: updated, fileExtension: "mp3")
            XCTAssertEqual(parsed?.mood, moodValue)
        }

        // ID3v2.4 should emit standard TMOO frame.
        let id3v24 = makeID3Tag(version: 4, frames: [
            ("TIT2", Data([0x03]) + Data("Old Title".utf8)),
        ])
        var ext24 = EmbeddedMetadataEdits.ExtendedTagEdits()
        ext24.mood = .set("Dreamy")
        let updated24 = try XCTUnwrap(
            EmbeddedMetadataWriter.applyingExtendedEdits(ext24, originalSnapshot: id3v24, to: id3v24, fileExtension: "mp3")
        )
        let items24 = try OrderedTagContainer.items(in: updated24, format: .mp3)
        XCTAssertTrue(items24.contains(where: { $0.key == "TMOO" }))
        XCTAssertEqual(EmbeddedTagMetadataParser.parse(head: updated24, fileExtension: "mp3")?.mood, "Dreamy")
    }

    func test02P1_3_CoverReplacementOnExistingCoverVerifiesAndRollsBackOnTamper() async throws {
        let url = try makeAACFixture()
        let firstPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        let secondPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!

        // Seed initial front cover so the next save takes the `existingCoverEdit != nil` in-place replacement path.
        _ = try await EmbeddedMetadataWriter.writeAndVerify(
            EmbeddedMetadataEdits(tags: nil, coverData: firstPNG, lyrics: .keep),
            to: url
        )
        let beforeSecondWrite = try Data(contentsOf: url)

        // Tamper with the written file right before verification; verification must catch it and restore `beforeSecondWrite`.
        do {
            _ = try await EmbeddedMetadataWriter.writeAndVerify(
                EmbeddedMetadataEdits(tags: nil, coverData: secondPNG, lyrics: .keep),
                to: url,
                beforeVerification: { writtenURL in
                    try beforeSecondWrite.write(to: writtenURL, options: .atomic)
                }
            )
            XCTFail("Expected cover verification failure when existingCoverEdit bytes do not match")
        } catch EmbeddedMetadataWriterError.verificationFailed(let field) {
            XCTAssertEqual(field, "cover artwork")
        }

        XCTAssertEqual(try Data(contentsOf: url), beforeSecondWrite, "Failed cover verification must roll back")
    }

    // MARK: - 02:P1-11 & 02:P1-12: Scrobble File Queue Migration & Last.fm 403 Retryability

    @MainActor
    func test02P1_11_ScrobbleQueueMigratesOnceFromUserDefaultsToFile() async throws {
        let suite = "wave-b2-scrobble-migrate-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let queueURL = tempDir.appendingPathComponent("scrobble-queue.json")
        let spokenStore = SpokenWordStore(storeURL: tempDir.appendingPathComponent("spoken.json"))
        let settings = ScrobbleSettingsStore.shared
        let prevEnabled = settings.isEnabled
        settings.isEnabled = false
        defer {
            settings.isEnabled = prevEnabled
            ScrobbleService.flushPendingQueueWrites()
            defaults.removePersistentDomain(forName: suite)
        }

        let now = Int(Date().timeIntervalSince1970)
        let v2Row: [String: Any] = [
            "entry": ["songID": "migrated-v2", "title": "V2 Track", "artist": "Artist", "startedAt": now - 60],
            "pendingProviders": ["lastFm"],
            "attempts": 1,
            "nextRetryAt": 0,
        ]
        let v1Row: [String: Any] = [
            "entry": ["songID": "migrated-v1", "title": "V1 Track", "artist": "Artist", "startedAt": now - 120],
            "pendingProviders": ["lastFm"],
            "attempts": 0,
            "nextRetryAt": 0,
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: ["entries": [v2Row]]), forKey: "primuse.scrobble.queue.v2")
        defaults.set(try JSONSerialization.data(withJSONObject: [v1Row]), forKey: "primuse.scrobble.queue.v1")

        let service = ScrobbleService(
            defaults: defaults,
            queueFileURL: queueURL,
            providers: { [] },
            spokenWordStore: spokenStore,
            songLookup: { ScrobbleSongLookup(single: { id in
                Song(id: id, title: id, artistName: "Artist", duration: 240, fileFormat: .flac, filePath: "/\(id).flac", sourceID: "local")
            }) }
        )
        XCTAssertEqual(service.pendingCount, 2, "Both v2 and v1 entries must migrate into memory")
        XCTAssertNil(defaults.data(forKey: "primuse.scrobble.queue.v2"), "UserDefaults v2 key must be cleared after file migration")
        XCTAssertNil(defaults.data(forKey: "primuse.scrobble.queue.v1"), "UserDefaults v1 key must be cleared after file migration")
        XCTAssertTrue(FileManager.default.fileExists(atPath: queueURL.path), "Dedicated queue file must exist")

        // Reopen without UserDefaults entries; dedicated file must carry both rows.
        let reopened = ScrobbleService(
            defaults: defaults,
            queueFileURL: queueURL,
            providers: { [] },
            spokenWordStore: spokenStore,
            songLookup: { ScrobbleSongLookup(single: { id in
                Song(id: id, title: id, artistName: "Artist", duration: 240, fileFormat: .flac, filePath: "/\(id).flac", sourceID: "local")
            }) }
        )
        XCTAssertEqual(reopened.pendingCount, 2)
        XCTAssertNil(defaults.data(forKey: "primuse.scrobble.queue.v2"))
    }

    @MainActor
    func test02P1_12_LastFmBareForbiddenIsRetryableWhileExplicitAuthCodesRejectCredentials() async throws {
        let entry = ScrobbleEntry(songID: "lfm-1", title: "Track", artist: "Artist", startedAt: 1_700_000_000)

        // 1. Bare proxy/WAF HTTP 403 HTML and bare HTTP 401 plain text MUST be retryable HTTPResponseFailure.
        for (status, body) in [(403, "<html>WAF Blocked</html>"), (403, ""), (401, "Gateway Auth Required")] {
            let suite = "wave-b2-lfm-bare-\(status)-\(UUID().uuidString)"
            defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
            let fixture = WaveB2HTTPFixture(status: status, body: body)
            let requests = ScrobbleRequests(registry: RequestQuotaRegistry(), cooldowns: ScrobbleCooldownStore(suiteName: suite))
            let provider = LastFmProvider(
                apiKey: UUID().uuidString, apiSecret: "sec", sessionKey: "sk",
                session: fixture.session(), requests: requests
            )
            do {
                try await provider.submitListens([entry])
                XCTFail("Expected retryable HTTPResponseFailure for bare HTTP \(status)")
            } catch let failure as HTTPResponseFailure {
                XCTAssertEqual(failure.statusCode, status)
                XCTAssertEqual(failure.isRetryable, true)
                XCTAssertGreaterThanOrEqual(failure.retryAfter ?? 0, 50)
            } catch {
                XCTFail("Bare HTTP \(status) should not reject credentials: \(error)")
            }
        }

        // 2. Inside ScrobbleService, bare 403 must keep listen queued without credential lockout.
        let svcSuite = "wave-b2-lfm-svc-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: svcSuite))
        let queueURL = tempDir.appendingPathComponent("lfm-403-queue.json")
        let spokenStore = SpokenWordStore(storeURL: tempDir.appendingPathComponent("lfm-spoken.json"))
        let settings = ScrobbleSettingsStore.shared
        let prevEnabled = settings.isEnabled
        settings.isEnabled = false
        defer {
            settings.isEnabled = prevEnabled
            ScrobbleService.flushPendingQueueWrites()
            defaults.removePersistentDomain(forName: svcSuite)
        }
        let wafFixture = WaveB2HTTPFixture(status: 403, body: "<html>Edge Block</html>")
        let wafRequests = ScrobbleRequests(registry: RequestQuotaRegistry(), cooldowns: ScrobbleCooldownStore(suiteName: svcSuite))
        let wafProvider = LastFmProvider(
            apiKey: UUID().uuidString, apiSecret: "sec", sessionKey: "sk",
            session: wafFixture.session(), requests: wafRequests
        )
        let service = ScrobbleService(
            defaults: defaults,
            queueFileURL: queueURL,
            providers: { [wafProvider] },
            spokenWordStore: spokenStore,
            songLookup: { .unavailable }
        )
        service.handlePlaybackStarted(song: Song(
            id: "lfm-403", title: "Track", albumTitle: "Album", artistName: "Artist",
            duration: 60, fileFormat: .flac, filePath: "/track.flac", sourceID: "local"
        ))
        service.handleProgressTick(playedDelta: 30)
        for _ in 0..<500 where wafFixture.count < 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(service.pendingCount, 1)
        XCTAssertTrue(service.rejectedCredentials.isEmpty, "Bare HTTP 403 must not mark Last.fm credentials rejected")

        // 3. Explicit Last.fm auth error codes [4, 9, 10, 26] on HTTP 200 or 403 MUST throw .invalidCredentials.
        for code in [4, 9, 10, 26] {
            for status in [200, 403] {
                let fixture = WaveB2HTTPFixture(status: status, body: #"{"error":\#(code),"message":"Invalid auth"}"#)
                let provider = LastFmProvider(
                    apiKey: UUID().uuidString, apiSecret: "sec", sessionKey: "sk",
                    session: fixture.session(), requests: ScrobbleRequests(registry: RequestQuotaRegistry())
                )
                do {
                    try await provider.submitListens([entry])
                    XCTFail("Expected invalidCredentials for Last.fm error \(code) / HTTP \(status)")
                } catch ScrobbleError.invalidCredentials {
                    // expected
                } catch {
                    XCTFail("Unexpected error for Last.fm auth error \(code): \(error)")
                }
            }
        }
    }

    // MARK: - LY-GATE-01: Online Lyrics & OpenHome Artwork Auto-Fetch Gates

    @MainActor
    func testLY_GATE_01_LyricsFallbackAndUsableServerDocumentRespectSettingsAndNetworkGates() async {
        let song = Song(
            id: "gate-song-\(UUID().uuidString)",
            title: "Test Song",
            albumTitle: "Album",
            artistName: "Artist",
            duration: 210,
            fileFormat: .flac,
            filePath: "/song.flac",
            sourceID: "subsonic-1"
        )
        let enabledLyricsSettings = ScraperSettings(
            sources: [ScraperSourceConfig(id: "amll", type: .amll, isEnabled: true, priority: 0)],
            autoFetchOnlineLyrics: true
        )
        let disabledLyricsSettings = ScraperSettings(
            sources: [ScraperSourceConfig(id: "amll", type: .amll, isEnabled: true, priority: 0)],
            autoFetchOnlineLyrics: false
        )
        let sampleOnline = [LyricLine(timestamp: 1.0, text: "干净的中文歌词")]

        // 1. serverFallbackOnlineLyrics blocked when autoFetchOnlineLyrics == false.
        let callsDisabled = LockedCounter()
        let r1 = await LyricsLoader.serverFallbackOnlineLyrics(
            for: song,
            settings: disabledLyricsSettings,
            allowsAutomaticInternetRequests: true,
            fetchOnline: { callsDisabled.increment(); return sampleOnline }
        )
        XCTAssertNil(r1)
        XCTAssertEqual(callsDisabled.value, 0)

        // 2. serverFallbackOnlineLyrics blocked when allowsAutomaticInternetRequests == false.
        let callsOffline = LockedCounter()
        let r2 = await LyricsLoader.serverFallbackOnlineLyrics(
            for: song,
            settings: enabledLyricsSettings,
            allowsAutomaticInternetRequests: false,
            fetchOnline: { callsOffline.increment(); return sampleOnline }
        )
        XCTAssertNil(r2)
        XCTAssertEqual(callsOffline.value, 0)

        // 3. serverFallbackOnlineLyrics proceeds when both gates allow.
        let callsAllowed = LockedCounter()
        let r3 = await LyricsLoader.serverFallbackOnlineLyrics(
            for: song,
            settings: enabledLyricsSettings,
            allowsAutomaticInternetRequests: true,
            fetchOnline: { callsAllowed.increment(); return sampleOnline }
        )
        XCTAssertEqual(r3?.first?.text, "干净的中文歌词")
        XCTAssertEqual(callsAllowed.value, 1)

        // 4. usableServerDocument on damaged server lyrics must respect BOTH autoFetchOnlineLyrics & network gate.
        let damaged = [LyricLine(timestamp: 1.0, text: "\u{FFFD}\u{FFFD}乱码歌词\u{FFFD}")]
        let song2 = Song(
            id: "gate-damaged-\(UUID().uuidString)",
            title: "Damaged Song",
            albumTitle: "Album",
            artistName: "Artist",
            duration: 210,
            fileFormat: .flac,
            filePath: "/damaged.flac",
            sourceID: "subsonic-1"
        )
        let damagedDisabledCalls = LockedCounter()
        let u1 = await LyricsLoader.usableServerDocument(
            damaged, for: song2, cachedDocument: nil, trigger: .initial,
            settings: disabledLyricsSettings, allowsAutomaticInternetRequests: true,
            fetchOnline: { damagedDisabledCalls.increment(); return sampleOnline }
        )
        XCTAssertNil(u1)
        XCTAssertEqual(damagedDisabledCalls.value, 0)

        let damagedOfflineCalls = LockedCounter()
        let u2 = await LyricsLoader.usableServerDocument(
            damaged, for: song2, cachedDocument: nil, trigger: .initial,
            settings: enabledLyricsSettings, allowsAutomaticInternetRequests: false,
            fetchOnline: { damagedOfflineCalls.increment(); return sampleOnline }
        )
        XCTAssertNil(u2)
        XCTAssertEqual(damagedOfflineCalls.value, 0)

        let damagedAllowedCalls = LockedCounter()
        let u3 = await LyricsLoader.usableServerDocument(
            damaged, for: song2, cachedDocument: nil, trigger: .initial,
            settings: enabledLyricsSettings, allowsAutomaticInternetRequests: true,
            fetchOnline: { damagedAllowedCalls.increment(); return sampleOnline }
        )
        XCTAssertEqual(u3?.first?.text, "干净的中文歌词")
        XCTAssertEqual(damagedAllowedCalls.value, 1)
    }

    func testLY_GATE_01_AutomaticOnlineArtworkGateRequiresExplicitCoverScraperAndOnlineState() {
        // Fresh default settings have no explicitly enabled cover scraper -> blocked.
        let fresh = ScraperSettings()
        XCTAssertFalse(
            AutomaticOnlineArtworkGate.allowsAutomaticFetch(
                settings: fresh,
                isGlobalOfflineMode: false,
                allowsAutomaticInternetRequests: true,
                hasOpenSubsonicTargets: false
            )
        )

        // Explicitly enabling iTunes cover scraper allows online fetch.
        var withItunes = ScraperSettings(sources: [
            ScraperSourceConfig(id: "itunes", type: .itunes, isEnabled: true, priority: 0),
        ])
        XCTAssertTrue(
            AutomaticOnlineArtworkGate.allowsAutomaticFetch(
                settings: withItunes,
                isGlobalOfflineMode: false,
                allowsAutomaticInternetRequests: true,
                hasOpenSubsonicTargets: false
            )
        )
        // Blocked in global offline mode.
        XCTAssertFalse(
            AutomaticOnlineArtworkGate.allowsAutomaticFetch(
                settings: withItunes,
                isGlobalOfflineMode: true,
                allowsAutomaticInternetRequests: true,
                hasOpenSubsonicTargets: false
            )
        )
        // Blocked when automatic internet requests are disallowed.
        XCTAssertFalse(
            AutomaticOnlineArtworkGate.allowsAutomaticFetch(
                settings: withItunes,
                isGlobalOfflineMode: false,
                allowsAutomaticInternetRequests: false,
                hasOpenSubsonicTargets: false
            )
        )
        // Blocked when cover field rule is set to .skip.
        withItunes.fieldRules[.cover].mode = .skip
        XCTAssertFalse(
            AutomaticOnlineArtworkGate.allowsAutomaticFetch(
                settings: withItunes,
                isGlobalOfflineMode: false,
                allowsAutomaticInternetRequests: true,
                hasOpenSubsonicTargets: false
            )
        )
    }

    // MARK: - SU-33: Scraper Config Share Secret Stripping & Temp File Cleanup

    func testSU_33_ScraperConfigShareExporterStripsSecretsAndCleansUpTempFile() throws {
        let config = ScraperConfig(
            id: "custom_api_test",
            name: "Custom API",
            version: 1,
            headers: [
                "User-Agent": "PrimuseTest/1.0",
                "Cookie": "session=LEAKED_HEADER_COOKIE",
                "Authorization": "Bearer LEAKED_AUTH_TOKEN",
            ],
            capabilities: ["metadata", "cover"],
            cookie: "SESSION=LEAKED_TOPLEVEL_COOKIE",
            secrets: ["apiKey": "LEAKED_API_SECRET", "xor": "LEAKED_XOR"]
        )

        let exportedURL = try ScraperConfigShareExporter.exportFile(for: config, baseTemporaryDirectory: tempDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportedURL.path))
        XCTAssertEqual(
            exportedURL.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent,
            ScraperConfigShareExporter.stagingRootName
        )

        let rawData = try Data(contentsOf: exportedURL)
        let text = String(decoding: rawData, as: UTF8.self)
        XCTAssertFalse(text.contains("LEAKED_API_SECRET"))
        XCTAssertFalse(text.contains("LEAKED_XOR"))
        XCTAssertFalse(text.contains("LEAKED_TOPLEVEL_COOKIE"))
        XCTAssertFalse(text.contains("LEAKED_HEADER_COOKIE"))
        XCTAssertFalse(text.contains("LEAKED_AUTH_TOKEN"))
        XCTAssertFalse(text.contains("\"secrets\""))
        XCTAssertFalse(text.contains("\"cookie\""))

        let decoded = try JSONDecoder().decode(ScraperConfig.self, from: rawData)
        XCTAssertNil(decoded.secrets)
        XCTAssertNil(decoded.cookie)
        XCTAssertEqual(decoded.headers, ["User-Agent": "PrimuseTest/1.0"], "Non-sensitive headers should remain intact")

        let stagingSubdir = exportedURL.deletingLastPathComponent()
        ScraperConfigShareExporter.cleanup(fileURL: exportedURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: exportedURL.path), "Exported temp file must be removed on cleanup")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingSubdir.path), "Staging UUID directory must be removed on cleanup")
    }

    @MainActor
    func testSU_33_MacShareSheetCoordinatorDefersCleanupUntilShareFinishesOrCancels() throws {
        let config = ScraperConfig(
            id: "mac_defer_test",
            name: "Mac Share Test",
            version: 1,
            capabilities: ["metadata"],
            secrets: ["token": "SECRET"]
        )
        let exported1 = try ScraperConfigShareExporter.exportFile(for: config, baseTemporaryDirectory: tempDir)
        let service = try XCTUnwrap(NSSharingService(named: .composeEmail))
        let picker = NSSharingServicePicker(items: [exported1])
        var completions1 = 0
        let coord1 = MacShareSheetCoordinator(fallbackDelay: .seconds(30)) {
            completions1 += 1
            ScraperConfigShareExporter.cleanup(fileURL: exported1)
        }
        coord1.registerActive()
        XCTAssertTrue(coord1.sharingServicePicker(picker, delegateFor: service) === coord1)

        // Choosing a service must NOT delete the temp file while sharing is still in progress.
        coord1.sharingServicePicker(picker, didChoose: service)
        XCTAssertEqual(completions1, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exported1.path))

        // Completing the service cleans up the temp file exactly once.
        coord1.sharingService(service, didShareItems: [exported1])
        coord1.sharingService(service, didFailToShareItems: [exported1], error: NSError(domain: "test", code: 1))
        XCTAssertEqual(completions1, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: exported1.path))

        // Dismissing picker without picking a service cleans up immediately.
        let exported2 = try ScraperConfigShareExporter.exportFile(for: config, baseTemporaryDirectory: tempDir)
        var completions2 = 0
        let coord2 = MacShareSheetCoordinator {
            completions2 += 1
            ScraperConfigShareExporter.cleanup(fileURL: exported2)
        }
        coord2.registerActive()
        coord2.sharingServicePicker(NSSharingServicePicker(items: [exported2]), didChoose: nil)
        XCTAssertEqual(completions2, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: exported2.path))
    }

    // MARK: - 02:P1-2: Real FLAC Writeback with Trailing "TAG" Audio Bytes vs Genuine ID3v1

    func test02P1_2_RealFLACWriteRestoresRawTAGAudioTrailerAndPreservesValidID3v1() async throws {
        // Real TagLib-valid FLAC frames (same minimal valid stream as EmbeddedTagPreservationWriteTests).
        let flacStream = try XCTUnwrap(Data(base64Encoded: "EgASAAAADgAAEArEQvAAAKxE0rEgGZAZtjnVp+KzRj6clw=="))
        let flacAudio = try XCTUnwrap(Data(base64Encoded: "//hZGABrAAAAAAAAEIr/+FkYAWwAAAAAAACH///4WRgCZQAAAAAAAL5l//hZGANiAAAAAAAAKRD/+FkYBHcAAAAAAADNUf/4WRgFcAAAAAAAAFok//hZGAZ5AAAAAAAAY77/+FkYB34AAAAAAAD0y//4WRgIUwAAAAAAACs5//h5GAkKQ3AAAAAAAACYhQ=="))

        func buildFLAC(comments: [String], trailer: Data) -> Data {
            var vc = Data()
            let vendor = Data("PrimuseTest".utf8)
            var vLen = UInt32(vendor.count).littleEndian
            vc.append(Data(bytes: &vLen, count: 4))
            vc.append(vendor)
            var count = UInt32(comments.count).littleEndian
            vc.append(Data(bytes: &count, count: 4))
            for c in comments {
                let b = Data(c.utf8)
                var l = UInt32(b.count).littleEndian
                vc.append(Data(bytes: &l, count: 4))
                vc.append(b)
            }
            var out = Data("fLaC".utf8)
            out.append(contentsOf: [0x00, 0x00, 0x00, UInt8(flacStream.count)])
            out.append(flacStream)
            out.append(contentsOf: [0x84, UInt8((vc.count >> 16) & 0xFF), UInt8((vc.count >> 8) & 0xFF), UInt8(vc.count & 0xFF)])
            out.append(vc)
            out.append(flacAudio)
            out.append(trailer)
            return out
        }

        // Case 1: Compressed audio ending with 128 raw binary bytes starting with "TAG".
        var rawAudioTail = Data(count: 128)
        rawAudioTail.replaceSubrange(0..<3, with: Data("TAG".utf8))
        for i in 3..<128 { rawAudioTail[i] = UInt8((i * 19 + 5) & 0xFF) }
        let rawURL = tempDir.appendingPathComponent("raw-tag-tail.flac")
        try buildFLAC(comments: ["TITLE=Old Title", "ARTIST=Ada Reed"], trailer: rawAudioTail).write(to: rawURL)

        let tags = EmbeddedMetadataEdits.Tags(
            title: "Harbour Light", artist: nil, albumTitle: nil, genre: nil, year: nil, trackNumber: nil, discNumber: nil
        )
        let savedRaw = try await EmbeddedMetadataWriter.writeAndVerify(
            EmbeddedMetadataEdits(tags: tags, coverData: nil, lyrics: .keep, changedFields: [.title]),
            to: rawURL
        )
        XCTAssertEqual(savedRaw.title, "Harbour Light")
        let afterRaw = try Data(contentsOf: rawURL)
        XCTAssertEqual(afterRaw.suffix(128), rawAudioTail, "TagLib must not corrupt raw FLAC audio ending with 'TAG'")

        // Case 2: Genuine ID3v1 tag behind a FLAC keeps unedited GBK bytes while updating edited title.
        var validV1 = Data(count: 128)
        validV1.replaceSubrange(0..<3, with: Data("TAG".utf8))
        validV1.replaceSubrange(3..<7, with: Data([0xBE, 0xC9, 0xC2, 0xEB]))
        validV1.replaceSubrange(33..<37, with: Data([0xC0, 0xEF, 0xB5, 0xC2]))
        validV1.replaceSubrange(63..<72, with: Data("Low Water".utf8))
        validV1.replaceSubrange(93..<97, with: Data("2019".utf8))
        validV1.replaceSubrange(97..<107, with: Data("Short note".utf8))
        validV1[125] = 0
        validV1[126] = 3
        validV1[127] = 80
        let v1URL = tempDir.appendingPathComponent("real-id3v1-tail.flac")
        try buildFLAC(comments: ["ARTIST=Ada Reed"], trailer: validV1).write(to: v1URL)

        _ = try await EmbeddedMetadataWriter.writeAndVerify(
            EmbeddedMetadataEdits(tags: tags, coverData: nil, lyrics: .keep, changedFields: [.title]),
            to: v1URL
        )
        let afterV1 = try Data(contentsOf: v1URL)
        XCTAssertEqual(afterV1.suffix(125).prefix(30), Data("Harbour Light".utf8) + Data(count: 17))
        XCTAssertEqual(afterV1.suffix(95), validV1.suffix(95))
    }

    // MARK: - Helpers

    private func makeAACFixture() throws -> URL {
        let url = tempDir.appendingPathComponent("fixture-\(UUID().uuidString).m4a")
        let file = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100.0,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000,
            ],
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 22_050))
        buffer.frameLength = 22_050
        try file.write(from: buffer)
        return url
    }

    private func makeSyntheticFLAC(comments: [String], picturePayload: Data, audioPayload: Data) -> Data {
        var out = Data("fLaC".utf8)
        // Block 0: STREAMINFO (34 bytes, not last)
        out.append(contentsOf: [0x00, 0x00, 0x00, 34])
        out.append(Data(count: 34))

        // Block 1: VORBIS_COMMENT (type 4, not last)
        var vc = Data()
        let vendor = Data("PrimuseTest".utf8)
        var vendorLen = UInt32(vendor.count).littleEndian
        vc.append(Data(bytes: &vendorLen, count: 4))
        vc.append(vendor)
        var count = UInt32(comments.count).littleEndian
        vc.append(Data(bytes: &count, count: 4))
        for comment in comments {
            let bytes = Data(comment.utf8)
            var len = UInt32(bytes.count).littleEndian
            vc.append(Data(bytes: &len, count: 4))
            vc.append(bytes)
        }
        out.append(contentsOf: [
            0x04,
            UInt8((vc.count >> 16) & 0xFF),
            UInt8((vc.count >> 8) & 0xFF),
            UInt8(vc.count & 0xFF),
        ])
        out.append(vc)

        // Block 2: PICTURE (type 6, isLast = true -> 0x86)
        out.append(contentsOf: [
            0x86,
            UInt8((picturePayload.count >> 16) & 0xFF),
            UInt8((picturePayload.count >> 8) & 0xFF),
            UInt8(picturePayload.count & 0xFF),
        ])
        out.append(picturePayload)
        out.append(audioPayload)
        return out
    }

    private func makeID3Tag(version: UInt8, frames: [(String, Data)]) -> Data {
        var body = Data()
        for (id, payload) in frames {
            body.append(Data(id.utf8))
            let size = UInt32(payload.count)
            if version == 4 {
                body.append(contentsOf: [
                    UInt8((size >> 21) & 0x7F),
                    UInt8((size >> 14) & 0x7F),
                    UInt8((size >> 7) & 0x7F),
                    UInt8(size & 0x7F),
                ])
            } else {
                var be = size.bigEndian
                body.append(Data(bytes: &be, count: 4))
            }
            body.append(contentsOf: [0, 0])
            body.append(payload)
        }
        let total = UInt32(body.count)
        var header = Data([0x49, 0x44, 0x33, version, 0, 0])
        header.append(contentsOf: [
            UInt8((total >> 21) & 0x7F),
            UInt8((total >> 14) & 0x7F),
            UInt8((total >> 7) & 0x7F),
            UInt8(total & 0x7F),
        ])
        return header + body
    }
}

private extension Data {
    func hasSuffix(_ suffix: Data) -> Bool {
        guard count >= suffix.count else { return false }
        return self[(count - suffix.count)..<count] == suffix
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class WaveB2HTTPFixture: @unchecked Sendable {
    private let status: Int
    private let body: Data
    private let lock = NSLock()
    private var requests = 0
    var count: Int { lock.withLock { requests } }

    init(status: Int, body: String) {
        self.status = status
        self.body = Data(body.utf8)
    }

    func reply() -> (Int, Data) {
        lock.withLock {
            requests += 1
            return (status, body)
        }
    }

    func session() -> URLSession {
        WaveB2HTTPProtocol.lock.withLock { WaveB2HTTPProtocol.fixture = self }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaveB2HTTPProtocol.self]
        return URLSession(configuration: config)
    }
}

private final class WaveB2HTTPProtocol: URLProtocol {
    static let lock = NSLock()
    nonisolated(unsafe) static var fixture: WaveB2HTTPFixture?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let fixture = Self.lock.withLock { Self.fixture! }
        let (status, body) = fixture.reply()
        client?.urlProtocol(
            self,
            didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: [:])!,
            cacheStoragePolicy: .notAllowed
        )
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
