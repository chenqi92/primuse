import CryptoKit
import Darwin
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class LocalVolumeBookmarkAndImportTests: XCTestCase {
    private var tempRoot: URL!
    private var cleanupSourceIDs: [String] = []

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave5LocalExtdrive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for id in cleanupSourceIDs {
            LocalBookmarkStore.remove(sourceID: id)
            LocalVolumeEventLog.shared.endVolumeUnmount(volumeURL: nil)
        }
        cleanupSourceIDs.removeAll()
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func writeFakeAudio(_ url: URL, size: Int = 4096) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: max(size, 1024)).write(to: url)
    }

    // MARK: - EXT-P0-1: VolumeMountSnapshot & Scan Inventory Unplug Protection

    func testVolumeMountSnapshotFailsClosedWhenRootDisappearsOrReplacesInode() async throws {
        let mountRoot = tempRoot.appendingPathComponent("USBDrive", isDirectory: true)
        try writeFakeAudio(mountRoot.appendingPathComponent("Album/01.flac"))
        let snapshot = try VolumeMountSnapshot(capturing: mountRoot)
        XCTAssertTrue(snapshot.isUnchanged())

        try FileManager.default.removeItem(at: mountRoot)
        XCTAssertFalse(snapshot.isUnchanged())
        XCTAssertThrowsError(try snapshot.verifyUnchanged()) { error in
            guard case SourceError.pathNotFound = error else { return XCTFail("Expected pathNotFound, got \(error)") }
        }

        // Recreating a directory at the same path gets a new inode; snapshot must still detect replacement.
        try FileManager.default.createDirectory(at: mountRoot, withIntermediateDirectories: true)
        XCTAssertFalse(snapshot.isUnchanged())

        // buildScanInventorySafe on an unplugged root throws SourceError.pathNotFound instead of empty list.
        let missingRoot = tempRoot.appendingPathComponent("UnpluggedMount", isDirectory: true)
        let resolver = LocalFileSource.PathResolver(roots: [], canonicalBasePath: missingRoot.path)
        do {
            _ = try await LocalFileSource.buildScanInventorySafe(sourceID: "s1", startURLs: [missingRoot], paths: resolver)
            XCTFail("Expected pathNotFound for missing volume root")
        } catch SourceError.pathNotFound {}
    }

    // MARK: - EXT-P0-2: InPlaceFileRewrite Pre-Write Bookmark & Timestamp Rounding Protection

    func testInPlaceRewriteNeverDropsBackupOnExFATOrFAT32TimestampRoundingAndCapturesPreWriteBookmark() throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000.432)
        let roundedFATDate = Date(timeIntervalSince1970: 1_750_000_002.000)
        let recorded = InPlaceFileRewriteRestorePolicy.RecordedState(
            originalSHA256: "orig-sha",
            damagedSize: 2_000_000,
            damagedModified: baseDate,
            attemptedWriteSHA256: "attempted-full-sha",
            attemptedWritePrefixSHA256: "attempted-prefix-sha",
            attemptedWritePrefixByteCount: 65_536,
            damagedSHA256: "damaged-sha"
        )

        // FAT32 2s timestamp rounding with matching damagedSHA256 or prefix SHA must restore, never dropBackup!
        XCTAssertEqual(
            InPlaceFileRewriteRestorePolicy.decide(
                recorded: recorded,
                observed: .init(size: 2_000_000, modified: roundedFATDate),
                readTargetSHA256: { "damaged-sha" }
            ),
            .restoreFromBackup
        )
        XCTAssertEqual(
            InPlaceFileRewriteRestorePolicy.decide(
                recorded: recorded,
                observed: .init(size: 2_000_000, modified: roundedFATDate),
                readTargetSHA256: { "post-remount-sha" },
                readTargetPrefixSHA256: { _ in "attempted-prefix-sha" }
            ),
            .restoreFromBackup
        )
        // Even if prefix differs while size == damagedSize and attemptedWriteSHA256 is present, keep backup rather than dropping.
        XCTAssertEqual(
            InPlaceFileRewriteRestorePolicy.decide(
                recorded: recorded,
                observed: .init(size: 2_000_000, modified: roundedFATDate),
                readTargetSHA256: { "ambiguous-same-size-sha" },
                readTargetPrefixSHA256: { _ in "different-prefix" }
            ),
            .keepBackupForRetry
        )

        // Pre-write bookmark is captured BEFORE overwrite even when omitDamagedSnapshot simulates sudden unplug.
        let backups = tempRoot.appendingPathComponent("Backups", isDirectory: true)
        let originalBytes = Data(repeating: 0x31, count: 150_000)
        let editedBytes = Data(repeating: 0x42, count: 200_000)
        let oldVolumeSong = tempRoot.appendingPathComponent("OldMount/Lossless/Track.flac")
        let sourceEdit = tempRoot.appendingPathComponent("edited.flac")
        try FileManager.default.createDirectory(at: oldVolumeSong.deletingLastPathComponent(), withIntermediateDirectories: true)
        try originalBytes.write(to: oldVolumeSong)
        try editedBytes.write(to: sourceEdit)

        XCTAssertThrowsError(try InPlaceFileRewrite.rewrite(
            oldVolumeSong,
            with: sourceEdit,
            sourceID: "ext-p0-2",
            backupDirectory: backups,
            faults: .init(failWriteAfterBytes: 80_000, failRestore: true, omitDamagedSnapshot: true)
        ))
        let pending = InPlaceFileRewrite.pendingRestores(in: backups)
        XCTAssertEqual(pending.count, 1)
        XCTAssertNotNil(pending.first?.fileBookmark, "fileBookmark must be captured before overwrite while drive is online")
    }

    // MARK: - EXT-P0-3: Non-mmap CUE & STRM Reads

    func testCueSheetParserReadsValidSheetAndRejectsOversizedSheetWithoutMmap() throws {
        let cueURL = tempRoot.appendingPathComponent("Album.cue")
        let cueText = """
        PERFORMER "Artist"
        TITLE "Album"
        FILE "01.flac" WAVE
          TRACK 01 AUDIO
            TITLE "Opening"
            INDEX 01 00:00:00
        """
        try Data(cueText.utf8).write(to: cueURL)
        let parsed = try XCTUnwrap(CueSheetParser.parse(contentsOf: cueURL))
        XCTAssertEqual(parsed.files.first?.tracks.first?.title, "Opening")

        let oversized = tempRoot.appendingPathComponent("Huge.cue")
        try Data(repeating: 0x20, count: CueSheetScanCache.maximumSheetBytes + 10).write(to: oversized)
        XCTAssertNil(CueSheetParser.parse(contentsOf: oversized))
    }

    // MARK: - EXT-P1-1 & EXT-P1-2: Wake Wildcard Log & Unmount Suppression Window

    func testSystemWakeRecordsWildcardVolumeEntryAndWillUnmountSuppressesReResolution() async throws {
        let log = LocalVolumeEventLog(observeSystemEvents: false)
        let g0 = log.currentGeneration
        log.recordVolumeEvent(volumeURL: URL(fileURLWithPath: "/Volumes/Other1"))
        log.recordVolumeEvent(volumeURL: URL(fileURLWithPath: "/Volumes/Other2"))
        let afterOthers = log.checkForAffectedVolume(since: g0, rootPaths: ["/Volumes/MusicSSD/Lossless"])
        XCTAssertFalse(afterOthers.affected)

        log.recordSystemWake()
        let afterWake = log.checkForAffectedVolume(since: afterOthers.generation, rootPaths: ["/Volumes/MusicSSD/Lossless"])
        XCTAssertTrue(afterWake.affected, "recordSystemWake must append wildcard entry so post-wake checkForAffectedVolume is true")

        // 15s unmount suppression window prevents LocalFileSource from re-locking security scope during eject.
        let volumeRoot = tempRoot.appendingPathComponent("EjectingDisk", isDirectory: true)
        try writeFakeAudio(volumeRoot.appendingPathComponent("Song.flac"))
        let sourceID = "unmount-suppress-\(UUID().uuidString)"
        cleanupSourceIDs.append(sourceID)
        try LocalBookmarkStore.save(sourceID: sourceID, url: volumeRoot)

        let local = LocalFileSource(sourceID: sourceID, basePath: volumeRoot)
        let now: UInt64 = 10_000_000_000
        await local.setUptimeProviderForTesting { now }
        try await local.connect()
        let activeBefore = await local.activeReferenceRootCountForTesting
        XCTAssertEqual(activeBefore, 1)

        LocalVolumeEventLog.shared.beginVolumeUnmount(volumeURL: volumeRoot, nowUptime: now)
        _ = LocalFileSourceVolumeRegistry.shared.releaseAffectedSourcesSynchronously(forVolumeURL: volumeRoot)
        _ = await LocalFileSourceVolumeRegistry.shared.releaseAffectedSourcesAndWait(forVolumeURL: volumeRoot)
        XCTAssertTrue(LocalVolumeEventLog.shared.isVolumeUnmounting(forRootPaths: [volumeRoot.path], nowUptime: now + 5_000_000_000))

        await local.resolveReferenceRootsIfNeeded(checkReachability: true)
        let activeDuringUnmount = await local.activeReferenceRootCountForTesting
        XCTAssertEqual(activeDuringUnmount, 0, "Background access during 15s willUnmount window must not re-acquire security scope")

        // Clearing unmount on remount restores normal resolution immediately.
        LocalVolumeEventLog.shared.endVolumeUnmount(volumeURL: volumeRoot)
        LocalVolumeEventLog.shared.recordVolumeEvent(volumeURL: volumeRoot)
        try await local.connect()
        let activeAfterRemount = await local.activeReferenceRootCountForTesting
        XCTAssertEqual(activeAfterRemount, 1)
    }

    // MARK: - EXT-P2-2: Local Source Overlap Detection

    /// 选的文件夹已经全在某个开着的源里才拦下;只重合一部分、选了上一层、那个源停用了或扫的不是这里,照常添加。
    func testOnlyFolderAnotherSourceAlreadyScansIsRefused() throws {
        let library = tempRoot.appendingPathComponent("ExistingLibrary", isDirectory: true)
        let jazz = library.appendingPathComponent("Jazz", isDirectory: true)
        let rock = library.appendingPathComponent("Rock", isDirectory: true)
        let elsewhere = tempRoot.appendingPathComponent("Elsewhere", isDirectory: true)
        for folder in [jazz, rock, elsewhere] { try writeFakeAudio(folder.appendingPathComponent("01.flac")) }

        let existingID = "existing-local-\(UUID().uuidString)"
        cleanupSourceIDs.append(existingID)
        try LocalBookmarkStore.save(sourceID: existingID, url: library)
        let existing = MusicSource(id: existingID, name: "ExistingLibrary", type: .local, basePath: library.path)
        func scanning(_ urls: [URL], by source: MusicSource) throws -> String? {
            LocalSourceOverlapPolicy.sourceAlreadyScanning(try LocalFileSelection(urls), in: [source])?.id
        }

        XCTAssertEqual(try scanning([library], by: existing), existingID)
        XCTAssertEqual(try scanning([jazz], by: existing), existingID)
        XCTAssertEqual(try scanning([jazz, rock], by: existing), existingID)
        XCTAssertNil(try scanning([jazz, elsewhere], by: existing), "还有一个文件夹没人扫,要能加进来")
        XCTAssertNil(try scanning([tempRoot], by: existing), "上一层还有别的歌")
        XCTAssertNil(try scanning([jazz.appendingPathComponent("01.flac")], by: existing))

        var disabled = existing
        disabled.isEnabled = false
        XCTAssertNil(try scanning([jazz], by: disabled))
        var onlyRock = existing
        onlyRock.extraConfig = MusicSource.encodeScannedDirectories(["/Rock"], into: nil, type: .local)
        XCTAssertEqual(try scanning([rock], by: onlyRock), existingID)
        XCTAssertNil(try scanning([jazz], by: onlyRock))
    }

    // MARK: - EXT-P1-4: lastKnownPath Folder Grant Fallback, Multi-Root Edit Preservation & Volume Rename

    func testGrantFolderAccessUsesLastKnownPathWhenFileBookmarkBrokenAndMultiRootEditPreservesSiblings() throws {
        let folderA = tempRoot.appendingPathComponent("RootA", isDirectory: true)
        let folderB = tempRoot.appendingPathComponent("RootB", isDirectory: true)
        let folderC = tempRoot.appendingPathComponent("RootC", isDirectory: true)
        let singleFileFolder = tempRoot.appendingPathComponent("Singles", isDirectory: true)
        let singleFile = singleFileFolder.appendingPathComponent("Replaced.flac")
        for dir in [folderA, folderB, folderC, singleFileFolder] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try writeFakeAudio(singleFile)

        // 1. Corrupt individual file bookmarkData; grantFolderAccess must still match via lastKnownPath.
        let fileSourceID = "broken-file-grant-\(UUID().uuidString)"
        cleanupSourceIDs.append(fileSourceID)
        try LocalBookmarkStore.saveReferences(sourceID: fileSourceID, selection: try LocalFileSelection([singleFile]))
        let key = LocalBookmarkStore.referencesKey(for: fileSourceID)
        var stored = try JSONDecoder().decode(
            [LocalBookmarkStore.StoredReference].self,
            from: try XCTUnwrap(UserDefaults.standard.data(forKey: key))
        )
        stored[0] = .init(
            virtualPathComponent: stored[0].virtualPathComponent,
            bookmarkData: Data("invalid-bookmark".utf8),
            isDirectory: false,
            lastKnownPath: stored[0].lastKnownPath
        )
        UserDefaults.standard.set(try JSONEncoder().encode(stored), forKey: key)
        XCTAssertEqual(try LocalBookmarkStore.grantFolderAccess(sourceID: fileSourceID, folderURL: singleFileFolder), 1)

        // 2. Editing one root in a multi-root v1 source preserves the sibling root bookmark.
        let multiID = "multi-edit-\(UUID().uuidString)"
        cleanupSourceIDs.append(multiID)
        try LocalBookmarkStore.saveReferences(sourceID: multiID, selection: try LocalFileSelection([folderA, folderB]))
        _ = try LocalBookmarkStore.persistEditedSourceSelection(
            sourceID: multiID,
            pickedURLs: [folderC],
            replacingRootIndex: 0
        )
        let resolvedAfterEdit = try XCTUnwrap(LocalBookmarkStore.resolveReferences(sourceID: multiID))
        XCTAssertEqual(resolvedAfterEdit.count, 2)
        XCTAssertEqual(
            Set(resolvedAfterEdit.map { LocalBookmarkStore.comparablePath($0.url) }),
            Set([LocalBookmarkStore.comparablePath(folderC), LocalBookmarkStore.comparablePath(folderB)])
        )

        // 3. Volume-rename subpath matching when old volume path is offline.
        let indices = LocalBookmarkStore.volumeRenameReauthorizationIndices(
            originalPaths: ["/Volumes/UnmountedOldName_\(UUID().uuidString)/Lossless/Jazz"],
            selectedPaths: ["/Volumes/RenamedSSD/Lossless/Jazz"]
        )
        XCTAssertEqual(indices, [0])
    }

    /// Authorising an opened file again after its drive was renamed moves every note of where it is, so the
    /// old location is not mistaken for a deleted file; its place in the source stays the same.
    func testReauthorisedOpenedFileIsRememberedAtItsNewPlace() {
        let old = "/Volumes/Old Harbour/Nocturne.flac"
        let moved = tempRoot.appendingPathComponent("Nocturne (live).flac")
        var opened = LocalBookmarkStore.StoredReference(
            virtualPathComponent: "Nocturne.flac", bookmarkData: Data([1]), isDirectory: false,
            fileName: "Nocturne.flac", lastKnownPath: old, openedPath: old
        )
        opened.relocate(to: moved, bookmark: Data([2]))
        XCTAssertEqual(opened.virtualPathComponent, "Nocturne.flac")
        XCTAssertEqual(opened.bookmarkData, Data([2]))
        XCTAssertEqual(opened.fileName, "Nocturne (live).flac")
        XCTAssertEqual(opened.lastKnownPath, LocalBookmarkStore.comparablePath(moved))
        XCTAssertEqual(opened.openedPath, LocalBookmarkStore.comparablePath(moved))

        var picked = LocalBookmarkStore.StoredReference(
            virtualPathComponent: "Nocturne.flac", bookmarkData: Data([1]), isDirectory: false,
            fileName: "Nocturne.flac", lastKnownPath: old
        )
        picked.relocate(to: moved, bookmark: Data([2]))
        XCTAssertNil(picked.openedPath)
    }

    // MARK: - EXT-P1-5: Unicode Spellings, CUE Identity Inheritance & Uppercase Sidecars

    func testUnicodeSpellingsCueTrackIdentityInheritanceAndUppercaseSidecars() throws {
        let nfc = "ポートの歌/Café.flac"
        let nfd = "ホ\u{309A}ートの歌/Cafe\u{0301}.flac"
        XCTAssertNotEqual(Array(nfc.utf8), Array(nfd.utf8))
        // The id follows the spelling on disk, as it always did: normalising it would give a song that is
        // removed and scanned again a new id, and its playlists and likes would no longer find it.
        XCTAssertEqual(
            LocalFileSource.generateID(sourceID: "src", path: nfd),
            SHA256.hash(data: Data("src:\(nfd)".utf8)).map { String(format: "%02x", $0) }.joined()
        )
        // A change event may spell the same name differently and still finds the song.
        for spelling in [nfc, nfd] {
            let candidates = LocalFileSource.candidateGeneratedIDs(sourceID: "src", path: spelling)
            XCTAssertEqual(candidates.first, LocalFileSource.generateID(sourceID: "src", path: spelling))
            XCTAssertTrue(candidates.contains(LocalFileSource.generateID(sourceID: "src", path: nfc)))
            XCTAssertTrue(candidates.contains(LocalFileSource.generateID(sourceID: "src", path: nfd)))
        }

        // Legacy NFD-hashed CUE track inherits id, dateAdded, and user-edited title when rescanned as NFC.
        let legacyDate = Date(timeIntervalSince1970: 1_700_123_456)
        var existingTrack = Song(
            id: "legacy-nfd-cue-track-id",
            title: "User Custom Title",
            trackNumber: 2,
            duration: 180,
            fileFormat: .flac,
            filePath: "/\(nfd)",
            sourceID: "src",
            dateAdded: legacyDate,
            cueSheetPath: "/ホ\u{309A}ートの歌/Album.cue",
            cueStartTime: 120.0,
            cueEndTime: 300.0
        )
        existingTrack.userMetadataEditedAt = legacyDate

        let rebuiltSong = Song(
            id: "new-nfc-cue-track-id",
            title: "CUE Raw Title",
            trackNumber: 2,
            duration: 180,
            fileFormat: .flac,
            filePath: "/\(nfc)",
            sourceID: "src",
            dateAdded: Date(),
            cueSheetPath: "/ポートの歌/Album.cue",
            cueStartTime: 120.004,
            cueEndTime: 300.0
        )
        let reconciled = LocalFileSource.reconcileCueTrackIdentities(
            built: [ConnectorScannedSong(song: rebuiltSong, displayName: rebuiltSong.title, titleMetadataInspected: false)],
            existingTracks: [existingTrack]
        )
        XCTAssertEqual(reconciled.first?.song.id, "legacy-nfd-cue-track-id")
        XCTAssertEqual(reconciled.first?.song.dateAdded, legacyDate)
        XCTAssertEqual(reconciled.first?.song.title, "User Custom Title")

        // Uppercase .LRC and .MP4 sidecars are discovered.
        let sidecarDir = tempRoot.appendingPathComponent("Sidecars", isDirectory: true)
        let audioURL = sidecarDir.appendingPathComponent("Track01.flac")
        let upperLRC = sidecarDir.appendingPathComponent("Track01.LRC")
        let upperMP4 = sidecarDir.appendingPathComponent("Track01.MP4")
        try writeFakeAudio(audioURL)
        try Data("[00:01.00]Hello".utf8).write(to: upperLRC)
        try Data("fake-mp4".utf8).write(to: upperMP4)
        let foundLRC = try XCTUnwrap(SidecarMetadataLoader.findLyrics(for: audioURL))
        let foundMP4 = try XCTUnwrap(SidecarMetadataLoader.findMusicVideo(for: audioURL))
        XCTAssertEqual(try foundLRC.resourceValues(forKeys: [.nameKey]).name, "Track01.LRC")
        XCTAssertEqual(try foundMP4.resourceValues(forKeys: [.nameKey]).name, "Track01.MP4")
        XCTAssertEqual(SidecarMetadataLoader.loadLyrics(at: foundLRC)?.first?.text, "Hello")
    }

    /// On a disk that tells upper and lower case apart, a lyrics or video file whose name differs from the
    /// song's only in case, or spells one character as two, is still taken along by an import.
    func testImportFindsSidecarsSpelledDifferently() throws {
        let root = tempRoot.appendingPathComponent("Spellings", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let title = "\u{30DD}\u{30FC}\u{30C8}の歌"
        XCTAssertNotEqual(Array(title.utf8), Array(title.decomposedStringWithCanonicalMapping.utf8))
        for name in [title.decomposedStringWithCanonicalMapping + ".LRC", "HARBOUR lights.Mp4", "Harbour Lights.flac", "Paper Boats.lrc"] {
            try Data("x".utf8).write(to: root.appendingPathComponent(name))
        }
        var index = LocalImportService.LanguageTaggedSidecarCache()
        let lyrics = index.sidecar(for: root.appendingPathComponent(title + ".flac"), extensions: ["ttml", "lrc"])
        XCTAssertEqual(lyrics?.lastPathComponent, title + ".LRC")
        let video = index.sidecar(for: root.appendingPathComponent("Harbour Lights.flac"), extensions: ["mp4"])
        XCTAssertEqual(video?.lastPathComponent, "HARBOUR lights.Mp4")
        XCTAssertNil(index.sidecar(for: root.appendingPathComponent("Harbour Lights.flac"), extensions: ["lrc"]))
    }

    // MARK: - EXT-P1-6: Case-Only Rename & EOPNOTSUPP / EINVAL / ENOSYS Fallback

    func testExclusiveRenameHandlesCaseOnlyRenameAndExtendedFallbackErrnos() throws {
        let dir = tempRoot.appendingPathComponent("CaseRename", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let lower = dir.appendingPathComponent("01 - intro.flac")
        let upper = dir.appendingPathComponent("01 - Intro.flac")
        try Data("flac-payload".utf8).write(to: lower)

        try LocalFileSource.exclusiveRename(
            from: lower,
            to: upper,
            renameImpl: { _, _ in errno = EOPNOTSUPP; return -1 }
        )
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        if names.count == 1 {
            // Case-insensitive APFS/exFAT: same inode renamed in-place to new case!
            XCTAssertEqual(names, ["01 - Intro.flac"])
        }
        XCTAssertEqual(try Data(contentsOf: upper), Data("flac-payload".utf8))

        for code in [ENOSYS, EINVAL] {
            let src = dir.appendingPathComponent("src-\(code).flac")
            let dst = dir.appendingPathComponent("dst-\(code).flac")
            try Data("ok".utf8).write(to: src)
            try LocalFileSource.exclusiveRename(
                from: src,
                to: dst,
                renameImpl: { _, _ in errno = code; return -1 },
                linkImpl: { _, _ in errno = code; return -1 }
            )
            XCTAssertTrue(FileManager.default.fileExists(atPath: dst.path))
        }
    }

    // MARK: - EXT-P1-8, EXT-P1-9 & EXT-P2-4: Picker CUE, Symlink Safety & Foreign iOS Path Filter

    func testSymlinkCycleAndBoundarySafetyCuePickerEligibilityAndForeignIOSPathFilter() async throws {
        let rootDir = tempRoot.appendingPathComponent("SymlinkRoot", isDirectory: true)
        let hiddenPool = rootDir.appendingPathComponent(".pool", isDirectory: true)
        let outsideDir = tempRoot.appendingPathComponent("OutsideRoot", isDirectory: true)
        let inRootTarget = hiddenPool.appendingPathComponent("HiddenTrack.flac")
        let outsideTarget = outsideDir.appendingPathComponent("Secret.flac")
        try writeFakeAudio(inRootTarget, size: 8192)
        try writeFakeAudio(outsideTarget, size: 4096)

        let inRootFileLink = rootDir.appendingPathComponent("LinkedTrack.flac")
        let outOfRootFileLink = rootDir.appendingPathComponent("EscapedTrack.flac")
        let cycleDirLink = rootDir.appendingPathComponent("CycleSelf")
        try FileManager.default.createSymbolicLink(at: inRootFileLink, withDestinationURL: inRootTarget)
        try FileManager.default.createSymbolicLink(at: outOfRootFileLink, withDestinationURL: outsideTarget)
        try FileManager.default.createSymbolicLink(at: cycleDirLink, withDestinationURL: rootDir)

        // LocalFileSelection resolves symlinks without throwing fileReadUnknown.
        let sel = try LocalFileSelection([inRootFileLink])
        XCTAssertEqual(sel.items.count, 1)
        XCTAssertFalse(sel.items[0].isDirectory)

        // A link is listed as the file it points to, with that file's size; one that leaves the source or loops back is not.
        let local = LocalFileSource(sourceID: "sym-src", basePath: rootDir)
        let listed = try await local.listFiles(at: "/")
        XCTAssertEqual(listed.map(\.name), [".pool", "LinkedTrack.flac"])
        let linkedTrack = try XCTUnwrap(listed.first { $0.name == "LinkedTrack.flac" })
        XCTAssertEqual(linkedTrack.path, "/.pool/HiddenTrack.flac")
        XCTAssertEqual(linkedTrack.size, 8192)

        let resolver = LocalFileSource.PathResolver(roots: [], canonicalBasePath: rootDir.resolvingSymlinksInPath().path)
        let inv = try await LocalFileSource.buildScanInventorySafe(sourceID: "sym-src", startURLs: [rootDir], paths: resolver)
        XCTAssertEqual(inv.items.map(\.path), [], "The scan follows no link, so a cycle cannot trap it")

        // Followed links would show the same song under two paths, and a rescan of the linked folder would not find it again.
        let linkedRoot = tempRoot.appendingPathComponent("VisibleLinks", isDirectory: true)
        let album = linkedRoot.appendingPathComponent("Albums/Harbour", isDirectory: true)
        try writeFakeAudio(album.appendingPathComponent("01 - Harbour Lights.flac"), size: 8192)
        try writeFakeAudio(linkedRoot.appendingPathComponent(".store/02 - Paper Boats.flac"), size: 8192)
        for (name, target) in [
            ("Favourites", "Albums/Harbour"), ("Best.flac", "Albums/Harbour/01 - Harbour Lights.flac"), ("Store", ".store"),
        ] {
            try FileManager.default.createSymbolicLink(
                at: linkedRoot.appendingPathComponent(name), withDestinationURL: linkedRoot.appendingPathComponent(target)
            )
        }
        let linkedSource = LocalFileSource(sourceID: "links", basePath: linkedRoot)
        func scannedPaths(from path: String) async throws -> [String] {
            var found: [String] = []
            for try await row in try await linkedSource.scanSongs(from: path) { found.append(row.song.filePath) }
            return found.sorted()
        }
        let whole = try await scannedPaths(from: "/")
        XCTAssertEqual(whole, ["/Albums/Harbour/01 - Harbour Lights.flac"])
        // Choosing a linked folder chooses the folder behind it, so a hidden one can still be scanned on purpose.
        let entries = try await linkedSource.listFiles(at: "/")
        XCTAssertEqual(entries.filter(\.isDirectory).map(\.path).sorted(), ["/.store", "/.store", "/Albums", "/Albums/Harbour"])
        XCTAssertEqual(entries.first { $0.name == "Best.flac" }?.path, "/Albums/Harbour/01 - Harbour Lights.flac")
        let store = try XCTUnwrap(entries.first { $0.name == "Store" })
        let chosen = try await scannedPaths(from: store.path)
        XCTAssertEqual(chosen, ["/.store/02 - Paper Boats.flac"])

        // EXT-P1-8: .cue is accepted by LocalMediaPicker.isEligiblePickedItem.
        let cueURL = rootDir.appendingPathComponent("Album.cue")
        try Data("FILE \"LinkedTrack.flac\" WAVE".utf8).write(to: cueURL)
        let cueSel = try LocalFileSelection([inRootFileLink, cueURL])
        XCTAssertTrue(cueSel.items.allSatisfy(LocalMediaPicker.isEligiblePickedItem))
        XCTAssertEqual(LocalMediaPicker.copyableURLs(from: cueSel), [inRootFileLink])

        // EXT-P2-4: Only /var/mobile and /private/var/mobile are flagged as foreign iOS container paths on macOS.
        XCTAssertTrue(SourcesStore.isForeignIOSContainerPath("/var/mobile/Containers/Data/Application/123/Documents/LocalMusic"))
        XCTAssertTrue(SourcesStore.isForeignIOSContainerPath("/private/var/mobile/Media"))
        XCTAssertFalse(SourcesStore.isForeignIOSContainerPath("/Volumes/UnpluggedExternalSSD/Music"))
        XCTAssertFalse(SourcesStore.isForeignIOSContainerPath("/Users/audiophile/Music"))
    }
}
