import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class LocalReferenceFileChangeTests: XCTestCase {
    private let timestamp = Date(timeIntervalSince1970: 1_750_000_000)

    private func write(_ title: String, to file: URL, artist: String? = nil, lyrics: String? = nil, atomically: Bool = false) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        func frame(_ key: String, _ value: String) -> Data {
            let text = Data([0]) + Data(value.utf8)
            return Data(key.utf8) + Data([0, 0, 0, UInt8(text.count), 0, 0]) + text
        }
        var tags = frame("TIT2", title)
        if let artist { tags.append(frame("TPE1", artist)) }
        if let lyrics {
            let payload = Data([0]) + Data("eng".utf8) + Data([0]) + Data(lyrics.utf8)
            tags.append(Data("USLT".utf8) + Data([0, 0, 0, UInt8(payload.count), 0, 0]) + payload)
        }
        tags.append(Data(repeating: 0, count: 100 - tags.count))
        var bytes = Data([0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, 100]) + tags
        let audio = Data([0xFF, 0xFB, 0x90, 0x64]) + Data(repeating: 0, count: 413)
        for _ in 0..<100 { bytes.append(audio) }
        try bytes.write(to: file, options: atomically ? .atomic : [])
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: file.path)
    }

    private func scanned(_ local: LocalFileSource, existing: [Song] = []) async throws -> [Song] {
        var songs: [Song] = []
        for try await row in try await local.scanSongs(from: "/", existingSongs: existing) { songs.append(row.song) }
        return songs
    }

    func testCueLyricsWritebackKeepsEachTrackAndTheAlbumDocument() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try write("Disc", to: root.appendingPathComponent("Disc.mp3"))
        let cue = root.appendingPathComponent("Disc.cue")
        try Data("""
            FILE "Disc.mp3" MP3
              TRACK 01 AUDIO
                TITLE "North Window"
                INDEX 01 00:00:00
              TRACK 02 AUDIO
                TITLE "Quiet Pier"
                INDEX 01 00:01:00
            """.utf8).write(to: cue)
        let shared = root.appendingPathComponent("Disc.lrc")
        let albumLyrics = Data("[00:00.00]All the lamps along the quay".utf8)
        try albumLyrics.write(to: shared)
        let source = LocalFileSource(sourceID: UUID().uuidString, basePath: root)
        let songs = try await scanned(source)
        let first = try XCTUnwrap(songs.first { $0.trackNumber == 1 })
        var second = try XCTUnwrap(songs.first { $0.trackNumber == 2 })
        // Older rows can carry a scraped track number and the shared image reference.
        second.trackNumber = 1
        second.lyricsFileName = "/Disc.lrc"
        let writer = SidecarWriteService.shared
        func save(_ text: String, for song: Song, fillOnly: Bool = false) async -> SidecarWriteService.WriteResult {
            await writer.writeSidecars(for: song, using: source, coverData: nil,
                lyricsLines: LyricsParser.parse(text), lyricsContent: text, keepsExistingFiles: fillOnly)
        }
        let north = "[00:00.00]The north window keeps the amber light"
        let pier = "[00:00.00]Three quiet boats wait here"
        let revised = "[00:00.00]Four quiet boats wait here"
        let a = await save(north, for: first, fillOnly: true)
        let b = await save(pier, for: second)
        let c = await save(revised, for: second)
        XCTAssertEqual(a.verifiedLyricsWrite?.target.fileName, "01 North Window.lrc", a.errors.joined())
        XCTAssertEqual(b.verifiedLyricsWrite?.target.fileName, "02 Quiet Pier.lrc", b.errors.joined())
        XCTAssertEqual(c.verifiedLyricsWrite?.target.replacesExistingFile, true, c.errors.joined())
        for (song, expected) in [(first, north), (second, revised)] {
            let document = try await LyricsLoader.authoritativeLyricsFile(for: song, connector: source)
            let file = try XCTUnwrap(document)
            let bytes = try await source.fetchRange(path: file.path, offset: 0, length: file.size)
            XCTAssertEqual(bytes, Data(expected.utf8))
        }
        try Data("unreadable".utf8).write(to: cue)
        let failed = await save(pier, for: second)
        XCTAssertFalse(failed.lyricsWritten)
        XCTAssertFalse(failed.errors.isEmpty)
        XCTAssertEqual(try Data(contentsOf: shared), albumLyrics)
    }

    func testExternalEmbeddedReplacementUpdatesDefaultAndRetainsExplicitSavedCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = root.appendingPathComponent("Album/Track.mp3")
        let source = MusicSource(id: UUID().uuidString, name: "Folder", type: .local, basePath: root.path)
        let local = LocalFileSource(sourceID: source.id, basePath: root)
        try write("Amber", to: file, lyrics: "Earlier words")
        let first = try await scanned(local)
        let read = try await local.refreshedLocalSong(XCTUnwrap(first.first), notified: true)
        let song = try XCTUnwrap(read)
        let assets = MetadataAssetStore.shared
        addTeardownBlock {
            await assets.invalidateCaches(forSongIDs: [song.id])
            try? FileManager.default.removeItem(at: root)
        }
        let keep = LyricsDocumentSource.embedded.stamped(LyricsParser.parse("Deliberately kept"))
        let stored = await assets.cachedLyrics(forSongID: song.id)
        let original = try XCTUnwrap(stored)
        _ = await assets.cacheLyrics(keep, forSongID: song.id, force: true)
        _ = await assets.cacheLyrics(original, forSongID: song.id, force: true, previousVersion: .keep)

        try write("Amber", to: file, lyrics: "Changed words", atomically: true)
        _ = try await local.refreshedLocalSong(song, notified: true)
        let refreshed = await assets.cachedLyrics(forSongID: song.id)
        XCTAssertEqual(refreshed?.map(\.text), ["Changed words"])
        let versions = await assets.lyricsSourceCollection(forSongID: song.id)
        XCTAssertFalse(versions.candidates.contains { $0.lines.first?.text == "Earlier words" })
        XCTAssertTrue(versions.candidates.contains { versions.isKept($0.id) && $0.lines.first?.text == "Deliberately kept" })

        let fields = try EmbeddedLyricsArchive.entries(in: Data(contentsOf: file), fileExtension: "mp3")
        var selection = LyricsVersionPreferences()
        selection.selectedID = "embedded:" + (try XCTUnwrap(fields.first)).id
        selection.selectedLines = try XCTUnwrap(refreshed)
        try await assets.chooseLyricsVersion(selection, lines: selection.selectedLines, forSongID: song.id)
        try write("Amber", to: file, lyrics: "Another edit", atomically: true)
        _ = try await local.refreshedLocalSong(song, notified: true)
        let afterPinnedFieldChanged = await assets.cachedLyrics(forSongID: song.id)
        XCTAssertEqual(afterPinnedFieldChanged?.map(\.text), ["Another edit"])

    }

    func testIndependentCopiesConvergeOnlyAfterEachFileChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceID = UUID().uuidString
        let mac = LocalFileSource(sourceID: sourceID, basePath: root.appendingPathComponent("Mac"))
        let phone = LocalFileSource(sourceID: sourceID, basePath: root.appendingPathComponent("Phone"))
        let a = root.appendingPathComponent("Mac/Album/Track.mp3")
        let b = root.appendingPathComponent("Phone/Album/Track.mp3")
        try write("Amber", to: a)
        try write("Amber", to: b)
        let firstMac = try await scanned(mac)
        let firstPhone = try await scanned(phone)
        let macRead = try await mac.refreshedLocalSong(XCTUnwrap(firstMac.first), notified: true)
        let phoneRead = try await phone.refreshedLocalSong(XCTUnwrap(firstPhone.first), notified: true)
        let original = try XCTUnwrap(macRead)
        let other = try XCTUnwrap(phoneRead)
        XCTAssertEqual(original.title, "Amber")
        XCTAssertEqual(original.id, other.id)
        try write("Cedar", to: a)
        let afterScan = try await scanned(mac, existing: [original])
        let updated = try XCTUnwrap(afterScan.first)
        XCTAssertEqual(updated.title, "Cedar")
        XCTAssertEqual(updated.id, original.id)
        XCTAssertEqual(updated.dateAdded, original.dateAdded)
        XCTAssertEqual(updated.fileSize, original.fileSize)
        XCTAssertEqual(updated.lastModified, original.lastModified)
        XCTAssertNotEqual(updated.revision, original.revision)
        let unchanged = try await phone.refreshedLocalSong(other, notified: false)
        XCTAssertNil(unchanged)
        let unchangedScan = try await scanned(phone, existing: [other])
        XCTAssertEqual(unchangedScan.first?.title, "Amber")
        try write("Cedar", to: b, atomically: true)
        let delivered = try await phone.refreshedLocalSong(other, notified: false)
        XCTAssertEqual(delivered?.title, "Cedar")
        XCTAssertNil(delivered?.userMetadataEditedAt)
        var edited = other
        edited.title = "My title"
        edited.userMetadataEditedAt = Date()
        let protected = try await phone.refreshedLocalSong(edited, notified: true)
        XCTAssertEqual(protected?.title, edited.title)
        XCTAssertEqual(protected?.userMetadataEditedAt, edited.userMetadataEditedAt)
        let source = MusicSource(id: sourceID, name: "Local", type: .local)
        XCTAssertFalse(PeerScanSeedStore.isEligible(source))
        XCTAssertTrue(MusicSourceCloudSyncPolicy.eligibleSongs([updated], sources: [source]).isEmpty)
    }

    func testCoordinatedFolderEditRefreshesOnlyTheReportedFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Music", isDirectory: true)
        let file = directory.appendingPathComponent("Album/Track.mp3")
        let sibling = directory.appendingPathComponent("Other/Track.mp3")
        try write("Amber", to: file)
        try write("Amber", to: sibling)
        let source = MusicSource(id: UUID().uuidString, name: "Folder", type: .local, basePath: directory.path)
        #if os(iOS)
        // A mobile picker returns a minimal bookmark. On Mac the fixture is
        // already accessible under the test host's temporary directory.
        let bookmark = try directory.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(bookmark, forKey: "primuse.localBookmark." + source.id)
        defer { LocalBookmarkStore.remove(sourceID: source.id) }
        #endif
        let local = LocalFileSource(sourceID: source.id, basePath: directory)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in local })
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("Library"))
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("Sources"))
        store.add(source)
        var expectsFolderDiscovery = false
        let scan = ScanService(fileManager: LocalRefreshTestFileManager(root: root), connectorProvider: { _ in
            XCTAssertTrue(expectsFolderDiscovery, "A known file edit should not launch directory discovery")
            return local
        }, diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) })
        scan.automaticScansAllowed = { true }
        let initial = try await scanned(local)
        for song in initial {
            let read = try await local.refreshedLocalSong(song, notified: true)
            library.addSongs([try XCTUnwrap(read)], pruneMissingSongs: false)
        }
        let target = try XCTUnwrap(library.songs.first { $0.filePath == "/Album/Track.mp3" })
        let untouched = try XCTUnwrap(library.songs.first { $0.filePath == "/Other/Track.mp3" })
        var enabled = true
        let service = LocalReferenceRefreshService(sourcesStore: store, sourceManager: manager, library: library,
            scanService: scan, scraperService: MusicScraperService(sourceManager: manager, checkpointDirectory: root),
            automaticRefreshEnabled: { _ in enabled }, automaticWorkAllowed: { true })
        service.start()
        defer { service.stop() }
        func hasPresenter() -> Bool {
            NSFileCoordinator.filePresenters.contains { $0.presentedItemURL?.resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path }
        }
        for _ in 0..<100 where !hasPresenter() { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(hasPresenter())
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: file, options: [], error: &coordinationError) { url in
            do { try write("Cedar", to: url) } catch { writeError = error }
        }
        XCTAssertNil(coordinationError)
        XCTAssertNil(writeError)
        for _ in 0..<160 where library.storedSong(id: target.id)?.title != "Cedar" {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(library.storedSong(id: target.id)?.title, "Cedar")
        XCTAssertEqual(library.storedSong(id: untouched.id)?.title, "Amber")
        #if os(macOS)
        // Command-line editors can modify the physical file without coordinating a write.
        try write("Maple", to: file)
        for _ in 0..<160 where library.storedSong(id: target.id)?.title != "Maple" {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(library.storedSong(id: target.id)?.title, "Maple")
        XCTAssertEqual(library.storedSong(id: untouched.id)?.title, "Amber")
        #endif
        service.stop()
        try write("Birch", to: file, atomically: true)
        service.start()
        service.verifyWhenVisible(target)
        service.verifyWhenVisible(untouched)
        for _ in 0..<160 where library.storedSong(id: target.id)?.title != "Birch" {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(library.storedSong(id: target.id)?.title, "Birch")
        XCTAssertEqual(library.storedSong(id: untouched.id)?.title, "Amber")
        expectsFolderDiscovery = true
        let destination = sibling.deletingLastPathComponent().appendingPathComponent("Moved.mp3")
        let mover = NSFileCoordinator()
        mover.coordinate(writingItemAt: file, options: .forMoving, writingItemAt: destination, options: [],
                         error: &coordinationError) { from, to in
            do {
                try FileManager.default.moveItem(at: from, to: to)
                mover.item(at: from, didMoveTo: to)
            } catch { writeError = error }
        }
        XCTAssertNil(coordinationError)
        XCTAssertNil(writeError)
        func moveWasIndexed() -> Bool {
            !library.songs.contains { $0.filePath == "/Album/Track.mp3" }
                && library.songs.contains { $0.filePath == "/Other/Moved.mp3" }
        }
        // The old path gets one short grace retry before it counts as gone.
        for _ in 0..<300 where !moveWasIndexed() { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(moveWasIndexed())
        XCTAssertEqual(library.storedSong(id: untouched.id)?.title, "Amber")
        enabled = false
        service.refreshPreferences()
        XCTAssertFalse(hasPresenter())
        try await library.persistNowAndWait().get()
    }

    func testLegacyBaselineAndExplicitNotificationWhenProviderPreservesAllStamps() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Track.mp3")
        let local = LocalFileSource(sourceID: UUID().uuidString, basePath: root)
        try write("Amber", to: file, artist: "River Room")
        let initial = try await scanned(local)
        let read = try await local.refreshedLocalSong(XCTUnwrap(initial.first), notified: true)
        var legacy = try XCTUnwrap(read)
        legacy.revision = legacy.revision?.components(separatedBy: "|").first
        XCTAssertEqual(legacy.artistName, "River Room")
        let originalState = try await local.metadataWritebackState(for: legacy.filePath)
        XCTAssertTrue(originalState.matchesScannedSong(legacy))
        let remoteState = EmbeddedMetadataRemoteFileState(fileSize: originalState.fileSize, modifiedDate: originalState.modifiedDate,
                                                         revision: originalState.revision)
        XCTAssertFalse(remoteState.matchesScannedSong(legacy))
        try write("Cedar", to: file)
        let updatedState = try await local.metadataWritebackState(for: legacy.filePath)
        XCTAssertFalse(updatedState.matchesScannedSong(legacy))
        var unversioned = legacy
        unversioned.revision = nil
        let rescanned = try await scanned(local, existing: [unversioned])
        XCTAssertEqual(rescanned.first?.title, "Cedar")
        legacy.revision = updatedState.revision
        let skipped = try await local.refreshedLocalSong(legacy, notified: false)
        XCTAssertNil(skipped)
        let notified = try await local.refreshedLocalSong(legacy, notified: true)
        XCTAssertEqual(notified?.title, "Cedar")
        XCTAssertNil(notified?.artistName)
    }

    func testReferencePathsRespectIndividualFilesAndNamedRoots() {
        let root = URL(fileURLWithPath: "/media/Album", isDirectory: true)
        let reference = LocalBookmarkStore.ResolvedReference(virtualPathComponent: "Album (2)", url: root, isDirectory: true)
        XCTAssertEqual(reference.sourcePath(for: root.appendingPathComponent("Disc/Track.mp3")), "/Album (2)/Disc/Track.mp3")
        XCTAssertNil(reference.sourcePath(for: URL(fileURLWithPath: "/media/Album2/Track.mp3")))
        let file = root.appendingPathComponent("Track.mp3")
        let single = LocalBookmarkStore.ResolvedReference(virtualPathComponent: "Track (2).mp3", url: file, isDirectory: false)
        XCTAssertEqual(single.sourcePath(for: file), "/Track (2).mp3")
        XCTAssertNil(single.sourcePath(for: root.appendingPathComponent("Other.mp3")))
    }

    #if os(macOS)
    func testFileEventsReportOnlyTheIndividuallySelectedFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let selected = root.appendingPathComponent("Track.mp3")
        let other = root.appendingPathComponent("Other.mp3")
        try write("Amber", to: selected)
        try write("Amber", to: other)
        let changed = expectation(description: "Selected file changed")
        changed.assertForOverFulfill = false
        let reference = LocalBookmarkStore.ResolvedReference(virtualPathComponent: "Track (2).mp3", url: selected, isDirectory: false)
        let stream = try XCTUnwrap(MacLocalReferenceEvents(references: [reference]) { events in
            for event in events {
                switch event {
                case .item("/Track (2).mp3"): changed.fulfill()
                // The date reset after the write can arrive as its own event.
                case .check("/Track (2).mp3"): break
                default: XCTFail("Unselected path was reported")
                }
            }
        })
        try write("Cedar", to: other)
        try write("Cedar", to: selected)
        await fulfillment(of: [changed], timeout: 8)
        withExtendedLifetime(stream) {}
    }

    /// Tag editors and iCloud rename a finished copy over the file.
    func testAtomicSaveOfAnIndividualFileIsAChangeNotARemoval() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let selected = root.appendingPathComponent("Track.mp3")
        try write("Amber", to: selected)
        let changed = expectation(description: "Replaced file reported as changed")
        changed.assertForOverFulfill = false
        let reference = LocalBookmarkStore.ResolvedReference(virtualPathComponent: "Track.mp3", url: selected, isDirectory: false)
        let stream = try XCTUnwrap(MacLocalReferenceEvents(references: [reference]) { events in
            for event in events {
                switch event {
                case .item("/Track.mp3"): changed.fulfill()
                case .check("/Track.mp3"): break
                default: XCTFail("An atomic save was reported as \(event)")
                }
            }
        })
        try write("Cedar", to: selected, atomically: true)
        await fulfillment(of: [changed], timeout: 8)
        withExtendedLifetime(stream) {}
    }

    /// The bookmark and the event stream can spell the same file differently.
    func testIndividualFileMatchesOtherSpellingsOfItsPath() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "Caf\u{E9} \u{2013} \u{6668}\u{5149}\u{FF08}\u{73B0}\u{573A}\u{FF09}.mp3"
        let selected = root.appendingPathComponent(name)
        try write("Amber", to: selected)
        // Decomposed form of the same name.
        var spellings = [root.appendingPathComponent(name.decomposedStringWithCanonicalMapping)]
        let path = root.path
        if path.hasPrefix("/private/var/") {
            spellings.append(URL(fileURLWithPath: String(path.dropFirst("/private".count))).appendingPathComponent(name))
        } else if path.hasPrefix("/var/") {
            spellings.append(URL(fileURLWithPath: "/private" + path).appendingPathComponent(name))
        }
        if try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false {
            spellings.append(root.appendingPathComponent(name.uppercased()))
        }
        var streams: [MacLocalReferenceEvents] = []
        var expectations: [XCTestExpectation] = []
        for (index, spelling) in spellings.enumerated() {
            let changed = expectation(description: "Spelling \(index) matched")
            changed.assertForOverFulfill = false
            expectations.append(changed)
            let reference = LocalBookmarkStore.ResolvedReference(virtualPathComponent: "Track.mp3", url: spelling, isDirectory: false)
            streams.append(try XCTUnwrap(MacLocalReferenceEvents(references: [reference]) { events in
                if events.contains(.item("/Track.mp3")) { changed.fulfill() }
            }))
        }
        try write("Cedar", to: selected)
        await fulfillment(of: expectations, timeout: 8)
        withExtendedLifetime(streams) {}
    }

    /// Primuse's own writeback lands as a rename onto the song; the watcher
    /// sees the file exactly as written and does not read it again.
    func testWatcherSkipsTheFileThisAppJustWrote() async throws {
        let folder = try await makeWatchedFolder()
        defer { folder.service.stop() }
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp3")
        defer { try? FileManager.default.removeItem(at: staging) }
        try write("Fir", to: staging)
        let before = try await folder.local.metadataWritebackState(for: folder.target.filePath)
        try await folder.local.replaceMetadataFile(at: folder.target.filePath, with: staging, expected: before)
        let after = try await folder.local.metadataWritebackState(for: folder.target.filePath)
        var written = try XCTUnwrap(folder.library.storedSong(id: folder.target.id))
        written.title = "Fir"
        written.revision = after.revision
        written.fileSize = after.fileSize
        written.lastModified = after.modifiedDate
        folder.library.replaceSong(written)
        let rereads = folder.service.activity.reread
        for _ in 0..<200 where folder.service.activity.ownWrite == 0 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(folder.service.activity.ownWrite, 0)
        XCTAssertEqual(folder.service.activity.reread, rereads)
        XCTAssertEqual(folder.library.storedSong(id: folder.target.id)?.title, "Fir")
        // Someone else's edit afterwards is read as usual.
        try write("Pine", to: folder.file)
        for _ in 0..<200 where folder.library.storedSong(id: folder.target.id)?.title != "Pine" {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(folder.library.storedSong(id: folder.target.id)?.title, "Pine")
    }
    #endif

    func testOwnWritebackIsRecognisedUntilSomeoneElseChangesTheFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Track.mp3")
        let local = LocalFileSource(sourceID: UUID().uuidString, basePath: root)
        try write("Amber", to: file)
        let initial = try await scanned(local)
        let read = try await local.refreshedLocalSong(XCTUnwrap(initial.first), notified: true)
        var song = try XCTUnwrap(read)
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp3")
        defer { try? FileManager.default.removeItem(at: staging) }
        try write("Cedar", to: staging)
        let before = try await local.metadataWritebackState(for: song.filePath)
        try await local.replaceMetadataFile(at: song.filePath, with: staging, expected: before)
        let after = try await local.metadataWritebackState(for: song.filePath)
        song.title = "Cedar"
        song.revision = after.revision
        song.fileSize = after.fileSize
        song.lastModified = after.modifiedDate
        for notified in [true, false] {
            let outcome = try await local.refreshLocalSong(song, notified: notified)
            guard case .ownWrite = outcome else { return XCTFail("Own write was read again: \(outcome)") }
        }
        let stillOwn = await local.isOwnWrite(song.filePath)
        XCTAssertTrue(stillOwn)
        try write("Maple", to: file)
        let outcome = try await local.refreshLocalSong(song, notified: true)
        guard case .updated(let reread) = outcome else { return XCTFail("External edit was not read: \(outcome)") }
        XCTAssertEqual(reread.title, "Maple")
        let ownAfterEdit = await local.isOwnWrite(song.filePath)
        XCTAssertFalse(ownAfterEdit)
    }

    func testUnfinishedOrMissingFilesAreDeferredInsteadOfDropped() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Track.mp3")
        let local = LocalFileSource(sourceID: UUID().uuidString, basePath: root)
        try write("Amber", to: file)
        let initial = try await scanned(local)
        let read = try await local.refreshedLocalSong(XCTUnwrap(initial.first), notified: true)
        let song = try XCTUnwrap(read)
        try Data(repeating: 0, count: 100).write(to: file)
        let partial = try await local.refreshLocalSong(song, notified: true)
        guard case .deferred(.changing) = partial else { return XCTFail("Partial file: \(partial)") }
        try FileManager.default.removeItem(at: file)
        let missing = try await local.refreshLocalSong(song, notified: true)
        guard case .deferred(.missing) = missing else { return XCTFail("Missing file: \(missing)") }
        try write("Cedar", to: file)
        let complete = try await local.refreshLocalSong(song, notified: false)
        guard case .updated(let updated) = complete else { return XCTFail("Complete file: \(complete)") }
        XCTAssertEqual(updated.title, "Cedar")
    }

    /// A notified change that cannot be read yet is retried; on iPhone the
    /// rest of the write produces no further notification.
    func testNotifiedChangeStillBeingWrittenIsReadOnceComplete() async throws {
        let folder = try await makeWatchedFolder()
        defer { folder.service.stop() }
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: folder.file, options: [], error: &coordinationError) { url in
            do { try Data(repeating: 0, count: 100).write(to: url) } catch { writeError = error }
        }
        XCTAssertNil(coordinationError)
        XCTAssertNil(writeError)
        let id = folder.target.id
        for _ in 0..<160 where !folder.service.retryingSongIDs.contains(id) { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(folder.service.retryingSongIDs.contains(id))
        XCTAssertEqual(folder.library.storedSong(id: id)?.title, "Amber")
        try write("Cedar", to: folder.file)
        for _ in 0..<300 where folder.library.storedSong(id: id)?.title != "Cedar" { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(folder.library.storedSong(id: id)?.title, "Cedar")
        XCTAssertFalse(folder.service.retryingSongIDs.contains(id))
    }

    private struct WatchedFolder {
        let file: URL
        let local: LocalFileSource
        let library: MusicLibrary
        let service: LocalReferenceRefreshService
        let target: Song
    }

    /// One watched folder with `/Album/Track.mp3` read into the library.
    private func makeWatchedFolder() async throws -> WatchedFolder {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Music", isDirectory: true)
        let file = directory.appendingPathComponent("Album/Track.mp3")
        try write("Amber", to: file)
        let source = MusicSource(id: UUID().uuidString, name: "Folder", type: .local, basePath: directory.path)
        #if os(iOS)
        let bookmark = try directory.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(bookmark, forKey: "primuse.localBookmark." + source.id)
        let sourceID = source.id
        addTeardownBlock { LocalBookmarkStore.remove(sourceID: sourceID) }
        #endif
        let local = LocalFileSource(sourceID: source.id, basePath: directory)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in local })
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("Library"))
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("Sources"))
        store.add(source)
        let scan = ScanService(fileManager: LocalRefreshTestFileManager(root: root), connectorProvider: { _ in local },
            diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) })
        scan.automaticScansAllowed = { true }
        for song in try await scanned(local) {
            let read = try await local.refreshedLocalSong(song, notified: true)
            library.addSongs([try XCTUnwrap(read)], pruneMissingSongs: false)
        }
        let target = try XCTUnwrap(library.songs.first { $0.filePath == "/Album/Track.mp3" })
        let service = LocalReferenceRefreshService(sourcesStore: store, sourceManager: manager, library: library,
            scanService: scan, scraperService: MusicScraperService(sourceManager: manager, checkpointDirectory: root),
            automaticRefreshEnabled: { _ in true }, automaticWorkAllowed: { true })
        service.start()
        func hasPresenter() -> Bool {
            NSFileCoordinator.filePresenters.contains {
                $0.presentedItemURL?.resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path
            }
        }
        for _ in 0..<100 where !hasPresenter() { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(hasPresenter())
        return WatchedFolder(file: file, local: local, library: library, service: service, target: target)
    }

    func testUbiquitousPlaceholderAndCloudPathDetection() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/Music", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
        }

        let trackURL = root.appendingPathComponent("Track.flac")
        let placeholderURL = UbiquitousPlaybackFile.evictedPlaceholderURL(for: trackURL)
        XCTAssertEqual(placeholderURL.lastPathComponent, ".Track.flac.icloud")
        try Data("stub".utf8).write(to: placeholderURL)

        let cloudBacked = await UbiquitousPlaybackFile.isCloudBacked(trackURL)
        XCTAssertTrue(cloudBacked)
        XCTAssertTrue(UbiquitousPlaybackFile.isEvictedPlaceholder(trackURL))
        let needsBefore = await UbiquitousPlaybackFile.needsDownload(trackURL)
        XCTAssertTrue(needsBefore)
        let snapBefore = UbiquitousPlaybackFile.snapshot(of: trackURL)
        XCTAssertEqual(snapBefore.status, .notDownloaded)

        try FileManager.default.removeItem(at: placeholderURL)
        try Data(repeating: 0x5A, count: 2048).write(to: trackURL)
        XCTAssertFalse(UbiquitousPlaybackFile.isEvictedPlaceholder(trackURL))
        let needsAfter = await UbiquitousPlaybackFile.needsDownload(trackURL)
        XCTAssertFalse(needsAfter)
    }

    func testCloudBackedLocalSourceCachesAndServesCachedFileWhenEvicted() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cloudDir = tempRoot.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/Music", isDirectory: true)
        let file = cloudDir.appendingPathComponent("Album/CloudTrack.mp3")
        try write("CloudTrack", to: file)
        let fileSize = ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? Int64) ?? 0
        XCTAssertGreaterThan(fileSize, 0)

        let source = MusicSource(
            id: "test-cloud-local-\(UUID().uuidString)",
            name: "iCloud Local",
            type: .local,
            basePath: cloudDir.path
        )
        let song = Song(
            id: "song-\(UUID().uuidString)",
            title: "CloudTrack",
            fileFormat: .mp3,
            filePath: "/Album/CloudTrack.mp3",
            sourceID: source.id,
            fileSize: fileSize
        )
        let local = LocalFileSource(sourceID: source.id, basePath: cloudDir)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in local })
        addTeardownBlock {
            await MainActor.run {
                manager.deleteAudioCache(for: song)
                CloudBackedLocalSourceRegistry.shared.unregister(sourceID: source.id)
            }
            try? FileManager.default.removeItem(at: tempRoot)
        }

        XCTAssertTrue(manager.isCloudBackedLocalSource(source))
        let initialURL = try await manager.resolveURL(for: song, acquirePlaybackCacheLease: false)
        XCTAssertEqual(initialURL.resolvingSymlinksInPath().path, file.resolvingSymlinksInPath().path)

        XCTAssertTrue(manager.cacheInBackground(song: song, cacheEnabled: true))
        await manager.waitForBackgroundAudioCache(for: song)

        let cachedURL = try XCTUnwrap(manager.cachedPlaybackURL(for: song))
        XCTAssertNotEqual(cachedURL.resolvingSymlinksInPath().path, file.resolvingSymlinksInPath().path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cachedURL.path))

        // Simulate iCloud eviction / original file missing: playback must resolve directly from cache.
        try FileManager.default.removeItem(at: file)
        let resolvedAfterEviction = try await manager.resolveURL(for: song, acquirePlaybackCacheLease: false)
        XCTAssertEqual(resolvedAfterEviction.resolvingSymlinksInPath().path, cachedURL.resolvingSymlinksInPath().path)
    }

    func testPlainLocalSourceDoesNotDuplicateIntoPlaybackCache() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let localDir = tempRoot.appendingPathComponent("PlainMusic", isDirectory: true)
        let file = localDir.appendingPathComponent("Album/PlainTrack.mp3")
        try write("PlainTrack", to: file)
        let fileSize = ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? Int64) ?? 0

        let source = MusicSource(
            id: "test-plain-local-\(UUID().uuidString)",
            name: "Plain Local",
            type: .local,
            basePath: localDir.path
        )
        let song = Song(
            id: "song-\(UUID().uuidString)",
            title: "PlainTrack",
            fileFormat: .mp3,
            filePath: "/Album/PlainTrack.mp3",
            sourceID: source.id,
            fileSize: fileSize
        )
        let local = LocalFileSource(sourceID: source.id, basePath: localDir)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in local })
        addTeardownBlock {
            await MainActor.run {
                manager.deleteAudioCache(for: song)
            }
            try? FileManager.default.removeItem(at: tempRoot)
        }

        XCTAssertFalse(manager.isCloudBackedLocalSource(source))
        // 先让这个源的缓存范围校验完:没校验时 `cacheInBackground` 在登记任务之前就返回了,
        // 测不到「本机源不复制进播放缓存」这一条。任务排上了、跑完了、没有缓存,才是这一条拦下的。
        let validated = await manager.prepareAutomaticOfflineDownload(song: song, forceRedownload: false)
        XCTAssertTrue(validated, "the plain local source's cache scope validates")
        XCTAssertTrue(manager.cacheInBackground(song: song, cacheEnabled: true), "a background cache task is scheduled")
        await manager.waitForBackgroundAudioCache(for: song)
        XCTAssertNil(manager.cachedPlaybackURL(for: song))
        XCTAssertFalse(FileManager.default.fileExists(atPath: manager.cacheURL(for: song).path))

        let resolved = try await manager.resolveURL(for: song, acquirePlaybackCacheLease: false)
        XCTAssertEqual(resolved.resolvingSymlinksInPath().path, file.resolvingSymlinksInPath().path)
    }

    private func storeBookmark(for directory: URL, sourceID: String) throws {
        #if os(macOS)
        try LocalBookmarkStore.save(sourceID: sourceID, url: directory)
        #else
        let bookmark = try directory.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        UserDefaults.standard.set(bookmark, forKey: "primuse.localBookmark." + sourceID)
        #endif
    }

    func testLocalFileSourceRecoversAfterLateMountThroughCachedSourceManagerConnector() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let volumeDir = tempRoot.appendingPathComponent("ExternalDisk", isDirectory: true)
        let trackRelPath = "/Album/Track.mp3"
        let file = volumeDir.appendingPathComponent("Album/Track.mp3")
        let fallbackDir = tempRoot.appendingPathComponent("FallbackShouldNotBeUsed", isDirectory: true)
        try write("LateMountTrack", to: file)
        try FileManager.default.createDirectory(at: fallbackDir, withIntermediateDirectories: true)
        let sourceID = "test-late-mount-\(UUID().uuidString)"
        try storeBookmark(for: volumeDir, sourceID: sourceID)
        addTeardownBlock { LocalBookmarkStore.remove(sourceID: sourceID); try? FileManager.default.removeItem(at: tempRoot) }
        try FileManager.default.removeItem(at: volumeDir)
        XCTAssertEqual(LocalBookmarkStore.resolveReferences(sourceID: sourceID)?.isEmpty, true)

        let source = MusicSource(id: sourceID, name: "External SSD", type: .local, basePath: fallbackDir.path,
            extraConfig: MusicSource.encodeScannedDirectories(["/"], into: nil, type: .local))
        let song = Song(id: "song-\(UUID())", title: "LateMountTrack", fileFormat: .mp3, filePath: trackRelPath, sourceID: source.id, fileSize: 4096)
        let local = LocalFileSource(sourceID: sourceID, basePath: fallbackDir)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in local })

        // Repeated probes while unplugged must hit the negative cache without repeated bookmark IPC.
        for _ in 0..<10 {
            let direct = await manager.directLocalFileURL(for: song)
            XCTAssertNil(direct)
            let outcome = try await local.refreshLocalSong(song, notified: false)
            guard case .deferred(.inaccessible) = outcome else {
                return XCTFail("Expected .deferred(.inaccessible) while volume is unplugged")
            }
        }
        let unpluggedCount = await local.referenceResolutionCount
        XCTAssertEqual(unpluggedCount, 1, "Unplugged probes must throttle bookmark resolution")
        do {
            _ = try await manager.resolveURL(for: song, acquirePlaybackCacheLease: false)
            XCTFail("Unmounted bookmarked local source must fail closed")
        } catch SourceError.credentialUnavailable {}

        // Mounting the disk + volume/foreground signal invalidates the negative cache immediately.
        try write("LateMountTrack", to: file)
        #if os(macOS)
        LocalVolumeEventLog.shared.recordVolumeEvent(volumeURL: volumeDir)
        #else
        LocalVolumeEventLog.shared.recordForegroundReturn()
        #endif
        let resolvedAfterMount = try await manager.resolveURL(for: song, acquirePlaybackCacheLease: false)
        XCTAssertEqual(resolvedAfterMount.resolvingSymlinksInPath().path, file.resolvingSymlinksInPath().path)
        let directAfterMount = await manager.directLocalFileURL(for: song)
        XCTAssertEqual(directAfterMount?.resolvingSymlinksInPath().path, file.resolvingSymlinksInPath().path)

        // Monotonic negative-cache cooldown also expires without any OS event (e.g. foreground USB plug-in).
        let cooldownLocal = LocalFileSource(sourceID: sourceID, basePath: fallbackDir)
        await cooldownLocal.setUnavailableRetryCooldownForTesting(40_000_000)
        try FileManager.default.removeItem(at: volumeDir)
        do { try await cooldownLocal.connect() } catch SourceError.credentialUnavailable {}
        try write("LateMountTrack", to: file)
        do { try await cooldownLocal.connect() } catch SourceError.credentialUnavailable {}
        let beforeCooldownCount = await cooldownLocal.referenceResolutionCount
        XCTAssertEqual(beforeCooldownCount, 1)
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        var reconnected = false
        while ContinuousClock.now < deadline {
            if (try? await cooldownLocal.connect()) != nil { reconnected = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(reconnected, "Monotonic cooldown must eventually permit re-resolution")
        let afterCooldownCount = await cooldownLocal.referenceResolutionCount
        XCTAssertEqual(afterCooldownCount, 2)
    }

    func testLocalFileSourceThrottlesReResolutionWhileRootStaysUnreachable() async throws {
        final class RootBox: @unchecked Sendable {
            private let lock = NSLock(); private var value: URL
            init(_ value: URL) { self.value = value }
            func get() -> URL { lock.withLock { value } }
            func set(_ newValue: URL) { lock.withLock { value = newValue } }
        }
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let mountA = tempRoot.appendingPathComponent("UnreachableA", isDirectory: true)
        let mountB = tempRoot.appendingPathComponent("RemountedB", isDirectory: true)
        let fileA = mountA.appendingPathComponent("Album/Track.mp3")
        let fileB = mountB.appendingPathComponent("Album/Track.mp3")
        try write("TrackA", to: fileA)
        addTeardownBlock { try? FileManager.default.removeItem(at: tempRoot) }

        let activeRoot = RootBox(mountA)
        let sourceID = "test-unreachable-throttle-\(UUID())"
        let local = LocalFileSource(sourceID: sourceID, basePath: mountA)
        await local.setReferenceResolverForTesting { _ in
            [.init(virtualPathComponent: nil, url: activeRoot.get(), isDirectory: true)]
        }
        try await local.connect()
        let initialCount = await local.referenceResolutionCount; XCTAssertEqual(initialCount, 1)

        // Root disappears while bookmark still resolves to missing mountA: only the first check re-resolves.
        try FileManager.default.removeItem(at: mountA)
        let song = Song(id: "s-\(UUID())", title: "T", fileFormat: .mp3, filePath: "/Album/Track.mp3", sourceID: sourceID, fileSize: 6)
        for _ in 0..<20 {
            do { _ = try await local.localURL(for: "/Album/Track.mp3"); XCTFail("Expected missing file") } catch {}
            _ = try? await local.refreshLocalSong(song, notified: false)
        }
        let throttledCount = await local.referenceResolutionCount
        XCTAssertEqual(throttledCount, 2, "Unreachable root must throttle repeated re-resolutions")

        // Volume/foreground event immediately invalidates the unreachable cooldown and picks up mountB.
        try write("TrackB", to: fileB); activeRoot.set(mountB)
        #if os(macOS)
        LocalVolumeEventLog.shared.recordVolumeEvent(volumeURL: mountB)
        #else
        LocalVolumeEventLog.shared.recordForegroundReturn()
        #endif
        let recovered = try await local.localURL(for: "/Album/Track.mp3")
        XCTAssertEqual(recovered.resolvingSymlinksInPath().path, fileB.resolvingSymlinksInPath().path)
        let afterEventCount = await local.referenceResolutionCount; XCTAssertEqual(afterEventCount, 3)

        // Monotonic cooldown expiry also re-resolves mountB -> mountA without an OS volume event.
        await local.setUnavailableRetryCooldownForTesting(40_000_000)
        try FileManager.default.removeItem(at: mountB)
        _ = try? await local.localURL(for: "/Album/Track.mp3")
        let beforeExpiryCount = await local.referenceResolutionCount; XCTAssertEqual(beforeExpiryCount, 4)
        try write("TrackA2", to: fileA); activeRoot.set(mountA)
        let stillThrottled = try? await local.localURL(for: "/Album/Track.mp3")
        XCTAssertNil(stillThrottled)
        let duringCooldownCount = await local.referenceResolutionCount; XCTAssertEqual(duringCooldownCount, 4)
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        var resolvedAfterCooldown: URL?
        while ContinuousClock.now < deadline {
            if let url = try? await local.localURL(for: "/Album/Track.mp3") { resolvedAfterCooldown = url; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(resolvedAfterCooldown?.resolvingSymlinksInPath().path, fileA.resolvingSymlinksInPath().path)
        let finalCount = await local.referenceResolutionCount; XCTAssertEqual(finalCount, 5)
    }

    func testLocalFileSourceRecoversAfterUnmountAndReconnectAtNewMountPath() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let mountA = tempRoot.appendingPathComponent("MountA", isDirectory: true)
        let mountB = tempRoot.appendingPathComponent("MountB", isDirectory: true)
        let fileB = mountB.appendingPathComponent("Album/Track.mp3")
        try write("TrackA", to: mountA.appendingPathComponent("Album/Track.mp3"))

        let sourceID = "test-remount-\(UUID())"
        try storeBookmark(for: mountA, sourceID: sourceID)
        addTeardownBlock { LocalBookmarkStore.remove(sourceID: sourceID); try? FileManager.default.removeItem(at: tempRoot) }

        let refreshConnector = LocalFileSource(sourceID: sourceID, basePath: mountA)
        let prepareConnector = LocalFileSource(sourceID: sourceID, basePath: mountA)
        let probeConnector = LocalFileSource(sourceID: sourceID, basePath: mountA)
        try await refreshConnector.connect()
        try await prepareConnector.connect()
        try await probeConnector.connect()

        // Mid-session remount to a new mount path BEFORE any track is played.
        try FileManager.default.removeItem(at: mountA)
        try write("TrackB-Remounted", to: fileB)
        try storeBookmark(for: mountB, sourceID: sourceID)

        let fileBValues = try fileB.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let fileBSize = Int64(fileBValues.fileSize ?? 0)
        let matchingSong = Song(id: "song-remount-\(UUID())", title: "Track", fileFormat: .mp3,
            filePath: "/Album/Track.mp3", sourceID: sourceID, fileSize: fileBSize, lastModified: fileBValues.contentModificationDate)
        let refreshOutcome = try await refreshConnector.refreshLocalSong(matchingSong, notified: false)
        guard case .unchanged = refreshOutcome else {
            return XCTFail("refreshLocalSong must re-resolve remounted root before playback, got \(refreshOutcome)")
        }
        try await prepareConnector.prepareForMetadataWriteback(at: "/Album/Track.mp3")
        let probeState = try await probeConnector.metadataWritebackState(for: "/Album/Track.mp3")
        XCTAssertEqual(probeState.fileSize, fileBSize)
        let remountedURL = try await refreshConnector.localURL(for: "/Album/Track.mp3")
        XCTAssertEqual(remountedURL.resolvingSymlinksInPath().path, fileB.resolvingSymlinksInPath().path)
    }

    func testLocalReferenceRefreshServiceReattachesPresenterAfterLateMountRecovery() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let healthyDir = tempRoot.appendingPathComponent("HealthyDisk", isDirectory: true)
        let volumeDir = tempRoot.appendingPathComponent("ExternalDisk", isDirectory: true)
        let unrelatedDMG = tempRoot.appendingPathComponent("UnrelatedImage", isDirectory: true)
        try write("HealthyTrack", to: healthyDir.appendingPathComponent("Keep.mp3"))
        let file = volumeDir.appendingPathComponent("Album/Track.mp3")
        try write("LateWatch", to: file)

        let healthySource = MusicSource(id: "test-healthy-watch-\(UUID())", name: "Healthy", type: .local,
            basePath: healthyDir.path, extraConfig: MusicSource.encodeScannedDirectories(["/"], into: nil, type: .local))
        let source = MusicSource(id: "test-late-watch-\(UUID())", name: "External Watch", type: .local,
            basePath: volumeDir.path, extraConfig: MusicSource.encodeScannedDirectories(["/"], into: nil, type: .local))
        try storeBookmark(for: healthyDir, sourceID: healthySource.id)
        try storeBookmark(for: volumeDir, sourceID: source.id)
        addTeardownBlock {
            LocalBookmarkStore.remove(sourceID: healthySource.id)
            LocalBookmarkStore.remove(sourceID: source.id)
            try? FileManager.default.removeItem(at: tempRoot)
        }

        try FileManager.default.removeItem(at: volumeDir)
        let healthyLocal = LocalFileSource(sourceID: healthySource.id, basePath: healthyDir)
        let local = LocalFileSource(sourceID: source.id, basePath: volumeDir)
        let manager = SourceManager(sourcesProvider: { [healthySource, source] },
            connectorFactory: { $0.id == healthySource.id ? healthyLocal : local })
        let library = MusicLibrary(storageDirectory: tempRoot.appendingPathComponent("Library"))
        let store = SourcesStore(storageDirectoryURL: tempRoot.appendingPathComponent("Sources"))
        store.add(healthySource); store.add(source)
        let scan = ScanService(fileManager: LocalRefreshTestFileManager(root: tempRoot),
            connectorProvider: { $0.id == healthySource.id ? healthyLocal : local },
            diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) })
        let service = LocalReferenceRefreshService(sourcesStore: store, sourceManager: manager, library: library, scanService: scan,
            scraperService: MusicScraperService(sourceManager: manager, checkpointDirectory: tempRoot),
            automaticRefreshEnabled: { _ in true }, automaticWorkAllowed: { true })
        service.start()
        defer { service.stop() }

        func hasPresenter(for path: URL) -> Bool {
            NSFileCoordinator.filePresenters.contains { $0.presentedItemURL?.resolvingSymlinksInPath().path == path.resolvingSymlinksInPath().path }
        }
        for _ in 0..<100 where !hasPresenter(for: healthyDir) { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(hasPresenter(for: healthyDir))
        XCTAssertFalse(hasPresenter(for: volumeDir))

        let healthyPresenterID = try XCTUnwrap(service.presentersBySourceID[healthySource.id]?.first.map(ObjectIdentifier.init))
        #if os(macOS)
        let healthyStreamID = try XCTUnwrap(service.eventStreams[healthySource.id].map(ObjectIdentifier.init))
        #endif

        // Unrelated volume mount/unmount must never tear down healthy presenters or FSEventStreams.
        service.handleVolumeChange(kind: .mounted, volumeURL: unrelatedDMG)
        service.handleVolumeChange(kind: .unmounted, volumeURL: unrelatedDMG)
        let idleDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while service.presenterReconciliationTask != nil, ContinuousClock.now < idleDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(service.presentersBySourceID[healthySource.id]?.first.map(ObjectIdentifier.init), healthyPresenterID)
        #if os(macOS)
        XCTAssertEqual(service.eventStreams[healthySource.id].map(ObjectIdentifier.init), healthyStreamID)
        #endif

        // Late-mount recovery attaches ExternalDisk without recreating HealthyDisk's watcher.
        do { try await local.connect() } catch SourceError.credentialUnavailable {}
        try write("LateWatch", to: file)
        #if os(macOS)
        LocalVolumeEventLog.shared.recordVolumeEvent(volumeURL: volumeDir)
        #else
        LocalVolumeEventLog.shared.recordForegroundReturn()
        #endif
        try await local.connect()

        for _ in 0..<100 where !hasPresenter(for: volumeDir) { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(hasPresenter(for: volumeDir))
        XCTAssertEqual(service.presentersBySourceID[healthySource.id]?.first.map(ObjectIdentifier.init), healthyPresenterID)
        #if os(macOS)
        XCTAssertEqual(service.eventStreams[healthySource.id].map(ObjectIdentifier.init), healthyStreamID)

        // Unmounting ExternalDisk tears down only ExternalDisk and leaves HealthyDisk intact.
        try FileManager.default.removeItem(at: volumeDir)
        service.handleVolumeChange(kind: .unmounted, volumeURL: volumeDir)
        let unmountDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (hasPresenter(for: volumeDir) || service.eventStreams[source.id] != nil), ContinuousClock.now < unmountDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(hasPresenter(for: volumeDir))
        XCTAssertNil(service.eventStreams[source.id])
        XCTAssertEqual(service.presentersBySourceID[healthySource.id]?.first.map(ObjectIdentifier.init), healthyPresenterID)
        XCTAssertEqual(service.eventStreams[healthySource.id].map(ObjectIdentifier.init), healthyStreamID)
        #endif
    }

    #if os(macOS)
    func testMacVolumeEventLogMatchesOnlyAffectedVolumeAndRevalidatesSamePathRemount() async throws {
        let log = LocalVolumeEventLog(observeSystemEvents: false)
        let g0 = log.currentGeneration
        let diskA = URL(fileURLWithPath: "/Volumes/DiskA", isDirectory: true)
        let diskB = URL(fileURLWithPath: "/Volumes/DiskB", isDirectory: true)
        log.recordVolumeEvent(volumeURL: diskA)
        let affected = log.checkForAffectedVolume(since: g0, rootPaths: ["/Volumes/DiskA/Music"])
        XCTAssertTrue(affected.affected); XCTAssertGreaterThan(affected.generation, g0)
        let unaffected = log.checkForAffectedVolume(since: g0, rootPaths: ["/Volumes/DiskB/Music"])
        XCTAssertFalse(unaffected.affected); XCTAssertEqual(unaffected.generation, affected.generation)
        XCTAssertFalse(log.checkForAffectedVolume(since: g0, rootPaths: ["/Volumes/DiskA 2/Music"]).affected)

        let samePathRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let mountDir = samePathRoot.appendingPathComponent("SamePathDisk", isDirectory: true)
        let replacementDir = samePathRoot.appendingPathComponent("ReplacementDisk", isDirectory: true)
        try write("Before", to: mountDir.appendingPathComponent("Track.mp3"))
        try write("After", to: replacementDir.appendingPathComponent("Track.mp3"))
        let sourceID = "test-mac-volume-event-\(UUID())"
        try storeBookmark(for: mountDir, sourceID: sourceID)
        addTeardownBlock { LocalBookmarkStore.remove(sourceID: sourceID); try? FileManager.default.removeItem(at: samePathRoot) }

        let local = LocalFileSource(sourceID: sourceID, basePath: mountDir)
        let initialURL = try await local.localURL(for: "/Track.mp3")
        XCTAssertEqual(initialURL.resolvingSymlinksInPath().path, mountDir.appendingPathComponent("Track.mp3").resolvingSymlinksInPath().path)
        // Unrelated volume mount event must not trigger re-resolution even if bookmark changed behind the scenes.
        try storeBookmark(for: replacementDir, sourceID: sourceID)
        LocalVolumeEventLog.shared.recordVolumeEvent(volumeURL: diskB)
        let stillCachedURL = try await local.localURL(for: "/Track.mp3")
        XCTAssertEqual(stillCachedURL.resolvingSymlinksInPath().path, mountDir.appendingPathComponent("Track.mp3").resolvingSymlinksInPath().path)
        // Volume event covering mountDir forces re-resolution even while mountDir still exists on disk.
        LocalVolumeEventLog.shared.recordVolumeEvent(volumeURL: mountDir)
        let revalidatedURL = try await local.localURL(for: "/Track.mp3")
        XCTAssertEqual(revalidatedURL.resolvingSymlinksInPath().path, replacementDir.appendingPathComponent("Track.mp3").resolvingSymlinksInPath().path)
    }
    #endif
}

private final class LocalRefreshTestFileManager: FileManager, @unchecked Sendable {
    let root: URL
    init(root: URL) { self.root = root; super.init() }
    override func urls(for directory: FileManager.SearchPathDirectory,
                       in domainMask: FileManager.SearchPathDomainMask) -> [URL] { [root] }
}
