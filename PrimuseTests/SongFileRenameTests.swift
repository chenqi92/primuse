import Foundation
import PrimuseKit
import XCTest
import SwiftUI
#if os(iOS)
import UIKit
#endif
@testable import Primuse

final class SongFileRenameTests: XCTestCase {
    func testSynologyRescanPreservesMovedIDWhenOldNameIsReused() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SynologyMovedFilesProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let api = SynologyAPI(host: "synology-move.invalid", port: 443, useSsl: true, session: session)
        let login = await api.login(account: "qa", password: "fixture")
        XCTAssertTrue(login.success)
        let scanner = SynologyScanner(api: api, sourceID: UUID().uuidString)
        func scan(_ songs: [Song]) async throws -> SynologyScanner.ScanUpdate {
            var terminal: SynologyScanner.ScanUpdate?
            for try await update in await scanner.scan(directories: ["/Music"], existingSongs: songs) {
                terminal = update
            }
            return try XCTUnwrap(terminal)
        }
        let first = try await scan([])
        var moved = try XCTUnwrap(first.songs.first { $0.filePath == "/Music/Old.flac" })
        moved.filePath = "/Music/New.flac"
        for size in [Int64(4096), 2048] {
            moved.fileSize = size
            let rescanned = try await scan([moved])
            XCTAssertEqual(rescanned.songs.count, 2)
            XCTAssertEqual(rescanned.songs.first { $0.filePath == moved.filePath }?.id, moved.id)
            let replacement = try XCTUnwrap(rescanned.songs.first { $0.filePath == "/Music/Old.flac" })
            XCTAssertNotEqual(replacement.id, moved.id)
            let index = try XCTUnwrap(rescanned.resumeState?.index)
            XCTAssertEqual(index.values.first { $0.path == moved.filePath }?.songIDs, [moved.id])
            XCTAssertEqual(index.values.first { $0.path == replacement.filePath }?.songIDs, [replacement.id])
        }
    }

    func testSynologyScanSkipsDiscFormatErrorAndRetainsExistingTracks() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SynologyDiscFormatErrorProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let sourceID = UUID().uuidString
        let api = SynologyAPI(host: "synology-disc.invalid", port: 443, useSsl: true, session: session)
        let login = await api.login(account: "qa", password: "fixture")
        XCTAssertTrue(login.success)
        let saved = [1, 2].map { number in
            Song(id: "saved-\(number)", title: "Saved \(number)", fileFormat: .sacdISO,
                 filePath: "/Music/Broken.iso", sourceID: sourceID, cueSheetPath: "/Music/Broken.iso",
                 cueStartTime: 0, sacdTrackNumber: number)
        }
        let scanner = SynologyScanner(api: api, sourceID: sourceID)
        var terminal: SynologyScanner.ScanUpdate?
        for try await update in await scanner.scan(directories: ["/Music"], existingSongs: saved) {
            terminal = update
        }
        let final = try XCTUnwrap(terminal)
        XCTAssertEqual(final.resumeState?.pendingDirectories, [])
        XCTAssertEqual(final.songs.filter { $0.filePath == "/Music/Broken.iso" }, saved)
        XCTAssertTrue(final.songs.contains { $0.filePath == "/Music/Sibling.flac" })
        XCTAssertEqual(final.resumeState?.index["path:/music/broken.iso"]?.songIDs, saved.map(\.id))
    }

    /// 群晖扫描:.cue 这一轮下载不下来时沿用曲库里的分轨,不把整轨另算成一首;整轨的文件头也读不到时,
    /// 最后一轨的时长按无损音频估,不会估成几个小时。
    func testSynologyScanKeepsCueTracksWhileTheSheetCannotBeRead() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SynologyCueSheetProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let sourceID = UUID().uuidString
        let cache = CueSheetScanCache.directory(sourceID: sourceID)
        defer { try? FileManager.default.removeItem(at: cache) }
        func scan(host: String, existing: [Song]) async throws -> [Song] {
            let api = SynologyAPI(host: host, port: 443, useSsl: true, session: session)
            let login = await api.login(account: "qa", password: "fixture")
            XCTAssertTrue(login.success)
            let scanner = SynologyScanner(api: api, sourceID: sourceID)
            var terminal: SynologyScanner.ScanUpdate?
            for try await update in await scanner.scan(directories: ["/Music"], existingSongs: existing) {
                terminal = update
            }
            return try XCTUnwrap(terminal).songs
        }
        let first = try await scan(host: "synology-sheet.invalid", existing: [])
        let tracks = first.filter(\.isCueTrack).sorted { ($0.trackNumber ?? 0) < ($1.trackNumber ?? 0) }
        XCTAssertEqual(tracks.map(\.title), ["Sample Track 1", "Sample Track 2", "Sample Track 3"])
        XCTAssertEqual(try XCTUnwrap(tracks.last).duration, 192.72, accuracy: 0.01)

        try? FileManager.default.removeItem(at: cache)
        let rescanned = try await scan(host: "synology-sheet-refused.invalid", existing: first)
        XCTAssertEqual(Set(rescanned.map(\.id)), Set(first.map(\.id)))
        XCTAssertTrue(rescanned.allSatisfy(\.isCueTrack))
    }

    func testRenamedIdentityRemainsReservedAcrossSnapshotUpdatesAndRepeatedCollisions() {
        let songs = [
            Song(id: "original", title: "First", fileFormat: .flac, filePath: "/renamed.flac", sourceID: "source"),
            Song(id: "collision-1", title: "Second", fileFormat: .flac, filePath: "/another.flac", sourceID: "source")
        ]
        var snapshot = IndexedSongSnapshot(songs, matchingOriginalPathsForSourceID: "source")
        var updated = songs[0]
        updated.filePath = "/old.flac"
        snapshot.update(updated)
        let replacementID = PathSongIdentityPolicy.unoccupiedID(
            generatedID: "original", path: "/old.flac",
            existingPath: { snapshot.originalFilePath(forID: $0) },
            collisionID: { "collision-\($0)" }
        )
        XCTAssertEqual(replacementID, "collision-2")
        XCTAssertEqual(PathSongIdentityPolicy.unoccupiedID(
            generatedID: "original", path: "/renamed.flac",
            existingPath: { snapshot.originalFilePath(forID: $0) },
            collisionID: { "collision-\($0)" }
        ), "original")
    }

    func testLocalCueRescanKeepsImageMembershipOrderAndInvalidatesChangedSheets() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CueRescan-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func sheet(_ image: Int, title: String) -> String {
            """
            TITLE "Collection \(image)"
            PERFORMER "Fixture Artist"
            FILE "image-\(image).flac" WAVE
              TRACK 01 AUDIO
                TITLE "\(title)"
                INDEX 01 00:00:00
              TRACK 02 AUDIO
                TITLE "Second \(image)"
                INDEX 01 00:01:00
            """
        }
        for image in 0..<3 {
            try Data(repeating: 0, count: 2_048).write(to: directory.appendingPathComponent("image-\(image).flac"))
            try Data(sheet(image, title: "First \(image)").utf8)
                .write(to: directory.appendingPathComponent("image-\(image).cue"))
        }
        let connector = LocalFileSource(sourceID: UUID().uuidString, basePath: directory)
        var initial: [Song] = []
        for try await row in try await connector.scanSongs(from: "/") { initial.append(row.song) }
        XCTAssertEqual(initial.count, 6)
        XCTAssertTrue(initial.allSatisfy(\.isCueTrack))
        let sourceID = try XCTUnwrap(initial.first?.sourceID)
        var existing = Array(initial.reversed())
        for index in existing.indices { existing[index].title = "Edited \(index)" }
        // A whole-file row at the same path must not become a virtual track.
        existing.append(Song(id: "physical", title: "Whole image", fileFormat: .flac,
                             filePath: "/image-0.flac", sourceID: sourceID))
        var rescanned: [Song] = []
        for try await row in try await connector.scanSongs(from: "/", existingSongs: existing) {
            rescanned.append(row.song)
        }
        for image in 0..<3 {
            let path = "/image-\(image).flac"
            let expected = existing.filter { $0.filePath == path && $0.isCueTrack }
            let actual = rescanned.filter { $0.filePath == path }
            XCTAssertEqual(actual.map(\.id), expected.map(\.id))
            XCTAssertEqual(actual.map(\.title), expected.map(\.title))
        }
        try Data(sheet(1, title: "Changed first track").utf8)
            .write(to: directory.appendingPathComponent("image-1.cue"))
        var updated: [Song] = []
        for try await row in try await connector.scanSongs(from: "/", existingSongs: existing) {
            updated.append(row.song)
        }
        XCTAssertEqual(updated.count, 6)
        XCTAssertTrue(updated.contains { $0.filePath == "/image-1.flac" && $0.title == "Changed first track" })
        XCTAssertTrue(updated.filter { $0.filePath != "/image-1.flac" }.allSatisfy { $0.title.hasPrefix("Edited ") })
        await connector.disconnect()
    }

    func testWebDAVRenameUsesConditionalMoveWithoutOverwrite() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RenameDAVProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let id = UUID().uuidString
        let source = WebDAVSource(sourceID: id, host: "rename.invalid", useSsl: true,
            username: "", password: "", mutationSession: session)
        let state = EmbeddedMetadataRemoteFileState(fileSize: 8, modifiedDate: nil, revision: "\"version-1\"")
        try await source.moveFileWithoutReplacing(from: "/\(id)/old.flac", to: "/\(id)/歌手.flac", expected: state)
        let request = try XCTUnwrap(RenameDAVProtocol.takeRequest(id))
        XCTAssertEqual(request.httpMethod, "MOVE")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Overwrite"), "F")
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"version-1\"")
        XCTAssertEqual(URL(string: try XCTUnwrap(request.value(forHTTPHeaderField: "Destination")))?.path, "/\(id)/歌手.flac")
        await source.disconnect()
    }

    /// 群晖这类前面隔着反向代理的 WebDAV 不认 MOVE 上的 `If` 目标条件，每次都回 412。
    /// 目标仍是编辑前那一份时去掉条件再覆盖一次。
    func testWebDAVReplaceRetriesUnconditionallyWhenServerRejectsIfOnUnchangedDestination() async throws {
        let id = UUID().uuidString
        ConditionalMoveDAVProtocol.prepare(id, etag: "\"v1\"", moveStatuses: [412, 204])
        let source = Self.conditionalMoveSource(id)
        let edited = FileManager.default.temporaryDirectory.appendingPathComponent("edited-\(id).flac")
        try Data(repeating: 7, count: 16).write(to: edited)
        defer { try? FileManager.default.removeItem(at: edited) }
        let expected = EmbeddedMetadataRemoteFileState(fileSize: 8, modifiedDate: nil, revision: "\"v1\"")

        try await source.replaceMetadataFile(at: "/\(id)/song.flac", with: edited, expected: expected)

        let moves = ConditionalMoveDAVProtocol.requests(id).filter { $0.httpMethod == "MOVE" }
        XCTAssertEqual(moves.count, 2)
        XCTAssertNotNil(moves.first?.value(forHTTPHeaderField: "If"))
        XCTAssertNil(moves.last?.value(forHTTPHeaderField: "If"))
        XCTAssertEqual(moves.last?.value(forHTTPHeaderField: "Overwrite"), "T")
        await source.disconnect()
    }

    func testWebDAVReplaceStillConflictsWhenDestinationChangedBehindTheRejectedMove() async throws {
        let id = UUID().uuidString
        ConditionalMoveDAVProtocol.prepare(id, etag: "\"v2\"", moveStatuses: [412, 204])
        let source = Self.conditionalMoveSource(id)
        let edited = FileManager.default.temporaryDirectory.appendingPathComponent("edited-\(id).flac")
        try Data(repeating: 7, count: 16).write(to: edited)
        defer { try? FileManager.default.removeItem(at: edited) }
        let expected = EmbeddedMetadataRemoteFileState(fileSize: 8, modifiedDate: nil, revision: "\"v1\"")

        do {
            try await source.replaceMetadataFile(at: "/\(id)/song.flac", with: edited, expected: expected)
            XCTFail("A changed destination must not be overwritten")
        } catch EmbeddedMetadataWritebackSourceError.conflict {}

        let methods = ConditionalMoveDAVProtocol.requests(id).compactMap(\.httpMethod)
        XCTAssertEqual(methods.filter { $0 == "MOVE" }.count, 1)
        XCTAssertTrue(methods.contains("DELETE"), "The uploaded temporary file is cleaned up")
        await source.disconnect()
    }

    private static func conditionalMoveSource(_ id: String) -> WebDAVSource {
        WebDAVSource(
            sourceID: id, host: "conditional-move.invalid", useSsl: true,
            username: "", password: "",
            sessionConfiguration: {
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [ConditionalMoveDAVProtocol.self]
                return configuration
            }
        )
    }

    func testLocalRenameKeepsBytesCompanionsAndSongIdentityAcrossRescan() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = Data(repeating: 0x2A, count: 2048)
        try audio.write(to: directory.appendingPathComponent("old.mp3"))
        try Data("[00:01]Hello".utf8).write(to: directory.appendingPathComponent("old.lrc"))
        try Data([1, 2, 3]).write(to: directory.appendingPathComponent("old-cover.jpg"))
        try Data([4, 5, 6]).write(to: directory.appendingPathComponent("cover.jpg"))
        let connector = LocalFileSource(sourceID: UUID().uuidString, basePath: directory)
        try await connector.connect()
        let sourceID = await connector.sourceID
        var initial: [Song] = []
        for try await row in try await connector.scanSongs(from: "/") { initial.append(row.song) }
        var original = try XCTUnwrap(initial.first)
        XCTAssertEqual(original.sourceID, sourceID)
        original.title = "Edited title"
        original.coverArtFileName = "/old-cover.jpg"
        original.lyricsFileName = "/old.lrc"
        let state = try await connector.metadataWritebackState(for: original.filePath)
        original.revision = state.revision
        original.lastModified = state.modifiedDate
        original.userMetadataEditedAt = Date()
        let result = try await connector.renameSongFile(original, stem: "歌手 - New Song")
        XCTAssertEqual(result.song.id, original.id)
        XCTAssertEqual(result.song.filePath, "/歌手 - New Song.mp3")
        XCTAssertEqual(result.song.lyricsFileName, "/歌手 - New Song.lrc")
        XCTAssertEqual(result.song.coverArtFileName, "/歌手 - New Song-cover.jpg")
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("歌手 - New Song.mp3")), audio)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("cover.jpg")), Data([4, 5, 6]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("old.mp3").path))
        var rescanned: [Song] = []
        for try await row in try await connector.scanSongs(from: "/", existingSongs: [result.song]) {
            rescanned.append(row.song)
        }
        XCTAssertEqual(rescanned.map(\.id), [original.id])
        XCTAssertEqual(rescanned.first?.title, "Edited title")
        try audio.write(to: directory.appendingPathComponent("old.mp3"))
        var reusedName: [Song] = []
        for try await row in try await connector.scanSongs(from: "/", existingSongs: [result.song]) {
            reusedName.append(row.song)
        }
        XCTAssertEqual(Set(reusedName.map(\.id)).count, 2)
        XCTAssertEqual(reusedName.first { $0.filePath == result.song.filePath }?.id, original.id)
        let scanner = ConnectorScanner(connector: connector, sourceID: sourceID)
        var scanned: [Song] = []
        for try await update in await scanner.scan(directories: ["/"], existingSongs: [result.song]) {
            scanned = update.songs
        }
        XCTAssertEqual(Set(scanned.map(\.id)), Set(reusedName.map(\.id)))
        XCTAssertEqual(scanned.first { $0.id == original.id }?.title, "Edited title")
        await connector.disconnect()
    }

    /// 本机文件夹源的 revision 并着同名封面、歌词的指纹。刮削在歌旁边写了封面、歌词文件之后，
    /// 嵌封面、改标签、改名不能因此把音频当成被改过；音频真被别处改了照旧算冲突。
    func testLocalWritebackIgnoresSidecarsWrittenSinceTheScanButNotAudioChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(repeating: 0x2A, count: 2048).write(to: directory.appendingPathComponent("song.mp3"))
        let connector = LocalFileSource(sourceID: UUID().uuidString, basePath: directory)
        try await connector.connect()
        var scanned: [Song] = []
        for try await row in try await connector.scanSongs(from: "/") { scanned.append(row.song) }
        var song = try XCTUnwrap(scanned.first)
        let initial = try await connector.metadataWritebackState(for: song.filePath)
        song.fileSize = initial.fileSize
        song.lastModified = initial.modifiedDate
        song.revision = initial.revision
        XCTAssertNotNil(song.revision)
        XCTAssertTrue(initial.matchesScannedSong(song))

        try Data([1, 2, 3]).write(to: directory.appendingPathComponent("song-cover.jpg"))
        try Data("[00:01.00]Paper lights".utf8).write(to: directory.appendingPathComponent("song.lrc"))
        let afterSidecars = try await connector.metadataWritebackState(for: song.filePath)
        XCTAssertFalse(afterSidecars.matchesScannedSong(song), "The local fingerprint folds the new sidecars in")
        XCTAssertTrue(LocalFileSource.revisionFoldsSidecarFingerprints)
        XCTAssertTrue(afterSidecars.matchesScannedSong(song, revisionFoldsSidecarFingerprints: true))
        XCTAssertFalse(afterSidecars.matchesScannedSong(song, revisionFoldsSidecarFingerprints: false))

        var legacy = song
        legacy.revision = try XCTUnwrap(song.revision?.split(separator: "|").first.map(String.init))
        XCTAssertTrue(afterSidecars.matchesScannedSong(legacy, revisionFoldsSidecarFingerprints: true))

        let audio = directory.appendingPathComponent("song.mp3")
        let savedDate = try XCTUnwrap(initial.modifiedDate)
        try Data(repeating: 0x2C, count: 2048).write(to: audio)
        try FileManager.default.setAttributes([.modificationDate: savedDate], ofItemAtPath: audio.path)
        let sameSizeAndMtime = try await connector.metadataWritebackState(for: song.filePath)
        XCTAssertEqual(sameSizeAndMtime.fileSize, song.fileSize)
        XCTAssertEqual(try XCTUnwrap(sameSizeAndMtime.modifiedDate).timeIntervalSince(savedDate), 0, accuracy: 0.001)
        XCTAssertFalse(sameSizeAndMtime.matchesScannedSong(song, revisionFoldsSidecarFingerprints: true))

        try FileManager.default.setAttributes([.modificationDate: savedDate.addingTimeInterval(0.25)], ofItemAtPath: audio.path)
        let subsecondAudioChange = try await connector.metadataWritebackState(for: song.filePath)
        XCTAssertFalse(subsecondAudioChange.matchesScannedSong(legacy, revisionFoldsSidecarFingerprints: true))

        try Data(repeating: 0x2B, count: 4096).write(to: audio)
        let afterAudioChange = try await connector.metadataWritebackState(for: song.filePath)
        XCTAssertFalse(afterAudioChange.matchesScannedSong(song, revisionFoldsSidecarFingerprints: true))
        await connector.disconnect()
    }

    func testRemoteRescanDistinguishesNewFileAtPreviousName() async throws {
        let connector = RenameFixture()
        let scanner = ConnectorScanner(connector: connector, sourceID: connector.sourceID)
        var initial: [Song] = []
        for try await update in await scanner.scan(directories: ["/"]) { initial = update.songs }
        let original = try XCTUnwrap(initial.first)
        let result = try await connector.renameSongFile(original, stem: "new")
        await connector.restoreOldName()
        var rescanned: [Song] = []
        for try await update in await scanner.scan(directories: ["/"], existingSongs: [result.song], identityIndex: [:]) {
            rescanned = update.songs
        }
        XCTAssertEqual(Set(rescanned.map(\.id)).count, 2)
        XCTAssertEqual(rescanned.first { $0.filePath == "/new.flac" }?.id, original.id)
    }

    @MainActor
    func testRenamedPathUpdatesPersistedScanIndex() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = root.appendingPathComponent("Primuse")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        let original = RenameFixture().song
        let oldKey = "path:\(original.filePath)"
        let entry = SourceSyncIndexedItem(stableKey: oldKey, path: original.filePath,
            displayName: "old.flac", parentPath: "/", isDirectory: false, songIDs: [original.id],
            size: 8, modifiedDate: nil, revision: "audio")
        let state = SourceSyncState(sourceID: original.sourceID, scopeFingerprint: "fixture", index: [oldKey: entry])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([original.sourceID: state]).write(to: storage.appendingPathComponent("source-sync-states.json"))
        let fileManager = RenameTestFileManager(root: root)
        let scan = ScanService(fileManager: fileManager)
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"), deferredMaintenanceAllowed: { false })
        await library.whenReady()
        library.addSongs([original])
        await library.waitForPendingIndex()
        var updated = original
        updated.filePath = "/New.flac"
        updated.lyricsFileName = "/New.lrc"
        try await scan.prepareForFileRename(sourceID: original.sourceID)
        try await scan.recordMetadataFileReplacement(original: original, updated: updated, in: library)
        let index = ScanService(fileManager: fileManager).libraryFolderSyncIndex(for: original.sourceID)
        XCTAssertNil(index[oldKey])
        XCTAssertEqual(index["path:/new.flac"]?.path, "/New.flac")
        XCTAssertEqual(index["path:/new.flac"]?.displayName, "New.flac")
        XCTAssertEqual(index["path:/new.flac"]?.songIDs, [original.id])
        XCTAssertEqual(library.storedSong(id: original.id)?.lyricsFileName, "/New.lrc")
    }

    @MainActor
    func testPausedPlaybackAndRepeatedQueueEntriesKeepNewLocation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "rename-playback-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let player = AudioPlayerService(playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: root.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Renaming a paused song must not start playback") })
        var original = RenameFixture().song
        original.duration = 180
        player.queueEntries = [QueueEntry(song: original), QueueEntry(song: original)]
        let entryIDs = player.queueEntries.map(\.id)
        player.currentSong = original
        player.currentTime = 42
        let finish = try player.prepareForSourceFileRename(original)
        var updated = original
        updated.filePath = "/new.flac"
        updated.lyricsFileName = "/new.lrc"
        finish(updated)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.currentTime, 42)
        XCTAssertEqual(player.currentSong?.filePath, updated.filePath)
        XCTAssertEqual(player.queueEntries.map(\.id), entryIDs)
        XCTAssertTrue(player.queueEntries.allSatisfy { $0.song.filePath == updated.filePath })
    }

    #if os(iOS)
    @MainActor
    func testArtistAlbumsGridUsesTheArtistPageScrollView() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "rename-grid-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = MusicLibrary(storageDirectory: root, deferredMaintenanceAllowed: { false }, searchIndexDefaults: defaults)
        let player = AudioPlayerService(library: library, playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: root.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Browsing albums must not start playback") })
        let albums = (1...20).map { Album(id: "album-\($0)", title: "Album \($0)", artistName: "Artist") }
        let view = NavigationStack {
            ScrollView {
                VStack(alignment: .leading) {
                    Text("Artist")
                    ArtistAlbumsGrid(albums: albums)
                }
                .padding(.horizontal, 20)
            }
        }
            .environment(library).environment(player)
            .environment(SourceManager(sourcesProvider: { [] }))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = UIHostingController(rootView: view)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(700))
        func scrollViews(_ view: UIView) -> [UIScrollView] {
            ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
        }
        let pageScrollViews = scrollViews(host.view)
        XCTAssertEqual(pageScrollViews.count, 1, "Expanded albums must share the artist page's scroll view")
        let scroll = try XCTUnwrap(pageScrollViews.first { $0.contentSize.height > $0.bounds.height })
        XCTAssertLessThanOrEqual(scroll.contentSize.width, scroll.bounds.width + 1)
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "artist-all-albums-grid"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    #endif

    func testLocalExclusiveMoveDoesNotOverwriteLateDestination() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data([1, 2]).write(to: directory.appendingPathComponent("old.mp3"))
        let connector = LocalFileSource(sourceID: UUID().uuidString, basePath: directory)
        let state = try await connector.renameFileState(at: "/old.mp3")
        try Data([3, 4]).write(to: directory.appendingPathComponent("new.mp3"))
        do {
            try await connector.moveFileWithoutReplacing(from: "/old.mp3", to: "/new.mp3", expected: state)
            XCTFail("Must not overwrite a file created after preflight")
        } catch { }
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("old.mp3")), Data([1, 2]))
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("new.mp3")), Data([3, 4]))
    }

    /// 本机改名后新路径上的那份是 Primuse 自己刚做的：文件变动通知不再重读；之后被别处改过就照常读。
    func testLocalRenameIsRecordedAsThisAppsOwnWrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data([1, 2]).write(to: directory.appendingPathComponent("old.mp3"))
        let connector = LocalFileSource(sourceID: UUID().uuidString, basePath: directory)
        let state = try await connector.renameFileState(at: "/old.mp3")
        try await connector.moveFileWithoutReplacing(from: "/old.mp3", to: "/new.mp3", expected: state)
        let ownWrite = await connector.isOwnWrite("/new.mp3")
        XCTAssertTrue(ownWrite)
        try Data([5, 6, 7]).write(to: directory.appendingPathComponent("new.mp3"))
        let changedElsewhere = await connector.isOwnWrite("/new.mp3")
        XCTAssertFalse(changedElsewhere)
    }

    func testLocalRenameRefusesSymbolicLinkWithoutMovingItsTarget() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1, 2]).write(to: root.appendingPathComponent("target.mp3"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.mp3"), withDestinationURL: root.appendingPathComponent("target.mp3"))
        let connector = LocalFileSource(sourceID: UUID().uuidString, basePath: root)
        let canRename = await connector.canRenameFile(at: "/link.mp3")
        XCTAssertFalse(canRename)
        do {
            _ = try await connector.renameFileState(at: "/link.mp3")
            XCTFail("A rename must not follow the final symbolic link")
        } catch { }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("target.mp3")), Data([1, 2]))
    }

    func testFailureRollsBackCompanions() async throws {
        let connector = RenameFixture(failure: .beforeAudio)
        do {
            _ = try await connector.renameSongFile(connector.song, stem: "new")
            XCTFail("Expected move rejection")
        } catch { }
        let paths = await connector.paths
        XCTAssertEqual(paths, Set(["/old.flac", "/old.lrc"]))
    }

    func testLostMoveReplyIsReconciledAndRolledBack() async throws {
        let connector = RenameFixture(failure: .lostReply)
        do {
            _ = try await connector.renameSongFile(connector.song, stem: "new")
            XCTFail("Expected lost reply")
        } catch { }
        let paths = await connector.paths
        XCTAssertEqual(paths, Set(["/old.flac", "/old.lrc"]))
    }

    func testLostRollbackReplyDoesNotPublishUnconfirmedNewPath() async throws {
        let connector = RenameFixture(failure: .lostRollbackReply)
        do {
            _ = try await connector.renameSongFile(connector.song, stem: "new")
            XCTFail("Expected the original move rejection")
        } catch SongFileRenameError.partial {
            XCTFail("A confirmed rollback must keep the original paths")
        } catch { }
        let paths = await connector.paths
        XCTAssertEqual(paths, Set(["/old.flac", "/old.lrc"]))
    }

    func testFailedRollbackReturnsConfirmedCompanionLocation() async throws {
        let connector = RenameFixture(failure: .rollback)
        do {
            _ = try await connector.renameSongFile(connector.song, stem: "new")
            XCTFail("Expected partial failure")
        } catch SongFileRenameError.partial(let result, _) {
            XCTAssertEqual(result.song.filePath, "/old.flac")
            XCTAssertEqual(result.song.lyricsFileName, "/new.lrc")
            XCTAssertEqual(result.song.id, connector.song.id)
        }
    }

    func testStaleSongDoesNotMutateFiles() async throws {
        let connector = RenameFixture()
        var stale = connector.song
        stale.revision = "stale"
        do {
            _ = try await connector.renameSongFile(stale, stem: "new")
            XCTFail("Expected conflict")
        } catch { }
        let count = await connector.moveCount
        XCTAssertEqual(count, 0)
    }

    func testUnavailableReadbackKeepsCommittedLocation() async throws {
        let connector = RenameFixture(failure: .readback)
        let result = try await connector.renameSongFile(connector.song, stem: "new")
        XCTAssertEqual(result.song.filePath, "/new.flac")
        XCTAssertNotNil(result.notice)
        let paths = await connector.paths
        XCTAssertEqual(paths, Set(["/new.flac", "/new.lrc"]))
    }

    // One name in its two Unicode spellings. Swift `==` cannot tell them apart; a byte-preserving server can.
    private static let siblingNames = ["/caf\u{E9}.flac", "/cafe\u{301}.flac"]

    private func siblingRename(_ connector: SiblingRenameFixture, stem: String) async -> (partial: Song?, files: [String], moves: Int) {
        var partial: Song?
        do {
            _ = try await connector.renameSongFile(connector.song, stem: stem)
            XCTFail("Expected the lost reply to surface")
        } catch SongFileRenameError.partial(let result, _) { partial = result.song } catch { }
        return await (partial, connector.listed, connector.moveCount)
    }

    func testSiblingOfTheSongDoesNotHideACommittedMove() async throws {
        for (own, sibling) in zip(Self.siblingNames, Self.siblingNames.reversed()) {
            for usesListing in [false, true] {
                let connector = SiblingRenameFixture([(own, "audio"), (sibling, "other")], usesListing: usesListing,
                    steps: [.init(replies: false), .init()])
                let outcome = await siblingRename(connector, stem: "new")
                XCTAssertNil(outcome.partial)
                XCTAssertEqual(outcome.files, SiblingRenameFixture.describe([(own, "audio"), (sibling, "other")]))
                XCTAssertEqual(outcome.moves, 2)
            }
        }
    }

    func testSiblingOfTheNewNameDoesNotHideACommittedRollback() async throws {
        for (target, sibling) in zip(Self.siblingNames, Self.siblingNames.reversed()) {
            let connector = SiblingRenameFixture([("/old.flac", "audio")],
                steps: [.init(replies: false, after: [.add(sibling, "other")]), .init(replies: false)])
            let outcome = await siblingRename(connector, stem: String(target.dropFirst().dropLast(5)))
            XCTAssertNil(outcome.partial, "The library must not follow a name that now belongs to another file")
            XCTAssertEqual(outcome.files, SiblingRenameFixture.describe([("/old.flac", "audio"), (sibling, "other")]))
        }
    }

    func testSiblingOfTheNewNameIsNotTakenForTheMovedFile() async throws {
        // The move never happened: another client took the file away and left a copy under the other spelling.
        for (target, sibling) in zip(Self.siblingNames, Self.siblingNames.reversed()) {
            for usesListing in [false, true] {
                let connector = SiblingRenameFixture([("/old.flac", "audio")], usesListing: usesListing,
                    steps: [.init(commits: false, after: [.rename("/old.flac", "/elsewhere.flac"), .add(sibling, "audio")])])
                let outcome = await siblingRename(connector, stem: String(target.dropFirst().dropLast(5)))
                XCTAssertNil(outcome.partial)
                XCTAssertEqual(outcome.moves, 1)
                XCTAssertEqual(outcome.files, SiblingRenameFixture.describe([("/elsewhere.flac", "audio"), (sibling, "audio")]))
            }
        }
    }

    func testSiblingOfTheSongIsNotTakenForTheRestoredFile() async throws {
        for (own, sibling) in zip(Self.siblingNames, Self.siblingNames.reversed()) {
            for usesListing in [false, true] {
                let connector = SiblingRenameFixture([(own, "audio")], usesListing: usesListing, steps: [.init(replies: false),
                    .init(commits: false, after: [.rename("/new.flac", "/elsewhere.flac"), .add(sibling, "audio")])])
                let outcome = await siblingRename(connector, stem: "new")
                XCTAssertNotNil(outcome.partial, "The song's own file was not restored")
                XCTAssertEqual(outcome.partial.map { Array($0.filePath.utf8) }, Array(own.utf8), "Nothing is left at the new name")
            }
        }
    }

    func testSiblingDoesNotWeakenTheGuardAgainstChangedContents() async throws {
        let (own, sibling) = (Self.siblingNames[0], Self.siblingNames[1])
        // Edited right after the lost move: unconfirmed, so it is not moved back.
        var connector = SiblingRenameFixture([(own, "audio"), (sibling, "other")],
            steps: [.init(replies: false, after: [.change("/new.flac", "edited")])])
        var outcome = await siblingRename(connector, stem: "new")
        XCTAssertNil(outcome.partial)
        XCTAssertEqual(outcome.moves, 1)
        XCTAssertEqual(outcome.files, SiblingRenameFixture.describe([("/new.flac", "edited"), (sibling, "other")]))
        // Edited just before the rollback: refused, and the library follows the listed file.
        connector = SiblingRenameFixture([(own, "audio"), (sibling, "other")],
            steps: [.init(replies: false), .init(before: [.change("/new.flac", "edited")])])
        outcome = await siblingRename(connector, stem: "new")
        XCTAssertEqual(outcome.partial?.filePath, "/new.flac")
        XCTAssertEqual(outcome.files, SiblingRenameFixture.describe([("/new.flac", "edited"), (sibling, "other")]))
        // Edited after a rollback whose reply was lost: not confirmed as restored, and the empty new name is not used.
        connector = SiblingRenameFixture([(own, "audio"), (sibling, "other")],
            steps: [.init(replies: false), .init(replies: false, after: [.change(own, "edited")])])
        outcome = await siblingRename(connector, stem: "new")
        XCTAssertEqual(outcome.partial.map { Array($0.filePath.utf8) }, Array(own.utf8))
        XCTAssertEqual(outcome.files, SiblingRenameFixture.describe([(own, "edited"), (sibling, "other")]))
    }

    @MainActor
    func testLibraryReplacementKeepsPlaylistAndLikedState() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        await library.whenReady()
        let connector = RenameFixture()
        library.addSongs([connector.song])
        await library.waitForPendingIndex()
        library.toggleLiked(songID: connector.song.id)
        let playlist = library.createPlaylist(name: "Keep membership")
        library.add(songIDs: [connector.song.id], toPlaylist: playlist.id)
        let result = try await connector.renameSongFile(connector.song, stem: "new")
        library.replaceSong(result.song)
        XCTAssertTrue(library.isLiked(songID: connector.song.id))
        XCTAssertEqual(library.songs(forPlaylist: playlist.id).map(\.id), [connector.song.id])
        XCTAssertEqual(library.storedSong(id: connector.song.id)?.filePath, "/new.flac")
    }
}

/// 带条件的 MOVE 先按给定的状态码答，PROPFIND 报出固定的强 ETag。按路径第一段区分用例。
private final class ConditionalMoveDAVProtocol: URLProtocol, @unchecked Sendable {
    private struct State {
        var etag: String
        var moveStatuses: [Int]
        var requests: [URLRequest] = []
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var states: [String: State] = [:]

    static func prepare(_ id: String, etag: String, moveStatuses: [Int]) {
        lock.withLock { states[id] = State(etag: etag, moveStatuses: moveStatuses) }
    }

    static func requests(_ id: String) -> [URLRequest] {
        lock.withLock { states[id]?.requests ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let id = url.path.split(separator: "/").first.map(String.init) else { return }
        var status = 201
        var body = Data()
        var headers = ["Content-Length": "0"]
        Self.lock.withLock {
            guard var state = Self.states[id] else { return }
            state.requests.append(request)
            switch request.httpMethod {
            case "PROPFIND":
                status = 207
                body = Data("""
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:"><D:response><D:href>\(url.path)</D:href><D:propstat><D:prop>
                <D:getcontentlength>8</D:getcontentlength><D:getetag>\(state.etag)</D:getetag>
                <D:resourcetype/></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>
                """.utf8)
                headers = ["Content-Type": "application/xml", "Content-Length": "\(body.count)"]
            case "MOVE":
                status = state.moveStatuses.isEmpty ? 204 : state.moveStatuses.removeFirst()
            case "DELETE":
                status = 204
            default:
                status = 201
            }
            Self.states[id] = state
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class RenameDAVProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requests: [String: URLRequest] = [:]
    static func takeRequest(_ id: String) -> URLRequest? { lock.withLock { requests.removeValue(forKey: id) } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let id = url.path.split(separator: "/").first else { return }
        Self.lock.withLock { Self.requests[String(id)] = request }
        let response = HTTPURLResponse(url: url, statusCode: 201, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "0"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class SynologyMovedFilesProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let payload: [String: Any]
        if url.path == "/webapi/auth.cgi" {
            payload = ["sid": "fixture"]
        } else {
            let files: [[String: Any]] = ["Old.flac", "New.flac"].map {
                ["name": $0, "path": "/Music/" + $0, "isdir": false, "additional": ["size": 4096]]
            }
            payload = ["total": files.count, "files": files]
        }
        let body = try! JSONSerialization.data(withJSONObject: ["success": true, "data": payload])
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                              headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// 一张三轨的整轨镜像。名字里带 refused 的那台主机不给 .cue;整轨的文件头两台都读不到。
private final class SynologyCueSheetProtocol: URLProtocol, @unchecked Sendable {
    private static let sheet = Data("""
    FILE "Sample.wav" WAVE
      TRACK 01 AUDIO
        TITLE "Sample Track 1"
        INDEX 01 00:00:00
      TRACK 02 AUDIO
        TITLE "Sample Track 2"
        INDEX 01 11:40:00
      TRACK 03 AUDIO
        TITLE "Sample Track 3"
        INDEX 01 23:20:00
    """.utf8)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        var status = 200
        let body: Data
        if query.first(where: { $0.name == "api" })?.value == "SYNO.FileStation.Download" {
            let isSheet = query.first(where: { $0.name == "path" })?.value == "/Music/Sample.cue"
            let isServed = isSheet && url.host?.contains("refused") == false
            status = isServed ? 200 : 404
            body = isServed ? Self.sheet : Data()
        } else {
            let files: [[String: Any]] = [
                ["name": "Sample.wav", "path": "/Music/Sample.wav", "isdir": false, "additional": ["size": 280_955_852]],
                ["name": "Sample.cue", "path": "/Music/Sample.cue", "isdir": false, "additional": ["size": Self.sheet.count]]
            ]
            let payload: [String: Any] = url.path == "/webapi/auth.cgi" ? ["sid": "fixture"] : ["total": files.count, "files": files]
            body = try! JSONSerialization.data(withJSONObject: ["success": true, "data": payload])
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class SynologyDiscFormatErrorProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        if url.path == "/webapi/auth.cgi" {
            let body = try! JSONSerialization.data(withJSONObject: ["success": true, "data": ["sid": "fixture"]])
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if query.first(where: { $0.name == "api" })?.value == "SYNO.FileStation.Download" {
            let range = request.value(forHTTPHeaderField: "Range") ?? ""
            var sector = Data(repeating: 0, count: 2048)
            if range.hasPrefix("bytes=1044480-") {
                sector.replaceSubrange(0..<8, with: Data("SACDMTOC".utf8))
                sector[8] = 1 // Master TOC with no playable area triggers Failure.invalidTable.
            }
            let headers = ["Content-Type": "application/octet-stream", "Content-Range": "\(range.replacingOccurrences(of: "=", with: " "))/\(600 * 2048)"]
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: sector)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let files: [[String: Any]] = [
            ["name": "Broken.iso", "path": "/Music/Broken.iso", "isdir": false, "additional": ["size": 600 * 2048]],
            ["name": "Sibling.flac", "path": "/Music/Sibling.flac", "isdir": false, "additional": ["size": 4096]]
        ]
        let body = try! JSONSerialization.data(withJSONObject: ["success": true, "data": ["total": 2, "files": files]])
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private actor RenameFixture: PathFileRenameConnector {
    enum Failure: Sendable { case beforeAudio, lostReply, lostRollbackReply, rollback, readback }
    nonisolated let sourceID = "rename-fixture"
    nonisolated let supportsSidecarWriting = true
    nonisolated var song: Song {
        var song = Song(id: "stable-id", title: "Title", fileFormat: .flac,
            filePath: "/old.flac", sourceID: sourceID, fileSize: 8, lyricsFileName: "/old.lrc")
        song.revision = "audio"
        return song
    }
    let failure: Failure?
    var files: [String: String] = ["/old.flac": "audio", "/old.lrc": "lyrics"]
    private(set) var moveCount = 0
    var paths: Set<String> { Set(files.keys) }
    init(failure: Failure? = nil) { self.failure = failure }
    func restoreOldName() { files["/old.flac"] = "another-audio" }
    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        files.map { .init(name: ($0.key as NSString).lastPathComponent, path: $0.key,
            isDirectory: false, size: 8, modifiedDate: Date(timeIntervalSince1970: 100), revision: $0.value) }
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
    func metadataWritebackState(for path: String) async throws -> EmbeddedMetadataRemoteFileState {
        if failure == .readback && path == "/new.flac" { throw URLError(.networkConnectionLost) }
        guard let revision = files[path] else { throw SourceError.fileNotFound(path) }
        return .init(fileSize: 8, modifiedDate: Date(timeIntervalSince1970: 100), revision: revision)
    }
    func replaceMetadataFile(at path: String, with localURL: URL, expected: EmbeddedMetadataRemoteFileState) async throws {
        throw SongFileRenameError.unsupported
    }
    func moveFileWithoutReplacing(from: String, to: String, expected: EmbeddedMetadataRemoteFileState) async throws {
        moveCount += 1
        if from == "/old.flac", failure == .beforeAudio || failure == .rollback || failure == .lostRollbackReply { throw POSIXError(.EACCES) }
        if from == "/new.lrc", failure == .rollback { throw POSIXError(.EACCES) }
        guard files[to] == nil else { throw POSIXError(.EEXIST) }
        guard files[from] == expected.revision else { throw EmbeddedMetadataWritebackSourceError.conflict }
        files[to] = files.removeValue(forKey: from)
        if from == "/old.flac", failure == .lostReply { throw URLError(.networkConnectionLost) }
        if from == "/new.lrc", failure == .lostRollbackReply { throw URLError(.networkConnectionLost) }
    }
}

/// An in-memory folder that compares names byte for byte. Each move call takes the next step;
/// `before` and `after` are what other clients do around it.
private actor SiblingRenameFixture: PathFileRenameConnector {
    enum Edit: Sendable { case add(String, String), change(String, String), rename(String, String) }
    struct Step: Sendable { var before: [Edit] = [], commits = true, replies = true, after: [Edit] = [] }
    nonisolated let sourceID = "sibling-rename-fixture"
    nonisolated let supportsSidecarWriting = true
    nonisolated let song: Song
    /// Looks a path up in the folder listing, as Synology does, instead of asking for that exact path.
    let usesListing: Bool
    private var files: [(path: String, revision: String)]
    private var steps: [Step]
    private(set) var moveCount = 0
    var listed: [String] { Self.describe(files) }
    /// Scalars rather than `String` equality, so that the two spellings compare as different.
    static func describe(_ files: [(String, String)]) -> [String] {
        files.map { "\($0.0.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " ")) = \($0.1)" }.sorted()
    }
    init(_ files: [(String, String)], usesListing: Bool = false, steps: [Step]) {
        self.files = files.map { (path: $0.0, revision: $0.1) }
        self.usesListing = usesListing
        self.steps = steps
        var song = Song(id: "stable-id", title: "Title", fileFormat: .flac, filePath: files[0].0, sourceID: sourceID, fileSize: 8)
        song.revision = files[0].1
        self.song = song
    }
    private func index(of path: String) -> Int? { files.firstIndex { $0.path.utf8.elementsEqual(path.utf8) } }
    private func apply(_ edits: [Edit]) {
        for edit in edits {
            switch edit {
            case .add(let path, let revision): files.append((path: path, revision: revision))
            case .change(let path, let revision): if let index = index(of: path) { files[index].revision = revision }
            case .rename(let path, let new): if let index = index(of: path) { files[index].path = new }
            }
        }
    }
    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        files.map { .init(name: ($0.path as NSString).lastPathComponent, path: $0.path,
            isDirectory: false, size: 8, modifiedDate: Date(timeIntervalSince1970: 100), revision: $0.revision) }
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
    func metadataWritebackState(for path: String) async throws -> EmbeddedMetadataRemoteFileState {
        if usesListing { return try await listedMetadataWritebackState(for: path) }
        guard let index = index(of: path) else { throw SourceError.fileNotFound(path) }
        return .init(fileSize: 8, modifiedDate: Date(timeIntervalSince1970: 100), revision: files[index].revision)
    }
    func replaceMetadataFile(at path: String, with localURL: URL, expected: EmbeddedMetadataRemoteFileState) async throws {
        throw SongFileRenameError.unsupported
    }
    func moveFileWithoutReplacing(from: String, to: String, expected: EmbeddedMetadataRemoteFileState) async throws {
        moveCount += 1
        let step = steps.isEmpty ? Step() : steps.removeFirst()
        apply(step.before)
        defer { apply(step.after) }
        guard step.commits else { throw URLError(.networkConnectionLost) }
        guard index(of: to) == nil else { throw POSIXError(.EEXIST) }
        guard let index = index(of: from), files[index].revision == expected.revision else {
            throw EmbeddedMetadataWritebackSourceError.conflict
        }
        files[index].path = to
        if !step.replies { throw URLError(.networkConnectionLost) }
    }
}

private final class RenameTestFileManager: FileManager, @unchecked Sendable {
    let root: URL
    init(root: URL) { self.root = root; super.init() }
    override func urls(for directory: FileManager.SearchPathDirectory,
                       in domainMask: FileManager.SearchPathDomainMask) -> [URL] { [root] }
}
