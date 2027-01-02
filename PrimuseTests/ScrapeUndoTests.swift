import PrimuseKit
import UIKit
import XCTest
@testable import Primuse

/// 撤销单曲刮削（#746）：标签、封面、歌词回到刮削之前，写在歌旁边的封面文件也一起改回；刮削之后又改过的、
/// 不是刮削写的文件一概不动；音乐源连不上时本机先改回来，连上再点一次接着写。
@MainActor
final class ScrapeUndoTests: LibraryReadyCatalogFixture {
    private static let sourceID = "scrape-undo-nas"
    private static let audioPath = "/Paper Lanterns.mp3"
    private static let coverPath = "/Paper Lanterns-cover.jpg"

    @MainActor
    private struct Setup {
        let root: URL
        let library: MusicLibrary
        let connector: FolderConnector
        let manager: SourceManager
        let sources: SourcesStore
        let song: Song

        func file(_ path: String) -> Data? { try? Data(contentsOf: root.appendingPathComponent(String(path.dropFirst()))) }
        var row: Song? { library.storedSong(id: song.id) }
    }

    override func setUp() async throws {
        try await super.setUp()
        let mode = EmbeddedCoverPolicy.mode()
        EmbeddedCoverPolicy.setMode(.off)
        addTeardownBlock { EmbeddedCoverPolicy.setMode(mode) }
    }

    private func makeSetup(
        coverFile: Data? = nil, filePicture: Data? = nil, adjust: (inout Song) -> Void = { _ in }
    ) throws -> Setup {
        let root = directory.appendingPathComponent("files-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let audio = TagRereadBatchTests.mp3(title: "Paper Lanterns", picture: filePicture)
        try audio.write(to: root.appendingPathComponent(String(Self.audioPath.dropFirst())))
        if let coverFile { try coverFile.write(to: root.appendingPathComponent(String(Self.coverPath.dropFirst()))) }
        var song = Song(
            id: "scrape-undo-\(UUID().uuidString)", title: "Paper Lanterns", albumTitle: "Harbour Notes", artistName: "Quay Ensemble",
            duration: 2, fileFormat: .mp3, filePath: Self.audioPath, sourceID: Self.sourceID, fileSize: Int64(audio.count),
            coverArtFileName: coverFile == nil ? nil : Self.coverPath
        )
        adjust(&song)
        let source = MusicSource(id: Self.sourceID, name: "Attic NAS", type: .smb)
        let connector = FolderConnector(sourceID: source.id, root: root)
        let library = makeLibrary()
        library.addSongs([song], affectedSourceIDs: [source.id])
        let songID = song.id
        addTeardownBlock { @MainActor in
            ScrapeUndoStore.shared.remove(songIDs: [songID])
            await ScrapeUndoStore.shared.waitForWrites()
            await MetadataAssetStore.shared.invalidateCoverCache(forSongID: songID)
            _ = await MetadataAssetStore.shared.invalidateLyricsCache(forSongID: songID)
        }
        return Setup(
            root: root, library: library, connector: connector,
            manager: SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector }),
            sources: SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources-\(songID)")), song: song
        )
    }

    private func jpeg(_ color: UIColor) throws -> Data {
        try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).jpegData(withCompressionQuality: 0.9) { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        })
    }

    private func scrape(_ setup: Setup, title: String, album: String? = nil, cover: Data?) async throws {
        let song = try XCTUnwrap(setup.row)
        var catalog = ScrapeReviewCatalog()
        if let cover {
            catalog.add(.init(id: "wrong", source: "wrong", value: .cover(.init(data: cover))), for: .cover)
            catalog.recommended[.cover] = "wrong"
        }
        let request = ScraperSettings(sources: []).reviewFields(for: song, parts: .all)
        var draft = ScrapeReviewDraft(song: song, catalog: catalog, request: request, defaults: request)
        var form = ScrapeManualMetadataForm(draft: draft)
        form.setText(title, for: .title)
        if let album { form.setText(album, for: .album) }
        XCTAssertTrue(draft.applyManualEdits(from: form))
        XCTAssertEqual(draft.cover != nil, cover != nil)
        let center = ScrapeWritebackCenter.shared
        center.startManual(.init(draft: draft, images: ScrapeReviewImages(), library: setup.library,
                                 sourceManager: setup.manager, sourcesStore: setup.sources, onApplied: { _ in }))
        try await settle(center)
    }

    @discardableResult
    private func undo(_ setup: Setup) async throws -> ScrapeWritebackCenter.Job {
        let center = ScrapeWritebackCenter.shared
        center.startUndo(.init(song: setup.song, library: setup.library, sourceManager: setup.manager,
                               sourcesStore: setup.sources, onApplied: { _ in }))
        let jobID = try XCTUnwrap(center.jobs.last?.id)
        while center.isRunning { try await Task.sleep(for: .milliseconds(5)) }
        let job = try XCTUnwrap(center.jobs.first { $0.id == jobID })
        center.acknowledge()
        return job
    }

    private func settle(_ center: ScrapeWritebackCenter) async throws {
        while center.isRunning { try await Task.sleep(for: .milliseconds(5)) }
        center.acknowledge()
    }

    private func state(_ kind: ScrapeWritebackCenter.StepKind, in job: ScrapeWritebackCenter.Job) -> ScrapeWritebackCenter.StepState? {
        job.steps.first { $0.kind == kind }?.state
    }

    // MARK: -

    func testUndoBringsBackTagsAndRemovesTheCoverFileTheScrapeCreated() async throws {
        let setup = try makeSetup()
        try await scrape(setup, title: "Wrong Song", album: "Wrong Album", cover: jpeg(.red))
        let scraped = try XCTUnwrap(setup.row)
        XCTAssertEqual(scraped.title, "Wrong Song")
        XCTAssertEqual(StoredArtworkOrigin.resolve(scraped.coverArtFileName), .selected)
        XCTAssertNotNil(scraped.userMetadataEditedAt)
        XCTAssertNotNil(setup.file(Self.coverPath), "the scrape wrote a cover beside the song")
        XCTAssertNotNil(ScrapeUndoStore.shared.records[setup.song.id])

        let job = try await undo(setup)
        XCTAssertFalse(job.hasFailure, "\(job.steps)")
        let restored = try XCTUnwrap(setup.row)
        XCTAssertEqual(restored.title, "Paper Lanterns")
        XCTAssertEqual(restored.albumTitle, "Harbour Notes")
        XCTAssertNil(restored.coverArtFileName)
        XCTAssertNil(restored.userMetadataEditedAt)
        XCTAssertNil(setup.file(Self.coverPath), "the next scan would pick the wrong cover up again")
        XCTAssertNotNil(setup.file(Self.audioPath))
        XCTAssertNil(ScrapeUndoStore.shared.records[setup.song.id])
        let cached = await MetadataAssetStore.shared.cachedCoverData(forSongID: setup.song.id)
        XCTAssertNil(cached)
    }

    func testUndoPutsBackTheCoverFileThatWasThereBefore() async throws {
        let original = try jpeg(.blue)
        let setup = try makeSetup(coverFile: original)
        try await scrape(setup, title: "Wrong Song", cover: jpeg(.red))
        XCTAssertNotEqual(setup.file(Self.coverPath), original)

        let job = try await undo(setup)
        XCTAssertFalse(job.hasFailure, "\(job.steps)")
        XCTAssertEqual(setup.file(Self.coverPath), original, "byte for byte, not re-encoded")
        XCTAssertEqual(setup.row?.coverArtFileName, Self.coverPath)
    }

    func testScrapingTwiceStillUndoesToTheOriginal() async throws {
        let original = try jpeg(.blue)
        let setup = try makeSetup(coverFile: original)
        try await scrape(setup, title: "Wrong One", cover: jpeg(.red))
        try await scrape(setup, title: "Wrong Two", cover: jpeg(.green))

        try await undo(setup)
        XCTAssertEqual(setup.row?.title, "Paper Lanterns")
        XCTAssertEqual(setup.file(Self.coverPath), original)
        XCTAssertNil(setup.row?.userMetadataEditedAt)
    }

    func testLaterEditsAndForeignFilesAreLeftAlone() async throws {
        let setup = try makeSetup()
        try await scrape(setup, title: "Wrong Song", album: "Wrong Album", cover: jpeg(.red))
        var edited = try XCTUnwrap(setup.row)
        edited.title = "My Own Title"
        edited.userMetadataEditedAt = Date().addingTimeInterval(5)
        setup.library.replaceSong(edited)
        let mine = try jpeg(.green)
        try mine.write(to: setup.root.appendingPathComponent(String(Self.coverPath.dropFirst())))

        let job = try await undo(setup)
        let row = try XCTUnwrap(setup.row)
        XCTAssertEqual(row.title, "My Own Title")
        XCTAssertEqual(row.albumTitle, "Harbour Notes")
        XCTAssertNotNil(row.userMetadataEditedAt, "the hand edit still has to survive the next read")
        XCTAssertEqual(setup.file(Self.coverPath), mine, "not the file the scrape wrote")
        XCTAssertEqual(state(.source, in: job), .partial(String(localized: "scrape_undo_source_changed")))
    }

    func testAnUnreachableSourceKeepsTheRestOfTheUndoForLater() async throws {
        let setup = try makeSetup()
        try await scrape(setup, title: "Wrong Song", cover: jpeg(.red))
        await setup.connector.setOffline(true)
        let first = try await undo(setup)
        XCTAssertEqual(setup.row?.title, "Paper Lanterns", "what is on this device goes back right away")
        XCTAssertNil(setup.row?.coverArtFileName)
        XCTAssertEqual(state(.source, in: first)?.hasFailure, true)
        XCTAssertNotNil(setup.file(Self.coverPath))
        XCTAssertNotNil(ScrapeUndoStore.shared.records[setup.song.id])

        await setup.connector.setOffline(false)
        let second = try await undo(setup)
        XCTAssertFalse(second.hasFailure, "\(second.steps)")
        XCTAssertNil(setup.file(Self.coverPath))
        XCTAssertEqual(setup.row?.title, "Paper Lanterns")
        XCTAssertNil(ScrapeUndoStore.shared.records[setup.song.id])
    }

    func testUndoReturnsTheEarlierLyricsWithoutPinningThem() async throws {
        let setup = try makeSetup()
        let assets = MetadataAssetStore.shared
        let songID = setup.song.id
        let original = LyricsContentParser.parseText("[00:01.00]Paper lanterns\n[00:03.00]Trace the quay")
        let wrong = LyricsContentParser.parseText("[00:01.00]Another song\n[00:04.00]Entirely")
        let stored = await assets.cacheLyrics(original, forSongID: songID, force: true)
        XCTAssertTrue(stored)
        let capture = await ScrapeUndoCapture.begin(for: setup.song)
        let replaced = await assets.cacheLyrics(wrong, forSongID: songID, force: true, origin: .user)
        XCTAssertTrue(replaced)
        await ScrapeUndoStore.shared.finish(capture, after: setup.song)
        let pinnedByScrape = await assets.isUserPinned(forSongID: songID)
        XCTAssertTrue(pinnedByScrape)

        try await undo(setup)
        let lines = await assets.cachedLyrics(forSongID: songID)
        XCTAssertEqual(lines?.map(\.text), original.map(\.text))
        let pinned = await assets.isUserPinned(forSongID: songID)
        XCTAssertFalse(pinned, "the source may update these lyrics again, as before the scrape")
    }

    func testUndoingLyricsThatWereMissingLeavesRoomForAutomaticOnes() async throws {
        let setup = try makeSetup()
        let assets = MetadataAssetStore.shared
        let songID = setup.song.id
        let capture = await ScrapeUndoCapture.begin(for: setup.song)
        let wrong = LyricsContentParser.parseText("[00:01.00]Another song")
        let stored = await assets.cacheLyrics(wrong, forSongID: songID, force: true, origin: .user)
        XCTAssertTrue(stored)
        await ScrapeUndoStore.shared.finish(capture, after: setup.song)

        try await undo(setup)
        let lines = await assets.cachedLyrics(forSongID: songID)
        XCTAssertNil(lines)
        let cleared = await assets.hasUserClearedLyrics(forSongID: songID)
        XCTAssertFalse(cleared, "undoing is not the listener asking for no lyrics")
    }

    func testAScrapeThatChangedNothingLeavesNothingToUndo() async throws {
        let setup = try makeSetup()
        let capture = await ScrapeUndoCapture.begin(for: setup.song)
        await ScrapeUndoStore.shared.finish(capture, after: setup.song)
        XCTAssertNil(ScrapeUndoStore.shared.records[setup.song.id])
        let job = try await undo(setup)
        XCTAssertTrue(job.hasFailure)
        XCTAssertEqual(setup.row?.title, "Paper Lanterns")
    }

    func testRecordsSurviveRelaunchAndOldFilesAreCollected() async throws {
        let folder = directory.appendingPathComponent("undo-store", isDirectory: true)
        let store = ScrapeUndoStore(directory: folder)
        var song = Song(id: "relaunch", title: "Paper Lanterns", fileFormat: .mp3, filePath: Self.audioPath, sourceID: Self.sourceID)
        song.lyricsFileName = nil
        let assets = MetadataAssetStore.shared
        addTeardownBlock { await assets.invalidateCoverCache(forSongID: "relaunch") }
        let original = try jpeg(.blue)
        let reference = await assets.storeAttributedCover(original, songID: song.id, origin: .embedded)
        song.coverArtFileName = reference
        let capture = await ScrapeUndoCapture.begin(for: song)
        var after = song
        after.coverArtFileName = "selected-" + String(repeating: "ab", count: 32) + ".jpg"
        await store.finish(capture, after: after)
        await store.waitForWrites()

        let reopened = ScrapeUndoStore(directory: folder)
        await reopened.prepare()
        let record = try XCTUnwrap(reopened.records[song.id])
        XCTAssertEqual(record.cover?.referenceBefore, reference)
        let image = await reopened.data(named: record.cover?.imageBefore)
        XCTAssertEqual(image, original)

        reopened.remove(songIDs: [song.id])
        await reopened.waitForWrites()
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("files").path)
        XCTAssertEqual(files, [])
    }

    // MARK: - 恢复文件标签

    func testRestoringFileTagsAlsoReplacesAScrapedCoverWithTheFilesOwn() async throws {
        let assets = MetadataAssetStore.shared
        let scrapedCover = await assets.storeAttributedCover(try jpeg(.red), songID: nil, origin: .selected)
        let withPicture = try makeSetup(filePicture: jpeg(.blue)) { song in
            song.title = "Wrong Song"
            song.coverArtFileName = scrapedCover
            song.userMetadataEditedAt = Date(timeIntervalSince1970: 1_700_000_000)
        }
        let result = await makeBackfill(withPicture).restoreFileTags(songIDs: [withPicture.song.id])
        XCTAssertEqual(result.completed, 1)
        XCTAssertEqual(withPicture.row?.title, "Paper Lanterns")
        XCTAssertEqual(StoredArtworkOrigin.resolve(withPicture.row?.coverArtFileName), .embedded)

        // 文件里没有封面：和别的字段一样，文件里没有就留着现在的。
        let withoutPicture = try makeSetup { song in
            song.title = "Wrong Song"
            song.coverArtFileName = scrapedCover
            song.userMetadataEditedAt = Date(timeIntervalSince1970: 1_700_000_000)
        }
        _ = await makeBackfill(withoutPicture).restoreFileTags(songIDs: [withoutPicture.song.id])
        XCTAssertEqual(withoutPicture.row?.title, "Paper Lanterns")
        XCTAssertEqual(withoutPicture.row?.coverArtFileName, scrapedCover)
    }

    private func makeBackfill(_ setup: Setup) -> MetadataBackfillService {
        stoppingAtTeardown(MetadataBackfillService(
            library: setup.library, sourceManager: setup.manager, backfillableSourceIDs: { [Self.sourceID] },
            storageDirectory: directory.appendingPathComponent("backfill-\(setup.song.id)", isDirectory: true)
        ))
    }
}

/// 一个本机目录当 NAS：列得出、写得进、删得掉；`offline` 时什么都做不了。
private actor FolderConnector: MusicSourceConnector {
    let sourceID: String
    nonisolated let supportsSidecarWriting = true
    private let root: URL
    private var offline = false

    init(sourceID: String, root: URL) {
        self.sourceID = sourceID
        self.root = root
    }

    func setOffline(_ value: Bool) { offline = value }

    private func url(_ path: String) throws -> URL {
        if offline { throw SourceError.connectionFailed("offline") }
        return root.appendingPathComponent(path.hasPrefix("/") ? String(path.dropFirst()) : path)
    }

    func connect() async throws {}
    func disconnect() async {}

    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        let folder = try url(path)
        return try FileManager.default.contentsOfDirectory(atPath: folder.path).map { name in
            let size = try Data(contentsOf: folder.appendingPathComponent(name)).count
            return RemoteFileItem(name: name, path: "/" + name, isDirectory: false, size: Int64(size), modifiedDate: nil)
        }
    }

    func localURL(for path: String) async throws -> URL {
        let file = try url(path)
        guard FileManager.default.fileExists(atPath: file.path) else { throw SourceError.fileNotFound(path) }
        return file
    }

    func writeFile(data: Data, to path: String) async throws { try data.write(to: url(path)) }
    func deleteFile(at path: String) async throws { try FileManager.default.removeItem(at: url(path)) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}
