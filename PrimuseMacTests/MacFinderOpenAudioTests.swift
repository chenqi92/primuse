import Foundation
import PrimuseKit
import UniformTypeIdentifiers
import XCTest
@testable import Primuse

@MainActor
final class MacFinderOpenAudioTests: XCTestCase {
    private var tempRoot: URL!
    private var cleanupSourceIDs: [String] = []
    private var cleanupDefaultsKeys: [String] = []

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacFinderOpenAudioTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        IncomingDocument.resetMacOpenDeduplicationForTesting()
    }

    override func tearDown() async throws {
        IncomingDocument.resetMacOpenDeduplicationForTesting()
        for id in cleanupSourceIDs {
            LocalBookmarkStore.remove(sourceID: id)
        }
        cleanupSourceIDs.removeAll()
        for key in cleanupDefaultsKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
        cleanupDefaultsKeys.removeAll()
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func writeFakeAudio(_ url: URL, size: Int = 2048) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: size).write(to: url)
    }

    private func makeDefaultsKey(_ suffix: String) -> String {
        let key = "primuse.test.macExternalOpenSourceID.\(suffix).\(UUID().uuidString)"
        cleanupDefaultsKeys.append(key)
        return key
    }

    // MARK: - Info-macOS.plist Document Types

    func testMacAppBundleDeclaresAudioAlternateViewerAndListeningShareOwner() throws {
        let types = try XCTUnwrap(Bundle.main.infoDictionary?["CFBundleDocumentTypes"] as? [[String: Any]])
        let shareEntry = try XCTUnwrap(types.first {
            ($0["LSItemContentTypes"] as? [String])?.contains("com.welape.primuse.listening-share") == true
        })
        XCTAssertEqual(shareEntry["CFBundleTypeRole"] as? String, "Viewer")
        XCTAssertEqual(shareEntry["LSHandlerRank"] as? String, "Owner")

        let audioEntry = try XCTUnwrap(types.first {
            ($0["LSItemContentTypes"] as? [String])?.contains(UTType.audio.identifier) == true
        })
        XCTAssertEqual(audioEntry["CFBundleTypeRole"] as? String, "Viewer")
        XCTAssertEqual(audioEntry["LSHandlerRank"] as? String, "Alternate")

        let declaredTypes = types
            .flatMap { $0["LSItemContentTypes"] as? [String] ?? [] }
            .compactMap { UTType($0) }
        for ext in ["mp3", "flac", "m4a", "wav", "aiff"] {
            let fileType = try XCTUnwrap(UTType(filenameExtension: ext))
            XCTAssertTrue(declaredTypes.contains { fileType.conforms(to: $0) }, "Expected conformance for .\(ext)")
        }
        XCTAssertFalse(declaredTypes.contains(.data))
    }

    // MARK: - File Eligibility & Batch Classification

    func testSupportedMacOpenFileFilter() {
        for name in ["Track.flac", "Song.MP3", "Live.m4a", "Audio.wav", "Album.cue", "Stream.strm", "Mix.stem.mp4"] {
            XCTAssertTrue(IncomingDocument.isSupportedMacOpenFile(tempRoot.appendingPathComponent(name)), name)
        }
        for name in ["Notes.txt", "Booklet.pdf", "Share.primuseshare", "Lyrics.lrc", "Cover.jpg"] {
            XCTAssertFalse(IncomingDocument.isSupportedMacOpenFile(tempRoot.appendingPathComponent(name)), name)
        }
    }

    func testSingleMultiFileAndFolderBatchClassificationWithNestedAndMultiRootSources() throws {
        let libraryRoot = tempRoot.appendingPathComponent("MusicLibrary", isDirectory: true)
        let nestedJazzRoot = libraryRoot.appendingPathComponent("Jazz", isDirectory: true)
        let trackInLibrary = libraryRoot.appendingPathComponent("Pop/01.flac")
        let trackInNested = nestedJazzRoot.appendingPathComponent("Blue.flac")
        let multiRootA = tempRoot.appendingPathComponent("MultiA", isDirectory: true)
        let multiRootB = tempRoot.appendingPathComponent("MultiB", isDirectory: true)
        let trackInMulti = multiRootB.appendingPathComponent("Live/02.mp3")
        let disabledRoot = tempRoot.appendingPathComponent("DisabledSource", isDirectory: true)
        let trackInDisabled = disabledRoot.appendingPathComponent("Hidden.flac")
        let newFolder = tempRoot.appendingPathComponent("FreshAlbum", isDirectory: true)
        let externalTrack1 = tempRoot.appendingPathComponent("Downloads/Loose1.flac")
        let externalTrack2 = tempRoot.appendingPathComponent("Downloads/Loose2.wav")
        let unsupportedDoc = tempRoot.appendingPathComponent("Downloads/Readme.txt")
        let symlinkTrack = tempRoot.appendingPathComponent("Downloads/SymlinkToPop.flac")

        for url in [trackInLibrary, trackInNested, trackInMulti, trackInDisabled, externalTrack1, externalTrack2] {
            try writeFakeAudio(url, size: 3072)
        }
        try FileManager.default.createDirectory(at: multiRootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newFolder, withIntermediateDirectories: true)
        try Data("ignore me".utf8).write(to: unsupportedDoc)
        try FileManager.default.createSymbolicLink(at: symlinkTrack, withDestinationURL: trackInLibrary)

        let parentID = "finder-parent-\(UUID().uuidString)"
        let nestedID = "finder-nested-\(UUID().uuidString)"
        let multiID = "finder-multi-\(UUID().uuidString)"
        let disabledID = "finder-disabled-\(UUID().uuidString)"
        cleanupSourceIDs.append(contentsOf: [parentID, nestedID, multiID, disabledID])

        try LocalBookmarkStore.save(sourceID: parentID, url: libraryRoot)
        try LocalBookmarkStore.save(sourceID: nestedID, url: nestedJazzRoot)
        try LocalBookmarkStore.saveReferences(sourceID: multiID, selection: try LocalFileSelection([multiRootA, multiRootB]))
        try LocalBookmarkStore.save(sourceID: disabledID, url: disabledRoot)

        let parentSource = MusicSource(id: parentID, name: "Library", type: .local, basePath: libraryRoot.path)
        let nestedSource = MusicSource(id: nestedID, name: "Jazz", type: .local, basePath: nestedJazzRoot.path)
        let multiSource = MusicSource(id: multiID, name: "Multi", type: .local, basePath: multiRootA.path)
        let enabledSources = [parentSource, nestedSource, multiSource]

        // Single-file classification
        let singleBatch = IncomingDocument.classifyMacURLsOffMain([trackInLibrary], enabledLocalSources: enabledSources)
        XCTAssertEqual(singleBatch.inSourceMatches.count, 1)
        XCTAssertEqual(singleBatch.inSourceMatches.first?.source.id, parentID)
        XCTAssertEqual(singleBatch.inSourceMatches.first?.relativePath, "/Pop/01.flac")
        XCTAssertEqual(singleBatch.inSourceMatches.first?.fileSize, 3072)
        XCTAssertTrue(singleBatch.newFolders.isEmpty)
        XCTAssertTrue(singleBatch.externalFiles.isEmpty)

        // Multi-file + folder + symlink + duplicate + non-file + unsupported batch
        let remoteURL = try XCTUnwrap(URL(string: "https://example.invalid/song.flac"))
        let mixed = IncomingDocument.classifyMacURLsOffMain(
            [
                trackInLibrary,
                symlinkTrack, // resolves to same canonical file as trackInLibrary -> deduplicated
                trackInNested, // matches longest root (nestedSource), not parentSource
                trackInMulti,
                trackInDisabled, // disabled source excluded -> external
                newFolder,
                externalTrack1,
                externalTrack2,
                externalTrack1, // duplicate external -> deduplicated
                unsupportedDoc,
                remoteURL,
            ],
            enabledLocalSources: enabledSources
        )

        XCTAssertEqual(mixed.inSourceMatches.count, 3)
        XCTAssertEqual(mixed.inSourceMatches[0].source.id, parentID)
        XCTAssertEqual(mixed.inSourceMatches[0].relativePath, "/Pop/01.flac")
        XCTAssertEqual(mixed.inSourceMatches[1].source.id, nestedID)
        XCTAssertEqual(mixed.inSourceMatches[1].relativePath, "/Blue.flac")
        XCTAssertEqual(mixed.inSourceMatches[2].source.id, multiID)
        XCTAssertEqual(mixed.inSourceMatches[2].relativePath, "/MultiB/Live/02.mp3")

        XCTAssertEqual(mixed.newFolders, [newFolder])
        XCTAssertEqual(mixed.externalFiles.map(\.url), [trackInDisabled, externalTrack1, externalTrack2])
    }

    // MARK: - Folder Overlap Detection

    func testLocalFolderOverlapDetection() throws {
        let libraryRoot = tempRoot.appendingPathComponent("Existing", isDirectory: true)
        let childFolder = libraryRoot.appendingPathComponent("Classical", isDirectory: true)
        let siblingFolder = tempRoot.appendingPathComponent("Unrelated", isDirectory: true)
        for dir in [libraryRoot, childFolder, siblingFolder] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let existingID = "finder-overlap-\(UUID().uuidString)"
        let deletedID = "finder-deleted-\(UUID().uuidString)"
        cleanupSourceIDs.append(contentsOf: [existingID, deletedID])
        try LocalBookmarkStore.save(sourceID: existingID, url: libraryRoot)

        let existing = MusicSource(id: existingID, name: "Existing", type: .local, basePath: libraryRoot.path)
        var deleted = MusicSource(id: deletedID, name: "Deleted", type: .local, basePath: siblingFolder.path)
        deleted.isDeleted = true

        XCTAssertEqual(
            IncomingDocument.detectLocalFolderOverlap(for: libraryRoot, in: [existing, deleted])?.kind,
            .exactDuplicate
        )
        XCTAssertEqual(
            IncomingDocument.detectLocalFolderOverlap(for: childFolder, in: [existing, deleted])?.kind,
            .coveredByExisting
        )
        XCTAssertEqual(
            IncomingDocument.detectLocalFolderOverlap(for: tempRoot, in: [existing, deleted])?.kind,
            .coversExisting
        )
        XCTAssertNil(IncomingDocument.detectLocalFolderOverlap(for: siblingFolder, in: [existing, deleted]))
    }

    // MARK: - External File Bookmark Appending & LocalFileSource Interoperability

    func testExternalFileReferencesAppendDeduplicateDisambiguateAndResolveThroughLocalFileSource() async throws {
        let dirA = tempRoot.appendingPathComponent("FolderA", isDirectory: true)
        let dirB = tempRoot.appendingPathComponent("FolderB", isDirectory: true)
        let fileA = dirA.appendingPathComponent("Nocturne.flac")
        let fileB = dirB.appendingPathComponent("Nocturne.flac")
        let fileC = dirB.appendingPathComponent("Prelude.wav")
        for file in [fileA, fileB, fileC] {
            try writeFakeAudio(file, size: 4096)
        }

        let extSourceID = "finder-ext-refs-\(UUID().uuidString)"
        cleanupSourceIDs.append(extSourceID)

        // Wave 1: first file
        let wave1 = try LocalBookmarkStore.appendOpenedFiles(sourceID: extSourceID, urls: [fileA])
        XCTAssertEqual(wave1.map(\.sourcePath), ["/Nocturne.flac"])

        // Grant folder access on dirA so we can verify appending later preserves sidecar folder grants.
        XCTAssertEqual(try LocalBookmarkStore.grantFolderAccess(sourceID: extSourceID, folderURL: dirA), 1)
        XCTAssertTrue(LocalBookmarkStore.supportsSidecarWriting(sourceID: extSourceID))

        // Wave 2: reopen fileA (must reuse "/Nocturne.flac") + add colliding filename fileB + new fileC
        let wave2 = try LocalBookmarkStore.appendOpenedFiles(sourceID: extSourceID, urls: [fileA, fileB, fileC])
        XCTAssertEqual(wave2.map(\.sourcePath), ["/Nocturne.flac", "/Nocturne (2).flac", "/Prelude.wav"])

        // LocalBookmarkStore resolves all 3 references and retains dirA's folder grant on fileA.
        let resolved = try XCTUnwrap(LocalBookmarkStore.resolveReferences(sourceID: extSourceID))
        XCTAssertEqual(resolved.count, 3)
        XCTAssertEqual(resolved.map(\.virtualPathComponent), ["Nocturne.flac", "Nocturne (2).flac", "Prelude.wav"])
        XCTAssertNotNil(resolved[0].folderURL)
        XCTAssertEqual(
            IncomingDocument.comparableMacPath(try XCTUnwrap(resolved[0].folderURL)),
            IncomingDocument.comparableMacPath(dirA)
        )

        // LocalFileSource lists and resolves every appended external file cleanly.
        let localSource = LocalFileSource(sourceID: extSourceID, basePath: fileA)
        let listed = try await localSource.listFiles(at: "/")
        XCTAssertEqual(Set(listed.map(\.path)), Set(["/Nocturne.flac", "/Nocturne (2).flac", "/Prelude.wav"]))
        let resolvedB = try await localSource.localURL(for: "/Nocturne (2).flac")
        XCTAssertEqual(IncomingDocument.comparableMacPath(resolvedB), IncomingDocument.comparableMacPath(fileB))

        // Re-classifying already-imported external files matches them directly inside the enabled external source.
        let extMusicSource = MusicSource(id: extSourceID, name: "Reference Files", type: .local, basePath: fileA.path)
        let reclassified = IncomingDocument.classifyMacURLsOffMain([fileA, fileB], enabledLocalSources: [extMusicSource])
        XCTAssertEqual(reclassified.inSourceMatches.count, 2)
        XCTAssertEqual(reclassified.inSourceMatches.map(\.relativePath), ["/Nocturne.flac", "/Nocturne (2).flac"])
        XCTAssertTrue(reclassified.externalFiles.isEmpty)
    }

    /// 打开过的文件删掉一个,其余的照样能放;下次再打开文件时把它清掉。
    func testADeletedFileDoesNotTakeTheOthersWithIt() async throws {
        let folder = tempRoot.appendingPathComponent("Inbox", isDirectory: true)
        let gone = folder.appendingPathComponent("Paper Boats.flac")
        let kept = folder.appendingPathComponent("Harbour Lights.flac")
        let later = folder.appendingPathComponent("Night Ferry.flac")
        for file in [gone, kept, later] { try writeFakeAudio(file) }
        let sourceID = "finder-deleted-file-\(UUID().uuidString)"
        cleanupSourceIDs.append(sourceID)
        _ = try LocalBookmarkStore.appendOpenedFiles(sourceID: sourceID, urls: [gone, kept])

        try FileManager.default.removeItem(at: gone)

        XCTAssertEqual(LocalBookmarkStore.resolveReferences(sourceID: sourceID)?.map(\.virtualPathComponent), ["Harbour Lights.flac"])
        let source = LocalFileSource(sourceID: sourceID, basePath: gone)
        let listed = try await source.listFiles(at: "/")
        XCTAssertEqual(listed.map(\.path), ["/Harbour Lights.flac"])
        let url = try await source.localURL(for: "/Harbour Lights.flac")
        XCTAssertEqual(IncomingDocument.comparableMacPath(url), IncomingDocument.comparableMacPath(kept))

        XCTAssertEqual(try LocalBookmarkStore.appendOpenedFiles(sourceID: sourceID, urls: [later]).map(\.sourcePath), ["/Night Ferry.flac"])
        XCTAssertEqual(try storedReferences(sourceID).map(\.virtualPathComponent), ["Harbour Lights.flac", "Night Ferry.flac"])
    }

    /// 连文件夹都不在了,多半是外置盘没接上:不能当成删掉了,整个源先等着,记录也留着。
    func testAFileOnADiskThatIsNotConnectedIsNotForgotten() throws {
        let disk = tempRoot.appendingPathComponent("Disk", isDirectory: true)
        let away = disk.appendingPathComponent("Paper Boats.flac")
        let here = tempRoot.appendingPathComponent("Harbour Lights.flac")
        for file in [away, here] { try writeFakeAudio(file) }
        let sourceID = "finder-disk-away-\(UUID().uuidString)"
        cleanupSourceIDs.append(sourceID)
        _ = try LocalBookmarkStore.appendOpenedFiles(sourceID: sourceID, urls: [away])

        try FileManager.default.removeItem(at: disk)

        XCTAssertEqual(LocalBookmarkStore.resolveReferences(sourceID: sourceID)?.count, 0)
        _ = try LocalBookmarkStore.appendOpenedFiles(sourceID: sourceID, urls: [here])
        XCTAssertEqual(try storedReferences(sourceID).map(\.virtualPathComponent), ["Paper Boats.flac", "Harbour Lights.flac"])
    }

    func testAMovedFileKeepsItsPlaceInTheSource() throws {
        let before = tempRoot.appendingPathComponent("Inbox/Paper Boats.flac")
        let after = tempRoot.appendingPathComponent("Sorted/Paper Boats.flac")
        try writeFakeAudio(before)
        try FileManager.default.createDirectory(at: after.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sourceID = "finder-moved-file-\(UUID().uuidString)"
        cleanupSourceIDs.append(sourceID)
        _ = try LocalBookmarkStore.appendOpenedFiles(sourceID: sourceID, urls: [before])

        try FileManager.default.moveItem(at: before, to: after)

        XCTAssertEqual(try LocalBookmarkStore.appendOpenedFiles(sourceID: sourceID, urls: [after]).map(\.sourcePath), ["/Paper Boats.flac"])
        XCTAssertEqual(try storedReferences(sourceID).map(\.openedPath), [LocalBookmarkStore.comparablePath(after)])
    }

    /// 记录读不懂时不能当成一份都没有,再写一份盖上去。
    func testUnreadableRecordsAreNotReplaced() throws {
        let file = tempRoot.appendingPathComponent("Paper Boats.flac")
        try writeFakeAudio(file)
        let sourceID = "finder-unreadable-\(UUID().uuidString)"
        cleanupSourceIDs.append(sourceID)
        let damaged = Data("not a list".utf8)
        UserDefaults.standard.set(damaged, forKey: LocalBookmarkStore.referencesKey(for: sourceID))

        XCTAssertThrowsError(try LocalBookmarkStore.appendOpenedFiles(sourceID: sourceID, urls: [file]))
        XCTAssertEqual(UserDefaults.standard.data(forKey: LocalBookmarkStore.referencesKey(for: sourceID)), damaged)
    }

    private func storedReferences(_ sourceID: String) throws -> [LocalBookmarkStore.StoredReference] {
        let data = try XCTUnwrap(UserDefaults.standard.data(forKey: LocalBookmarkStore.referencesKey(for: sourceID)))
        return try JSONDecoder().decode([LocalBookmarkStore.StoredReference].self, from: data)
    }

    // MARK: - End-to-End openMacURLs: Catalog Match, Unscanned In-Source, Mixed Batch & Dedup

    /// 访达一次打开三个文件:系统把第一个交给窗口,其余的交给应用代理。只放第一首,三个都加进来。
    func testFilesArrivingFromTwoSidesOpenAsOneBatch() async throws {
        let files = ["Paper Boats.flac", "Harbour Lights.flac", "Night Ferry.flac"].map { tempRoot.appendingPathComponent("Inbox/" + $0) }
        for file in files { try writeFakeAudio(file) }
        let sourcesStore = SourcesStore(storageDirectoryURL: tempRoot.appendingPathComponent("Sources"))
        let library = MusicLibrary(storageDirectory: tempRoot.appendingPathComponent("Library"))
        await library.whenReady()
        let share = ListeningShareCoordinator()
        let key = makeDefaultsKey("batch")
        var played: [String] = []
        var windows = 0
        let scanned = expectation(description: "the opened files are scanned")
        let env = IncomingDocument.MacOpenEnvironment(
            sourcesStore: sourcesStore, musicLibrary: library,
            playSong: { played.append($0.filePath) }, playSongFromURL: { song, _ in played.append(song.filePath) },
            refreshConnector: { _ in }, scanSource: { _ in scanned.fulfill() }, showToast: { _ in },
            bringMainWindowToFront: { windows += 1 }, externalSourceIDDefaultsKey: key
        )

        IncomingDocument.collectMacFiles([files[0]], listeningShare: share, environment: env)
        IncomingDocument.collectMacFiles(Array(files[1...]), listeningShare: share, environment: env)
        IncomingDocument.collectMacFiles([], listeningShare: share, environment: env)
        await fulfillment(of: [scanned], timeout: 10)
        for _ in 0..<100 where played.isEmpty { try await Task.sleep(for: .milliseconds(20)) }

        let sourceID = try XCTUnwrap(UserDefaults.standard.string(forKey: key))
        cleanupSourceIDs.append(sourceID)
        XCTAssertEqual(played, ["/Paper Boats.flac"])
        XCTAssertEqual(windows, 1)
        XCTAssertEqual(try storedReferences(sourceID).map(\.virtualPathComponent), files.map(\.lastPathComponent))
    }

    func testOpenMacURLsMatchesIngestedCatalogSongAndPlaysStoredRecord() async throws {
        let libraryRoot = tempRoot.appendingPathComponent("IngestedRoot", isDirectory: true)
        let trackURL = libraryRoot.appendingPathComponent("Album/01 - Harbor.flac")
        try writeFakeAudio(trackURL, size: 5120)

        let sourceID = "finder-catalog-match-\(UUID().uuidString)"
        cleanupSourceIDs.append(sourceID)
        try LocalBookmarkStore.save(sourceID: sourceID, url: libraryRoot)

        let sourcesStore = SourcesStore(storageDirectoryURL: tempRoot.appendingPathComponent("Sources"))
        let source = MusicSource(id: sourceID, name: "Main Music", type: .local, basePath: libraryRoot.path)
        try sourcesStore.addDurably(source)

        let library = MusicLibrary(storageDirectory: tempRoot.appendingPathComponent("Library"))
        await library.whenReady()
        let storedSong = Song(
            id: LocalFileSource.generateID(sourceID: sourceID, path: "/Album/01 - Harbor.flac"),
            title: "Harbor (Remastered)",
            albumTitle: "Coastlines",
            artistName: "Nora Sample",
            duration: 245,
            fileFormat: .flac,
            filePath: "/Album/01 - Harbor.flac",
            sourceID: sourceID,
            fileSize: 5120
        )
        library.addSongs([storedSong], affectedSourceIDs: [sourceID])
        _ = await library.catalogReaderCaughtUp()

        var playedStored: [Song] = []
        var playedDirect: [(Song, URL)] = []
        var scannedSourceIDs: [String] = []
        var toasts: [PMToastItem] = []

        let env = IncomingDocument.MacOpenEnvironment(
            sourcesStore: sourcesStore,
            musicLibrary: library,
            playSong: { playedStored.append($0) },
            playSongFromURL: { playedDirect.append(($0, $1)) },
            refreshConnector: { _ in },
            scanSource: { scannedSourceIDs.append($0.id) },
            showToast: { toasts.append($0) },
            bringMainWindowToFront: {},
            externalSourceIDDefaultsKey: makeDefaultsKey("ingested")
        )

        await IncomingDocument.openMacURLs([trackURL], startPlayback: true, environment: env)

        XCTAssertEqual(playedStored.map(\.id), [storedSong.id])
        XCTAssertEqual(playedStored.first?.title, "Harbor (Remastered)")
        XCTAssertEqual(playedStored.first?.artistName, "Nora Sample")
        XCTAssertEqual(playedStored.first?.duration, 245)
        XCTAssertTrue(playedDirect.isEmpty)
        XCTAssertTrue(scannedSourceIDs.isEmpty)
        XCTAssertTrue(toasts.isEmpty)
    }

    func testOpenMacURLsPlaysProvisionalSongAndScansOnceForUnscannedInSourceFiles() async throws {
        let libraryRoot = tempRoot.appendingPathComponent("UnscannedRoot", isDirectory: true)
        let track1 = libraryRoot.appendingPathComponent("Disc1/01 - Dawn.flac")
        let track2 = libraryRoot.appendingPathComponent("Disc1/02 - Noon.flac")
        try writeFakeAudio(track1, size: 6144)
        try writeFakeAudio(track2, size: 7168)

        let sourceID = "finder-unscanned-\(UUID().uuidString)"
        cleanupSourceIDs.append(sourceID)
        try LocalBookmarkStore.save(sourceID: sourceID, url: libraryRoot)

        let sourcesStore = SourcesStore(storageDirectoryURL: tempRoot.appendingPathComponent("Sources"))
        let source = MusicSource(id: sourceID, name: "Main Music", type: .local, basePath: libraryRoot.path)
        try sourcesStore.addDurably(source)

        let library = MusicLibrary(storageDirectory: tempRoot.appendingPathComponent("Library"))
        await library.whenReady()

        var playedStored: [Song] = []
        var playedDirect: [(Song, URL)] = []
        var scannedSourceIDs: [String] = []

        let env = IncomingDocument.MacOpenEnvironment(
            sourcesStore: sourcesStore,
            musicLibrary: library,
            playSong: { playedStored.append($0) },
            playSongFromURL: { playedDirect.append(($0, $1)) },
            refreshConnector: { _ in },
            scanSource: { scannedSourceIDs.append($0.id) },
            showToast: { _ in },
            bringMainWindowToFront: {},
            externalSourceIDDefaultsKey: makeDefaultsKey("unscanned")
        )

        await IncomingDocument.openMacURLs([track1, track2], startPlayback: true, environment: env)

        XCTAssertTrue(playedStored.isEmpty)
        XCTAssertEqual(scannedSourceIDs, [sourceID])
        XCTAssertEqual(playedDirect.count, 1)
        XCTAssertEqual(
            playedDirect[0].0.id,
            LocalFileSource.generateID(sourceID: sourceID, path: "/Disc1/01 - Dawn.flac")
        )
        XCTAssertEqual(playedDirect[0].0.fileFormat, .flac)
        XCTAssertEqual(playedDirect[0].0.fileSize, 6144)
        XCTAssertEqual(
            IncomingDocument.comparableMacPath(playedDirect[0].1),
            IncomingDocument.comparableMacPath(track1)
        )
    }

    func testOpenMacURLsMixedBatchHandlesOverlapNewFolderAndExternalFileImport() async throws {
        let existingRoot = tempRoot.appendingPathComponent("ExistingRoot", isDirectory: true)
        let overlappingChild = existingRoot.appendingPathComponent("Jazz", isDirectory: true)
        let brandNewFolder = tempRoot.appendingPathComponent("AddedAlbum", isDirectory: true)
        let externalTrack1 = tempRoot.appendingPathComponent("Inbox/01 - Sunrise.flac")
        let externalTrack2 = tempRoot.appendingPathComponent("Inbox/02 - Sunset.m4a")
        for dir in [existingRoot, overlappingChild, brandNewFolder] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try writeFakeAudio(externalTrack1, size: 3000)
        try writeFakeAudio(externalTrack2, size: 4000)

        let existingID = "finder-existing-\(UUID().uuidString)"
        cleanupSourceIDs.append(existingID)
        try LocalBookmarkStore.save(sourceID: existingID, url: existingRoot)

        let sourcesStore = SourcesStore(storageDirectoryURL: tempRoot.appendingPathComponent("Sources"))
        let existingSource = MusicSource(id: existingID, name: "ExistingRoot", type: .local, basePath: existingRoot.path)
        try sourcesStore.addDurably(existingSource)

        let library = MusicLibrary(storageDirectory: tempRoot.appendingPathComponent("Library"))
        await library.whenReady()

        let extKey = makeDefaultsKey("mixed")
        var playedDirect: [(Song, URL)] = []
        var refreshedSourceIDs: [String] = []
        var scannedSourceIDs: [String] = []
        var toasts: [PMToastItem] = []

        let env = IncomingDocument.MacOpenEnvironment(
            sourcesStore: sourcesStore,
            musicLibrary: library,
            playSong: { _ in },
            playSongFromURL: { playedDirect.append(($0, $1)) },
            refreshConnector: { refreshedSourceIDs.append($0) },
            scanSource: { scannedSourceIDs.append($0.id) },
            showToast: { toasts.append($0) },
            bringMainWindowToFront: {},
            externalSourceIDDefaultsKey: extKey
        )

        await IncomingDocument.openMacURLs(
            [overlappingChild, brandNewFolder, externalTrack1, externalTrack2],
            startPlayback: true,
            environment: env
        )

        // Track newly created source IDs for tearDown cleanup.
        let addedFolderSource = try XCTUnwrap(sourcesStore.sources.first {
            $0.name == "AddedAlbum" && $0.type == .local
        })
        let extSourceID = try XCTUnwrap(UserDefaults.standard.string(forKey: extKey))
        cleanupSourceIDs.append(contentsOf: [addedFolderSource.id, extSourceID])

        // Overlapping child did NOT create a duplicate source (only ExistingRoot + AddedAlbum + Reference Files).
        XCTAssertEqual(sourcesStore.sources.filter { !$0.isDeleted && $0.type == .local }.count, 3)
        XCTAssertTrue(scannedSourceIDs.contains(existingID))
        XCTAssertTrue(scannedSourceIDs.contains(addedFolderSource.id))
        XCTAssertTrue(scannedSourceIDs.contains(extSourceID))
        XCTAssertEqual(refreshedSourceIDs, [extSourceID])

        // Bookmarks persisted for both the new folder and both external files.
        let folderRefs = try XCTUnwrap(LocalBookmarkStore.resolveReferences(sourceID: addedFolderSource.id))
        XCTAssertEqual(folderRefs.count, 1)
        XCTAssertTrue(folderRefs[0].isDirectory)
        let extRefs = try XCTUnwrap(LocalBookmarkStore.resolveReferences(sourceID: extSourceID))
        XCTAssertEqual(extRefs.map(\.virtualPathComponent), ["01 - Sunrise.flac", "02 - Sunset.m4a"])

        // First external playable track started immediately.
        XCTAssertEqual(playedDirect.count, 1)
        XCTAssertEqual(playedDirect[0].0.sourceID, extSourceID)
        XCTAssertEqual(playedDirect[0].0.filePath, "/01 - Sunrise.flac")
        XCTAssertEqual(playedDirect[0].0.fileFormat, .flac)
        XCTAssertEqual(playedDirect[0].0.fileSize, 3000)

        // Re-opening after external source is disabled re-enables the same source without duplicating references.
        sourcesStore.setEnabledOnThisDevice(extSourceID, false)
        await IncomingDocument.openMacURLs([externalTrack1], startPlayback: false, environment: env)
        XCTAssertEqual(sourcesStore.source(id: extSourceID)?.isEnabled, true)
        XCTAssertEqual(LocalBookmarkStore.resolveReferences(sourceID: extSourceID)?.count, 2)
    }

    func testOpenMacBatchDeduplicatesRapidDuplicateDeliveriesAndRejectsUnsupportedOnlyBatch() async throws {
        let externalTrack = tempRoot.appendingPathComponent("Dedup/Single.flac")
        let unsupported = tempRoot.appendingPathComponent("Dedup/Notes.txt")
        try writeFakeAudio(externalTrack, size: 2048)
        try Data("hello".utf8).write(to: unsupported)

        let sourcesStore = SourcesStore(storageDirectoryURL: tempRoot.appendingPathComponent("Sources"))
        let library = MusicLibrary(storageDirectory: tempRoot.appendingPathComponent("Library"))
        await library.whenReady()
        let shareCoordinator = ListeningShareCoordinator()

        let extKey = makeDefaultsKey("dedup")
        var playedDirectCount = 0
        var windowBringCount = 0
        var toasts: [PMToastItem] = []

        let env = IncomingDocument.MacOpenEnvironment(
            sourcesStore: sourcesStore,
            musicLibrary: library,
            playSong: { _ in },
            playSongFromURL: { _, _ in playedDirectCount += 1 },
            refreshConnector: { _ in },
            scanSource: { _ in },
            showToast: { toasts.append($0) },
            bringMainWindowToFront: { windowBringCount += 1 },
            externalSourceIDDefaultsKey: extKey
        )

        // The same file delivered twice in quick succession opens only once.
        await IncomingDocument.openMacBatch([externalTrack], listeningShare: shareCoordinator, environment: env)
        await IncomingDocument.openMacBatch([externalTrack], listeningShare: shareCoordinator, environment: env)

        if let extSourceID = UserDefaults.standard.string(forKey: extKey) {
            cleanupSourceIDs.append(extSourceID)
        }
        XCTAssertEqual(playedDirectCount, 1)
        XCTAssertEqual(windowBringCount, 1)

        // Unsupported-only batch shows error toast without starting playback.
        await IncomingDocument.openMacBatch([unsupported], listeningShare: shareCoordinator, environment: env)
        XCTAssertEqual(playedDirectCount, 1)
        XCTAssertEqual(toasts.last?.tone, .error)
    }
}
