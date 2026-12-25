import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 大曲库上换文件夹标签(#651):以前每换一次都整库重分、列表冻着半个多小时。现在主线程上的同步冲洗不为它等,
/// 后台逐批重判那个文件夹,读者自始至终读实时目录;中途又来了新的写入、又换了标签,停下让路,之后接着判到最新的那一份。
@MainActor
final class LibraryCatalogMirrorFolderTagTests: XCTestCase {
    private var directory: URL!
    private var mirrors: [LibraryCatalogMirror] = []

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LibraryCatalogMirrorFolderTag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        LibraryCatalogHost.deviceIsConstrainedForTesting = { false }
    }

    override func tearDown() async throws {
        LibraryCatalogHost.deviceIsConstrainedForTesting = nil
        for mirror in mirrors {
            await mirror.stop()
            await mirror.waitForLocalizedIndexVerificationForTesting()
            mirror.lock.withLock { mirror.state.catalog }?.close()
        }
        mirrors = []
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private static func inputs(_ tags: [String: ListeningContentKind]) -> LibraryCatalogMirrorInputs {
        var inputs = LibraryCatalogMirrorTests.defaultInputs
        inputs.grouping.classification.folderRules = SpokenWordFolderRules(
            folderTags: ["src-a": tags],
            sources: [LibraryFolderSourceDescriptor(source: MusicSource(id: "src-a", name: "Alpha", type: .smb))]
        )
        return inputs
    }

    func testALargeLibraryAppliesFolderTagsInTheBackgroundWithoutFreezing() async throws {
        let pending = LibraryPendingSongWrites()
        var environment = LibraryCatalogMirrorEnvironment(
            catalogURL: directory.appendingPathComponent("library-catalog.sqlite"),
            storeURL: directory.appendingPathComponent("library-songs.sqlite")
        )
        environment.synchronousGroupingRebuildMaximumSongs = 40
        environment.incrementalApplyMaximumPause = .milliseconds(400)
        let scrolling = InteractionFlag()
        environment.incrementalApplyGate = { !scrolling.isSet }
        let mirror = LibraryCatalogMirror(environment: environment, pendingWrites: pending)
        mirrors.append(mirror)
        let catalog = try LibraryCatalog(path: environment.catalogURL.path)
        let songs = LibraryCatalogMirrorTests.makeSongs(320, sources: ["src-a", "src-b"])
        _ = try catalog.apply(upserts: songs)
        try catalog.setGroupingConfiguration(LibraryCatalogMirrorTests.defaultInputs.grouping)
        try catalog.markAuthoritative(minimumSongsContentRevision: 1)
        let generation = try catalog.groupingGeneration()
        mirror.configureAuthoritativeReady(catalog: catalog, ownerReady: true, pendingWrites: pending)
        mirror.updateInputs(LibraryCatalogMirrorTests.defaultInputs)
        await mirror.waitUntilIdle()
        XCTAssertNil(mirror.shownExclusions)

        // 正滑着列表时换标签,主线程接着来一次同步冲洗:马上返回,读者照读实时目录,写入照落。
        scrolling.set(true)
        mirror.applyInteraction.set(true)
        mirror.updateInputs(Self.inputs(["/Music/src-a": .podcast]))
        let excluded = Self.inputs(["/Music/src-a": .excluded])
        mirror.updateInputs(excluded)
        let added = Song(id: "added-while-waiting", title: "Added", albumTitle: "Album 0", artistName: "Singer 0", duration: 90,
                         fileFormat: .flac, filePath: "/Music/src-b/added.flac", sourceID: "src-b")
        let sequence = pending.record(upserts: [added])
        mirror.enqueueAuthoritativeApply(
            upserts: [added], deletingIDs: [], renaming: [:], throughSequence: sequence, pendingWrites: pending
        )
        let start = ContinuousClock.now
        mirror.flushAuthoritativeWritesSync(pendingWrites: pending)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
        XCTAssertEqual(pending.pendingCount, 0)
        XCTAssertFalse(mirror.readsAreFrozen)
        XCTAssertEqual(mirror.readableCatalog?.isFrozenView, false)

        scrolling.set(false)
        mirror.applyInteraction.set(false)
        await mirror.waitUntilIdle()
        XCTAssertEqual(catalog.groupingConfiguration, excluded.grouping, "the newest tags are the ones applied")
        XCTAssertEqual(try catalog.excludedSongCountsBySource(), ["src-a": 160])
        XCTAssertEqual(try catalog.songCount(.visible), 161)
        XCTAssertEqual(try catalog.songCount(.everything), 321)
        XCTAssertEqual(mirror.shownExclusions?.hasExclusions, true)
        XCTAssertEqual(try catalog.groupingGeneration(), generation)
        XCTAssertEqual(mirror.statistics.groupingRebuilds, 0)
        XCTAssertGreaterThanOrEqual(mirror.statistics.folderTagPasses, 1)
        XCTAssertEqual(mirror.statistics.frozenReads, 0)
        XCTAssertEqual(mirror.statistics.unreadableSpells, 0)
    }
}
